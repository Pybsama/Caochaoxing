// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.android.state

import com.caochaoxing.core.model.ChaoxingAccountSession
import com.caochaoxing.core.model.ChaoxingCourse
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
import com.caochaoxing.core.store.ChaoxingAppDependencies
import com.caochaoxing.core.store.ChaoxingSharedHttpClientFactory
import com.caochaoxing.core.store.LiveChaoxingAppDependencies
import kotlinx.coroutines.delay
import okhttp3.OkHttpClient

/**
 * Shared OkHttp client factory delegating to [ChaoxingSharedHttpClientFactory].
 */
object AppStateHttpClientFactory {
    val sharedBaseClient: OkHttpClient
        get() = ChaoxingSharedHttpClientFactory.sharedBaseClient

    fun createClient(
        session: ChaoxingAccountSession,
        userAgent: String,
        sharedBaseClient: OkHttpClient = this.sharedBaseClient,
    ): ChaoxingHttpClient = ChaoxingSharedHttpClientFactory.createClient(
        session = session,
        userAgent = userAgent,
        sharedBaseClient = sharedBaseClient,
    )
}

/**
 * Injectable service dependencies for [AndroidAppState], enabling pure-JVM unit testing.
 */
interface AppStateDependencies : ChaoxingAppDependencies

/**
 * Production implementation of [AppStateDependencies] backed by `:core` services and a shared [OkHttpClient].
 */
class LiveAppStateDependencies(
    sharedHttpClient: OkHttpClient = AppStateHttpClientFactory.sharedBaseClient,
    onLogin: suspend (phoneNumber: String, password: String, userAgent: String, isPrimary: Boolean) -> ChaoxingAccountSession =
        { phoneNumber, password, userAgent, isPrimary ->
            ChaoxingAuthService.login(
                phoneNumber = phoneNumber,
                password = password,
                userAgent = userAgent,
                isPrimary = isPrimary,
            )
        },
    onFetchCourses: suspend (ChaoxingHttpClient) -> List<ChaoxingCourse> =
        { client -> ChaoxingCourseService.fetchCourses(client) },
    onFetchIMConfig: suspend (ChaoxingHttpClient) -> ChaoxingEasemobIMConfig =
        { client -> ChaoxingGroupService.getEasemobConfig(client) },
    onFetchGroups: suspend (ChaoxingHttpClient, ChaoxingEasemobIMConfig) -> List<ChaoxingIMGroup> =
        { client, imConfig -> ChaoxingGroupService.fetchJoinedGroups(client, imConfig) },
    onFetchCourseActivities: suspend (ChaoxingHttpClient, ChaoxingCourse) -> List<ChaoxingSignActivity> =
        { client, course -> ChaoxingActivityService.fetchCourseActivities(client, course) },
    onFetchGroupActivities: suspend (ChaoxingHttpClient, ChaoxingIMGroup, ChaoxingEasemobIMConfig) -> List<ChaoxingGroupSignActivity> =
        { client, group, imConfig -> ChaoxingGroupService.fetchGroupSignActivities(client, group, imConfig) },
    onFetchSignDetail: suspend (ChaoxingHttpClient, Long, Int, Long) -> ChaoxingSignDetailMetadata =
        { client, activeId, fallbackClassId, fallbackCourseId ->
            ChaoxingActivityService.fetchSignDetail(
                client = client,
                activeId = activeId,
                fallbackClassId = fallbackClassId,
                fallbackCourseId = fallbackCourseId,
            )
        },
    onPrepareSign: suspend (ChaoxingHttpClient, ChaoxingSignActivity) -> ChaoxingSignActivityStatus =
        { client, activity -> ChaoxingSignExecutor.preSign(client, activity) },
    onSleep: suspend (Long) -> Unit = { delayMs -> delay(delayMs) },
) : LiveChaoxingAppDependencies(
    sharedHttpClient = sharedHttpClient,
    onLogin = onLogin,
    onFetchCourses = onFetchCourses,
    onFetchIMConfig = onFetchIMConfig,
    onFetchGroups = onFetchGroups,
    onFetchCourseActivities = onFetchCourseActivities,
    onFetchGroupActivities = onFetchGroupActivities,
    onFetchSignDetail = onFetchSignDetail,
    onPrepareSign = onPrepareSign,
    onSleep = onSleep,
), AppStateDependencies
