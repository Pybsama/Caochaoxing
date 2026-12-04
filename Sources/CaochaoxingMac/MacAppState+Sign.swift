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
    // MARK: - Sign-in, Radar & Group Activities (Isolated from Course Study)

    public func toggleStarCourse(_ courseId: Int64) async {
        if starredCourseIds.contains(courseId) {
            starredCourseIds.remove(courseId)
        } else {
            starredCourseIds.insert(courseId)
        }
        try? await persistAccounts()
    }

    public func boundLocation(for courseId: Int64) -> ChaoxingLocationPreset? {
        courseLocationBindings[String(courseId)]
    }

    public func bindLocation(_ preset: ChaoxingLocationPreset, toCourseId courseId: Int64) async {
        guard courseId > 0 else { return }
        courseLocationBindings[String(courseId)] = preset
        try? await persistAccounts()
    }

    public func fetchSignDetail(for activity: ChaoxingSignActivity) async -> ChaoxingSignDetailMetadata? {
        guard let client else { return nil }
        return try? await ChaoxingActivityService.fetchSignDetail(
            client: client,
            activeId: activity.id,
            fallbackClassId: activity.classId,
            fallbackCourseId: activity.courseId
        )
    }

    func prepareSignWorkspace(for activity: ChaoxingSignActivity) async -> MacPreparedSignWorkspace {
        let sessionID = signSessionID
        let unavailable = MacPreparedSignWorkspace(activityID: activity.id, sessionID: sessionID, status: nil, detail: nil)
        guard let client, accountRemovalTask == nil, !Task.isCancelled else { return unavailable }
        async let preSignTask = try? ChaoxingSignExecutor.preSign(client: client, activity: activity)
        async let detailTask = try? ChaoxingActivityService.fetchSignDetail(
            client: client,
            activeId: activity.id,
            fallbackClassId: activity.classId,
            fallbackCourseId: activity.courseId
        )
        let (status, detail) = await (preSignTask, detailTask)
        guard sessionID == signSessionID, !Task.isCancelled else { return unavailable }
        return MacPreparedSignWorkspace(activityID: activity.id, sessionID: sessionID, status: status, detail: detail)
    }

    public func courseIdByClassIdMap() -> [Int: Int64] {
        var map: [Int: Int64] = [:]
        map.reserveCapacity(courses.count)
        for c in courses where c.classId != 0 && c.courseId != 0 {
            map[c.classId] = c.courseId
        }
        return map
    }

    public func copySanitizedDiagnosticsToClipboard() {
        let report = ChaoxingDiagnostics.exportReport(
            platform: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            extraSummary: [
                "Accounts": "\(accounts.count)",
                "Courses": "\(courses.count)",
                "BatchDelayMs": "\(batchSignDelayMs)"
            ]
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        appendLog("已复制脱敏诊断日志到剪贴板（\(ChaoxingDiagnostics.snapshot().count) 条）")
    }

    public func resolveStandaloneQRCode(_ rawValue: String) async throws -> (activity: ChaoxingSignActivity, raw: String) {
        guard let client else {
            throw ChaoxingError.sessionExpired("请先登录账号")
        }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = try ChaoxingQRCodeParser.parse(rawValue: trimmed)
        let activity = try await ChaoxingActivityService.buildActivityFromQRCode(
            client: client,
            qrResult: parsed,
            cachedCourseIdByClassId: courseIdByClassIdMap()
        )
        return (activity, trimmed)
    }

    public func buildLinkedSignOutActivity(signOutId: Int64, source: ChaoxingSignActivity) async throws -> ChaoxingSignActivity {
        guard let client else {
            throw ChaoxingError.sessionExpired("请先登录账号")
        }
        let meta = try await ChaoxingActivityService.fetchSignDetail(
            client: client,
            activeId: signOutId,
            fallbackClassId: source.classId,
            fallbackCourseId: source.courseId
        )
        return ChaoxingSignActivity(
            id: signOutId,
            startTimeMs: nil,
            endTimeMs: nil,
            userStatus: 0,
            otherId: meta.signType.rawValue,
            isLook: false,
            type: 2,
            activeType: 2,
            nameOne: meta.title.isEmpty ? "签退活动 #\(signOutId)" : meta.title,
            status: 1,
            nameFour: "",
            courseId: meta.signOutInfo.courseId != 0 ? meta.signOutInfo.courseId : source.courseId,
            classId: meta.signOutInfo.classId != 0 ? meta.signOutInfo.classId : source.classId,
            courseName: source.courseName,
            extContent: ""
        )
    }

    public func completeCaptchaChallenge(id: UUID, validate: String) {
        guard activeCaptchaChallenge?.id == id else { return }
        let cont = captchaContinuation
        captchaContinuation = nil
        activeCaptchaChallenge = nil
        cont?.resume(returning: validate)
    }

    public func cancelCaptchaChallenge(id: UUID) {
        guard activeCaptchaChallenge?.id == id else { return }
        let cont = captchaContinuation
        captchaContinuation = nil
        activeCaptchaChallenge = nil
        cont?.resume(throwing: ChaoxingError.captchaFailed("已取消滑块验证"))
    }

    private func resolveCaptchaAutoOrManual(
        client runnerClient: ChaoxingHTTPClient,
        accountName: String,
        refererURL: String
    ) async throws -> String {
        var lastFetched: (captcha: ChaoxingCaptchaData, shadeImageData: Data, cutoutImageData: Data)?
        // 1. Try local gradient auto-solver up to 3 times before asking user to drag manually.
        for attempt in 1...3 {
            try Task.checkCancellation()
            let fetched = try await ChaoxingCaptchaService.fetchCaptcha(client: runnerClient, refererURL: refererURL)
            try Task.checkCancellation()
            lastFetched = fetched
            if let estimatedX = ChaoxingCaptchaSolver.estimateXPosition(
                shadeImageData: fetched.shadeImageData,
                cutoutImageData: fetched.cutoutImageData
            ) {
                if let validate = try? await ChaoxingCaptchaService.verifyCaptcha(
                    client: runnerClient,
                    captcha: fetched.captcha,
                    xPosition: estimatedX,
                    refererURL: refererURL
                ), !validate.isEmpty {
                    try Task.checkCancellation()
                    appendLog("[\(accountName)] 本地滑块自动验证成功 (第 \(attempt) 次)")
                    return validate
                }
            }
        }

        // 2. Fallback to manual slider sheet on macOS.
        try Task.checkCancellation()
        let manualChallenge = if let existing = lastFetched {
            existing
        } else {
            try await ChaoxingCaptchaService.fetchCaptcha(client: runnerClient, refererURL: refererURL)
        }
        try Task.checkCancellation()
        appendLog("[\(accountName)] 本地自动滑块未通过，请在弹窗中手动拖动完成验证")
        return try await waitForManualCaptcha(
            MacCaptchaChallenge(
                client: runnerClient,
                refererURL: refererURL,
                accountName: accountName,
                captcha: manualChallenge.captcha,
                shadeImageData: manualChallenge.shadeImageData,
                cutoutImageData: manualChallenge.cutoutImageData
            )
        )
    }

    func waitForManualCaptcha(_ challenge: MacCaptchaChallenge) async throws -> String {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, activeCaptchaChallenge == nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                captchaContinuation = continuation
                activeCaptchaChallenge = challenge
            }
        } onCancel: {
            Task { @MainActor in self.cancelCaptchaChallenge(id: challenge.id) }
        }
    }

    func cancelRadarScan() {
        radarTask?.cancel()
        radarTask = nil
        radarScanID = nil
    }

    @discardableResult
    func scanPendingActivities() -> Task<Void, Never>? {
        guard let client, !courses.isEmpty, !isScanningRadar, accountRemovalTask == nil else { return nil }
        let targetCourses = starredCourseIds.isEmpty
            ? Array(courses.prefix(12))
            : courses.filter { starredCourseIds.contains($0.courseId) }
        let scanID = UUID()
        radarScanID = scanID
        radarScanMessage = nil
        radarFailedCourses = 0
        pendingRadarActivities = []
        let task = Task {
            defer {
                if radarScanID == scanID {
                    radarTask = nil
                    radarScanID = nil
                }
            }
            let (found, failures) = await withTaskGroup(of: [ChaoxingSignActivity]?.self) { group in
                for course in targetCourses {
                    _ = group.addTaskUnlessCancelled {
                        let activities = try? await ChaoxingActivityService.fetchCourseActivities(client: client, course: course)
                        return activities?.filter { $0.isAvailable && !$0.isAlreadySignedByStatus }
                    }
                }
                var found: [ChaoxingSignActivity] = []
                var failures = 0
                for await batch in group {
                    if let batch { found.append(contentsOf: batch) } else { failures += 1 }
                }
                return (found, failures)
            }
            guard radarScanID == scanID, !Task.isCancelled else { return }
            let message: String
            if targetCourses.isEmpty {
                message = "当前没有可扫描的课程"
            } else if failures == targetCourses.count {
                message = "\(failures) 门课程均查询失败，请重试"
            } else {
                let checked = targetCourses.count - failures
                message = "已检查 \(checked) 门课程，发现 \(found.count) 个待签活动"
                    + (failures > 0 ? "，另有 \(failures) 门查询失败" : "")
            }
            pendingRadarActivities = found
            radarFailedCourses = failures
            radarScanMessage = message
            appendLog("签到雷达：\(message)", isError: failures > 0)
        }
        radarTask = task
        return task
    }

    public func loadActivities(for course: ChaoxingCourse) {
        signActivitiesTask?.cancel()
        selectedSignCourse = course
        courseActivities = []
        signErrorMessage = nil
        guard let client else { return }
        let expectedGen = accountSwitchGeneration
        isLoadingActivities = true

        signActivitiesTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled, self.accountSwitchGeneration == expectedGen, self.selectedSignCourse?.id == course.id {
                    self.isLoadingActivities = false
                }
            }
            do {
                let acts = try await ChaoxingActivityService.fetchCourseActivities(client: client, course: course)
                try Task.checkCancellation()
                guard self.accountSwitchGeneration == expectedGen, self.selectedSignCourse?.id == course.id else { return }
                self.courseActivities = acts
                self.appendLog("[\(course.courseName)] 加载 \(acts.count) 个签到活动")
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.accountSwitchGeneration == expectedGen, self.selectedSignCourse?.id == course.id else { return }
                self.signErrorMessage = error.localizedDescription
                self.appendLog("获取课程活动失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    public func loadGroups() async {
        guard let client else { return }
        let expectedGen = accountSwitchGeneration
        isLoadingGroups = true
        signErrorMessage = nil
        defer {
            if accountSwitchGeneration == expectedGen {
                isLoadingGroups = false
            }
        }
        do {
            let config = try await ChaoxingGroupService.getEasemobConfig(client: client)
            guard accountSwitchGeneration == expectedGen, !Task.isCancelled else { return }
            let fetched = try await ChaoxingGroupService.fetchJoinedGroups(client: client, imConfig: config)
            guard accountSwitchGeneration == expectedGen else { return }
            imConfig = config
            groups = fetched
            appendLog("已加载 \(groups.count) 个群聊")
        } catch {
            guard accountSwitchGeneration == expectedGen else { return }
            signErrorMessage = error.localizedDescription
            appendLog("获取群聊失败: \(error.localizedDescription)", isError: true)
        }
    }

    public func loadGroupActivities(for group: ChaoxingIMGroup) async {
        selectedGroup = group
        guard let client else { return }
        let expectedGen = accountSwitchGeneration
        isLoadingActivities = true
        signErrorMessage = nil
        defer {
            if accountSwitchGeneration == expectedGen {
                isLoadingActivities = false
            }
        }
        do {
            let config: ChaoxingEasemobIMConfig
            if let existing = imConfig {
                config = existing
            } else {
                let fetched = try await ChaoxingGroupService.getEasemobConfig(client: client)
                guard accountSwitchGeneration == expectedGen else { return }
                imConfig = fetched
                config = fetched
            }
            let fetchedGroupActs = try await ChaoxingGroupService.fetchGroupSignActivities(client: client, group: group, imConfig: config)
            guard accountSwitchGeneration == expectedGen, selectedGroup?.id == group.id else { return }
            groupActivities = fetchedGroupActs.map { gAct in
                ChaoxingSignActivity(
                    id: gAct.activeId,
                    startTimeMs: gAct.messageTimestampMs,
                    endTimeMs: nil,
                    userStatus: 0,
                    otherId: gAct.signType.rawValue,
                    isLook: false,
                    type: 2,
                    activeType: 2,
                    nameOne: gAct.title,
                    status: 1,
                    nameFour: gAct.startTimeTitle,
                    courseId: gAct.courseId,
                    classId: gAct.classId,
                    courseName: gAct.courseName,
                    extContent: ""
                )
            }
            appendLog("[\(group.name)] 加载 \(groupActivities.count) 个群聊活动")
        } catch {
            guard accountSwitchGeneration == expectedGen else { return }
            signErrorMessage = error.localizedDescription
            appendLog("获取群聊活动失败: \(error.localizedDescription)", isError: true)
        }
    }

    public func addLocationPreset(name: String, address: String, latitude: Double, longitude: Double) async {
        let preset = ChaoxingLocationPreset(name: name, address: address, latitude: latitude, longitude: longitude)
        locationPresets.insert(preset, at: 0)
        try? await persistAccounts()
    }

    public func deleteLocationPreset(_ id: UUID) async {
        locationPresets.removeAll { $0.id == id }
        try? await persistAccounts()
    }

    func invalidateSignWorkspace() {
        cancelSignBatch()
        signSessionID = UUID()
    }

    func cancelSignBatch(owner: UUID? = nil) {
        if let owner, signBatch?.owner != owner { return }
        signBatch?.task.cancel()
        signBatch = nil
        signRunnerClient?.invalidate()
        signRunnerClient = nil
        if let challenge = activeCaptchaChallenge { cancelCaptchaChallenge(id: challenge.id) }
    }

    func isSubmitting(owner: UUID) -> Bool { signBatch?.owner == owner }

    func canExecuteSign(activity: ChaoxingSignActivity, prepared: MacPreparedSignWorkspace?,
                        targetPhones: Set<String>) -> Bool {
        guard signBatch == nil, accountRemovalTask == nil, !isSwitchingAccount,
              let activePhoneNumber, let prepared, prepared.sessionID == signSessionID,
              prepared.activityID == activity.id, activity.isAvailable, !activity.isLate,
              let status = prepared.status, status != .expired, !targetPhones.isEmpty,
              prepared.signType(for: activity) != .unknown else { return false }
        let selected = accounts.map(\.phoneNumber).filter(targetPhones.contains)
        guard selected.count == targetPhones.count, Set(selected) == targetPhones else { return false }
        return status != .alreadySigned || targetPhones != [activePhoneNumber]
    }

    @discardableResult
    func executeSign(
        owner: UUID,
        activity: ChaoxingSignActivity,
        prepared: MacPreparedSignWorkspace?,
        location: ChaoxingLocationPreset?,
        code: String,
        qrCodeRaw: String,
        useProfileFacePhoto: Bool = false,
        photoImageData: Data? = nil,
        rememberLocationForCourse: Bool = true,
        targetPhones: Set<String>,
        onCompletion: @escaping ([MacSignResult]) -> Void = { _ in }
    ) -> Task<Void, Never>? {
        guard let prepared, canExecuteSign(activity: activity, prepared: prepared, targetPhones: targetPhones) else { return nil }
        let runners = accounts.filter { targetPhones.contains($0.phoneNumber) }
        let id = UUID()
        let task = Task {
            defer { if signBatch?.id == id { signBatch = nil } }
            do {
                let results = try await runSignBatch(
                    activity: activity, prepared: prepared, location: location, code: code, qrCodeRaw: qrCodeRaw,
                    useProfileFacePhoto: useProfileFacePhoto, photoImageData: photoImageData,
                    rememberLocationForCourse: rememberLocationForCourse, runners: runners
                )
                try Task.checkCancellation()
                onCompletion(results)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                appendLog("操作中断：\(error.localizedDescription)", isError: true)
            }
        }
        signBatch = (id, owner, task)
        return task
    }

    private func runSignBatch(
        activity: ChaoxingSignActivity, prepared: MacPreparedSignWorkspace,
        location: ChaoxingLocationPreset?, code: String, qrCodeRaw: String,
        useProfileFacePhoto: Bool, photoImageData: Data?, rememberLocationForCourse: Bool,
        runners: [ChaoxingAccountSession]
    ) async throws -> [MacSignResult] {
        let effectiveSignType = prepared.signType(for: activity)
        let detail = prepared.detail
        let requiresPosition = effectiveSignType == .location || (detail?.isPositionRequired ?? false)
        let requiresFace = detail?.isFaceRequired ?? false
        var results: [MacSignResult] = []

        for (index, session) in runners.enumerated() {
            try Task.checkCancellation()
            let skipDelayForDynamicQR = detail?.isRefreshQRCode ?? false
            if index > 0 && !skipDelayForDynamicQR && batchSignDelayMs > 0 {
                try await waitBetweenSignAccounts(.milliseconds(max(200, batchSignDelayMs)))
            }
            try Task.checkCancellation()
            let runnerClient = makeClient(for: session)
            signRunnerClient = runnerClient
            defer {
                if signRunnerClient === runnerClient { signRunnerClient = nil }
                runnerClient.invalidate()
            }
            let accountLabel = accountDisplayTitle(for: session)
            func record(_ disposition: ChaoxingSignDisposition, _ message: String) {
                results.append(MacSignResult(id: session.phoneNumber, accountName: accountLabel,
                                             disposition: disposition, message: message))
            }

            do {
                let status = try await ChaoxingSignExecutor.preSign(client: runnerClient, activity: activity)
                try Task.checkCancellation()
                if status == .alreadySigned {
                    record(.alreadySigned, "此前已签")
                    continue
                }
                if status == .expired {
                    record(.failed, "活动已结束")
                    continue
                }

                // Pre-check sign code / QR code before burning attempts
                if effectiveSignType == .password || effectiveSignType == .gesture {
                    let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        record(.failed, "请输入签到码/手势数字")
                        continue
                    }
                    if let valid = try? await ChaoxingSignExecutor.checkSignCode(
                        client: runnerClient,
                        activeId: activity.id,
                        signCode: trimmed
                    ), !valid {
                        record(.failed, "签到码或手势不正确")
                        continue
                    }
                }

                try Task.checkCancellation()
                let parsedQR: ChaoxingQRCodeParseResult?
                if effectiveSignType == .qrCode {
                    let trimmed = qrCodeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    let qr = try ChaoxingQRCodeParser.parse(rawValue: trimmed)
                    if let expired = await ChaoxingSignExecutor.isQRCodeExpired(
                        client: runnerClient,
                        activeId: activity.id,
                        qrResult: qr
                    ), expired {
                        record(.failed, "二维码已过期，请重新扫描最新二维码")
                        continue
                    }
                    parsedQR = qr
                } else {
                    parsedQR = nil
                }

                try Task.checkCancellation()
                if requiresPosition && location == nil {
                    record(.failed, "该活动要求位置校验，请先选择位置预设")
                    continue
                }

                let submitOnce: (_ validate: String?, _ enc2: String?) async throws -> ChaoxingSignOutcome = { validate, enc2 in
                    try Task.checkCancellation()
                    let locationInfo = location.map {
                        ChaoxingLocationSignInfo(
                            latitude: $0.latitude,
                            longitude: $0.longitude,
                            address: $0.address,
                            enableRandomOffset: self.enableLocationJitter
                        )
                    }
                    let faceObjId: String? = if requiresFace {
                        try await ChaoxingFaceService.fetchUserProfileFaceObjectId(client: runnerClient)
                    } else {
                        nil
                    }

                    try Task.checkCancellation()
                    switch effectiveSignType {
                    case .unknown:
                        throw ChaoxingError.unsupportedSignType()
                    case .photoOrClick:
                        let uploadedObjId: String?
                        if useProfileFacePhoto {
                            uploadedObjId = try await ChaoxingFaceService.fetchUserProfileFaceObjectId(client: runnerClient)
                        } else if let photoData = photoImageData {
                            uploadedObjId = try await ChaoxingCloudDriveService.uploadImage(
                                client: runnerClient,
                                imageData: photoData
                            )
                        } else {
                            uploadedObjId = nil
                        }
                        try Task.checkCancellation()
                        return try await ChaoxingSignExecutor.signPhotoOrClick(
                            client: runnerClient,
                            activity: activity,
                            objectId: uploadedObjId,
                            captchaValidate: validate,
                            enc2: enc2
                        )
                    case .location:
                        guard let locInfo = locationInfo else {
                            throw ChaoxingError.invalidInput("请先选择位置预设")
                        }
                        return try await ChaoxingSignExecutor.signLocation(
                            client: runnerClient,
                            activity: activity,
                            location: locInfo,
                            faceImageObjectId: faceObjId,
                            captchaValidate: validate,
                            enc2: enc2
                        )
                    case .password, .gesture:
                        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                        return try await ChaoxingSignExecutor.signCodeOrGesture(
                            client: runnerClient,
                            activity: activity,
                            signCode: trimmed,
                            location: requiresPosition ? locationInfo : nil,
                            captchaValidate: validate,
                            enc2: enc2
                        )
                    case .qrCode:
                        guard let qr = parsedQR else {
                            throw ChaoxingError.qrCodeParseFailed("请先粘贴或识别二维码")
                        }
                        return try await ChaoxingSignExecutor.signQRCode(
                            client: runnerClient,
                            activity: activity,
                            qrResult: qr,
                            location: requiresPosition ? locationInfo : nil,
                            faceImageObjectId: faceObjId,
                            captchaValidate: validate,
                            enc2: enc2
                        )
                    }
                }

                // Execute with automatic device-code regeneration and captcha solve-and-retry.
                let outcome: ChaoxingSignOutcome
                var deviceRetried = false
                var captchaValidate: String? = nil
                var captchaEnc2: String? = nil
                var finalOutcome: ChaoxingSignOutcome?

                for _ in 0..<4 {
                    try Task.checkCancellation()
                    do {
                        finalOutcome = try await submitOnce(captchaValidate, captchaEnc2)
                        break
                    } catch ChaoxingError.deviceDuplicated where !deviceRetried {
                        try Task.checkCancellation()
                        deviceRetried = true
                        var updatedSession = runnerClient.session
                        updatedSession.deviceCode = ChaoxingCrypto.randomizedDeviceCode()
                        runnerClient.updateSession(updatedSession)
                        if let accIdx = accounts.firstIndex(where: { $0.phoneNumber == session.phoneNumber }) {
                            accounts[accIdx].deviceCode = updatedSession.deviceCode
                        }
                        appendLog("[\(accountLabel)] 检测到设备码冲突，已自动重置设备码并重试")
                    } catch ChaoxingError.captchaRequired(let enc2) {
                        try Task.checkCancellation()
                        let referer = ChaoxingSignExecutor.preSignURL(client: runnerClient, activity: activity).absoluteString
                        captchaValidate = try await resolveCaptchaAutoOrManual(
                            client: runnerClient,
                            accountName: accountLabel,
                            refererURL: referer
                        )
                        captchaEnc2 = enc2
                    }
                }
                try Task.checkCancellation()
                guard let resolvedOutcome = finalOutcome else {
                    throw ChaoxingError.serverMessage("签到重试次数已达上限")
                }
                outcome = resolvedOutcome
                // Sync any refreshed cookies back into stored account pool
                if let accIdx = accounts.firstIndex(where: { $0.phoneNumber == session.phoneNumber }) {
                    var synced = runnerClient.session
                    synced.isPrimary = accounts[accIdx].isPrimary
                    synced.tags = accounts[accIdx].tags
                    accounts[accIdx] = synced
                }
                record(outcome.disposition, outcome.message)
            } catch {
                try Task.checkCancellation()
                record(ChaoxingSignDisposition(error: error), error.localizedDescription)
            }
        }

        try Task.checkCancellation()
        if let location, rememberLocationForCourse, activity.courseId > 0 {
            courseLocationBindings[String(activity.courseId)] = location
        }
        let counts = ChaoxingSignCounts(dispositions: results.map(\.disposition))
        let summary = results.map { "\($0.accountName): \($0.message)" }.joined(separator: "；")
        let entry = ChaoxingSignHistoryEntry(
            activeId: activity.id,
            activityName: activity.nameOne,
            courseName: activity.courseName,
            signTypeRaw: effectiveSignType.rawValue,
            successCount: counts.accepted,
            alreadySignedCount: counts.alreadySigned,
            totalCount: results.count,
            summary: summary
        )
        signHistory.insert(entry, at: 0)
        if signHistory.count > 100 {
            signHistory.removeLast(signHistory.count - 100)
        }
        do {
            try await persistAccounts()
        } catch {
            try Task.checkCancellation()
            appendLog("签到历史未能保存：\(error.localizedDescription)", isError: true)
        }
        try Task.checkCancellation()
        appendLog("签到执行 [\(activity.nameOne)] \(counts.summary)")

        if results.contains(where: { $0.id == activePhoneNumber && $0.disposition != .failed }) {
            if let curCourse = selectedSignCourse, curCourse.courseId == activity.courseId {
                loadActivities(for: curCourse)
            }
            pendingRadarActivities.removeAll { $0.id == activity.id }
        }
        return results
    }

    public static func detectQRCodeFromImageURL(_ url: URL) -> String? {
        guard let nsImage = NSImage(contentsOf: url),
              let tiff = nsImage.tiffRepresentation,
              let ciImage = CIImage(data: tiff) else {
            return nil
        }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let features = detector?.features(in: ciImage) as? [CIQRCodeFeature] ?? []
        return features.first?.messageString
    }

}
#endif
