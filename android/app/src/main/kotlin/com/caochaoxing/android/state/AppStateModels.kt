// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.android.state

import androidx.compose.runtime.Immutable
import androidx.compose.runtime.Stable
import com.caochaoxing.core.model.ChaoxingAccountSession
import com.caochaoxing.core.model.ChaoxingClientPreset
import com.caochaoxing.core.model.ChaoxingCourse
import com.caochaoxing.core.model.ChaoxingCustomClientProfile
import com.caochaoxing.core.model.ChaoxingEasemobIMConfig
import com.caochaoxing.core.model.ChaoxingError
import com.caochaoxing.core.model.ChaoxingGroupSignActivity
import com.caochaoxing.core.model.ChaoxingIMGroup
import com.caochaoxing.core.model.ChaoxingLocationPreset
import com.caochaoxing.core.model.ChaoxingModelDefaults
import com.caochaoxing.core.model.ChaoxingSignActivity
import com.caochaoxing.core.network.ChaoxingHttpClient
import com.caochaoxing.core.signer.ChaoxingSignOutcome
import com.caochaoxing.core.store.ChaoxingAppStateSnapshot
import com.caochaoxing.core.store.ChaoxingAppStateSupport
import com.caochaoxing.core.store.ChaoxingSignHistoryEntry

internal const val MAX_SIGN_HISTORY = ChaoxingAppStateSupport.MAX_SIGN_HISTORY
internal const val MAX_BATCH_DELAY_MS = ChaoxingAppStateSupport.MAX_BATCH_DELAY_MS

/**
 * Pairs a course with an active unsigned [ChaoxingSignActivity] discovered by the radar scanner.
 */
@Immutable
data class PendingRadarItem(
    val course: ChaoxingCourse,
    val activity: ChaoxingSignActivity,
)

/**
 * Pending slider captcha verification challenge presented by the UI dialog layer.
 */
@Stable
data class CaptchaChallengeRequest(
    val id: String = ChaoxingModelDefaults.newUuidString(),
    val client: ChaoxingHttpClient,
    val refererUrl: String,
)

enum class BatchSignDisposition(val label: String) {
    ACCEPTED("本次获接受"),
    ALREADY_SIGNED("此前已签"),
    FAILED_OR_UNCONFIRMED("失败或未确认"),
}

@Immutable
data class BatchSignResult(
    val id: String = ChaoxingModelDefaults.newUuidString(),
    val accountName: String,
    val phoneNumber: String,
    val disposition: BatchSignDisposition,
    val message: String,
) {
    companion object {
        internal fun from(account: ChaoxingAccountSession, result: Result<ChaoxingSignOutcome>): BatchSignResult {
            val response = result.getOrNull()
            val error = result.exceptionOrNull()
            val disposition = when {
                error is ChaoxingError.AlreadySigned -> BatchSignDisposition.ALREADY_SIGNED
                response?.success == true -> BatchSignDisposition.ACCEPTED
                else -> BatchSignDisposition.FAILED_OR_UNCONFIRMED
            }
            return BatchSignResult(
                accountName = account.name.ifBlank { account.phoneNumber },
                phoneNumber = account.phoneNumber,
                disposition = disposition,
                message = response?.message ?: error?.message.orEmpty(),
            )
        }
    }
}

internal data class BatchSignCounts(val accepted: Int, val alreadySigned: Int, val total: Int) {
    val description: String
        get() {
            if (accepted !in 0..total || alreadySigned !in 0..(total - accepted)) {
                return "历史记录的计数无效"
            }
            return "本次获接受 $accepted · 此前已签 $alreadySigned · 失败或未确认 ${total - accepted - alreadySigned}"
        }
}

internal fun List<BatchSignResult>.signCounts() = BatchSignCounts(
    accepted = count { it.disposition == BatchSignDisposition.ACCEPTED },
    alreadySigned = count { it.disposition == BatchSignDisposition.ALREADY_SIGNED },
    total = size,
)

internal val ChaoxingSignHistoryEntry.resultDescription: String
    get() = alreadySignedCount?.let { BatchSignCounts(successCount, it, totalCount).description }
        ?: "旧版合并统计 $successCount/$totalCount（本次获接受与此前已签未区分）"

/**
 * Snapshot of the active session generation and phone number used to discard stale async results.
 */
@Immutable
data class SessionToken(
    val generation: Long,
    val phoneNumber: String?,
)

/**
 * Immutable UI state snapshot published by [AndroidAppState.uiState] for Jetpack Compose screens.
 */
@Immutable
data class AppUiState(
    val isRestoring: Boolean = false,
    val persistenceBlocked: Boolean = false,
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
    val selectedTab: Int = AndroidAppState.TAB_COURSES,
    val deepLinkActivity: ChaoxingSignActivity? = null,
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

    val pendingRadarActivities: List<ChaoxingSignActivity>
        get() = pendingRadarItems.map { it.activity }

    fun boundLocation(courseId: Long): ChaoxingLocationPreset? =
        if (courseId == 0L) null else courseLocationBindings[courseId.toString()]
}

internal fun normalizeAccountTags(tags: List<String>): List<String> =
    ChaoxingAppStateSupport.normalizeAccountTags(tags)

internal fun AppUiState.toSnapshot(): ChaoxingAppStateSnapshot =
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
