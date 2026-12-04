// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

#if os(macOS)
import Foundation
import AVFoundation
import SwiftUI
import CoreImage
import AppKit
import ChaoxingCore

/// Observable per-tile worker for simultaneous multi-video playback.
/// Being a reference `@Observable` object isolates 500ms progress ticks to its own tile without
/// re-evaluating sibling `AVPlayerView`s or the surrounding `LazyVGrid`.
@MainActor
@Observable
public final class MacBatchWatchWorker: Identifiable {
    public let id: String
    public let courseName: String
    public let chapterTitle: String
    public let video: ChaoxingVideoTask?
    public let liveTask: ChaoxingLiveTask?
    public let title: String
    public private(set) var playURL: String?
    public let screenshotURL: String?
    public let isLiveReplay: Bool
    public let webPageURL: String?
    public var duration: Int
    public let legalRate: Double
    public let player: AVPlayer

    /// Smooth per-second UI progress position.
    public var displayedSec: Int
    /// Last position confirmed/persisted by the server.
    public var reportedSec: Int
    public var nextTickInSec: Int
    public var statusText: String
    public var isPassed: Bool
    public var isMuted: Bool
    public var isBuffering: Bool
    public var isPlayerReady: Bool
    public var hasPlaybackStarted: Bool
    public var playerError: String?

    /// `true` once the player has finished initial loading/buffering and started rendering frames,
    /// or when no direct media stream can be loaded (allowing heartbeat-only fallback without deadlocking).
    public var isPlaybackReadyForStudy: Bool {
        hasPlaybackStarted || playerError != nil || candidatePlayURLs.isEmpty
    }

    @ObservationIgnored private var candidatePlayURLs: [String]
    @ObservationIgnored private var currentPlayURLIndex = 0
    @ObservationIgnored private var itemStatusObserver: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObserver: NSKeyValueObservation?
    @ObservationIgnored private var endObserverToken: NSObjectProtocol?
    @ObservationIgnored private var bufferingWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSeekSec: Int?

    public init(
        courseName: String,
        chapterTitle: String,
        video: ChaoxingVideoTask,
        initialSec: Int
    ) {
        let initialURLs = video.videoPlayURL.flatMap { $0.isEmpty ? nil : [$0] } ?? []
        self.id = video.id
        self.courseName = courseName
        self.chapterTitle = chapterTitle
        self.video = video
        self.liveTask = nil
        self.title = video.name
        self.candidatePlayURLs = initialURLs
        self.playURL = initialURLs.first
        self.screenshotURL = video.screenshotURL
        self.isLiveReplay = false
        self.webPageURL = nil
        self.duration = video.effectiveClipEnd
        self.legalRate = video.allowedMaxRate
        self.player = AVPlayer()
        self.displayedSec = initialSec
        self.reportedSec = initialSec
        self.nextTickInSec = 0
        self.statusText = "等待视频加载缓冲..."
        self.isPassed = false
        self.isMuted = true
        self.isBuffering = !initialURLs.isEmpty
        self.isPlayerReady = false
        self.hasPlaybackStarted = initialURLs.isEmpty
        self.playerError = nil

        self.player.isMuted = true
        self.player.automaticallyWaitsToMinimizeStalling = true
        self.player.defaultRate = Float(video.allowedMaxRate)
        startPlayback(startAtSec: initialSec)
    }

    public init(
        courseName: String,
        chapterTitle: String,
        liveTask: ChaoxingLiveTask,
        initialSec: Int
    ) {
        let initialURLs = liveTask.allPlayURLs
        self.id = liveTask.id
        self.courseName = courseName
        self.chapterTitle = chapterTitle
        self.video = nil
        self.liveTask = liveTask
        self.title = liveTask.title
        self.candidatePlayURLs = initialURLs
        self.playURL = initialURLs.first
        self.screenshotURL = nil
        self.isLiveReplay = true
        self.webPageURL = liveTask.webPageURL
        self.duration = max(1, liveTask.duration)
        self.legalRate = 1.0
        self.player = AVPlayer()
        self.displayedSec = initialSec
        self.reportedSec = initialSec
        self.nextTickInSec = 0
        self.statusText = "连接直播回放 (\(liveTask.statusDescription))..."
        self.isPassed = false
        self.isMuted = true
        self.isBuffering = !initialURLs.isEmpty
        self.isPlayerReady = false
        self.hasPlaybackStarted = false
        self.playerError = nil

        self.player.isMuted = true
        self.player.automaticallyWaitsToMinimizeStalling = true
        self.player.defaultRate = 1.0
        startPlayback(startAtSec: initialSec)
    }

    public func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
    }

    /// Appends additional deduplicated playback URLs (e.g. `m3u8` + `mp4` fallback) discovered after session init,
    /// and automatically kicks off playback if no stream is currently ready.
    public func updateStreamURLs(_ urls: [String], startAtSec: Int) {
        let hadCount = candidatePlayURLs.count
        for raw in urls {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !candidatePlayURLs.contains(trimmed) {
                candidatePlayURLs.append(trimmed)
            }
        }
        guard candidatePlayURLs.count > hadCount else { return }
        if !isPlayerReady && (player.currentItem == nil || playerError != nil) {
            currentPlayURLIndex = hadCount
            playURL = candidatePlayURLs[currentPlayURLIndex]
            startPlayback(startAtSec: startAtSec)
        }
    }

    public func startPlayback(startAtSec: Int, overridePlayURL: String? = nil) {
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
            endObserverToken = nil
        }
        bufferingWatchdogTask?.cancel()
        bufferingWatchdogTask = nil

        if let overridePlayURL, !overridePlayURL.isEmpty {
            if let existingIdx = candidatePlayURLs.firstIndex(of: overridePlayURL) {
                currentPlayURLIndex = existingIdx
            } else {
                candidatePlayURLs.insert(overridePlayURL, at: 0)
                currentPlayURLIndex = 0
            }
        }

        let targetURL = currentPlayURLIndex < candidatePlayURLs.count ? candidatePlayURLs[currentPlayURLIndex] : nil
        self.playURL = targetURL
        let referer = isLiveReplay ? "\(ChaoxingCourseStudyService.zhiboBase)/" : "https://mooc1-2.chaoxing.com/ananas/modules/video/index.html"
        guard let item = MacVideoPlayerController.makeAuthenticatedPlayerItem(urlString: targetURL, referer: referer) else {
            isBuffering = false
            playerError = isLiveReplay ? "直播回放心跳同步中（30s/次）" : "无视频直链（仍正常上报心跳）"
            return
        }

        // Keep forward buffer lean and cap peak HLS bitrate so 5-10 simultaneous tiles start up quickly without saturating bandwidth.
        item.preferredForwardBufferDuration = 3
        item.preferredPeakBitRate = 1_500_000

        let shouldSeek = startAtSec > 0 && startAtSec < max(1, duration - 3)
        pendingSeekSec = shouldSeek ? startAtSec : nil
        isBuffering = true
        isPlayerReady = false
        hasPlaybackStarted = false
        playerError = nil

        player.automaticallyWaitsToMinimizeStalling = true
        player.defaultRate = Float(legalRate)
        player.replaceCurrentItem(with: item)

        if isLiveReplay {
            endObserverToken = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.restart(at: 0)
                }
            }
        }

        timeControlObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] p, _ in
            let tc = p.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch tc {
                case .playing:
                    self.isBuffering = false
                    if self.isPlayerReady && self.pendingSeekSec == nil {
                        self.hasPlaybackStarted = true
                    }
                    self.bufferingWatchdogTask?.cancel()
                    self.bufferingWatchdogTask = nil
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                case .paused:
                    self.isBuffering = !self.isPlayerReady && self.playerError == nil
                @unknown default:
                    break
                }
            }
        }

        itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let errText = observedItem.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === observedItem else { return }
                switch status {
                case .readyToPlay:
                    self.isPlayerReady = true
                    self.playerError = nil
                    self.bufferingWatchdogTask?.cancel()
                    self.bufferingWatchdogTask = nil
                    if let seekSec = self.pendingSeekSec {
                        self.pendingSeekSec = nil
                        let target = CMTime(seconds: Double(seekSec), preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                self.player.defaultRate = Float(self.legalRate)
                                self.player.play()
                                self.player.rate = Float(self.legalRate)
                                if self.player.timeControlStatus == .playing {
                                    self.isBuffering = false
                                    self.hasPlaybackStarted = true
                                }
                            }
                        }
                    } else {
                        self.player.defaultRate = Float(self.legalRate)
                        self.player.play()
                        self.player.rate = Float(self.legalRate)
                        if self.player.timeControlStatus == .playing {
                            self.isBuffering = false
                            self.hasPlaybackStarted = true
                        }
                    }
                case .failed:
                    self.bufferingWatchdogTask?.cancel()
                    self.bufferingWatchdogTask = nil
                    if self.tryFallbackStream() {
                        return
                    }
                    self.isPlayerReady = false
                    self.isBuffering = false
                    self.playerError = errText ?? "画面加载失败（心跳仍在运行）"
                case .unknown:
                    self.isBuffering = true
                @unknown default:
                    break
                }
            }
        }

        // If another fallback stream exists (e.g. progressive MP4 when HLS m3u8 times out), switch automatically after 15s stall.
        if currentPlayURLIndex + 1 < candidatePlayURLs.count {
            let watchedItem = item
            bufferingWatchdogTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.player.currentItem === watchedItem, !self.isPlayerReady else { return }
                    _ = self.tryFallbackStream()
                }
            }
        }

        // Kick off playback immediately only when starting from 0; otherwise wait for `.readyToPlay` -> seek -> play
        // so the tile does not flash frames from 00:00 before jumping to `startAtSec`.
        if !shouldSeek {
            player.play()
        }
    }

    private func tryFallbackStream() -> Bool {
        let nextIndex = currentPlayURLIndex + 1
        guard nextIndex < candidatePlayURLs.count else { return false }
        currentPlayURLIndex = nextIndex
        startPlayback(startAtSec: displayedSec)
        return true
    }

    public func restart(at startAtSec: Int) {
        let target = CMTime(seconds: Double(startAtSec), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.player.defaultRate = Float(self.legalRate)
                self.player.play()
                self.player.rate = Float(self.legalRate)
            }
        }
    }

    public func stopAndCleanup() {
        bufferingWatchdogTask?.cancel()
        bufferingWatchdogTask = nil
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
            endObserverToken = nil
        }
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

public enum MacWorkspaceTab: String, CaseIterable, Identifiable {
    case study = "课程看课"
    case sign = "课程签到"
    case groups = "群聊签到"
    case settings = "账号与设置"

    public var id: String { rawValue }
    public var systemImage: String {
        switch self {
        case .study: return "play.rectangle.on.rectangle"
        case .sign: return "location.viewfinder"
        case .groups: return "bubble.left.and.bubble.right"
        case .settings: return "gearshape"
        }
    }
}

enum PendingBatchPayload: Sendable {
    case video(ChaoxingVideoTask)
    case live(ChaoxingLiveTask)

    var id: String {
        switch self {
        case .video(let v): return v.id
        case .live(let l): return l.id
        }
    }

    var displayName: String {
        switch self {
        case .video(let v): return v.name
        case .live(let l): return l.title
        }
    }
}

struct PendingBatchItem: Sendable {
    let courseName: String
    let chapterTitle: String
    let payload: PendingBatchPayload
}

enum WorkerOutcome: Sendable {
    case passed
    case skipped
    case rateLimited(restSeconds: Int?)
    case failed(String)
}

#endif
