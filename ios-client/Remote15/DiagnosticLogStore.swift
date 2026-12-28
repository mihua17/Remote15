import Foundation
#if canImport(Combine)
import Combine
#endif

/// Single timestamped diagnostic log entry. Token is NEVER recorded.
struct DiagnosticLogEntry: Codable, Identifiable, Equatable {
    enum Category: String, Codable, CaseIterable, Identifiable {
        case detect = "DETECT"
        case session = "SESSION"
        case settings = "SETTINGS"
        case rtt = "RTT"
        case screenOff = "SCREEN_OFF"
        case error = "ERROR"

        var id: String { rawValue }

        var displayTitle: String {
            switch self {
            case .detect: return "链路判定"
            case .session: return "连接会话"
            case .settings: return "画质音频"
            case .rtt: return "延迟 RTT"
            case .screenOff: return "伪熄屏"
            case .error: return "异常"
            }
        }
    }

    let id: UUID
    let timestamp: Date
    let category: Category
    let message: String

    init(id: UUID = UUID(), timestamp: Date = Date(), category: Category, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.message = message
    }

    func formattedLine(formatter: DateFormatter) -> String {
        "[\(formatter.string(from: timestamp))] [\(category.rawValue)] \(message)"
    }
}

/// Persistent ring-buffer diagnostic log store (keeps last ~500 entries across launches).
/// Never logs or persists the pairing token; applies in-memory defense-in-depth scrubbing
/// if a registered sensitive token string ever appears in any diagnostic message.
#if canImport(Combine)
final class DiagnosticLogStore: ObservableObject {
    @Published private(set) var entries: [DiagnosticLogEntry] = []
    private let queue = DispatchQueue(label: "com.dandan.remote15.diaglog")
    private let storageURL: URL
    private let maxEntries: Int
    private var sensitiveTokens: [String] = []
    private var entriesBacking: [DiagnosticLogEntry] = []

    static let defaultMaxEntries = 500
    static let shared = DiagnosticLogStore()

    init(storageURL: URL? = nil, maxEntries: Int = defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
        self.storageURL = storageURL ?? Self.defaultStorageURL()
        let loaded = Self.loadEntries(from: self.storageURL, limit: self.maxEntries)
        self.entriesBacking = loaded
        self.entries = loaded
    }

    /// Registers a secret token ONLY in memory so any accidental inclusion is redacted to [REDACTED].
    func registerSensitiveToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return }
        queue.sync {
            if !sensitiveTokens.contains(trimmed) {
                sensitiveTokens.append(trimmed)
                if sensitiveTokens.count > 8 {
                    sensitiveTokens.removeFirst()
                }
            }
        }
    }

    func log(_ category: DiagnosticLogEntry.Category, _ message: String, timestamp: Date = Date()) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let sanitized = self.scrubSensitive(message)
            let entry = DiagnosticLogEntry(timestamp: timestamp, category: category, message: sanitized)
            self.entriesBacking.append(entry)
            if self.entriesBacking.count > self.maxEntries {
                self.entriesBacking.removeFirst(self.entriesBacking.count - self.maxEntries)
            }
            let snapshot = self.entriesBacking
            Self.saveEntries(snapshot, to: self.storageURL)
            DispatchQueue.main.async {
                self.entries = snapshot
            }
        }
    }

    /// Synchronous append variant for deterministic unit testing.
    func logSync(_ category: DiagnosticLogEntry.Category, _ message: String, timestamp: Date = Date()) {
        let snapshot: [DiagnosticLogEntry] = queue.sync {
            let sanitized = scrubSensitive(message)
            let entry = DiagnosticLogEntry(timestamp: timestamp, category: category, message: sanitized)
            entriesBacking.append(entry)
            if entriesBacking.count > maxEntries {
                entriesBacking.removeFirst(entriesBacking.count - maxEntries)
            }
            Self.saveEntries(entriesBacking, to: storageURL)
            return entriesBacking
        }
        if Thread.isMainThread {
            entries = snapshot
        } else {
            DispatchQueue.main.sync {
                entries = snapshot
            }
        }
    }

    func clear() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.entriesBacking.removeAll()
            Self.saveEntries([], to: self.storageURL)
            DispatchQueue.main.async {
                self.entries = []
            }
        }
    }

    func exportPlainText(
        appVersion: String = "1.0.1",
        liveWifi: LocalIPv4Interface? = nil,
        lastDialedHost: String? = nil,
        lastDaemonLanIps: [String]? = nil,
        lastVerdict: String? = nil
    ) -> String {
        let snapshot: [DiagnosticLogEntry] = queue.sync { entriesBacking }
        let fmt = Self.makeTimestampFormatter()
        var lines: [String] = []
        lines.append("=== 月遥 YueYao 诊断日志 ===")
        lines.append("exportedAt: \(fmt.string(from: Date()))")
        lines.append("appVersion: \(appVersion)")
        lines.append("entries: \(snapshot.count) / \(maxEntries)")
        lines.append("liveEn0: \(liveWifi?.displayText ?? "none")")
        if let host = lastDialedHost, !host.isEmpty {
            lines.append("lastDialedHost: \(host)")
        }
        if let ips = lastDaemonLanIps {
            lines.append("lastDaemonLanIps: \(ips.isEmpty ? "[]" : ips.joined(separator: ", "))")
        }
        if let verdict = lastVerdict, !verdict.isEmpty {
            lines.append("lastVerdict: \(verdict)")
        }
        lines.append("note: pairing token is never recorded")
        lines.append("---")
        for entry in snapshot {
            lines.append(entry.formattedLine(formatter: fmt))
        }
        return lines.joined(separator: "\n")
    }

    private func scrubSensitive(_ input: String) -> String {
        var result = input
        for secret in sensitiveTokens where !secret.isEmpty {
            let parts = result.components(separatedBy: secret)
            if parts.count > 1 {
                result = parts.joined(separator: "[REDACTED]")
            }
        }
        return result
    }

    static func makeTimestampFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }

    private static func defaultStorageURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("YueYao", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("diagnostic_log.json")
    }

    private static func loadEntries(from url: URL, limit: Int) -> [DiagnosticLogEntry] {
        guard let data = try? Data(contentsOf: url) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let decoded = try? decoder.decode([DiagnosticLogEntry].self, from: data) else {
            return []
        }
        if decoded.count > limit {
            return Array(decoded.suffix(limit))
        }
        return decoded
    }

    private static func saveEntries(_ entries: [DiagnosticLogEntry], to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(entries) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
#else
/// Non-Combine fallback so Swift unit tests on Linux/Windows can test exact same persistence,
/// 500-entry ring buffer, token scrubbing, and plain-text export logic.
final class DiagnosticLogStore {
    private(set) var entries: [DiagnosticLogEntry] = []
    private let queue = DispatchQueue(label: "com.dandan.remote15.diaglog")
    private let storageURL: URL
    private let maxEntries: Int
    private var sensitiveTokens: [String] = []

    static let defaultMaxEntries = 500
    static let shared = DiagnosticLogStore()

    init(storageURL: URL? = nil, maxEntries: Int = defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
        self.storageURL = storageURL ?? Self.defaultStorageURL()
        self.entries = Self.loadEntries(from: self.storageURL, limit: self.maxEntries)
    }

    func registerSensitiveToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return }
        queue.sync {
            if !sensitiveTokens.contains(trimmed) {
                sensitiveTokens.append(trimmed)
                if sensitiveTokens.count > 8 {
                    sensitiveTokens.removeFirst()
                }
            }
        }
    }

    func log(_ category: DiagnosticLogEntry.Category, _ message: String, timestamp: Date = Date()) {
        logSync(category, message, timestamp: timestamp)
    }

    func logSync(_ category: DiagnosticLogEntry.Category, _ message: String, timestamp: Date = Date()) {
        queue.sync {
            let sanitized = scrubSensitive(message)
            let entry = DiagnosticLogEntry(timestamp: timestamp, category: category, message: sanitized)
            entries.append(entry)
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
            Self.saveEntries(entries, to: storageURL)
        }
    }

    func clear() {
        queue.sync {
            entries.removeAll()
            Self.saveEntries([], to: storageURL)
        }
    }

    func exportPlainText(
        appVersion: String = "1.0.1",
        liveWifi: LocalIPv4Interface? = nil,
        lastDialedHost: String? = nil,
        lastDaemonLanIps: [String]? = nil,
        lastVerdict: String? = nil
    ) -> String {
        let snapshot: [DiagnosticLogEntry] = queue.sync { entries }
        let fmt = Self.makeTimestampFormatter()
        var lines: [String] = []
        lines.append("=== 月遥 YueYao 诊断日志 ===")
        lines.append("exportedAt: \(fmt.string(from: Date()))")
        lines.append("appVersion: \(appVersion)")
        lines.append("entries: \(snapshot.count) / \(maxEntries)")
        lines.append("liveEn0: \(liveWifi?.displayText ?? "none")")
        if let host = lastDialedHost, !host.isEmpty {
            lines.append("lastDialedHost: \(host)")
        }
        if let ips = lastDaemonLanIps {
            lines.append("lastDaemonLanIps: \(ips.isEmpty ? "[]" : ips.joined(separator: ", "))")
        }
        if let verdict = lastVerdict, !verdict.isEmpty {
            lines.append("lastVerdict: \(verdict)")
        }
        lines.append("note: pairing token is never recorded")
        lines.append("---")
        for entry in snapshot {
            lines.append(entry.formattedLine(formatter: fmt))
        }
        return lines.joined(separator: "\n")
    }

    private func scrubSensitive(_ input: String) -> String {
        var result = input
        for secret in sensitiveTokens where !secret.isEmpty {
            let parts = result.components(separatedBy: secret)
            if parts.count > 1 {
                result = parts.joined(separator: "[REDACTED]")
            }
        }
        return result
    }

    static func makeTimestampFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }

    private static func defaultStorageURL() -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("YueYao", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("diagnostic_log.json")
    }

    private static func loadEntries(from url: URL, limit: Int) -> [DiagnosticLogEntry] {
        guard let data = try? Data(contentsOf: url) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        guard let decoded = try? decoder.decode([DiagnosticLogEntry].self, from: data) else {
            return []
        }
        if decoded.count > limit {
            return Array(decoded.suffix(limit))
        }
        return decoded
    }

    private static func saveEntries(_ entries: [DiagnosticLogEntry], to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(entries) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
#endif
