// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Pybsama.

import Foundation

public enum ChaoxingDiagnosticLevel: String, Sendable {
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
}

public struct ChaoxingDiagnosticEvent: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let category: String
    public let level: ChaoxingDiagnosticLevel
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: String,
        level: ChaoxingDiagnosticLevel,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.message = message
    }

    public func formatLine() -> String {
        let time = ChaoxingDiagnostics.formatTime(timestamp)
        return "[\(time)] [\(level.rawValue)] [\(category)] \(message)"
    }
}

/// Thread-safe, automatically sanitized in-memory ring buffer capturing network anomalies,
/// auth refreshes, sign outcomes, and study diagnostics for one-tap troubleshooting export.
public final class ChaoxingDiagnostics: @unchecked Sendable {
    public static let shared = ChaoxingDiagnostics()

    private static let maxEvents = 500
    private let lock = NSLock()
    private var buffer: [ChaoxingDiagnosticEvent] = []

    private static let phoneRegex = try! NSRegularExpression(pattern: #"(?<!\d)((?:\+?86[ -]?)?1[3-9]\d)[ -]?\d{4}[ -]?(\d{4})(?!\d)"#)
    private static let secretParamRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:^|(?<=[\s&;,?"'({]))(password|passwd|pwd|uname|cookie|authorization|access_token|_token|dtoken|token|faceEnc|enc|enc2|validate|signCode|vc3|_d|uf|DSSTASH_LOG)\s*([=:])\s*([^&\s;,\]"']+)"#
    )
    private static let jsonSecretRegex = try! NSRegularExpression(
        pattern: #"(?i)"(password|passwd|uname|encryptedPassword|imEncryptedPassword|access_token|_token|dtoken|token|faceEnc|enc|validate)"\s*:\s*"([^"]*)""#
    )
    private static let timeFormatterLock = NSLock()
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private init() {
        buffer.reserveCapacity(Self.maxEvents)
    }

    static func formatTime(_ date: Date) -> String {
        timeFormatterLock.withLock {
            timeFormatter.string(from: date)
        }
    }

    public static func record(
        category: String,
        message: String,
        level: ChaoxingDiagnosticLevel = .info,
        timestamp: Date = Date()
    ) {
        shared.recordEvent(category: category, message: message, level: level, timestamp: timestamp)
    }

    public func recordEvent(
        category: String,
        message: String,
        level: ChaoxingDiagnosticLevel = .info,
        timestamp: Date = Date()
    ) {
        let clean = String(Self.sanitize(message).prefix(400))
        let event = ChaoxingDiagnosticEvent(
            timestamp: timestamp,
            category: category,
            level: level,
            message: clean
        )
        lock.withLock {
            if buffer.count >= Self.maxEvents {
                buffer.removeFirst()
            }
            buffer.append(event)
        }
    }

    public static func snapshot() -> [ChaoxingDiagnosticEvent] {
        shared.lock.withLock { shared.buffer }
    }

    public static func clear() {
        shared.lock.withLock { shared.buffer.removeAll(keepingCapacity: true) }
    }

    public static func sanitize(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        text = jsonSecretRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "\"$1\":\"***\""
        )
        text = secretParamRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1$2***"
        )
        text = phoneRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1****$2"
        )
        return text
    }

    public static func exportReport(
        platform: String,
        appVersion: String = "unknown",
        extraSummary: [String: String] = [:]
    ) -> String {
        let events = snapshot()
        let iso = ISO8601DateFormatter().string(from: Date())
        var lines: [String] = [
            "=== Caochaoxing Sanitized Diagnostics ===",
            "Platform: \(platform)",
            "Version: \(appVersion)",
            "GeneratedAt: \(iso)",
            "Events: \(events.count)"
        ]
        for key in extraSummary.keys.sorted() {
            if let value = extraSummary[key] {
                lines.append("\(key): \(sanitize(value))")
            }
        }
        lines.append("-----------------------------------------")
        if events.isEmpty {
            lines.append("(暂无异常或诊断记录)")
        } else {
            for event in events {
                lines.append(event.formatLine())
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
