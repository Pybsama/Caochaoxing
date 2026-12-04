// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.windows.state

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

object WindowsHttpClientFactory {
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

interface WindowsAppStateDependencies : ChaoxingAppDependencies

class LiveWindowsAppStateDependencies(
    sharedHttpClient: OkHttpClient = WindowsHttpClientFactory.sharedBaseClient,
    onLogin: suspend (String, String, String, Boolean) -> ChaoxingAccountSession = { phone, pwd, ua, primary ->
        ChaoxingAuthService.login(
            phoneNumber = phone,
            password = pwd,
            userAgent = ua,
            isPrimary = primary,
        )
    },
    onReLogin: suspend (ChaoxingHttpClient) -> ChaoxingAccountSession = { client ->
        ChaoxingAuthService.reLogin(client)
        client.session
    },
    onFetchCourses: suspend (ChaoxingHttpClient) -> List<ChaoxingCourse> = { client ->
        ChaoxingCourseService.fetchCourses(client)
    },
    onFetchIMConfig: suspend (ChaoxingHttpClient) -> ChaoxingEasemobIMConfig = { client ->
        ChaoxingGroupService.getEasemobConfig(client)
    },
    onFetchGroups: suspend (ChaoxingHttpClient, ChaoxingEasemobIMConfig) -> List<ChaoxingIMGroup> = { client, im ->
        ChaoxingGroupService.fetchJoinedGroups(client, im)
    },
    onFetchCourseActivities: suspend (ChaoxingHttpClient, ChaoxingCourse) -> List<ChaoxingSignActivity> = { client, course ->
        ChaoxingActivityService.fetchCourseActivities(client, course)
    },
    onFetchGroupActivities: suspend (ChaoxingHttpClient, ChaoxingIMGroup, ChaoxingEasemobIMConfig) -> List<ChaoxingGroupSignActivity> = { client, group, im ->
        ChaoxingGroupService.fetchGroupSignActivities(client, group, im)
    },
    onFetchSignDetail: suspend (ChaoxingHttpClient, Long, Int, Long) -> ChaoxingSignDetailMetadata = { client, aid, cid, courseId ->
        ChaoxingActivityService.fetchSignDetail(
            client = client,
            activeId = aid,
            fallbackClassId = cid,
            fallbackCourseId = courseId,
        )
    },
    onPrepareSign: suspend (ChaoxingHttpClient, ChaoxingSignActivity) -> ChaoxingSignActivityStatus = { client, activity ->
        ChaoxingSignExecutor.preSign(client, activity)
    },
    onSleep: suspend (Long) -> Unit = { delayMs -> delay(delayMs) },
) : LiveChaoxingAppDependencies(
    sharedHttpClient = sharedHttpClient,
    onLogin = onLogin,
    onReLogin = onReLogin,
    onFetchCourses = onFetchCourses,
    onFetchIMConfig = onFetchIMConfig,
    onFetchGroups = onFetchGroups,
    onFetchCourseActivities = onFetchCourseActivities,
    onFetchGroupActivities = onFetchGroupActivities,
    onFetchSignDetail = onFetchSignDetail,
    onPrepareSign = onPrepareSign,
    onSleep = onSleep,
), WindowsAppStateDependencies
