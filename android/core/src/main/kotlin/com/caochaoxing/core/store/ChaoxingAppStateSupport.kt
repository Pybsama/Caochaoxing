// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.core.store

import com.caochaoxing.core.model.ChaoxingAccountSession
import com.caochaoxing.core.model.ChaoxingClientPreset
import com.caochaoxing.core.model.ChaoxingCourse
import com.caochaoxing.core.model.ChaoxingCustomClientProfile
import com.caochaoxing.core.model.ChaoxingEasemobIMConfig
import com.caochaoxing.core.model.ChaoxingGroupSignActivity
import com.caochaoxing.core.model.ChaoxingIMGroup
import com.caochaoxing.core.model.ChaoxingSignActivity
import com.caochaoxing.core.model.ChaoxingSignActivityStatus
import com.caochaoxing.core.model.ChaoxingSignDetailMetadata
import com.caochaoxing.core.network.ChaoxingHttpClient
import com.caochaoxing.core.service.ChaoxingActivityService
import com.caochaoxing.core.service.ChaoxingAuthService
import com.caochaoxing.core.service.ChaoxingCourseService
import com.caochaoxing.core.service.ChaoxingGroupService
import com.caochaoxing.core.signer.ChaoxingSignExecutor
import kotlinx.coroutines.delay
import okhttp3.OkHttpClient
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.time.Instant

/**
 * Pure-Kotlin helpers shared across Android and Windows application state layers:
 * tag normalization, UA resolution, snapshot backup merging, and strict UTF-8 URL query decoding.
 */
object ChaoxingAppStateSupport {
    const val MAX_SIGN_HISTORY: Int = 100
    const val MAX_BATCH_DELAY_MS: Int = 60_000
    const val MAX_BACKUP_BYTES: Int = 8 * 1024 * 1024
    const val RADAR_SCAN_CONCURRENCY: Int = 6

    fun normalizeAccountTags(tags: List<String>): List<String> =
        tags.map { it.trim() }.filter { it.isNotEmpty() }.distinct()

    fun allSortedAccountTags(accounts: List<ChaoxingAccountSession>): List<String> =
        accounts.asSequence()
            .flatMap { it.tags.asSequence() }
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .toSortedSet()
            .toList()

    fun resolveUserAgent(
        selectedClientPreset: ChaoxingClientPreset,
        customUserAgent: String,
        customClientProfiles: List<ChaoxingCustomClientProfile>,
        selectedCustomClientId: String?,
    ): String {
        selectedCustomClientId?.let { id ->
            customClientProfiles.firstOrNull { it.id == id }
                ?.userAgent
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?.let { return it }
        }
        val trimmed = customUserAgent.trim()
        return trimmed.ifEmpty { selectedClientPreset.userAgent }
    }

    fun mergeAppStateSnapshots(
        base: ChaoxingAppStateSnapshot,
        imported: ChaoxingAppStateSnapshot,
        currentActivePhone: String?,
        maxSignHistory: Int = MAX_SIGN_HISTORY,
    ): Pair<ChaoxingAppStateSnapshot, String?> {
        val mergedPresets = base.locationPresets.toMutableList()
        for (preset in imported.locationPresets) {
            val byId = mergedPresets.indexOfFirst { it.id == preset.id }
            if (byId >= 0) {
                mergedPresets[byId] = preset
            } else {
                val duplicate = mergedPresets.any {
                    it.name == preset.name &&
                        it.address == preset.address &&
                        it.latitude == preset.latitude &&
                        it.longitude == preset.longitude
                }
                if (!duplicate) {
                    mergedPresets.add(preset)
                }
            }
        }

        val mergedProfiles = base.customClientProfiles.toMutableList()
        val remappedProfileIds = HashMap<String, String>()
        for (profile in imported.customClientProfiles) {
            val byId = mergedProfiles.indexOfFirst { it.id == profile.id }
            if (byId >= 0) {
                mergedProfiles[byId] = profile
                remappedProfileIds[profile.id] = profile.id
            } else {
                val existing = mergedProfiles.firstOrNull {
                    it.name == profile.name && it.userAgent == profile.userAgent
                }
                if (existing != null) {
                    remappedProfileIds[profile.id] = existing.id
                } else {
                    mergedProfiles.add(profile)
                    remappedProfileIds[profile.id] = profile.id
                }
            }
        }

        val mergedBindings = base.courseLocationBindings + imported.courseLocationBindings
        val mergedStars = (base.starredCourseIds + imported.starredCourseIds).distinct().sorted()

        val existingPrimaryPhone = base.accounts.firstOrNull { it.isPrimary }?.phoneNumber
        val mergedAccounts = base.accounts.toMutableList()
        for (incoming in imported.accounts) {
            val idx = mergedAccounts.indexOfFirst { it.phoneNumber == incoming.phoneNumber }
            if (idx >= 0) {
                mergedAccounts[idx] = incoming.copy(
                    tags = normalizeAccountTags(mergedAccounts[idx].tags + incoming.tags),
                )
            } else {
                mergedAccounts.add(incoming.copy(tags = normalizeAccountTags(incoming.tags)))
            }
        }
        val chosenPrimary = existingPrimaryPhone
            ?: mergedAccounts.firstOrNull { it.isPrimary }?.phoneNumber
            ?: mergedAccounts.firstOrNull()?.phoneNumber
        for (i in mergedAccounts.indices) {
            mergedAccounts[i] = mergedAccounts[i].copy(
                isPrimary = mergedAccounts[i].phoneNumber == chosenPrimary,
            )
        }
        val nextActivePhone = if (currentActivePhone != null && mergedAccounts.any { it.phoneNumber == currentActivePhone }) {
            currentActivePhone
        } else {
            chosenPrimary
        }

        val selectedPresetRaw = (ChaoxingClientPreset.fromRawValue(imported.selectedClientPreset)
            ?: ChaoxingClientPreset.DEFAULT).rawValue
        var resolvedCustomProfileId = imported.selectedCustomClientId?.let { id ->
            remappedProfileIds[id] ?: id.takeIf { candidateId -> mergedProfiles.any { it.id == candidateId } }
        }
        if (resolvedCustomProfileId != null && mergedProfiles.none { it.id == resolvedCustomProfileId }) {
            resolvedCustomProfileId = null
        }

        val mergedHistory = base.signHistory.toMutableList()
        val seenHistoryIds = mergedHistory.mapTo(HashSet()) { it.id }
        for (entry in imported.signHistory) {
            if (seenHistoryIds.add(entry.id)) {
                mergedHistory.add(entry)
            }
        }
        val sortedHistory = mergedHistory
            .sortedByDescending { it.timestampInstant() ?: Instant.EPOCH }
            .take(maxSignHistory)

        val candidate = ChaoxingAppStateSnapshot(
            accounts = mergedAccounts,
            locationPresets = mergedPresets,
            selectedClientPreset = selectedPresetRaw,
            customUserAgent = imported.customUserAgent,
            customClientProfiles = mergedProfiles,
            selectedCustomClientId = resolvedCustomProfileId,
            enableLocationJitter = imported.enableLocationJitter,
            batchSignDelayMs = imported.batchSignDelayMs,
            enableImageObfuscation = imported.enableImageObfuscation,
            autoSolveCaptcha = imported.autoSolveCaptcha,
            signHistory = sortedHistory,
            courseLocationBindings = mergedBindings,
            starredCourseIds = mergedStars,
        )
        return candidate to nextActivePhone
    }

    fun parseQueryItemsStrict(rawQuery: String?): List<Pair<String, String?>>? {
        if (rawQuery.isNullOrEmpty()) return emptyList()
        val items = ArrayList<Pair<String, String?>>()
        for (segment in rawQuery.split('&')) {
            val eqIndex = segment.indexOf('=')
            if (eqIndex < 0) {
                val key = percentDecodeUtf8OrNull(segment) ?: return null
                items.add(key to null)
            } else {
                val key = percentDecodeUtf8OrNull(segment.substring(0, eqIndex)) ?: return null
                val value = percentDecodeUtf8OrNull(segment.substring(eqIndex + 1)) ?: return null
                items.add(key to value)
            }
        }
        return items
    }

    fun percentDecodeUtf8OrNull(input: String): String? {
        if ('%' !in input) return input
        val out = StringBuilder(input.length)
        val byteBuffer = ByteArrayOutputStream()
        var index = 0
        while (index < input.length) {
            val ch = input[index]
            if (ch == '%') {
                if (index + 2 >= input.length) return null
                val hi = hexNibble(input[index + 1])
                val lo = hexNibble(input[index + 2])
                if (hi < 0 || lo < 0) return null
                byteBuffer.write((hi shl 4) or lo)
                index += 3
            } else {
                if (byteBuffer.size() > 0) {
                    val decoded = decodeStrictUtf8OrNull(byteBuffer.toByteArray()) ?: return null
                    out.append(decoded)
                    byteBuffer.reset()
                }
                out.append(ch)
                index += 1
            }
        }
        if (byteBuffer.size() > 0) {
            val decoded = decodeStrictUtf8OrNull(byteBuffer.toByteArray()) ?: return null
            out.append(decoded)
        }
        return out.toString()
    }

    fun decodeStrictUtf8OrNull(bytes: ByteArray): String? = try {
        Charsets.UTF_8
            .newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes))
            .toString()
    } catch (_: CharacterCodingException) {
        null
    }

    private fun hexNibble(ch: Char): Int = when (ch) {
        in '0'..'9' -> ch - '0'
        in 'a'..'f' -> ch - 'a' + 10
        in 'A'..'F' -> ch - 'A' + 10
        else -> -1
    }
}

/**
 * Shared OkHttp client factory ensuring all per-account [ChaoxingHttpClient] instances
 * reuse one connection pool and dispatcher rather than spinning up separate thread pools.
 */
object ChaoxingSharedHttpClientFactory {
    val sharedBaseClient: OkHttpClient by lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        ChaoxingHttpClient.defaultOkHttpClient()
    }

    fun createClient(
        session: ChaoxingAccountSession,
        userAgent: String,
        sharedBaseClient: OkHttpClient = this.sharedBaseClient,
    ): ChaoxingHttpClient = ChaoxingHttpClient(
        session = session,
        userAgent = userAgent,
        sharedBaseClient = sharedBaseClient,
    )
}

/**
 * Injectable service dependencies shared between Android and Windows app states.
 */
interface ChaoxingAppDependencies {
    val sharedHttpClient: OkHttpClient
        get() = ChaoxingSharedHttpClientFactory.sharedBaseClient

    fun createHttpClient(
        session: ChaoxingAccountSession,
        userAgent: String,
    ): ChaoxingHttpClient = ChaoxingSharedHttpClientFactory.createClient(
        session = session,
        userAgent = userAgent,
        sharedBaseClient = sharedHttpClient,
    )

    suspend fun login(
        phoneNumber: String,
        password: String,
        userAgent: String,
        isPrimary: Boolean,
    ): ChaoxingAccountSession

    suspend fun reLogin(client: ChaoxingHttpClient): ChaoxingAccountSession {
        ChaoxingAuthService.reLogin(client)
        return client.session
    }

    suspend fun fetchCourses(client: ChaoxingHttpClient): List<ChaoxingCourse>

    suspend fun fetchIMConfig(client: ChaoxingHttpClient): ChaoxingEasemobIMConfig

    suspend fun fetchGroups(
        client: ChaoxingHttpClient,
        imConfig: ChaoxingEasemobIMConfig,
    ): List<ChaoxingIMGroup>

    suspend fun fetchCourseActivities(
        client: ChaoxingHttpClient,
        course: ChaoxingCourse,
    ): List<ChaoxingSignActivity>

    suspend fun fetchGroupActivities(
        client: ChaoxingHttpClient,
        group: ChaoxingIMGroup,
        imConfig: ChaoxingEasemobIMConfig,
    ): List<ChaoxingGroupSignActivity>

    suspend fun fetchSignDetail(
        client: ChaoxingHttpClient,
        activeId: Long,
        fallbackClassId: Int,
        fallbackCourseId: Long,
    ): ChaoxingSignDetailMetadata

    suspend fun prepareSign(
        client: ChaoxingHttpClient,
        activity: ChaoxingSignActivity,
    ): ChaoxingSignActivityStatus

    suspend fun sleep(delayMs: Long)
}

/**
 * Production implementation of [ChaoxingAppDependencies] backed by `:core` services.
 */
open class LiveChaoxingAppDependencies(
    override val sharedHttpClient: OkHttpClient = ChaoxingSharedHttpClientFactory.sharedBaseClient,
    private val onLogin: suspend (phoneNumber: String, password: String, userAgent: String, isPrimary: Boolean) -> ChaoxingAccountSession =
        { phoneNumber, password, userAgent, isPrimary ->
            ChaoxingAuthService.login(
                phoneNumber = phoneNumber,
                password = password,
                userAgent = userAgent,
                isPrimary = isPrimary,
            )
        },
    private val onReLogin: suspend (ChaoxingHttpClient) -> ChaoxingAccountSession =
        { client ->
            ChaoxingAuthService.reLogin(client)
            client.session
        },
    private val onFetchCourses: suspend (ChaoxingHttpClient) -> List<ChaoxingCourse> =
        { client -> ChaoxingCourseService.fetchCourses(client) },
    private val onFetchIMConfig: suspend (ChaoxingHttpClient) -> ChaoxingEasemobIMConfig =
        { client -> ChaoxingGroupService.getEasemobConfig(client) },
    private val onFetchGroups: suspend (ChaoxingHttpClient, ChaoxingEasemobIMConfig) -> List<ChaoxingIMGroup> =
        { client, imConfig -> ChaoxingGroupService.fetchJoinedGroups(client, imConfig) },
    private val onFetchCourseActivities: suspend (ChaoxingHttpClient, ChaoxingCourse) -> List<ChaoxingSignActivity> =
        { client, course -> ChaoxingActivityService.fetchCourseActivities(client, course) },
    private val onFetchGroupActivities: suspend (ChaoxingHttpClient, ChaoxingIMGroup, ChaoxingEasemobIMConfig) -> List<ChaoxingGroupSignActivity> =
        { client, group, imConfig -> ChaoxingGroupService.fetchGroupSignActivities(client, group, imConfig) },
    private val onFetchSignDetail: suspend (ChaoxingHttpClient, Long, Int, Long) -> ChaoxingSignDetailMetadata =
        { client, activeId, fallbackClassId, fallbackCourseId ->
            ChaoxingActivityService.fetchSignDetail(
                client = client,
                activeId = activeId,
                fallbackClassId = fallbackClassId,
                fallbackCourseId = fallbackCourseId,
            )
        },
    private val onPrepareSign: suspend (ChaoxingHttpClient, ChaoxingSignActivity) -> ChaoxingSignActivityStatus =
        { client, activity -> ChaoxingSignExecutor.preSign(client, activity) },
    private val onSleep: suspend (Long) -> Unit = { delayMs -> delay(delayMs) },
) : ChaoxingAppDependencies {
    override suspend fun login(
        phoneNumber: String,
        password: String,
        userAgent: String,
        isPrimary: Boolean,
    ): ChaoxingAccountSession = onLogin(phoneNumber, password, userAgent, isPrimary)

    override suspend fun reLogin(client: ChaoxingHttpClient): ChaoxingAccountSession = onReLogin(client)

    override suspend fun fetchCourses(client: ChaoxingHttpClient): List<ChaoxingCourse> =
        onFetchCourses(client)

    override suspend fun fetchIMConfig(client: ChaoxingHttpClient): ChaoxingEasemobIMConfig =
        onFetchIMConfig(client)

    override suspend fun fetchGroups(
        client: ChaoxingHttpClient,
        imConfig: ChaoxingEasemobIMConfig,
    ): List<ChaoxingIMGroup> = onFetchGroups(client, imConfig)

    override suspend fun fetchCourseActivities(
        client: ChaoxingHttpClient,
        course: ChaoxingCourse,
    ): List<ChaoxingSignActivity> = onFetchCourseActivities(client, course)

    override suspend fun fetchGroupActivities(
        client: ChaoxingHttpClient,
        group: ChaoxingIMGroup,
        imConfig: ChaoxingEasemobIMConfig,
    ): List<ChaoxingGroupSignActivity> = onFetchGroupActivities(client, group, imConfig)

    override suspend fun fetchSignDetail(
        client: ChaoxingHttpClient,
        activeId: Long,
        fallbackClassId: Int,
        fallbackCourseId: Long,
    ): ChaoxingSignDetailMetadata = onFetchSignDetail(client, activeId, fallbackClassId, fallbackCourseId)

    override suspend fun prepareSign(
        client: ChaoxingHttpClient,
        activity: ChaoxingSignActivity,
    ): ChaoxingSignActivityStatus = onPrepareSign(client, activity)

    override suspend fun sleep(delayMs: Long) = onSleep(delayMs)
}
