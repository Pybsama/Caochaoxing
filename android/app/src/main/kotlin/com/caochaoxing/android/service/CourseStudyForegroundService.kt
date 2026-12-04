// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.android.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.caochaoxing.android.CaochaoxingApp
import com.caochaoxing.android.MainActivity
import com.caochaoxing.android.R
import com.caochaoxing.core.util.ChaoxingDiagnostics
import com.caochaoxing.core.util.DiagnosticLevel

/**
 * Foreground service keeping Android course-study heartbeat coroutines alive with a
 * [PowerManager.PARTIAL_WAKE_LOCK] while the screen is off or the user switches apps.
 */
class CourseStudyForegroundService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP_STUDY -> {
                runCatching {
                    CaochaoxingApp.from(this).courseStudyController.stopWatch(logStopped = true)
                }
                releaseWakeLock()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
        }

        ensureNotificationChannel()
        acquireWakeLock()

        val title = intent?.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() }
            ?: "超星课程任务运行中"
        val content = intent?.getStringExtra(EXTRA_CONTENT)?.takeIf { it.isNotBlank() }
            ?: "正在保持后台心跳同步，切后台或息屏也不会中断"
        val notification = buildNotification(title = title, content = content)

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (t: Throwable) {
            ChaoxingDiagnostics.record(
                category = "STUDY",
                message = "启动前台挂机通知失败（降级为前台运行）: ${t.message ?: t.javaClass.simpleName}",
                level = DiagnosticLevel.WARN,
            )
            releaseWakeLock()
            stopSelf()
            return START_NOT_STICKY
        }

        return START_NOT_STICKY
    }

    override fun onDestroy() {
        releaseWakeLock()
        super.onDestroy()
    }

    private fun acquireWakeLock() {
        try {
            val existing = wakeLock
            if (existing != null && existing.isHeld) return
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
            val lock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG).apply {
                setReferenceCounted(false)
                acquire(MAX_WAKE_LOCK_MS)
            }
            wakeLock = lock
        } catch (_: Throwable) {
            // Best-effort wake lock; service remains alive via startForeground.
        }
    }

    private fun releaseWakeLock() {
        try {
            wakeLock?.let { lock ->
                if (lock.isHeld) lock.release()
            }
        } catch (_: Throwable) {
            // Ignore duplicate release.
        } finally {
            wakeLock = null
        }
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "课程学习后台保活",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "在锁屏或切换应用时维持超星课程视频/直播回放心跳同步"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(title: String, content: String): Notification {
        val openAppIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPendingIntent = PendingIntent.getActivity(
            this,
            0,
            openAppIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stopIntent = Intent(this, CourseStudyForegroundService::class.java).apply {
            action = ACTION_STOP_STUDY
        }
        val stopPendingIntent = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(content)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setContentIntent(contentPendingIntent)
            .addAction(0, "停止任务", stopPendingIntent)
            .build()
    }

    companion object {
        private const val CHANNEL_ID = "caochaoxing_course_study"
        private const val NOTIFICATION_ID = 4201
        private const val WAKE_LOCK_TAG = "caochaoxing:course_study_wakelock"
        private const val MAX_WAKE_LOCK_MS = 6L * 60L * 60L * 1000L // 6 hours safety cap
        private const val ACTION_STOP_STUDY = "com.caochaoxing.android.action.STOP_STUDY"
        private const val EXTRA_TITLE = "extra_title"
        private const val EXTRA_CONTENT = "extra_content"

        fun startOrUpdate(context: Context, title: String, content: String) {
            val intent = Intent(context, CourseStudyForegroundService::class.java).apply {
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_CONTENT, content)
            }
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (t: Throwable) {
                ChaoxingDiagnostics.record(
                    category = "STUDY",
                    message = "无法调度前台挂机服务: ${t.message ?: t.javaClass.simpleName}",
                    level = DiagnosticLevel.WARN,
                )
            }
        }

        fun stop(context: Context) {
            runCatching {
                context.stopService(Intent(context, CourseStudyForegroundService::class.java))
            }
        }
    }
}
