// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

#if os(macOS)
import Foundation
import AVFoundation
import SwiftUI
import CoreImage
import AppKit
import ChaoxingCore

public struct MacCaptchaChallenge: Identifiable, Sendable {
    public let id = UUID()
    public let client: ChaoxingHTTPClient
    public let refererURL: String
    public let accountName: String
    public let captcha: ChaoxingCaptchaData
    public let shadeImageData: Data
    public let cutoutImageData: Data
}

struct MacPreparedSignWorkspace {
    let activityID: Int64
    let sessionID: UUID
    let status: ChaoxingSignActivityStatus?
    let detail: ChaoxingSignDetailMetadata?

    func signType(for activity: ChaoxingSignActivity) -> ChaoxingSignType {
        if let type = detail?.signType, type != .unknown { return type }
        return activity.signType
    }
}

struct MacSignResult: Identifiable {
    let id: String
    let accountName: String
    let disposition: ChaoxingSignDisposition
    let message: String
}

extension ChaoxingPersistenceStore {
    // Keep settings managed by other clients when writing the desktop fields.
    func saveMacState(_ state: ChaoxingAppStateSnapshot) throws {
        var snapshot = try load()
        snapshot.accounts = state.accounts
        snapshot.locationPresets = state.locationPresets
        snapshot.starredCourseIds = state.starredCourseIds
        snapshot.courseLocationBindings = state.courseLocationBindings
        snapshot.signHistory = state.signHistory
        snapshot.enableLocationJitter = state.enableLocationJitter
        snapshot.batchSignDelayMs = state.batchSignDelayMs
        try save(snapshot)
    }
}

@MainActor
@Observable
public final class MacAppState {
    public let store: ChaoxingPersistenceStore
    let clientConfiguration: URLSessionConfiguration
    let waitBetweenSignAccounts: @Sendable (Duration) async throws -> Void
    public let playerController = MacVideoPlayerController()

    public var selectedTab: MacWorkspaceTab = .study

    // Account & courses
    public var accounts: [ChaoxingAccountSession] = []
    public var activePhoneNumber: String?
    public var courses: [ChaoxingCourse] = []

    // Study state (completely decoupled from sign-in state)
    public var selectedStudyCourse: ChaoxingCourse?
    public var currentCpi: Int64 = 0
    public var chapters: [ChaoxingChapterNode] = []
    public var selectedChapter: ChaoxingChapterNode?
    public var videos: [ChaoxingVideoTask] = []
    public var liveTasks: [ChaoxingLiveTask] = []
    public var chapterAttachments: [ChaoxingChapterAttachment] = []
    public var selectedVideo: ChaoxingVideoTask?
    public var onlyPendingChapters = false
    public var completingDocumentIds: Set<String> = []

    // Sign-in & Radar state (completely decoupled from study state)
    public var selectedSignCourse: ChaoxingCourse?
    public var locationPresets: [ChaoxingLocationPreset] = []
    public var starredCourseIds: Set<Int64> = []
    public var courseLocationBindings: [String: ChaoxingLocationPreset] = [:]
    public var signHistory: [ChaoxingSignHistoryEntry] = []
    public var enableLocationJitter: Bool = true
    public var batchSignDelayMs: Int = 1200

    public var pendingRadarActivities: [ChaoxingSignActivity] = []
    public var isScanningRadar: Bool { radarScanID != nil }
    var radarScanMessage: String?
    var radarFailedCourses = 0
    public var courseActivities: [ChaoxingSignActivity] = []
    public var isLoadingActivities = false
    public var groups: [ChaoxingIMGroup] = []
    public var imConfig: ChaoxingEasemobIMConfig?
    public var selectedGroup: ChaoxingIMGroup?
    public var groupActivities: [ChaoxingSignActivity] = []
    public var isLoadingGroups = false
    public var activeCaptchaChallenge: MacCaptchaChallenge?
    var captchaContinuation: CheckedContinuation<String, Error>?

    // Isolated loading & error states
    public var isLoggingIn = false
    public var isSwitchingAccount = false
    public var refreshingAccountPhones: Set<String> = []
    public var showAddAccountSheet = false
    public var isLoadingCourses = false
    public var isLoadingChapters = false
    public var isLoadingVideos = false
    public var loginErrorMessage: String?
    public var studyErrorMessage: String?
    public var signErrorMessage: String?
    public var accountChangeError: String?

    // Single-video built-in player adaptive heartbeat state
    public var playerHeartbeatCountdownSec: Double = 0
    public var lastHeartbeatSummary: String?
    public var heartbeatSentCount: Int = 0

    // Single-video auto-watch state
    public var isAutoWatching = false
    public var autoAdvanceNextChapter: Bool = true {
        didSet { UserDefaults.standard.set(autoAdvanceNextChapter, forKey: "caochaoxing.mac.autoAdvance") }
    }
    public var autoCompleteDocuments: Bool = true {
        didSet { UserDefaults.standard.set(autoCompleteDocuments, forKey: "caochaoxing.mac.autoCompleteDocuments") }
    }
    public var autoWatchDisplayedSec: Int = 0
    public var autoWatchReportedSec: Int = 0
    public var autoWatchNextTickInSec: Int = 0
    public var autoWatchTaskId: String?

    // Streaming multi-way concurrent watch state
    public var maxConcurrentWatches: Int = 5 {
        didSet { UserDefaults.standard.set(maxConcurrentWatches, forKey: "caochaoxing.mac.maxConcurrency") }
    }
    public var watchAllCoursesAutomatically: Bool = false {
        didSet { UserDefaults.standard.set(watchAllCoursesAutomatically, forKey: "caochaoxing.mac.watchAllCourses") }
    }
    public var autoStartOnLaunch: Bool = false {
        didSet { UserDefaults.standard.set(autoStartOnLaunch, forKey: "caochaoxing.mac.autoStartOnLaunch") }
    }
    public var isBatchWatching = false
    public var batchScopeLabel: String = ""
    public var batchScanProgress: String?
    public var batchCooldownRemainingSec: Int = 0
    public var batchQueueCount: Int = 0
    public var batchCompletedCount: Int = 0
    public var batchCompletedDocsCount: Int = 0
    public var batchSkippedCount: Int = 0
    public var batchTotalDiscoveredCount: Int = 0
    public var batchActiveWorkers: [MacBatchWatchWorker] = []

    public var logs: [MacStudyLogLine] = []

    // Caches & task cancellation guards
    var chaptersCache: [String: (cpi: Int64, chapters: [ChaoxingChapterNode])] = [:]
    var chapterContentCache: [String: ChaoxingChapterContent] = [:]
    var courseSelectTask: Task<Void, Never>?
    var chapterSelectTask: Task<Void, Never>?
    var signActivitiesTask: Task<Void, Never>?
    var radarScanID: UUID?
    var radarTask: Task<Void, Never>?
    var signSessionID = UUID()
    var signBatch: (id: UUID, owner: UUID, task: Task<Void, Never>)?
    var signRunnerClient: ChaoxingHTTPClient?
    var accountRemovalTask: Task<Void, Never>?
    var pendingSave: Task<Void, Error>?

    var client: ChaoxingHTTPClient?
    var autoWatchRunner: Task<Void, Never>?
    var batchRunner: Task<Void, Never>?
    var batchWorkerTasks: [String: Task<WorkerOutcome, Never>] = [:]
    var playerHeartbeatTask: Task<Void, Never>?
    var lastPlayerLogTime: Date = .distantPast
    var powerActivityToken: NSObjectProtocol?
    var hasRestored = false
    var accountSwitchGeneration: UInt64 = 0
    var coursesCacheByPhone: [String: [ChaoxingCourse]] = [:]

    public convenience init() {
        self.init(store: ChaoxingPersistenceStore())
    }

    init(store: ChaoxingPersistenceStore, clientConfiguration: URLSessionConfiguration = .ephemeral,
         waitBetweenSignAccounts: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.store = store
        self.clientConfiguration = clientConfiguration
        self.waitBetweenSignAccounts = waitBetweenSignAccounts
        let savedConcurrency = UserDefaults.standard.integer(forKey: "caochaoxing.mac.maxConcurrency")
        if savedConcurrency >= 1 && savedConcurrency <= 10 {
            self.maxConcurrentWatches = savedConcurrency
        }
        if UserDefaults.standard.object(forKey: "caochaoxing.mac.autoAdvance") != nil {
            self.autoAdvanceNextChapter = UserDefaults.standard.bool(forKey: "caochaoxing.mac.autoAdvance")
        }
        if UserDefaults.standard.object(forKey: "caochaoxing.mac.autoCompleteDocuments") != nil {
            self.autoCompleteDocuments = UserDefaults.standard.bool(forKey: "caochaoxing.mac.autoCompleteDocuments")
        }
        self.watchAllCoursesAutomatically = UserDefaults.standard.bool(forKey: "caochaoxing.mac.watchAllCourses")
        self.autoStartOnLaunch = UserDefaults.standard.bool(forKey: "caochaoxing.mac.autoStartOnLaunch")

        playerController.onPlaybackEvent = { [weak self] event, sec in
            Task { @MainActor [weak self] in
                await self?.handlePlayerPlaybackEvent(event, playingTimeSec: sec)
            }
        }
    }

    func makeClient(for session: ChaoxingAccountSession) -> ChaoxingHTTPClient {
        ChaoxingHTTPClient(session: session, configuration: clientConfiguration)
    }

    public var playerHeartbeatIntervalSec: Double {
        let base = Double(selectedVideo?.reportTimeInterval ?? 60)
        return max(0.8, base / playerController.currentSpeed.rawValue)
    }

    public var activeAccount: ChaoxingAccountSession? {
        accounts.first { $0.phoneNumber == activePhoneNumber } ?? accounts.first
    }

    public func restore() async {
        guard !hasRestored else { return }
        hasRestored = true
        do {
            let snapshot = try await store.load()
            accounts = snapshot.accounts
            locationPresets = snapshot.locationPresets
            starredCourseIds = Set(snapshot.starredCourseIds)
            courseLocationBindings = snapshot.courseLocationBindings
            signHistory = snapshot.signHistory
            enableLocationJitter = snapshot.enableLocationJitter
            batchSignDelayMs = snapshot.batchSignDelayMs
            if let first = accounts.first(where: { $0.isPrimary }) ?? accounts.first {
                activePhoneNumber = first.phoneNumber
                client = makeClient(for: first)
                await loadCourses()
                if autoStartOnLaunch && !courses.isEmpty {
                    await startSimultaneousWatch()
                }
            }
        } catch {
            appendLog("初始化本地会话失败: \(error.localizedDescription)", isError: true)
        }
    }

    public func setEnableLocationJitter(_ enabled: Bool) {
        enableLocationJitter = enabled
        Task { try? await persistAccounts() }
    }

    public func accountRemark(for session: ChaoxingAccountSession) -> String {
        session.tags.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    public func accountDisplayTitle(for session: ChaoxingAccountSession) -> String {
        let baseName = session.name.isEmpty ? session.phoneNumber : session.name
        let remark = accountRemark(for: session)
        return remark.isEmpty ? baseName : "\(baseName) · \(remark)"
    }

    func accountLogTitle(for session: ChaoxingAccountSession) -> String {
        Self.redactPhones(in: accountDisplayTitle(for: session), known: [session.phoneNumber])
    }

    public func login(
        phoneNumber: String,
        password: String,
        remark: String = "",
        switchImmediately: Bool = true
    ) async {
        while let accountRemovalTask { await accountRemovalTask.value }
        guard !isLoggingIn else { return }
        let phone = phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRemark = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phone.isEmpty, !password.isEmpty else {
            loginErrorMessage = "请输入手机号和密码"
            return
        }
        isLoggingIn = true
        loginErrorMessage = nil
        defer { isLoggingIn = false }

        do {
            let originalSessionID = signSessionID
            let shouldActivate = switchImmediately || accounts.isEmpty || activePhoneNumber == nil || activePhoneNumber == phone
            let existingTags = accounts.first(where: { $0.phoneNumber == phone })?.tags ?? []
            var session = try await ChaoxingAuthService.login(
                phoneNumber: phone,
                password: password,
                userAgent: ChaoxingClientPreset.default.userAgent,
                isPrimary: shouldActivate
            )
            guard signSessionID == originalSessionID, !Task.isCancelled else {
                loginErrorMessage = "账号已变更，请重新登录"
                return
            }
            if !trimmedRemark.isEmpty {
                session.tags = [trimmedRemark]
            } else if !existingTags.isEmpty {
                session.tags = existingTags
            }

            if shouldActivate {
                invalidateSignWorkspace()
                accountSwitchGeneration &+= 1
                stopAllWatchActivity()
                client?.invalidate()
                for idx in accounts.indices {
                    accounts[idx].isPrimary = false
                }
                accounts.removeAll { $0.phoneNumber == session.phoneNumber }
                accounts.insert(session, at: 0)
                activePhoneNumber = session.phoneNumber
                client = makeClient(for: session)
                isSwitchingAccount = false
                resetWorkspaceCollections()
                let expectedSession = signSessionID
                try await persistAccounts()
                guard expectedSession == signSessionID else { return }
                appendLog("登录并切换至账号: \(accountLogTitle(for: session))")
                await loadCourses()
                if expectedSession == signSessionID, selectedTab == .groups {
                    await loadGroups()
                }
            } else {
                session.isPrimary = false
                if let idx = accounts.firstIndex(where: { $0.phoneNumber == session.phoneNumber }) {
                    invalidateSignWorkspace()
                    accounts[idx] = session
                } else {
                    accounts.append(session)
                }
                let expectedSession = signSessionID
                try await persistAccounts()
                guard expectedSession == signSessionID else { return }
                appendLog("已添加备用账号（保持当前播放不中断）: \(accountLogTitle(for: session))")
            }
        } catch {
            loginErrorMessage = error.localizedDescription
            appendLog("登录失败: \(error.localizedDescription)", isError: true)
        }
    }

    public func switchAccount(_ session: ChaoxingAccountSession) async {
        while let accountRemovalTask { await accountRemovalTask.value }
        guard session.phoneNumber != activePhoneNumber,
              accounts.contains(where: { $0.phoneNumber == session.phoneNumber }) else { return }
        invalidateSignWorkspace()
        accountChangeError = nil
        accountSwitchGeneration &+= 1
        let expectedGen = accountSwitchGeneration
        isSwitchingAccount = true
        defer {
            if accountSwitchGeneration == expectedGen {
                isSwitchingAccount = false
            }
        }

        // Persist current client's latest cookies before retiring it.
        syncActiveClientSessionInMemory()
        stopAllWatchActivity()
        client?.invalidate()

        for idx in accounts.indices {
            accounts[idx].isPrimary = (accounts[idx].phoneNumber == session.phoneNumber)
        }
        let targetSession = accounts.first(where: { $0.phoneNumber == session.phoneNumber }) ?? session
        activePhoneNumber = targetSession.phoneNumber
        client = makeClient(for: targetSession)
        resetWorkspaceCollections()

        // Show cached course list immediately for snappy switching, then refresh from server.
        if let cachedCourses = coursesCacheByPhone[targetSession.phoneNumber], !cachedCourses.isEmpty {
            courses = cachedCourses
        }
        do {
            try await persistAccounts()
        } catch {
            guard accountSwitchGeneration == expectedGen else { return }
            let message = "当前账号已切换，但未能保存：\(error.localizedDescription)"
            accountChangeError = message
            appendLog(message, isError: true)
        }
        guard accountSwitchGeneration == expectedGen else { return }
        appendLog("🔄 已切换账号: \(accountLogTitle(for: targetSession))")

        await loadCourses()
        guard accountSwitchGeneration == expectedGen else { return }
        if selectedTab == .groups {
            await loadGroups()
        }
    }

    public func switchToNextAccount() async {
        guard accounts.count > 1 else { return }
        let currentIdx = accounts.firstIndex(where: { $0.phoneNumber == activePhoneNumber }) ?? 0
        let nextIdx = (currentIdx + 1) % accounts.count
        await switchAccount(accounts[nextIdx])
    }

    public func switchToAccount(at index: Int) async {
        guard accounts.indices.contains(index) else { return }
        await switchAccount(accounts[index])
    }

    public func updateAccountRemark(phoneNumber: String, remark: String) async {
        while let accountRemovalTask { await accountRemovalTask.value }
        guard let idx = accounts.firstIndex(where: { $0.phoneNumber == phoneNumber }) else { return }
        let trimmed = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        accounts[idx].tags = trimmed.isEmpty ? [] : [trimmed]
        if phoneNumber == activePhoneNumber {
            client?.updateTags(accounts[idx].tags)
        }
        let label = accountDisplayTitle(for: accounts[idx])
        try? await persistAccounts()
        appendLog("已更新账号备注: \(label)")
    }

    public func refreshAccountSession(_ session: ChaoxingAccountSession) async {
        guard accountRemovalTask == nil, !refreshingAccountPhones.contains(session.phoneNumber) else { return }
        let originalSessionID = signSessionID
        refreshingAccountPhones.insert(session.phoneNumber)
        defer { refreshingAccountPhones.remove(session.phoneNumber) }

        let tempClient = (session.phoneNumber == activePhoneNumber ? client : nil) ?? makeClient(for: session)
        let shouldInvalidateTemp = (tempClient !== client)
        defer {
            if shouldInvalidateTemp {
                tempClient.invalidate()
            }
        }

        do {
            var refreshed = try await ChaoxingAuthService.reLogin(client: tempClient)
            guard signSessionID == originalSessionID else { return }
            if let idx = accounts.firstIndex(where: { $0.phoneNumber == session.phoneNumber }) {
                refreshed.isPrimary = accounts[idx].isPrimary
                refreshed.tags = accounts[idx].tags
                accounts[idx] = refreshed
            }
            try? await persistAccounts()
            guard signSessionID == originalSessionID else { return }
            appendLog("🔄 账号会话刷新成功: \(accountDisplayTitle(for: refreshed))")
            if session.phoneNumber == activePhoneNumber {
                await loadCourses(forceRefresh: true)
            }
        } catch {
            guard signSessionID == originalSessionID else { return }
            appendLog("账号会话刷新失败 [\(accountDisplayTitle(for: session))]: \(error.localizedDescription)", isError: true)
        }
    }

    public func removeAccount(_ session: ChaoxingAccountSession) async {
        while let accountRemovalTask { await accountRemovalTask.value }
        let phone = session.phoneNumber
        guard accounts.contains(where: { $0.phoneNumber == phone }) else { return }
        invalidateSignWorkspace()
        let removingActive = activePhoneNumber == phone
        if removingActive { cancelRadarScan() }
        accountChangeError = nil
        let nextPhone = accounts.first(where: { $0.phoneNumber != phone })?.phoneNumber
        let removal = Task {
            defer { accountRemovalTask = nil }
            var remaining = accounts.filter { $0.phoneNumber != phone }
            if removingActive {
                for index in remaining.indices { remaining[index].isPrimary = index == 0 }
            }
            do {
                try await saveMacState(accounts: remaining)
            } catch {
                let message = "未能移除账号：\(error.localizedDescription)"
                accountChangeError = message
                appendLog(message, isError: true)
                return
            }

            accounts = remaining
            coursesCacheByPhone.removeValue(forKey: phone)
            if removingActive {
                accountSwitchGeneration &+= 1
                isSwitchingAccount = false
                stopAllWatchActivity()
                client?.invalidate()
                activePhoneNumber = nextPhone
                client = activeAccount.map(makeClient(for:))
                resetWorkspaceCollections()
                appendLog("已退出账号: \(accountLogTitle(for: session))")
            } else {
                appendLog("已移除备用账号: \(accountLogTitle(for: session))")
            }
        }
        accountRemovalTask = removal
        await removal.value
        guard removingActive, let nextPhone, activePhoneNumber == nextPhone,
              let next = activeAccount, !accounts.contains(where: { $0.phoneNumber == phone }) else { return }
        appendLog("自动切换至账号: \(accountLogTitle(for: next))")
        await loadCourses()
        if activePhoneNumber == nextPhone, selectedTab == .groups { await loadGroups() }
    }

    public func logoutCurrent() async {
        guard let current = activeAccount else { return }
        await removeAccount(current)
    }

    func syncActiveClientSessionInMemory() {
        guard let client, let phone = activePhoneNumber,
              let idx = accounts.firstIndex(where: { $0.phoneNumber == phone }) else { return }
        var updated = client.session
        updated.isPrimary = accounts[idx].isPrimary
        updated.tags = accounts[idx].tags
        accounts[idx] = updated
    }

    public func shutdown() {
        invalidateSignWorkspace()
        stopAllWatchActivity()
        playerController.cleanup()
    }

    func stopAllWatchActivity() {
        cancelRadarScan()
        courseSelectTask?.cancel()
        chapterSelectTask?.cancel()
        signActivitiesTask?.cancel()
        playerController.pause()
        stopPlayerHeartbeat()
        stopBatchAutoWatch()
        stopAutoWatch()
    }

    func clearCaches() {
        chaptersCache.removeAll()
        chapterContentCache.removeAll()
    }

    func resetWorkspaceCollections() {
        clearCaches()
        courses = []
        chapters = []
        videos = []
        liveTasks = []
        chapterAttachments = []
        selectedStudyCourse = nil
        selectedSignCourse = nil
        selectedChapter = nil
        selectedVideo = nil
        courseActivities = []
        pendingRadarActivities = []
        radarScanMessage = nil
        radarFailedCourses = 0
        signErrorMessage = nil
        isLoadingActivities = false
        isLoadingGroups = false
        groups = []
        selectedGroup = nil
        groupActivities = []
        imConfig = nil
    }


    func persistAccounts() async throws {
        while let accountRemovalTask { await accountRemovalTask.value }
        try await saveMacState(accounts: accounts)
    }

    func saveMacState(accounts: [ChaoxingAccountSession]) async throws {
        let snapshot = ChaoxingAppStateSnapshot(
            accounts: accounts, locationPresets: locationPresets, enableLocationJitter: enableLocationJitter,
            batchSignDelayMs: batchSignDelayMs, signHistory: signHistory,
            courseLocationBindings: courseLocationBindings, starredCourseIds: Array(starredCourseIds)
        )
        let previous = pendingSave
        let save = Task { [store] in
            // A later change must also be able to retry after a failed write.
            _ = try? await previous?.value
            try await store.saveMacState(snapshot)
        }
        pendingSave = save
        try await save.value
    }


    static func redactPhones(in message: String, known: [String]) -> String {
        var redacted = message.replacingOccurrences(
            of: #"(?<![0-9])((?:\+?86[ -]?)?1[0-9]{2})[ -]?[0-9]{4}[ -]?([0-9]{4})(?![0-9])"#,
            with: "$1****$2", options: .regularExpression
        )
        for phone in known where phone.filter(\.isNumber).count >= 7 && redacted.contains(phone) {
            redacted = redacted.replacingOccurrences(of: phone, with: "****" + phone.suffix(4))
        }
        return redacted
    }

    public func appendLog(_ message: String, isError: Bool = false) {
        let redacted = Self.redactPhones(in: message, known: accounts.map(\.phoneNumber))
        logs.insert(MacStudyLogLine(message: redacted, isError: isError), at: 0)
        if logs.count > 150 {
            logs.removeLast(logs.count - 150)
        }
    }
}
#endif
