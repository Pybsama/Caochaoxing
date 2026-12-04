// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

package com.caochaoxing.core.util

import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

enum class DiagnosticLevel(val label: String) {
    INFO("INFO"),
    WARN("WARN"),
    ERROR("ERROR"),
}

data class DiagnosticEvent(
    val timestampMs: Long,
    val category: String,
    val level: DiagnosticLevel,
    val message: String,
) {
    fun formatLine(): String {
        val time = TIME_FORMATTER.format(Instant.ofEpochMilli(timestampMs).atZone(ZoneId.systemDefault()))
        return "[$time] [${level.label}] [$category] $message"
    }

    companion object {
        private val TIME_FORMATTER: DateTimeFormatter =
            DateTimeFormatter.ofPattern("HH:mm:ss.SSS", Locale.ROOT)
    }
}

/**
 * Thread-safe, automatically sanitized in-memory ring buffer capturing network anomalies,
 * auth refreshes, sign outcomes, and study diagnostics for one-tap troubleshooting export.
 */
object ChaoxingDiagnostics {
    private const val MAX_EVENTS = 500
    private val lock = Any()
    private val buffer = ArrayDeque<DiagnosticEvent>(MAX_EVENTS)

    private val PHONE_REGEX = Regex("""(?<!\d)((?:\+?86[ -]?)?1[3-9]\d)[ -]?\d{4}[ -]?(\d{4})(?!\d)""")
    private val SECRET_PARAM_REGEX = Regex(
        """(?i)(?:^|(?<=[\s&;,?"'({]))(password|passwd|pwd|uname|cookie|authorization|access_token|_token|dtoken|token|faceEnc|enc|enc2|validate|signCode|vc3|_d|uf|DSSTASH_LOG)\s*([=:])\s*([^&\s;,\]"']+)""",
    )
    private val JSON_SECRET_REGEX = Regex(
        """(?i)"(password|passwd|uname|encryptedPassword|imEncryptedPassword|access_token|_token|dtoken|token|faceEnc|enc|validate)"\s*:\s*"([^"]*)"""",
    )

    fun record(
        category: String,
        message: String,
        level: DiagnosticLevel = DiagnosticLevel.INFO,
        timestampMs: Long = System.currentTimeMillis(),
    ) {
        val clean = sanitize(message).take(400)
        synchronized(lock) {
            if (buffer.size >= MAX_EVENTS) {
                buffer.removeFirst()
            }
            buffer.addLast(
                DiagnosticEvent(
                    timestampMs = timestampMs,
                    category = category,
                    level = level,
                    message = clean,
                ),
            )
        }
    }

    fun snapshot(): List<DiagnosticEvent> = synchronized(lock) { buffer.toList() }

    fun clear() {
        synchronized(lock) {
            buffer.clear()
        }
    }

    fun sanitize(raw: String): String {
        var text = raw.replace('\r', ' ').replace('\n', ' ')
        text = JSON_SECRET_REGEX.replace(text) { m ->
            """"${m.groupValues[1]}":"***""""
        }
        text = SECRET_PARAM_REGEX.replace(text) { m ->
            "${m.groupValues[1]}${m.groupValues[2]}***"
        }
        text = PHONE_REGEX.replace(text) { m ->
            "${m.groupValues[1]}****${m.groupValues[2]}"
        }
        return text
    }

    fun exportReport(
        platform: String,
        appVersion: String = "unknown",
        extraSummary: Map<String, String> = emptyMap(),
    ): String {
        val events = snapshot()
        return buildString {
            appendLine("=== Caochaoxing Sanitized Diagnostics ===")
            appendLine("Platform: $platform")
            appendLine("Version: $appVersion")
            appendLine("GeneratedAt: ${Instant.now()}")
            appendLine("Events: ${events.size}")
            for ((k, v) in extraSummary) {
                appendLine("$k: ${sanitize(v)}")
            }
            appendLine("-----------------------------------------")
            if (events.isEmpty()) {
                appendLine("(暂无异常或诊断记录)")
            } else {
                for (event in events) {
                    appendLine(event.formatLine())
                }
            }
        }
    }
}
