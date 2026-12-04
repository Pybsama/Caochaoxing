// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.android

import android.app.Application
import android.content.Context
import com.caochaoxing.android.service.CourseStudyForegroundService
import com.caochaoxing.android.state.AndroidAppState
import com.caochaoxing.android.state.CourseStudyController
import com.caochaoxing.android.state.EncryptedFilePersistenceStore
import com.caochaoxing.android.state.LiveAppStateDependencies
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/**
 * Application entry point initializing encrypted persistence and the global [AndroidAppState].
 */
class CaochaoxingApp : Application() {
    val applicationScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    lateinit var persistenceStore: EncryptedFilePersistenceStore
        private set

    lateinit var appState: AndroidAppState
        private set

    lateinit var courseStudyController: CourseStudyController
        private set

    override fun onCreate() {
        super.onCreate()
        persistenceStore = EncryptedFilePersistenceStore(this)
        appState = AndroidAppState(
            store = persistenceStore,
            dependencies = LiveAppStateDependencies(),
            appScope = applicationScope,
            initialRestoring = true,
        )
        courseStudyController = CourseStudyController(
            appState = appState,
            scope = applicationScope,
        )
        applicationScope.launch {
            appState.uiState
                .map { it.activePhoneNumber }
                .distinctUntilChanged()
                .collect { phone ->
                    courseStudyController.onAccountChanged(phone)
                }
        }
        applicationScope.launch {
            courseStudyController.uiState
                .map { state ->
                    StudyNotificationSnapshot(
                        isWatching = state.isWatching,
                        scopeLabel = state.watchScopeLabel,
                        activeWorkers = state.activeWorkers.size,
                        completedVideos = state.completedVideosCount,
                        completedDocs = state.completedDocsCount,
                        cooldownActive = state.cooldownRemainingSec > 0,
                    )
                }
                .distinctUntilChanged()
                .collect { snap ->
                    if (snap.isWatching) {
                        val title = snap.scopeLabel.ifBlank { "超星课程任务运行中" }
                        val summary = if (snap.cooldownActive) {
                            "触发服务端冷却等待中 · 已完成视频 ${snap.completedVideos} / 文档 ${snap.completedDocs}"
                        } else {
                            "并行 ${snap.activeWorkers} 路 · 已完成视频 ${snap.completedVideos} / 文档 ${snap.completedDocs}"
                        }
                        CourseStudyForegroundService.startOrUpdate(this@CaochaoxingApp, title, summary)
                    } else {
                        CourseStudyForegroundService.stop(this@CaochaoxingApp)
                    }
                }
        }
        applicationScope.launch {
            appState.loadFromDisk()
        }
    }

    private data class StudyNotificationSnapshot(
        val isWatching: Boolean,
        val scopeLabel: String,
        val activeWorkers: Int,
        val completedVideos: Int,
        val completedDocs: Int,
        val cooldownActive: Boolean,
    )

    companion object {
        fun from(context: Context): CaochaoxingApp =
            context.applicationContext as CaochaoxingApp
    }
}
