// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

#if os(macOS)
import Foundation
import AVFoundation
import SwiftUI
import CoreImage
import AppKit
import ChaoxingCore

@MainActor
@Observable
public final class MacVideoPlayerController {
    public let player = AVPlayer()
    public var currentSpeed: ChaoxingPlaybackSpeed = .x1
    public var isPlaying = false
    public var isBuffering = false
    public var isReady = false
    public var playerErrorMessage: String?
    public var currentSeconds: Double = 0
    public var durationSeconds: Double = 0

    private var boostTimer: Timer?
    private var timeObserverToken: Any?
    private var endObserverToken: NSObjectProtocol?
    private var rateObserver: NSKeyValueObservation?
    private var itemStatusObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private var pendingResumeSec: Int?

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func get() -> Bool { lock.withLock { value } }
        func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    }
    private let suppressRateFlag = AtomicFlag()
    private var isBoostSeekInFlight = false
    private var pendingBoostDelta: Double = 0

    nonisolated private var suppressRateObservation: Bool {
        get { suppressRateFlag.get() }
        set { suppressRateFlag.set(newValue) }
    }

    public var onPlaybackEvent: ((ChaoxingVideoDragEvent, Int) -> Void)?

    public init() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 && !self.isBoostSeekInFlight {
                    self.currentSeconds = sec
                }
                if let dur = self.player.currentItem?.duration.seconds, dur.isFinite && dur > 0 {
                    self.durationSeconds = dur
                }
                self.isPlaying = self.player.rate > 0
            }
        }
        timeControlObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let tc = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch tc {
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = self.player.currentItem != nil
                case .playing:
                    self.isBuffering = false
                case .paused:
                    self.isBuffering = self.player.currentItem != nil && !self.isReady && self.playerErrorMessage == nil
                @unknown default:
                    break
                }
            }
        }
        rateObserver = player.observe(\.rate, options: [.old, .new]) { [weak self] player, change in
            guard let self else { return }
            if self.suppressRateObservation { return }
            let oldRate = change.oldValue ?? 0
            let newRate = change.newValue ?? player.rate
            Task { @MainActor [weak self] in
                guard let self, !self.suppressRateObservation else { return }
                let wasPlaying = oldRate > 0
                let nowPlaying = newRate > 0
                self.isPlaying = nowPlaying
                if !wasPlaying && nowPlaying {
                    if !self.currentSpeed.isNativeRateSupported || abs(Double(newRate) - self.currentSpeed.rawValue) > 0.05 {
                        self.suppressRateObservation = true
                        self.applyCurrentRate(playing: true)
                        self.suppressRateObservation = false
                    }
                    let playSec = Int(round(self.player.currentTime().seconds.isFinite ? self.player.currentTime().seconds : self.currentSeconds))
                    self.onPlaybackEvent?(.play, playSec)
                } else if wasPlaying && !nowPlaying {
                    let curSec = self.player.currentTime().seconds.isFinite ? self.player.currentTime().seconds : self.currentSeconds
                    let dur = self.durationSeconds
                    if dur <= 0 || curSec < dur - 0.5 {
                        self.onPlaybackEvent?(.pause, Int(round(curSec)))
                    }
                }
            }
        }
    }

    public func cleanup() {
        stopBoostTimer()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
            endObserverToken = nil
        }
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        rateObserver?.invalidate()
        rateObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    public func load(urlString: String?, fallbackDuration: Int, resumeAtSeconds: Int = 0) {
        suppressRateObservation = true
        stopBoostTimer()
        player.pause()
        isPlaying = false
        isReady = false
        playerErrorMessage = nil
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
            endObserverToken = nil
        }
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil

        let shouldResume = resumeAtSeconds > 0 && resumeAtSeconds < max(1, fallbackDuration - 3)
        pendingResumeSec = shouldResume ? resumeAtSeconds : nil
        currentSeconds = shouldResume ? Double(resumeAtSeconds) : 0
        durationSeconds = Double(max(0, fallbackDuration))
        suppressRateObservation = false

        guard let item = Self.makeAuthenticatedPlayerItem(urlString: urlString) else {
            isBuffering = false
            player.replaceCurrentItem(with: nil)
            if urlString != nil {
                playerErrorMessage = "无效的视频播放地址"
            }
            return
        }

        isBuffering = true
        player.replaceCurrentItem(with: item)

        itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let errMsg = observedItem.error?.localizedDescription
            let itemDur = observedItem.duration.seconds
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === observedItem else { return }
                switch status {
                case .readyToPlay:
                    self.isReady = true
                    self.playerErrorMessage = nil
                    if itemDur.isFinite && itemDur > 0 {
                        self.durationSeconds = itemDur
                    }
                    if let resume = self.pendingResumeSec {
                        self.pendingResumeSec = nil
                        let target = CMTime(seconds: Double(resume), preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                self.isBuffering = self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                                if self.isPlaying {
                                    self.suppressRateObservation = true
                                    self.applyCurrentRate(playing: true)
                                    self.suppressRateObservation = false
                                }
                            }
                        }
                    } else {
                        self.isBuffering = self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    }
                case .failed:
                    self.isReady = false
                    self.isBuffering = false
                    self.isPlaying = false
                    self.stopBoostTimer()
                    self.playerErrorMessage = errMsg ?? "视频流加载失败，请切换网络或重试"
                case .unknown:
                    self.isBuffering = true
                @unknown default:
                    break
                }
            }
        }

        // Observe ONLY this specific AVPlayerItem so concurrent batch players never trigger main player ended events.
        endObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                self.stopBoostTimer()
                self.isPlaying = false
                let endSec = Int(round(max(self.durationSeconds, self.currentSeconds)))
                self.currentSeconds = Double(endSec)
                self.onPlaybackEvent?(.ended, endSec)
            }
        }
    }

    public static func makeAuthenticatedPlayerItem(
        urlString: String?,
        referer: String = "https://mooc1-2.chaoxing.com/ananas/modules/video/index.html"
    ) -> AVPlayerItem? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        let headers = [
            "Referer": referer,
            "User-Agent": ChaoxingCourseStudyService.pcWebUserAgent
        ]
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        return AVPlayerItem(asset: asset)
    }

    public func setSpeed(_ speed: ChaoxingPlaybackSpeed) {
        currentSpeed = speed
        let nativeRate = Float(speed.isNativeRateSupported ? speed.rawValue : 16.0)
        player.defaultRate = nativeRate
        if isPlaying || player.rate > 0 {
            suppressRateObservation = true
            applyCurrentRate(playing: true)
            suppressRateObservation = false
        }
    }

    public func togglePlayPause() {
        if isPlaying || player.rate > 0 {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        guard player.currentItem != nil else { return }
        if durationSeconds > 0 && currentSeconds >= durationSeconds - 0.5 {
            seek(to: 0, emitLog: false)
        }
        suppressRateObservation = true
        let wasPlaying = isPlaying || player.rate > 0
        applyCurrentRate(playing: true)
        suppressRateObservation = false
        if !wasPlaying && isPlaying {
            onPlaybackEvent?(.play, Int(round(currentSeconds)))
        }
    }

    public func pause() {
        suppressRateObservation = true
        let wasPlaying = isPlaying || player.rate > 0
        stopBoostTimer()
        player.pause()
        isPlaying = false
        suppressRateObservation = false
        if wasPlaying {
            onPlaybackEvent?(.pause, Int(round(currentSeconds)))
        }
    }

    public func seek(to seconds: Double, emitLog: Bool = true) {
        let upper = durationSeconds > 0 ? durationSeconds : max(seconds, 0)
        let clamped = max(0, min(seconds, upper))
        pendingResumeSec = nil
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentSeconds = clamped
        if emitLog {
            onPlaybackEvent?(.drag, Int(round(clamped)))
        }
    }

    private func applyCurrentRate(playing: Bool) {
        stopBoostTimer()
        guard playing, player.currentItem != nil else {
            player.pause()
            isPlaying = false
            return
        }

        isPlaying = true
        let nativeRate = Float(currentSpeed.isNativeRateSupported ? currentSpeed.rawValue : 16.0)
        player.defaultRate = nativeRate
        player.play()
        player.rate = nativeRate

        if !currentSpeed.isNativeRateSupported {
            // AVFoundation reliably plays up to 16x; 32x and 64x pair 16x with non-overlapping forward seeks
            // ONLY once the video item is actually ready and playing (never during initial buffering).
            pendingBoostDelta = 0
            isBoostSeekInFlight = false
            let stepPeriod = 0.25
            let extraPerTick = (currentSpeed.rawValue - 16.0) * stepPeriod
            boostTimer = Timer.scheduledTimer(withTimeInterval: stepPeriod, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isPlaying, self.isReady, self.player.timeControlStatus == .playing else { return }
                    self.pendingBoostDelta += extraPerTick
                    guard !self.isBoostSeekInFlight else { return }

                    let dur = self.durationSeconds
                    let rawCur = self.player.currentTime().seconds
                    let cur = rawCur.isFinite ? rawCur : self.currentSeconds
                    let next = cur + self.pendingBoostDelta
                    self.pendingBoostDelta = 0

                    if dur > 0 && next >= dur - 0.3 {
                        self.suppressRateObservation = true
                        self.stopBoostTimer()
                        self.player.pause()
                        self.isPlaying = false
                        self.suppressRateObservation = false
                        self.seek(to: dur, emitLog: false)
                        self.onPlaybackEvent?(.ended, Int(round(dur)))
                    } else {
                        self.isBoostSeekInFlight = true
                        let target = CMTime(seconds: next, preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                            Task { @MainActor [weak self] in
                                self?.isBoostSeekInFlight = false
                            }
                        }
                        self.currentSeconds = next
                    }
                }
            }
        }
    }

    private func stopBoostTimer() {
        boostTimer?.invalidate()
        boostTimer = nil
        isBoostSeekInFlight = false
        pendingBoostDelta = 0
    }
}

public struct MacStudyLogLine: Identifiable, Sendable {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public let id = UUID()
    public let time: String
    public let message: String
    public let isError: Bool

    public init(message: String, isError: Bool = false) {
        self.time = Self.formatter.string(from: Date())
        self.message = message
        self.isError = isError
    }
}
#endif
