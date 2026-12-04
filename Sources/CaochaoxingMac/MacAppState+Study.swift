// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

#if os(macOS)
import Foundation
import AVFoundation
import SwiftUI
import CoreImage
import AppKit
import ChaoxingCore

extension MacAppState {
    // MARK: - Courses, Chapters & Content (Cached + Cancellable)

    public func loadCourses(forceRefresh: Bool = false) async {
        guard let client, let targetPhone = activePhoneNumber else { return }
        let expectedGen = accountSwitchGeneration
        if forceRefresh {
            clearCaches()
            coursesCacheByPhone.removeValue(forKey: targetPhone)
        }
        isLoadingCourses = true
        studyErrorMessage = nil
        defer {
            if accountSwitchGeneration == expectedGen {
                isLoadingCourses = false
            }
        }
        do {
            let fetched = try await ChaoxingCourseService.fetchCourses(client: client)
            while let accountRemovalTask { await accountRemovalTask.value }
            guard accountSwitchGeneration == expectedGen, activePhoneNumber == targetPhone else { return }
            courses = fetched
            coursesCacheByPhone[targetPhone] = fetched
            syncActiveClientSessionInMemory()
            try? await persistAccounts()
            guard accountSwitchGeneration == expectedGen, activePhoneNumber == targetPhone else { return }
            appendLog("已加载 \(courses.count) 门课程")
            if selectedStudyCourse == nil {
                let preferred = courses.first(where: { starredCourseIds.contains($0.courseId) }) ?? courses.first
                if let preferred {
                    selectStudyCourse(preferred)
                }
            }
        } catch {
            guard accountSwitchGeneration == expectedGen, activePhoneNumber == targetPhone else { return }
            studyErrorMessage = error.localizedDescription
            appendLog("获取课程失败: \(error.localizedDescription)", isError: true)
        }
    }

    public func selectStudyCourse(_ course: ChaoxingCourse, forceRefresh: Bool = false) {
        if !forceRefresh && selectedStudyCourse?.id == course.id && (isLoadingChapters || !chapters.isEmpty) {
            return
        }
        courseSelectTask?.cancel()
        chapterSelectTask?.cancel()
        selectedStudyCourse = course
        selectedChapter = nil
        selectedVideo = nil
        videos = []
        liveTasks = []
        chapterAttachments = []
        studyErrorMessage = nil

        if !forceRefresh, let cached = chaptersCache[course.id] {
            currentCpi = cached.cpi
            chapters = cached.chapters
            if let firstChapter = preferredInitialChapter(from: cached.chapters) {
                selectChapter(firstChapter)
            }
            return
        }

        chapters = []
        guard let client else { return }
        isLoadingChapters = true

        courseSelectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.selectedStudyCourse?.id == course.id {
                    self.isLoadingChapters = false
                }
            }
            do {
                let result = try await ChaoxingCourseStudyService.fetchCourseChapters(
                    client: client,
                    courseId: course.courseId,
                    classId: course.classId,
                    knownCpi: course.cpi ?? 0
                )
                try Task.checkCancellation()
                guard self.selectedStudyCourse?.id == course.id else { return }
                self.chaptersCache[course.id] = result
                self.currentCpi = result.cpi
                self.chapters = result.chapters
                if result.chapters.isEmpty {
                    self.appendLog("[\(course.courseName)] 暂无已发布章节")
                } else {
                    let pendingCnt = result.chapters.filter { ($0.pendingJobCount ?? 0) > 0 }.count
                    self.appendLog("[\(course.courseName)] 加载 \(result.chapters.count) 个章节（待完成 \(pendingCnt) 节，cpi=\(result.cpi)）")
                    if let firstChapter = self.preferredInitialChapter(from: result.chapters) {
                        self.selectChapter(firstChapter)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.selectedStudyCourse?.id == course.id else { return }
                self.studyErrorMessage = error.localizedDescription
                self.appendLog("加载章节失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private func preferredInitialChapter(from list: [ChaoxingChapterNode]) -> ChaoxingChapterNode? {
        let quizKeywords = ["测验", "作业", "考试", "测试", "题库", "问卷", "结课报告"]
        func looksLikeQuiz(_ ch: ChaoxingChapterNode) -> Bool {
            quizKeywords.contains { ch.title.contains($0) }
        }
        // 1. Prefer first unfinished chapter that doesn't look like a quiz/exam
        if let pendingNonQuiz = list.first(where: { ($0.pendingJobCount ?? 0) > 0 && !looksLikeQuiz($0) }) {
            return pendingNonQuiz
        }
        // 2. Next prefer chapters with unknown status (e.g., `roundpointStudent review`) that don't look like quizzes
        if let unknownNonQuiz = list.first(where: { $0.pendingJobCount == nil && !looksLikeQuiz($0) }) {
            return unknownNonQuiz
        }
        // 3. Fallback to any pending chapter, or simply the first chapter
        return list.first(where: { ($0.pendingJobCount ?? 0) > 0 }) ?? list.first
    }

    public func activeCookiesForWebView() -> [ChaoxingStoredCookie] {
        if let live = client?.exportCookies(), !live.isEmpty {
            return live
        }
        return activeAccount?.cookies ?? []
    }

    public func chapterStudyURL(for chapter: ChaoxingChapterNode) -> URL? {
        let resolvedCpi = currentCpi > 0 ? currentCpi : (selectedStudyCourse?.cpi ?? 0)
        var comps = URLComponents(string: "https://mooc1.chaoxing.com/mycourse/studentstudy")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "chapterId", value: chapter.id),
            URLQueryItem(name: "courseId", value: String(chapter.courseId)),
            URLQueryItem(name: "clazzid", value: String(chapter.classId)),
            URLQueryItem(name: "mooc2", value: "1")
        ]
        if resolvedCpi > 0 {
            items.append(URLQueryItem(name: "cpi", value: String(resolvedCpi)))
        }
        comps?.queryItems = items
        return comps?.url
    }

    public func refreshSelectedChapterAfterWebSession() {
        if let chapter = selectedChapter {
            let cacheKey = "\(chapter.courseId)_\(chapter.classId)_\(chapter.id)"
            chapterContentCache.removeValue(forKey: cacheKey)
            selectChapter(chapter, forceRefresh: true)
        }
    }

    public func selectChapter(_ chapter: ChaoxingChapterNode, forceRefresh: Bool = false) {
        if !forceRefresh && selectedChapter?.id == chapter.id && (isLoadingVideos || !videos.isEmpty || !liveTasks.isEmpty || !chapterAttachments.isEmpty) {
            return
        }
        chapterSelectTask?.cancel()
        selectedChapter = chapter
        selectedVideo = nil
        studyErrorMessage = nil

        let cacheKey = "\(chapter.courseId)_\(chapter.classId)_\(chapter.id)"
        if !forceRefresh, let cached = chapterContentCache[cacheKey] {
            videos = cached.videos
            liveTasks = cached.liveTasks
            chapterAttachments = cached.otherAttachments
            if let firstVideo = cached.videos.first(where: { !$0.isPassed && $0.isJob }) ?? cached.videos.first {
                selectVideo(firstVideo)
            }
            return
        }

        videos = []
        liveTasks = []
        chapterAttachments = []
        guard let client else { return }
        isLoadingVideos = true

        let resolvedCpi = currentCpi > 0 ? currentCpi : (selectedStudyCourse?.cpi ?? 0)
        chapterSelectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.selectedChapter?.id == chapter.id {
                    self.isLoadingVideos = false
                }
            }
            do {
                let fetched = try await ChaoxingCourseStudyService.fetchChapterContent(
                    client: client,
                    courseId: chapter.courseId,
                    classId: chapter.classId,
                    chapterId: chapter.id,
                    cpi: resolvedCpi
                )
                try Task.checkCancellation()
                guard self.selectedChapter?.id == chapter.id else { return }
                self.chapterContentCache[cacheKey] = fetched
                self.videos = fetched.videos
                self.liveTasks = fetched.liveTasks
                self.chapterAttachments = fetched.otherAttachments
                if fetched.videos.isEmpty && !fetched.liveTasks.isEmpty {
                    self.appendLog("[\(chapter.title)] 发现 \(fetched.liveTasks.count) 个直播回放任务，\(fetched.otherAttachments.count) 个其他任务")
                } else if fetched.videos.isEmpty && !fetched.otherAttachments.isEmpty {
                    let kinds = Set(fetched.otherAttachments.map(\.kind.displayName)).sorted().joined(separator: "/")
                    self.appendLog("[\(chapter.title)] 含 \(fetched.otherAttachments.count) 个非视频任务（\(kinds)）")
                } else {
                    let livePart = fetched.liveTasks.isEmpty ? "" : "，\(fetched.liveTasks.count) 个直播回放"
                    self.appendLog("[\(chapter.title)] 发现 \(fetched.videos.count) 个视频\(livePart)，\(fetched.otherAttachments.count) 个其他任务")
                }
                if let firstVideo = fetched.videos.first(where: { !$0.isPassed && $0.isJob }) ?? fetched.videos.first {
                    self.selectVideo(firstVideo)
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.selectedChapter?.id == chapter.id else { return }
                self.studyErrorMessage = error.localizedDescription
                self.appendLog("加载章节内容失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    public func selectVideo(_ video: ChaoxingVideoTask, forceReload: Bool = false) {
        if !forceReload && selectedVideo?.id == video.id && playerController.player.currentItem != nil && playerController.playerErrorMessage == nil {
            return
        }
        stopPlayerHeartbeat()
        selectedVideo = video
        lastHeartbeatSummary = nil
        heartbeatSentCount = 0
        let resumeSec = video.headOffsetMs > 0 ? video.headOffsetMs / 1000 : video.effectiveClipStart
        playerController.load(
            urlString: video.videoPlayURL,
            fallbackDuration: video.totalDuration,
            resumeAtSeconds: resumeSec
        )
    }

    public func completeDocument(_ attachment: ChaoxingChapterAttachment) async {
        guard let client, attachment.canCompleteAsDocument else { return }
        guard !completingDocumentIds.contains(attachment.id) else { return }
        completingDocumentIds.insert(attachment.id)
        defer { completingDocumentIds.remove(attachment.id) }

        do {
            let ok = try await ChaoxingCourseStudyService.completeDocumentTask(client: client, task: attachment)
            if ok {
                markDocumentAsPassedLocally(attachment)
                appendLog("📄 文档任务点已完成 ✅: \(attachment.name)")
            } else {
                appendLog("📄 文档任务点未返回通过状态: \(attachment.name)", isError: true)
            }
        } catch {
            appendLog("📄 文档任务点上报失败 [\(attachment.name)]: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Power Assertion (Prevent macOS App Nap from Throttling Heartbeats)

    private func updatePowerAssertion() {
        let needsAssertion = isAutoWatching || isBatchWatching
        if needsAssertion && powerActivityToken == nil {
            powerActivityToken = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
                reason: "Caochaoxing Course Video Heartbeat"
            )
        } else if !needsAssertion, let token = powerActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            powerActivityToken = nil
        }
    }

    // MARK: - Single-Video Player Adaptive Heartbeat

    func handlePlayerPlaybackEvent(_ event: ChaoxingVideoDragEvent, playingTimeSec: Int) async {
        guard let video = selectedVideo, let client else { return }
        if (isAutoWatching && autoWatchTaskId == video.id) || isBatchWatching { return }
        guard video.isReportableTask else { return }

        switch event {
        case .play:
            startPlayerHeartbeatLoop()
        case .pause, .ended:
            stopPlayerHeartbeat()
        case .drag, .playing:
            break
        }

        do {
            let speedLabel = playerController.currentSpeed.label
            let res = try await ChaoxingCourseStudyService.sendVideoLog(
                client: client,
                task: video,
                playingTimeSec: playingTimeSec,
                event: event
            )
            heartbeatSentCount += 1
            lastPlayerLogTime = Date()
            let statusText = "[\(speedLabel)] \(event.displayName) @ \(playingTimeSec)/\(video.totalDuration)s -> isPassed=\(res.isPassed)"
            lastHeartbeatSummary = statusText
            appendLog(statusText)

            if res.isPassed {
                await handleSingleVideoPassed(video)
            } else if event == .ended {
                appendLog("已播完并上报 ended(4)，服务端返回 isPassed=false（课程限速 \(Int(video.allowedMaxRate))x 或有效观看时长未达标，请使用同时看/合法挂机）", isError: true)
            }
        } catch {
            let msg = "播放器上报异常(\(event.displayName)): \(error.localizedDescription)"
            lastHeartbeatSummary = msg
            appendLog(msg, isError: true)
        }
    }

    private func startPlayerHeartbeatLoop() {
        stopPlayerHeartbeat()
        lastPlayerLogTime = Date()
        playerHeartbeatTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return }
                guard self.playerController.isPlaying,
                      self.playerController.isReady,
                      !self.playerController.isBuffering,
                      let video = self.selectedVideo,
                      video.isReportableTask,
                      let client = self.client else {
                    self.playerHeartbeatCountdownSec = 0
                    continue
                }

                let targetInterval = self.playerHeartbeatIntervalSec
                let elapsed = Date().timeIntervalSince(self.lastPlayerLogTime)
                self.playerHeartbeatCountdownSec = max(0, targetInterval - elapsed)

                if elapsed >= targetInterval {
                    self.lastPlayerLogTime = Date()
                    let sec = Int(round(self.playerController.currentSeconds))
                    let speedLabel = self.playerController.currentSpeed.label
                    do {
                        let res = try await ChaoxingCourseStudyService.sendVideoLog(
                            client: client,
                            task: video,
                            playingTimeSec: sec,
                            event: .playing
                        )
                        self.heartbeatSentCount += 1
                        let text = "[\(speedLabel) · 间隔\(String(format: "%.1f", targetInterval))s] playing(0) @ \(sec)/\(video.totalDuration)s -> isPassed=\(res.isPassed)"
                        self.lastHeartbeatSummary = text
                        self.appendLog(text)
                        if res.isPassed {
                            await self.handleSingleVideoPassed(video)
                            return
                        }
                        if res.videoTimeLimit || res.hasJobLimit {
                            self.appendLog("触发服务端学习时长或任务点上限，已暂停播放", isError: true)
                            self.playerController.pause()
                            return
                        }
                    } catch {
                        let msg = "心跳上报失败: \(error.localizedDescription)"
                        self.lastHeartbeatSummary = msg
                        self.appendLog(msg, isError: true)
                    }
                }
            }
        }
    }

    func stopPlayerHeartbeat() {
        playerHeartbeatTask?.cancel()
        playerHeartbeatTask = nil
        playerHeartbeatCountdownSec = 0
    }

    // MARK: - Single-Video Legal Auto-Watch

    public func startAutoWatch(for video: ChaoxingVideoTask) {
        guard video.isReportableTask else {
            appendLog("[\(video.name)] 非有效视频任务点（无 jobid 或 dtoken），已跳过", isError: true)
            return
        }
        if video.requiresFaceCapture {
            appendLog("[\(video.name)] 警告：课程启用了章节人脸抓拍，可能需要客户端配合人脸采集", isError: true)
        }
        stopPlayerHeartbeat()
        stopBatchAutoWatch()
        stopAutoWatch()
        guard let client else { return }

        isAutoWatching = true
        autoWatchTaskId = video.id
        updatePowerAssertion()
        // Sync single-video AVPlayer so the video visually plays along at the server-accepted speed.
        if selectedVideo?.id != video.id {
            selectVideo(video)
        }
        playerController.setSpeed(video.allowedMaxRate >= 2.0 ? .x2 : .x1)
        playerController.play()
        appendLog("开始合法挂机: \(video.name) · 速率 \(Int(video.allowedMaxRate))x · 间隔 \(max(15, video.reportTimeInterval))s · 区间 \(video.effectiveClipTime)")

        autoWatchRunner = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runLegalHeartbeatLoop(
                for: video,
                client: client,
                isReadyForStudy: { [weak self] in
                    guard let self else { return true }
                    return (self.playerController.isReady && !self.playerController.isBuffering)
                        || self.playerController.playerErrorMessage != nil
                        || (video.videoPlayURL?.isEmpty ?? true)
                },
                isCurrentlyBuffering: { [weak self] in
                    guard let self else { return false }
                    return self.playerController.isBuffering && self.playerController.playerErrorMessage == nil
                },
                onProgress: { displayed, reported, nextTick, status in
                    self.autoWatchDisplayedSec = displayed
                    self.autoWatchReportedSec = reported
                    self.autoWatchNextTickInSec = nextTick
                    self.lastHeartbeatSummary = status
                },
                onLoopRestart: { [weak self] startSec in
                    self?.playerController.seek(to: Double(startSec), emitLog: false)
                }
            )
            switch outcome {
            case .passed:
                await self.handleSingleVideoPassed(video)
            case .skipped, .rateLimited, .failed:
                self.stopAutoWatch()
            }
        }
    }

    public func stopAutoWatch() {
        let wasWatching = isAutoWatching
        autoWatchRunner?.cancel()
        autoWatchRunner = nil
        isAutoWatching = false
        autoWatchNextTickInSec = 0
        autoWatchTaskId = nil
        if wasWatching {
            playerController.pause()
        }
        updatePowerAssertion()
    }

    // MARK: - Streaming Simultaneous Watch (Fast Producer -> Immediate 3-Way Playback)

    /// Primary simultaneous watch entry point.
    /// Respects `watchAllCoursesAutomatically`:
    /// - `false` (default): watches ONLY the selected course.
    /// - `true`: watches the selected course first, then automatically continues across remaining courses.
    public func startSimultaneousWatch(preferredCourse: ChaoxingCourse? = nil) async {
        if courses.isEmpty {
            await loadCourses()
        }
        guard !courses.isEmpty else {
            appendLog("暂无课程可同时观看", isError: true)
            return
        }

        let primary = preferredCourse ?? selectedStudyCourse ?? courses.first
        if watchAllCoursesAutomatically {
            let orderedCourses = courses.sorted { lhs, rhs in
                if let primary {
                    if lhs.id == primary.id && rhs.id != primary.id { return true }
                    if rhs.id == primary.id && lhs.id != primary.id { return false }
                }
                let l = starredCourseIds.contains(lhs.courseId)
                let r = starredCourseIds.contains(rhs.courseId)
                if l != r { return l }
                return false
            }
            appendLog("🎬 启动跨课同时看（\(maxConcurrentWatches) 路流式同步播放 · 优先当前课，共 \(orderedCourses.count) 门课）")
            startBatchWatch(courses: orderedCourses, scopeLabel: "跨课全部 \(orderedCourses.count) 门课程")
        } else if let target = primary {
            appendLog("🎬 启动当前课程同时看（\(maxConcurrentWatches) 路流式同步播放 · 仅看 [\(target.courseName)]）")
            startBatchWatch(courses: [target], scopeLabel: target.courseName)
        }
    }

    public func startAllCoursesSimultaneousWatch() async {
        await startSimultaneousWatch()
    }

    public func startCourseBatchAutoWatch(for course: ChaoxingCourse) {
        if watchAllCoursesAutomatically {
            Task { await startSimultaneousWatch(preferredCourse: course) }
        } else {
            appendLog("🎬 启动当前课程同时看（\(maxConcurrentWatches) 路流式同步播放 · 仅看 [\(course.courseName)]）")
            startBatchWatch(courses: [course], scopeLabel: course.courseName)
        }
    }

    public func toggleBatchPlayerMute(taskId: String) {
        batchActiveWorkers.first(where: { $0.id == taskId })?.toggleMute()
    }

    public func skipBatchWorker(taskId: String) {
        if let task = batchWorkerTasks[taskId] {
            task.cancel()
        }
        if let worker = batchActiveWorkers.first(where: { $0.id == taskId }) {
            worker.stopAndCleanup()
            appendLog("⏭️ 已手动跳过: [\(worker.courseName)] \(worker.title)")
        }
    }

    private func cleanupAllBatchWorkers() {
        for worker in batchActiveWorkers {
            worker.stopAndCleanup()
        }
        batchActiveWorkers = []
    }

    /// Streams discovered unpassed videos immediately into up to `maxConcurrentWatches` simultaneous AVPlayers
    /// while continuing to scan remaining chapters in parallel (6-way scanner, skipping completed chapters).
    public func startBatchWatch(courses targetCourses: [ChaoxingCourse], scopeLabel: String) {
        playerController.pause()
        stopPlayerHeartbeat()
        stopAutoWatch()
        stopBatchAutoWatch()
        guard let client, !targetCourses.isEmpty else { return }

        isBatchWatching = true
        batchScopeLabel = scopeLabel
        batchCompletedCount = 0
        batchCompletedDocsCount = 0
        batchSkippedCount = 0
        batchTotalDiscoveredCount = 0
        batchQueueCount = 0
        batchCooldownRemainingSec = 0
        batchActiveWorkers = []
        batchScanProgress = "快速扫描 \(scopeLabel)..."
        updatePowerAssertion()

        batchRunner = Task { [weak self] in
            guard let self else { return }
            defer {
                self.cancelAllBatchWorkerTasks()
                self.cleanupAllBatchWorkers()
                self.batchScanProgress = nil
                self.batchCooldownRemainingSec = 0
                self.isBatchWatching = false
                self.batchQueueCount = 0
                self.updatePowerAssertion()
            }

            var pendingQueue: [PendingBatchItem] = []
            var seenItemIds: Set<String> = []
            var seenDocIds: Set<String> = []
            var scanningDone = false
            var failedCoursesCount = 0
            var effectiveConcurrency = max(1, self.maxConcurrentWatches)
            var cooldownUntil: Date? = nil

            // Background fast producer: scans chapters with 6-way bounded concurrency and skips chapters with `pendingJobCount == 0`.
            let producerTask = Task { [weak self] in
                guard let self else { return }
                for (cIdx, course) in targetCourses.enumerated() {
                    if Task.isCancelled { return }
                    self.batchScanProgress = "读取目录 \(cIdx + 1)/\(targetCourses.count): \(course.courseName)"
                    let fetched: (cpi: Int64, chapters: [ChaoxingChapterNode])
                    if let cached = self.chaptersCache[course.id] {
                        fetched = cached
                    } else {
                        do {
                            let fresh = try await ChaoxingCourseStudyService.fetchCourseChapters(
                                client: client,
                                courseId: course.courseId,
                                classId: course.classId,
                                knownCpi: course.cpi ?? 0
                            )
                            self.chaptersCache[course.id] = fresh
                            if self.selectedStudyCourse?.id == course.id {
                                self.currentCpi = fresh.cpi
                                self.chapters = fresh.chapters
                            }
                            fetched = fresh
                        } catch is CancellationError {
                            return
                        } catch {
                            failedCoursesCount += 1
                            self.appendLog("[\(course.courseName)] 读取章节失败: \(error.localizedDescription)", isError: true)
                            continue
                        }
                    }

                    if fetched.chapters.isEmpty {
                        continue
                    }

                    // Skip chapters explicitly confirmed as 0 pending (`pendingJobCount == 0`); keep `nil` (review/unknown) and `> 0`.
                    let candidateChapters = fetched.chapters.filter { ($0.pendingJobCount ?? 1) > 0 }
                    if candidateChapters.isEmpty {
                        self.appendLog("[\(course.courseName)] 所有章节均已完成，跳过扫描 ✅")
                        continue
                    }

                    let chunkSize = max(6, min(10, effectiveConcurrency))
                    var offset = 0
                    while offset < candidateChapters.count && !Task.isCancelled {
                        let end = min(candidateChapters.count, offset + chunkSize)
                        let slice = Array(candidateChapters[offset..<end])
                        self.batchScanProgress = "[\(course.courseName)] 高速扫描 \(end)/\(candidateChapters.count) 个待检查章节..."

                        let sliceContents = await withTaskGroup(of: (Int, ChaoxingChapterNode, ChaoxingChapterContent?).self) { group in
                            for (i, ch) in slice.enumerated() {
                                group.addTask {
                                    let content = try? await ChaoxingCourseStudyService.fetchChapterContent(
                                        client: client,
                                        courseId: ch.courseId,
                                        classId: ch.classId,
                                        chapterId: ch.id,
                                        cpi: fetched.cpi,
                                        skipPassedMediaMetadata: true
                                    )
                                    return (i, ch, content)
                                }
                            }
                            var res: [(Int, ChaoxingChapterNode, ChaoxingChapterContent?)] = []
                            for await item in group { res.append(item) }
                            return res.sorted { $0.0 < $1.0 }
                        }

                        for (_, ch, contentOpt) in sliceContents {
                            guard let content = contentOpt else { continue }
                            let cacheKey = "\(ch.courseId)_\(ch.classId)_\(ch.id)"
                            self.chapterContentCache[cacheKey] = content
                            if self.selectedChapter?.id == ch.id {
                                self.videos = content.videos
                                self.liveTasks = content.liveTasks
                                self.chapterAttachments = content.otherAttachments
                            }

                            // 1. Enqueue playable videos/audios FIRST so multi-way playback starts with zero wait.
                            for v in content.videos {
                                guard v.isReportableTask, !v.isPassed, !seenItemIds.contains(v.id) else { continue }
                                if v.requiresFaceCapture {
                                    seenItemIds.insert(v.id)
                                    self.batchSkippedCount += 1
                                    self.appendLog("⚠️ 跳过人脸抓拍视频: [\(course.courseName)] \(v.name)", isError: true)
                                    continue
                                }
                                seenItemIds.insert(v.id)
                                pendingQueue.append(PendingBatchItem(courseName: course.courseName, chapterTitle: ch.title, payload: .video(v)))
                                self.batchTotalDiscoveredCount += 1
                                self.batchQueueCount = pendingQueue.count
                            }

                            // 2. Enqueue external `zhibo.chaoxing.com` live-replay task points!
                            for live in content.liveTasks {
                                guard live.isReportableTask, !live.isPassed, !seenItemIds.contains(live.id) else { continue }
                                seenItemIds.insert(live.id)
                                pendingQueue.append(PendingBatchItem(courseName: course.courseName, chapterTitle: ch.title, payload: .live(live)))
                                self.batchTotalDiscoveredCount += 1
                                self.batchQueueCount = pendingQueue.count
                            }

                            // 3. Optionally auto-complete PDF/DOC/PPT document task points discovered during scan
                            if self.autoCompleteDocuments {
                                for doc in content.otherAttachments where doc.canCompleteAsDocument && !seenDocIds.contains(doc.id) {
                                    seenDocIds.insert(doc.id)
                                    if let ok = try? await ChaoxingCourseStudyService.completeDocumentTask(client: client, task: doc), ok {
                                        self.batchCompletedDocsCount += 1
                                        self.markDocumentAsPassedLocally(doc)
                                        self.appendLog("📄 已自动完成文档: [\(course.courseName)] \(doc.name)")
                                    }
                                }
                            }
                        }
                        offset = end
                    }
                }
                scanningDone = true
                self.batchScanProgress = nil
            }

            defer { producerTask.cancel() }

            // Streaming scheduler loop: launches AVPlayer + heartbeat workers immediately as videos/live replays arrive!
            while !Task.isCancelled {
                if let until = cooldownUntil {
                    let rem = Int(ceil(until.timeIntervalSinceNow))
                    if rem > 0 {
                        self.batchCooldownRemainingSec = rem
                    } else {
                        cooldownUntil = nil
                        self.batchCooldownRemainingSec = 0
                    }
                } else {
                    self.batchCooldownRemainingSec = 0
                }
                let canLaunchNow = cooldownUntil == nil

                var launchedThisCycle = 0
                while canLaunchNow && self.batchActiveWorkers.count < effectiveConcurrency && !pendingQueue.isEmpty && !Task.isCancelled {
                    if launchedThisCycle > 0 {
                        // Gently stagger multi-stream launches (5-10 tiles) so CDN/TLS handshakes don't stall each other.
                        try? await Task.sleep(for: .milliseconds(350))
                        if Task.isCancelled || self.batchActiveWorkers.count >= effectiveConcurrency || pendingQueue.isEmpty {
                            break
                        }
                    }
                    launchedThisCycle += 1
                    let item = pendingQueue.removeFirst()
                    self.batchQueueCount = pendingQueue.count
                    let itemId = item.payload.id

                    let worker: MacBatchWatchWorker
                    switch item.payload {
                    case .video(let v):
                        worker = MacBatchWatchWorker(
                            courseName: item.courseName,
                            chapterTitle: item.chapterTitle,
                            video: v,
                            initialSec: self.initialReportPosition(for: v)
                        )
                    case .live(let live):
                        worker = MacBatchWatchWorker(
                            courseName: item.courseName,
                            chapterTitle: item.chapterTitle,
                            liveTask: live,
                            initialSec: live.watchedSeconds
                        )
                    }
                    self.batchActiveWorkers.append(worker)

                    let workerTask = Task<WorkerOutcome, Never> { [weak self] in
                        guard let self else { return .skipped }
                        let outcome: WorkerOutcome
                        switch item.payload {
                        case .video(let v):
                            outcome = await self.runLegalHeartbeatLoop(
                                for: v,
                                client: client,
                                isReadyForStudy: { worker.isPlaybackReadyForStudy },
                                isCurrentlyBuffering: { worker.isBuffering && worker.playerError == nil },
                                onProgress: { displayed, reported, nextTick, status in
                                    worker.displayedSec = displayed
                                    worker.reportedSec = reported
                                    worker.nextTickInSec = nextTick
                                    worker.statusText = status
                                },
                                onLoopRestart: { startSec in
                                    worker.restart(at: startSec)
                                }
                            )
                        case .live(let live):
                            outcome = await self.runLegalLiveReplayLoop(
                                for: live,
                                client: client,
                                isReadyForStudy: { worker.isPlaybackReadyForStudy },
                                isCurrentlyBuffering: { worker.isBuffering && worker.playerError == nil },
                                onProgress: { displayed, reported, nextTick, status in
                                    worker.displayedSec = displayed
                                    worker.reportedSec = reported
                                    worker.nextTickInSec = nextTick
                                    worker.statusText = status
                                },
                                onSessionReady: { duration, streamURLs in
                                    if duration > 0 {
                                        worker.duration = duration
                                    }
                                    worker.updateStreamURLs(streamURLs, startAtSec: worker.displayedSec)
                                }
                            )
                        }

                        self.batchWorkerTasks.removeValue(forKey: itemId)
                        worker.stopAndCleanup()
                        self.batchActiveWorkers.removeAll { $0.id == itemId }

                        switch outcome {
                        case .passed:
                            self.batchCompletedCount += 1
                            switch item.payload {
                            case .video(let v):
                                self.markVideoAsPassedLocally(v)
                                self.appendLog("✅ 视频已通过 (\(self.batchCompletedCount)/\(self.batchTotalDiscoveredCount)): [\(item.courseName)] \(v.name)")
                            case .live(let live):
                                self.markLiveAsPassedLocally(live)
                                self.appendLog("✅ 直播回放已通过 (\(self.batchCompletedCount)/\(self.batchTotalDiscoveredCount)): [\(item.courseName)] \(live.title)")
                            }
                        case .skipped:
                            self.batchSkippedCount += 1
                        case .rateLimited(let restSeconds):
                            if effectiveConcurrency > 1 {
                                effectiveConcurrency -= 1
                                self.appendLog("⚠️ 服务端 403 限流，自动降并发至 \(effectiveConcurrency) 路并将 [\(item.payload.displayName)] 放回队尾", isError: true)
                            }
                            let waitSec = min(600, max(60, restSeconds ?? 60))
                            cooldownUntil = Date().addingTimeInterval(TimeInterval(waitSec))
                            self.batchCooldownRemainingSec = waitSec
                            self.appendLog("⚠️ 冷却 \(waitSec) 秒后继续补位队列", isError: true)
                            pendingQueue.append(item)
                            self.batchQueueCount = pendingQueue.count
                        case .failed(let reason):
                            self.batchSkippedCount += 1
                            self.appendLog("❌ 跳过异常任务 [\(item.payload.displayName)]: \(reason)", isError: true)
                        }
                        return outcome
                    }
                    self.batchWorkerTasks[itemId] = workerTask
                }

                if scanningDone && pendingQueue.isEmpty && self.batchActiveWorkers.isEmpty && self.batchWorkerTasks.isEmpty {
                    break
                }

                try? await Task.sleep(for: .milliseconds(250))
            }

            if !Task.isCancelled {
                if self.batchTotalDiscoveredCount == 0 && self.batchCompletedDocsCount == 0 {
                    if failedCoursesCount > 0 {
                        self.appendLog("⚠️ [\(scopeLabel)] 扫描结束，有 \(failedCoursesCount) 门课程目录读取失败，请刷新或重新登录", isError: true)
                    } else {
                        self.appendLog("[\(scopeLabel)] 未发现待完成的视频、直播回放或文档任务点（全部已通过或仅剩测验 ✅）")
                    }
                } else {
                    let docPart = self.batchCompletedDocsCount > 0 ? "，自动完成文档 \(self.batchCompletedDocsCount)" : ""
                    self.appendLog("🎉 [\(scopeLabel)] 同步看课全部结束：视频/直播通过 \(self.batchCompletedCount)\(docPart)，跳过/异常 \(self.batchSkippedCount)")
                }
            }
        }
    }

    /// Starts legal wall-clock 30s heartbeat watching for a single `zhibo.chaoxing.com` live replay task.
    public func startSingleLiveWatch(_ live: ChaoxingLiveTask) {
        guard let client else { return }
        guard live.isReportableTask else {
            appendLog("⚠️ 直播回放 [\(live.title)] 当前不可上报（\(live.statusDescription)）", isError: true)
            return
        }
        playerController.pause()
        stopPlayerHeartbeat()
        stopAutoWatch()
        stopBatchAutoWatch()

        let courseName = selectedStudyCourse?.courseName ?? "当前课程"
        let chapterTitle = selectedChapter?.title ?? "直播章节"
        isBatchWatching = true
        batchScopeLabel = "单场直播回放：\(live.title)"
        batchCompletedCount = 0
        batchCompletedDocsCount = 0
        batchSkippedCount = 0
        batchTotalDiscoveredCount = 1
        batchQueueCount = 0
        batchCooldownRemainingSec = 0
        batchScanProgress = nil
        updatePowerAssertion()

        let worker = MacBatchWatchWorker(
            courseName: courseName,
            chapterTitle: chapterTitle,
            liveTask: live,
            initialSec: live.watchedSeconds
        )
        batchActiveWorkers = [worker]
        appendLog("📺 开始合法挂机直播回放：\(live.title)（zhibo.chaoxing.com 每 30s 心跳上报）")

        batchRunner = Task { [weak self] in
            guard let self else { return }
            defer {
                self.cancelAllBatchWorkerTasks()
                self.cleanupAllBatchWorkers()
                self.isBatchWatching = false
                self.batchCooldownRemainingSec = 0
                self.updatePowerAssertion()
            }
            let outcome = await self.runLegalLiveReplayLoop(
                for: live,
                client: client,
                isReadyForStudy: { worker.isPlaybackReadyForStudy },
                isCurrentlyBuffering: { worker.isBuffering && worker.playerError == nil },
                onProgress: { displayed, reported, nextTick, status in
                    worker.displayedSec = displayed
                    worker.reportedSec = reported
                    worker.nextTickInSec = nextTick
                    worker.statusText = status
                },
                onSessionReady: { duration, streamURLs in
                    if duration > 0 { worker.duration = duration }
                    worker.updateStreamURLs(streamURLs, startAtSec: worker.displayedSec)
                }
            )
            switch outcome {
            case .passed:
                self.batchCompletedCount = 1
                self.markLiveAsPassedLocally(live)
                self.appendLog("✅ 直播回放已通过：\(live.title)")
            case .skipped:
                self.batchSkippedCount = 1
            case .rateLimited:
                self.batchSkippedCount = 1
                self.appendLog("⚠️ 直播回放触发 403 限流，请稍后再试：\(live.title)", isError: true)
            case .failed(let reason):
                self.batchSkippedCount = 1
                self.appendLog("❌ 直播回放挂机失败 [\(live.title)]: \(reason)", isError: true)
            }
        }
    }

    /// Suspends auto-watch heartbeat startup until the player finishes loading & initial buffering
    /// (or permanently fails / has no stream URL). Returns `false` if cancelled while waiting.
    func waitUntilPlaybackReady(
        title: String,
        isReady: @MainActor () -> Bool,
        onWaiting: @MainActor (Int) -> Void
    ) async -> Bool {
        if isReady() {
            return true
        }
        let startedAt = Date()
        while !Task.isCancelled {
            if isReady() {
                let waited = max(1, Int(round(Date().timeIntervalSince(startedAt))))
                appendLog("[\(title)] 加载与缓冲完成（用时 \(waited)s），正式开始自动刷课")
                return true
            }
            let elapsed = Int(floor(Date().timeIntervalSince(startedAt)))
            onWaiting(elapsed)
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return false
            }
        }
        return false
    }

    /// Wall-clock-accurate 30-second heartbeat loop for `zhibo.chaoxing.com` live replays.
    /// Follows Chaoxing's official `setFunction()` (`/saveTimePc` at `isStart=0`, then `isStart=1` at 29s and every 30s
    /// plus `/apis/live/put/watchMoment`) and periodically syncs real persisted server progress via `/ananas/live/liveinfo`.
    private func runLegalLiveReplayLoop(
        for initialLive: ChaoxingLiveTask,
        client: ChaoxingHTTPClient,
        isReadyForStudy: @MainActor () -> Bool = { true },
        isCurrentlyBuffering: @MainActor () -> Bool = { false },
        onProgress: @MainActor (Int, Int, Int, String) -> Void,
        onSessionReady: @MainActor (Int, [String]) -> Void
    ) async -> WorkerOutcome {
        onProgress(initialLive.watchedSeconds, initialLive.watchedSeconds, 0, "关联课程并初始化直播回放会话...")
        var session: ChaoxingLiveSessionContext
        do {
            session = try await ChaoxingCourseStudyService.prepareLiveReplaySession(client: client, task: initialLive)
        } catch is CancellationError {
            return .skipped
        } catch {
            return .failed("初始化直播回放失败: \(error.localizedDescription)")
        }

        let refreshedInfo = try? await ChaoxingCourseStudyService.fetchLiveInfo(client: client, task: initialLive)
        var targetDuration = max(refreshedInfo?.duration ?? 0, session.duration, initialLive.duration)
        var serverConfirmedSec = max(initialLive.watchedSeconds, (refreshedInfo?.playbackTimelongMs ?? 0) / 1000)
        var estimatedSec = serverConfirmedSec
        var serverPercent = max(initialLive.percentValue, refreshedInfo?.percentValue ?? 0)

        var candidateURLs: [String] = []
        for raw in [refreshedInfo?.m3u8URL, session.playURL, refreshedInfo?.mp4URL, initialLive.playURL, initialLive.fallbackPlayURL] {
            if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty,
               !candidateURLs.contains(trimmed) {
                candidateURLs.append(trimmed)
            }
        }
        onSessionReady(max(1, targetDuration), candidateURLs)

        let thresholdPercent = initialLive.rt * 100.0
        if targetDuration > 0 && serverPercent >= thresholdPercent {
            if let checked = try? await ChaoxingCourseStudyService.fetchChapterContent(
                client: client,
                courseId: initialLive.courseId,
                classId: initialLive.classId,
                chapterId: initialLive.chapterId,
                cpi: initialLive.cpi
            ), checked.liveTasks.first(where: { $0.id == initialLive.id })?.isPassed == true {
                return .passed
            }
        }

        // Wait until the video stream finishes loading & initial buffering before starting auto-watch heartbeats.
        let ready = await waitUntilPlaybackReady(
            title: initialLive.title,
            isReady: isReadyForStudy,
            onWaiting: { waitedSec in
                onProgress(estimatedSec, serverConfirmedSec, 0, "等待回放缓冲完成 (\(waitedSec)s)...")
            }
        )
        guard ready, !Task.isCancelled else { return .skipped }

        // Initial `isStart=0` heartbeat (exact official `watchTime == 1` call).
        onProgress(estimatedSec, serverConfirmedSec, 29, "发送直播起播心跳 (isStart=0)...")
        do {
            let startRes = try await ChaoxingCourseStudyService.sendLiveHeartbeat(
                client: client,
                task: initialLive,
                session: session,
                isStart: true,
                watchMomentSec: estimatedSec
            )
            if startRes.duration > targetDuration {
                targetDuration = startRes.duration
                onSessionReady(max(1, targetDuration), candidateURLs)
            }
            appendLog("📺 [\(initialLive.title)] 起播心跳已接收 (isStart=0，已入库 \(String(format: "%.1f%%", serverPercent)))")
        } catch is CancellationError {
            return .skipped
        } catch ChaoxingError.networkError(let code, _) where code == 403 {
            return .rateLimited(restSeconds: 60)
        } catch {
            return .failed("起播心跳失败: \(error.localizedDescription)")
        }

        var tickCount = 0
        var postThresholdTicks = 0
        var consecutiveErrors = 0
        var ticksSinceServerAdvance = 0
        var sessionRecoveryAttempts = 0
        let maxTicks = max(240, targetDuration > 0 ? (targetDuration / 30) + 30 : 240)

        while !Task.isCancelled && tickCount < maxTicks {
            // Exact official cadence: watchTime == 1 (isStart=0) -> 30 (+29s) -> 60 (+30s) -> 90 (+30s)...
            let stepSec = tickCount == 0 ? 29 : 30
            var activeElapsed: Double = 0
            var lastTickAt = Date()
            while !Task.isCancelled {
                let now = Date()
                let delta = max(0, min(2.0, now.timeIntervalSince(lastTickAt)))
                lastTickAt = now
                let buffering = isCurrentlyBuffering()
                if !buffering {
                    activeElapsed += delta
                }
                let remain = Int(ceil(Double(stepSec) - activeElapsed))
                if remain <= 0 { break }
                let visualSec = targetDuration > 0
                    ? min(targetDuration, estimatedSec + Int(floor(activeElapsed)))
                    : (estimatedSec + Int(floor(activeElapsed)))
                if buffering {
                    onProgress(visualSec, serverConfirmedSec, remain, "缓冲中，暂停计时...")
                } else {
                    let pctText = serverPercent > 0
                        ? " · 服务端入库 \(String(format: "%.1f%%", serverPercent))"
                        : " · 每60s入库同步"
                    onProgress(visualSec, serverConfirmedSec, remain, "直播回放合法同步中\(pctText)")
                }
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return .skipped
                }
            }
            if Task.isCancelled { return .skipped }

            let candidateMoment = targetDuration > 0 ? min(targetDuration, estimatedSec + stepSec) : (estimatedSec + stepSec)
            onProgress(candidateMoment, serverConfirmedSec, 0, "上报直播心跳 (isStart=1)...")
            do {
                let hbRes = try await ChaoxingCourseStudyService.sendLiveHeartbeat(
                    client: client,
                    task: initialLive,
                    session: session,
                    isStart: false,
                    watchMomentSec: candidateMoment
                )
                if hbRes.duration > targetDuration {
                    targetDuration = hbRes.duration
                    onSessionReady(max(1, targetDuration), candidateURLs)
                }
                consecutiveErrors = 0
                tickCount += 1
                ticksSinceServerAdvance += 1
                estimatedSec = max(serverConfirmedSec, candidateMoment)
            } catch is CancellationError {
                return .skipped
            } catch ChaoxingError.networkError(let code, _) where code == 403 {
                return .rateLimited(restSeconds: 60)
            } catch {
                consecutiveErrors += 1
                appendLog("⚠️ [\(initialLive.title)] 直播心跳重试 (\(consecutiveErrors)/4): \(error.localizedDescription)", isError: true)
                if consecutiveErrors >= 4 {
                    return .failed("连续心跳失败: \(error.localizedDescription)")
                }
                onProgress(estimatedSec, serverConfirmedSec, 5, "心跳波动，稍后重试...")
                try? await Task.sleep(for: .seconds(5))
                continue
            }

            let requiredSec = targetDuration > 0 ? Int(ceil(Double(targetDuration) * initialLive.rt)) : 0
            // Poll `/ananas/live/liveinfo` every 60s (matching Chaoxing's 60s server DB flush cycle) or near completion.
            let nearCompletion = requiredSec > 0 && estimatedSec >= requiredSec
            if tickCount % 2 == 0 || nearCompletion {
                if let info = try? await ChaoxingCourseStudyService.fetchLiveInfo(client: client, task: initialLive) {
                    if info.duration > targetDuration {
                        targetDuration = info.duration
                        onSessionReady(max(1, targetDuration), candidateURLs)
                    }
                    let serverWatched = info.playbackTimelongMs / 1000
                    let previousConfirmed = serverConfirmedSec
                    serverPercent = info.percentValue
                    if serverWatched > serverConfirmedSec {
                        serverConfirmedSec = serverWatched
                        estimatedSec = max(estimatedSec, serverConfirmedSec)
                        ticksSinceServerAdvance = 0
                        let m = serverConfirmedSec / 60
                        let s = serverConfirmedSec % 60
                        appendLog("📺 [\(initialLive.title)] 服务端已入库 \(String(format: "%02d:%02d", m, s)) (\(String(format: "%.1f%%", serverPercent)))")
                    } else if serverWatched > 0 && previousConfirmed == 0 {
                        serverConfirmedSec = serverWatched
                        estimatedSec = max(estimatedSec, serverConfirmedSec)
                        ticksSinceServerAdvance = 0
                    }

                    onProgress(
                        estimatedSec,
                        serverConfirmedSec,
                        30,
                        "直播回放 · 服务端已入库 \(String(format: "%.1f%%", serverPercent))"
                    )
                    let refreshedRequired = targetDuration > 0 ? Int(ceil(Double(targetDuration) * initialLive.rt)) : 0
                    let reachedTarget = serverPercent >= thresholdPercent || (refreshedRequired > 0 && serverConfirmedSec >= refreshedRequired)
                    if reachedTarget {
                        postThresholdTicks += 1
                        if let refreshedChapter = try? await ChaoxingCourseStudyService.fetchChapterContent(
                            client: client,
                            courseId: initialLive.courseId,
                            classId: initialLive.classId,
                            chapterId: initialLive.chapterId,
                            cpi: initialLive.cpi
                        ), refreshedChapter.liveTasks.first(where: { $0.id == initialLive.id })?.isPassed == true {
                            return .passed
                        }
                        if postThresholdTicks >= 2 {
                            return .passed
                        }
                    } else if ticksSinceServerAdvance >= 6 && sessionRecoveryAttempts < 2 {
                        // Self-heal if 3 minutes of accepted heartbeats haven't flushed into `liveinfo`.
                        sessionRecoveryAttempts += 1
                        ticksSinceServerAdvance = 0
                        appendLog("⚠️ [\(initialLive.title)] 服务端入库时长 3 分钟未刷新，正在重新建立直播关联并重发 isStart=0...", isError: true)
                        if let refreshedSession = try? await ChaoxingCourseStudyService.prepareLiveReplaySession(client: client, task: initialLive) {
                            session = refreshedSession
                            _ = try? await ChaoxingCourseStudyService.sendLiveHeartbeat(
                                client: client,
                                task: initialLive,
                                session: session,
                                isStart: true,
                                watchMomentSec: estimatedSec
                            )
                        }
                    }
                }
            }
        }

        return Task.isCancelled ? .skipped : .failed("达到最大挂机时长仍未收到服务端通过确认")
    }

    public func stopBatchAutoWatch() {
        batchRunner?.cancel()
        batchRunner = nil
        cancelAllBatchWorkerTasks()
        cleanupAllBatchWorkers()
        isBatchWatching = false
        batchScanProgress = nil
        batchCooldownRemainingSec = 0
        batchQueueCount = 0
        updatePowerAssertion()
    }

    private func cancelAllBatchWorkerTasks() {
        for (_, task) in batchWorkerTasks {
            task.cancel()
        }
        batchWorkerTasks.removeAll()
    }

    private func initialReportPosition(for video: ChaoxingVideoTask) -> Int {
        let start = video.effectiveClipStart
        let end = video.effectiveClipEnd
        let headSec = video.headOffsetMs / 1000
        if !video.isPassed && headSec > start && headSec < max(start + 1, end - 3) {
            return headSec
        }
        return start
    }

    /// Wall-clock-accurate single-video legal heartbeat loop with loop limit (`maxPasses = 2`) and automatic recovery.
    private func runLegalHeartbeatLoop(
        for initialVideo: ChaoxingVideoTask,
        client: ChaoxingHTTPClient,
        isReadyForStudy: @MainActor () -> Bool = { true },
        isCurrentlyBuffering: @MainActor () -> Bool = { false },
        onProgress: @MainActor (Int, Int, Int, String) -> Void,
        onLoopRestart: @MainActor (Int) -> Void
    ) async -> WorkerOutcome {
        let video = initialVideo
        let clipStart = video.effectiveClipStart
        let clipEnd = video.effectiveClipEnd
        guard clipEnd > clipStart else {
            return .failed("视频时长为 0")
        }

        var reportedSec = initialReportPosition(for: video)
        let intervalSec = max(15, video.reportTimeInterval)
        var legalRate = video.allowedMaxRate
        var completedPasses = 0
        let maxPasses = 2
        var consecutiveErrors = 0

        // Wait until the player finishes loading & initial buffering before sending `play(3)` and starting auto-watch.
        let ready = await waitUntilPlaybackReady(
            title: video.name,
            isReady: isReadyForStudy,
            onWaiting: { waitedSec in
                onProgress(reportedSec, reportedSec, 0, "等待缓冲完成 (\(waitedSec)s)...")
            }
        )
        guard ready, !Task.isCancelled else { return .skipped }

        onProgress(reportedSec, reportedSec, 0, "发送 play(3)...")
        do {
            let startRes = try await ChaoxingCourseStudyService.sendVideoLog(
                client: client,
                task: video,
                playingTimeSec: reportedSec,
                event: .play
            )
            appendLog("[\(video.name)] play(3) @ \(reportedSec)s -> isPassed=\(startRes.isPassed)")
            if startRes.isPassed { return .passed }
            if startRes.videoTimeLimit || startRes.hasJobLimit {
                appendLog("[\(video.name)] 触发服务端时长或任务点限制", isError: true)
                return .rateLimited(restSeconds: 300)
            }
        } catch is CancellationError {
            return .skipped
        } catch ChaoxingError.networkError(let code, let msg) where code == 403 {
            return .rateLimited(restSeconds: extractRestSeconds(from: msg))
        } catch {
            return .failed(error.localizedDescription)
        }

        while !Task.isCancelled {
            let remainingVideoSec = max(1, clipEnd - reportedSec)
            let stepRealSec = min(intervalSec, max(1, Int(ceil(Double(remainingVideoSec) / legalRate))))
            var activeElapsed: Double = 0
            var lastTickAt = Date()

            while !Task.isCancelled {
                let now = Date()
                let delta = max(0, min(2.0, now.timeIntervalSince(lastTickAt)))
                lastTickAt = now
                let buffering = isCurrentlyBuffering()
                if !buffering {
                    activeElapsed += delta
                }
                let remain = Int(ceil(Double(stepRealSec) - activeElapsed))
                let smoothPos = min(clipEnd, reportedSec + Int(floor(activeElapsed * legalRate)))
                if remain <= 0 { break }
                if buffering {
                    onProgress(smoothPos, reportedSec, remain, "缓冲中，暂停计时...")
                } else {
                    onProgress(smoothPos, reportedSec, remain, "运行中 (\(Int(legalRate))x) · \(smoothPos)/\(clipEnd)s")
                }
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return .skipped
                }
            }
            if Task.isCancelled { return .skipped }

            let advance = max(1, Int(floor(activeElapsed * legalRate)))
            let nextReportedSec = min(clipEnd, reportedSec + advance)
            let event: ChaoxingVideoDragEvent = nextReportedSec >= clipEnd ? .ended : .playing

            do {
                let res = try await ChaoxingCourseStudyService.sendVideoLog(
                    client: client,
                    task: video,
                    playingTimeSec: nextReportedSec,
                    event: event
                )
                consecutiveErrors = 0
                reportedSec = nextReportedSec
                appendLog("[\(video.name)] \(event.displayName) @ \(reportedSec)/\(clipEnd)s -> isPassed=\(res.isPassed)")
                onProgress(reportedSec, reportedSec, 0, "\(event.displayName) @ \(reportedSec)/\(clipEnd)s")

                if res.isPassed {
                    return .passed
                }
                if res.videoTimeLimit || res.hasJobLimit {
                    appendLog("[\(video.name)] 触发服务端时长或任务点限制", isError: true)
                    return .rateLimited(restSeconds: 300)
                }

                if reportedSec >= clipEnd {
                    completedPasses += 1
                    if completedPasses >= maxPasses {
                        let hint = video.requiresFaceCapture
                            ? "（该章节开启了人脸抓拍，需在官方学习通完成验证）"
                            : "（已含 1x 重头补看，可能存在视频内弹题或风控拦截）"
                        return .failed("完整播放 \(maxPasses) 轮后服务端仍未通过\(hint)")
                    }
                    let prevRate = legalRate
                    legalRate = 1.0
                    reportedSec = clipStart
                    onLoopRestart(clipStart)
                    if prevRate > 1.0 {
                        appendLog("[\(video.name)] 首轮(\(Int(prevRate))x)到片尾未通过，已自动降为 1x 从头补看...")
                    } else {
                        appendLog("[\(video.name)] 第 \(completedPasses) 轮到片尾但有效时长未达 rt=\(Int(video.rt * 100))%，自动重头续播...")
                    }
                    _ = try? await ChaoxingCourseStudyService.sendVideoLog(
                        client: client,
                        task: video,
                        playingTimeSec: clipStart,
                        event: .play
                    )
                }
            } catch is CancellationError {
                return .skipped
            } catch ChaoxingError.networkError(let code, let msg) where code == 403 {
                return .rateLimited(restSeconds: extractRestSeconds(from: msg))
            } catch {
                consecutiveErrors += 1
                appendLog("[\(video.name)] 心跳重试 (\(consecutiveErrors)/3): \(error.localizedDescription)", isError: true)
                if consecutiveErrors >= 3 {
                    return .failed(error.localizedDescription)
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        return .skipped
    }

    private func extractRestSeconds(from message: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"\[restTime:(\d+)\]"#),
              let match = regex.firstMatch(in: message, range: NSRange(location: 0, length: (message as NSString).length)),
              match.numberOfRanges > 1 else {
            return nil
        }
        return Int((message as NSString).substring(with: match.range(at: 1)))
    }

    private func decrementChapterPendingCount(courseId: Int64, classId: Int, chapterId: String) {
        let courseKey = "\(courseId)_\(classId)"
        if var cEntry = chaptersCache[courseKey],
           let idx = cEntry.chapters.firstIndex(where: { $0.id == chapterId }),
           let curPending = cEntry.chapters[idx].pendingJobCount, curPending > 0 {
            let old = cEntry.chapters[idx]
            cEntry.chapters[idx] = ChaoxingChapterNode(
                id: old.id,
                title: old.title,
                sectionTitle: old.sectionTitle,
                courseId: old.courseId,
                classId: old.classId,
                pendingJobCount: curPending - 1
            )
            chaptersCache[courseKey] = cEntry
            if selectedStudyCourse?.id == courseKey {
                chapters = cEntry.chapters
            }
        } else if selectedStudyCourse?.id == courseKey,
                  let idx = chapters.firstIndex(where: { $0.id == chapterId }),
                  let curPending = chapters[idx].pendingJobCount, curPending > 0 {
            let old = chapters[idx]
            chapters[idx] = ChaoxingChapterNode(
                id: old.id,
                title: old.title,
                sectionTitle: old.sectionTitle,
                courseId: old.courseId,
                classId: old.classId,
                pendingJobCount: curPending - 1
            )
        }
    }

    private func markVideoAsPassedLocally(_ video: ChaoxingVideoTask) {
        let updated = video.updating(isPassed: true, headOffsetMs: video.effectiveClipEnd * 1000)
        if let idx = videos.firstIndex(where: { $0.id == video.id }) {
            videos[idx] = updated
        }
        if selectedVideo?.id == video.id {
            selectedVideo = updated
        }
        let cacheKey = "\(video.courseId)_\(video.classId)_\(video.chapterId)"
        if let cached = chapterContentCache[cacheKey] {
            var newVideos = cached.videos
            if let idx = newVideos.firstIndex(where: { $0.id == video.id }) {
                newVideos[idx] = updated
                chapterContentCache[cacheKey] = ChaoxingChapterContent(
                    videos: newVideos,
                    liveTasks: cached.liveTasks,
                    otherAttachments: cached.otherAttachments
                )
            }
        }
        decrementChapterPendingCount(courseId: video.courseId, classId: video.classId, chapterId: video.chapterId)
    }

    private func markLiveAsPassedLocally(_ live: ChaoxingLiveTask) {
        let updated = live.updating(
            isPassed: true,
            playbackTimelongMs: max(live.playbackTimelongMs, live.duration * 1000),
            percentValue: max(live.percentValue, 100.0)
        )
        if let idx = liveTasks.firstIndex(where: { $0.id == live.id }) {
            liveTasks[idx] = updated
        }
        let cacheKey = "\(live.courseId)_\(live.classId)_\(live.chapterId)"
        if let cached = chapterContentCache[cacheKey] {
            var newLives = cached.liveTasks
            if let idx = newLives.firstIndex(where: { $0.id == live.id }) {
                newLives[idx] = updated
                chapterContentCache[cacheKey] = ChaoxingChapterContent(
                    videos: cached.videos,
                    liveTasks: newLives,
                    otherAttachments: cached.otherAttachments
                )
            }
        }
        decrementChapterPendingCount(courseId: live.courseId, classId: live.classId, chapterId: live.chapterId)
    }

    private func markDocumentAsPassedLocally(_ doc: ChaoxingChapterAttachment) {
        let updated = doc.updating(isPassed: true)
        if let idx = chapterAttachments.firstIndex(where: { $0.id == doc.id }) {
            chapterAttachments[idx] = updated
        }
        let cacheKey = "\(doc.courseId)_\(doc.classId)_\(doc.chapterId)"
        if let cached = chapterContentCache[cacheKey] {
            var newOthers = cached.otherAttachments
            if let idx = newOthers.firstIndex(where: { $0.id == doc.id }) {
                newOthers[idx] = updated
                chapterContentCache[cacheKey] = ChaoxingChapterContent(
                    videos: cached.videos,
                    liveTasks: cached.liveTasks,
                    otherAttachments: newOthers
                )
            }
        }
        decrementChapterPendingCount(courseId: doc.courseId, classId: doc.classId, chapterId: doc.chapterId)
    }

    private func handleSingleVideoPassed(_ video: ChaoxingVideoTask) async {
        stopAutoWatch()
        markVideoAsPassedLocally(video)
        appendLog("任务点已通过 ✅: \(video.name)")

        guard autoAdvanceNextChapter else { return }
        if let nextVideoInChapter = videos.first(where: { !$0.isPassed && $0.isReportableTask && $0.id != video.id }) {
            selectVideo(nextVideoInChapter)
            startAutoWatch(for: nextVideoInChapter)
            return
        }
        if let curChapterIdx = chapters.firstIndex(where: { $0.id == video.chapterId }) {
            for nextIdx in (curChapterIdx + 1)..<chapters.count {
                let nextChapter = chapters[nextIdx]
                if nextChapter.pendingJobCount == 0 { continue }
                selectChapter(nextChapter)
                await chapterSelectTask?.value
                if let pending = videos.first(where: { !$0.isPassed && $0.isReportableTask }) {
                    selectVideo(pending)
                    startAutoWatch(for: pending)
                    return
                }
            }
        }
        appendLog("当前课程暂无更多未完成视频任务点")
    }

}
#endif
