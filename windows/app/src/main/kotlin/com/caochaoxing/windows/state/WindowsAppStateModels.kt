// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.windows.state

import androidx.compose.runtime.Immutable
import androidx.compose.runtime.Stable
import com.caochaoxing.core.crypto.ChaoxingQrCodeParser
import com.caochaoxing.core.model.ChaoxingError
import com.caochaoxing.core.model.ChaoxingQrCodeParseResult
import com.caochaoxing.core.model.ChaoxingAccountSession
import com.caochaoxing.core.model.ChaoxingClientPreset
import com.caochaoxing.core.model.ChaoxingCourse
import com.caochaoxing.core.model.ChaoxingCustomClientProfile
import com.caochaoxing.core.model.ChaoxingEasemobIMConfig
import com.caochaoxing.core.model.ChaoxingGroupSignActivity
import com.caochaoxing.core.model.ChaoxingIMGroup
import com.caochaoxing.core.model.ChaoxingLocationPreset
import com.caochaoxing.core.model.ChaoxingModelDefaults
import com.caochaoxing.core.model.ChaoxingSignActivity
import com.caochaoxing.core.network.ChaoxingHttpClient
import com.caochaoxing.core.store.ChaoxingAppStateSnapshot
import com.caochaoxing.core.store.ChaoxingAppStateSupport
import com.caochaoxing.core.store.ChaoxingSignHistoryEntry

internal const val MAX_SIGN_HISTORY = ChaoxingAppStateSupport.MAX_SIGN_HISTORY
internal const val MAX_BATCH_DELAY_MS = ChaoxingAppStateSupport.MAX_BATCH_DELAY_MS

internal fun parseQrInputOrNull(text: String): ChaoxingQrCodeParseResult? = try {
    ChaoxingQrCodeParser.parse(text)
} catch (_: ChaoxingError.QrCodeParseFailed) {
    null
}

enum class WindowsWorkspaceTab(val title: String, val shortcutDigit: Char) {
    STUDY("课程看课", '1'),
    SIGN("签到工作台", '2'),
    GROUPS("群聊签到", '3'),
    HISTORY_LOCATIONS("历史与地点", '4'),
    SETTINGS("账号与设置", '5'),
}

enum class AppThemeMode(val displayName: String) {
    SYSTEM("跟随系统"),
    LIGHT("浅色模式"),
    DARK("深色模式"),
}

@Immutable
data class PendingRadarItem(
    val course: ChaoxingCourse,
    val activity: ChaoxingSignActivity,
)

@Stable
data class CaptchaChallengeRequest(
    val id: String = ChaoxingModelDefaults.newUuidString(),
    val client: ChaoxingHttpClient,
    val refererUrl: String,
)

@Immutable
data class BatchSignResult(
    val id: String = ChaoxingModelDefaults.newUuidString(),
    val accountName: String,
    val phoneNumber: String,
    val success: Boolean,
    val message: String,
)

@Immutable
data class SessionToken(
    val generation: Long,
    val phoneNumber: String?,
)

@Immutable
data class WindowsUiState(
    val isRestoring: Boolean = false,
    val persistenceBlocked: Boolean = false,
    val storageDescription: String = "",
    val accounts: List<ChaoxingAccountSession> = emptyList(),
    val activePhoneNumber: String? = null,
    val locationPresets: List<ChaoxingLocationPreset> = emptyList(),
    val selectedClientPreset: ChaoxingClientPreset = ChaoxingClientPreset.DEFAULT,
    val customUserAgent: String = "",
    val customClientProfiles: List<ChaoxingCustomClientProfile> = emptyList(),
    val selectedCustomClientId: String? = null,
    val enableLocationJitter: Boolean = true,
    val batchSignDelayMs: Int = 1200,
    val enableImageObfuscation: Boolean = true,
    val autoSolveCaptcha: Boolean = true,
    val signHistory: List<ChaoxingSignHistoryEntry> = emptyList(),
    val courseLocationBindings: Map<String, ChaoxingLocationPreset> = emptyMap(),
    val starredCourseIds: Set<Long> = emptySet(),
    val courses: List<ChaoxingCourse> = emptyList(),
    val courseActivities: Map<String, List<ChaoxingSignActivity>> = emptyMap(),
    val loadingCourseIds: Set<String> = emptySet(),
    val failedCourseActivityIds: Set<String> = emptySet(),
    val groups: List<ChaoxingIMGroup> = emptyList(),
    val groupActivities: Map<String, List<ChaoxingGroupSignActivity>> = emptyMap(),
    val loadingGroupIds: Set<String> = emptySet(),
    val failedGroupActivityIds: Set<String> = emptySet(),
    val imConfig: ChaoxingEasemobIMConfig? = null,
    val pendingRadarItems: List<PendingRadarItem> = emptyList(),
    val isScanningRadar: Boolean = false,
    val selectedTab: WindowsWorkspaceTab = WindowsWorkspaceTab.STUDY,
    val themeMode: AppThemeMode = AppThemeMode.SYSTEM,
    val showAddAccountDialog: Boolean = false,
    val activeSignActivity: ChaoxingSignActivity? = null,
    val pendingQrCodeInput: String? = null,
    val isLoading: Boolean = false,
    val statusMessage: String? = null,
    val errorMessage: String? = null,
    val captchaChallenge: CaptchaChallengeRequest? = null,
) {
    val activeAccount: ChaoxingAccountSession?
        get() = activePhoneNumber?.let { phone ->
            accounts.firstOrNull { it.phoneNumber == phone }
        } ?: accounts.firstOrNull { it.isPrimary } ?: accounts.firstOrNull()

    val currentUserAgent: String
        get() = ChaoxingAppStateSupport.resolveUserAgent(
            selectedClientPreset = selectedClientPreset,
            customUserAgent = customUserAgent,
            customClientProfiles = customClientProfiles,
            selectedCustomClientId = selectedCustomClientId,
        )

    val allAccountTags: List<String>
        get() = ChaoxingAppStateSupport.allSortedAccountTags(accounts)

    fun boundLocation(courseId: Long): ChaoxingLocationPreset? =
        if (courseId == 0L) null else courseLocationBindings[courseId.toString()]

    fun displayNameFor(account: ChaoxingAccountSession): String =
        account.name.trim().ifEmpty { account.phoneNumber }
}

internal fun normalizeAccountTags(tags: List<String>): List<String> =
    ChaoxingAppStateSupport.normalizeAccountTags(tags)

internal fun WindowsUiState.toSnapshot(): ChaoxingAppStateSnapshot =
    ChaoxingAppStateSnapshot(
        accounts = accounts,
        locationPresets = locationPresets,
        selectedClientPreset = selectedClientPreset.rawValue,
        customUserAgent = customUserAgent,
        customClientProfiles = customClientProfiles,
        selectedCustomClientId = selectedCustomClientId,
        enableLocationJitter = enableLocationJitter,
        batchSignDelayMs = batchSignDelayMs,
        enableImageObfuscation = enableImageObfuscation,
        autoSolveCaptcha = autoSolveCaptcha,
        signHistory = signHistory,
        courseLocationBindings = courseLocationBindings,
        starredCourseIds = starredCourseIds.sorted(),
    )

internal fun mergeAppStateSnapshots(
    base: ChaoxingAppStateSnapshot,
    imported: ChaoxingAppStateSnapshot,
    currentActivePhone: String?,
): Pair<ChaoxingAppStateSnapshot, String?> =
    ChaoxingAppStateSupport.mergeAppStateSnapshots(
        base = base,
        imported = imported,
        currentActivePhone = currentActivePhone,
        maxSignHistory = MAX_SIGN_HISTORY,
    )
