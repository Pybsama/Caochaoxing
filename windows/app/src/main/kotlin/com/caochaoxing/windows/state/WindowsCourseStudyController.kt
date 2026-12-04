// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.windows.state

import androidx.compose.runtime.Immutable
import androidx.compose.runtime.Stable
import com.caochaoxing.core.model.ChaoxingChapterAttachment
import com.caochaoxing.core.model.ChaoxingChapterContent
import com.caochaoxing.core.model.ChaoxingChapterNode
import com.caochaoxing.core.model.ChaoxingCourse
import com.caochaoxing.core.model.ChaoxingCourseChaptersResult
import com.caochaoxing.core.model.ChaoxingLiveTask
import com.caochaoxing.core.model.ChaoxingVideoTask
import com.caochaoxing.core.network.ChaoxingHttpClient
import com.caochaoxing.core.study.ChaoxingStudyDependencies
import com.caochaoxing.core.study.ChaoxingStudyEngine
import com.caochaoxing.core.study.ChaoxingStudyLogEntry
import com.caochaoxing.core.study.ChaoxingStudyState
import com.caochaoxing.core.study.ChaoxingStudyWorker
import com.caochaoxing.core.study.LiveChaoxingStudyDependencies
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

typealias WindowsCourseStudyDependencies = ChaoxingStudyDependencies
typealias LiveWindowsCourseStudyDependencies = LiveChaoxingStudyDependencies

@Immutable
data class StudyLogEntry(
    val id: Long,
    val timeText: String,
    val message: String,
    val isError: Boolean = false,
)

@Immutable
data class DesktopWatchWorker(
    val taskId: String,
    val courseKey: String,
    val courseName: String,
    val chapterKey: String,
    val chapterTitle: String,
    val videoName: String,
    val duration: Int,
    val confirmedSeconds: Int,
    val displaySeconds: Int,
    val speedMultiplier: Double,
    val requiresFaceCapture: Boolean,
    val nextReportCountdownSec: Int,
    val statusText: String,
    val isSkipping: Boolean = false,
    val isLiveReplay: Boolean = false,
    val webPageUrl: String? = null,
    val playUrl: String? = null,
) {
    val progressFraction: Float
        get() = if (duration <= 0) 0f else (displaySeconds.toFloat() / duration.toFloat()).coerceIn(0f, 1f)
}

@Immutable
data class WindowsCourseStudyUiState(
    val activeAccountPhone: String? = null,
    val selectedCourseId: String? = null,
    val selectedChapterKey: String? = null,
    val chaptersByCourse: Map<String, ChaoxingCourseChaptersResult> = emptyMap(),
    val loadingChapterCourseIds: Set<String> = emptySet(),
    val chapterErrorsByCourse: Map<String, String> = emptyMap(),
    val contentByChapterKey: Map<String, ChaoxingChapterContent> = emptyMap(),
    val loadingChapterKeys: Set<String> = emptySet(),
    val completingDocumentIds: Set<String> = emptySet(),
    val onlyPendingChapters: Boolean = false,
    val maxConcurrentWatches: Int = 3,
    val watchAllCoursesAutomatically: Boolean = false,
    val autoCompleteDocuments: Boolean = true,
    val isWatching: Boolean = false,
    val watchScopeLabel: String = "",
    val scanProgress: String = "",
    val cooldownRemainingSec: Int = 0,
    val queueCount: Int = 0,
    val completedVideosCount: Int = 0,
    val completedDocsCount: Int = 0,
    val skippedCount: Int = 0,
    val totalDiscoveredCount: Int = 0,
    val activeWorkers: List<DesktopWatchWorker> = emptyList(),
    val logs: List<StudyLogEntry> = emptyList(),
)

/**
 * Thin Compose Desktop facade delegating all course study execution to `:core`'s [ChaoxingStudyEngine].
 */
@Stable
class WindowsCourseStudyController(
    clientProvider: () -> ChaoxingHttpClient?,
    scope: CoroutineScope,
    dependencies: WindowsCourseStudyDependencies = LiveWindowsCourseStudyDependencies(),
    onWatchingStateChanged: (Boolean) -> Unit = {},
) {
    constructor(
        appState: WindowsAppState,
        scope: CoroutineScope,
        dependencies: WindowsCourseStudyDependencies = LiveWindowsCourseStudyDependencies(),
        onWatchingStateChanged: (Boolean) -> Unit = {},
    ) : this(
        clientProvider = { appState.activeClient },
        scope = scope,
        dependencies = dependencies,
        onWatchingStateChanged = onWatchingStateChanged,
    )

    private val _uiState = MutableStateFlow(WindowsCourseStudyUiState())
    val uiState: StateFlow<WindowsCourseStudyUiState> = _uiState.asStateFlow()

    private val engine = ChaoxingStudyEngine(
        clientProvider = clientProvider,
        scope = scope,
        dependencies = dependencies,
        maxConcurrencyCap = 5,
        onWatchingStateChanged = onWatchingStateChanged,
        onStateUpdated = { next -> _uiState.value = next.toWindowsUiState() },
    )

    fun onAccountChanged(phoneNumber: String?) = engine.onAccountChanged(phoneNumber)
    fun selectCourse(course: ChaoxingCourse) = engine.selectCourse(course)
    fun selectChapter(course: ChaoxingCourse, chapter: ChaoxingChapterNode) = engine.selectChapter(course, chapter)
    fun setOnlyPendingChapters(enabled: Boolean) = engine.setOnlyPendingChapters(enabled)
    fun setMaxConcurrentWatches(count: Int) = engine.setMaxConcurrentWatches(count)
    fun setWatchAllCoursesAutomatically(enabled: Boolean) = engine.setWatchAllCoursesAutomatically(enabled)
    fun setAutoCompleteDocuments(enabled: Boolean) = engine.setAutoCompleteDocuments(enabled)
    fun clearLogs() = engine.clearLogs()

    fun loadChapters(course: ChaoxingCourse, forceRefresh: Boolean = false) =
        engine.loadChapters(course, forceRefresh)

    fun loadChapterContent(
        course: ChaoxingCourse,
        chapter: ChaoxingChapterNode,
        forceRefresh: Boolean = false,
    ) = engine.loadChapterContent(course, chapter, forceRefresh)

    fun completeDocument(
        courseKey: String,
        chapter: ChaoxingChapterNode,
        attachment: ChaoxingChapterAttachment,
    ) = engine.completeDocument(courseKey, chapter, attachment)

    fun startSingleVideoWatch(course: ChaoxingCourse, chapter: ChaoxingChapterNode, video: ChaoxingVideoTask) =
        engine.startSingleVideoWatch(course, chapter, video)

    fun startSingleLiveWatch(course: ChaoxingCourse, chapter: ChaoxingChapterNode, live: ChaoxingLiveTask) =
        engine.startSingleLiveWatch(course, chapter, live)

    fun startWatch(primaryCourse: ChaoxingCourse, allCourses: List<ChaoxingCourse>) =
        engine.startWatch(primaryCourse, allCourses)

    fun skipWorker(taskId: String) = engine.skipWorker(taskId)
    fun stopWatch(logStopped: Boolean = true) = engine.stopWatch(logStopped)

    companion object {
        fun chapterKey(chapter: ChaoxingChapterNode): String = ChaoxingStudyEngine.chapterKey(chapter)
        fun formatTime(totalSec: Int): String = ChaoxingStudyEngine.formatTime(totalSec)
        fun formatRate(rate: Double): String = ChaoxingStudyEngine.formatRate(rate)
    }
}

private fun ChaoxingStudyState.toWindowsUiState(): WindowsCourseStudyUiState = WindowsCourseStudyUiState(
    activeAccountPhone = activeAccountPhone,
    selectedCourseId = selectedCourseId,
    selectedChapterKey = selectedChapterKey,
    chaptersByCourse = chaptersByCourse,
    loadingChapterCourseIds = loadingChapterCourseIds,
    chapterErrorsByCourse = chapterErrorsByCourse,
    contentByChapterKey = contentByChapterKey,
    loadingChapterKeys = loadingChapterKeys,
    completingDocumentIds = completingDocumentIds,
    onlyPendingChapters = onlyPendingChapters,
    maxConcurrentWatches = maxConcurrentWatches,
    watchAllCoursesAutomatically = watchAllCoursesAutomatically,
    autoCompleteDocuments = autoCompleteDocuments,
    isWatching = isWatching,
    watchScopeLabel = watchScopeLabel,
    scanProgress = scanProgress,
    cooldownRemainingSec = cooldownRemainingSec,
    queueCount = queueCount,
    completedVideosCount = completedVideosCount,
    completedDocsCount = completedDocsCount,
    skippedCount = skippedCount,
    totalDiscoveredCount = totalDiscoveredCount,
    activeWorkers = activeWorkers.map(ChaoxingStudyWorker::toDesktopWorker),
    logs = logs.map(ChaoxingStudyLogEntry::toWindowsLog),
)

private fun ChaoxingStudyWorker.toDesktopWorker(): DesktopWatchWorker = DesktopWatchWorker(
    taskId = taskId,
    courseKey = courseKey,
    courseName = courseName,
    chapterKey = chapterKey,
    chapterTitle = chapterTitle,
    videoName = videoName,
    duration = duration,
    confirmedSeconds = confirmedSeconds,
    displaySeconds = displaySeconds,
    speedMultiplier = speedMultiplier,
    requiresFaceCapture = requiresFaceCapture,
    nextReportCountdownSec = nextReportCountdownSec,
    statusText = statusText,
    isSkipping = isSkipping,
    isLiveReplay = isLiveReplay,
    webPageUrl = webPageUrl,
    playUrl = playUrl,
)

private fun ChaoxingStudyLogEntry.toWindowsLog(): StudyLogEntry = StudyLogEntry(
    id = id,
    timeText = timeText,
    message = message,
    isError = isError,
)
