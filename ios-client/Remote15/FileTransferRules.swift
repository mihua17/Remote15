import Foundation

/// Pure-Foundation file-transfer validation, filename sanitization, speed calculation,
/// and staging helpers shared by iOS FileTransferManager and standalone Swift unit tests.
///
/// Mirrors Android daemon FileTransferHelper rules so both ends enforce identical path safety:
/// - Rejects path separators (`/`, `\`), traversal (`..`), leading/trailing dots, control/bidi chars,
///   Windows/Android forbidden characters, and UTF-8 byte lengths > 200 bytes (leaves room for
///   `.yueyao-<sha12>-<name>.part` +26B and conflict suffixes ` (9999)` +7B under 255B FUSE/ext4 limit).
enum FileTransferRules {
    static let maxFileNameChars: Int = 200
    static let maxFileNameUtf8Bytes: Int = 200
    static let defaultChunkSize: Int = 131_072 // 128 KB
    static let minChunkSize: Int = 16_384      // 16 KB
    static let maxChunkSize: Int = 262_144     // 256 KB
    static let defaultWindowChunks: Int = 4    // 512 KB bounded in-flight
    static let maxWindowChunks: Int = 8
    static let defaultStalePartMaxAgeSeconds: TimeInterval = 7 * 24 * 60 * 60 // 7 days

    private static let forbiddenChars: Set<Unicode.Scalar> = [
        "/", "\\", ":", "*", "?", "\"", "<", ">", "|"
    ]

    static func clampChunkSize(_ requested: Int) -> Int {
        guard requested > 0 else { return defaultChunkSize }
        return max(minChunkSize, min(maxChunkSize, requested))
    }

    static func clampWindowChunks(_ requested: Int?) -> Int {
        guard let req = requested, req > 0 else { return defaultWindowChunks }
        return max(1, min(maxWindowChunks, req))
    }

    static func isValidSha256Hex(_ hex: String) -> Bool {
        let utf8 = hex.utf8
        guard utf8.count == 64 else { return false }
        for b in utf8 {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLower = (b >= 0x61 && b <= 0x66)
            let isUpper = (b >= 0x41 && b <= 0x46)
            if !(isDigit || isLower || isUpper) {
                return false
            }
        }
        return true
    }

    private static func isUnsafeScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v == 0 || v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
            return true
        }
        if (v >= 0x202A && v <= 0x202E) // BiDi embedding/override
            || (v >= 0x2066 && v <= 0x2069) // BiDi isolate
            || v == 0x200E || v == 0x200F   // LRM / RLM
            || v == 0x2028 || v == 0x2029   // Line/paragraph separator
        {
            return true
        }
        return false
    }

    private static func trimWhitespace(_ s: String) -> String {
        var scalars = Substring.UnicodeScalarView(s.unicodeScalars)
        while let first = scalars.first, first.properties.isWhitespace {
            scalars.removeFirst()
        }
        while let last = scalars.last, last.properties.isWhitespace {
            scalars.removeLast()
        }
        return String(scalars)
    }

    /// Strict validation for an untrusted incoming filename (e.g. from remote `file-offer`).
    /// Returns nil if unsafe.
    static func sanitizeIncomingFileName(_ rawName: String) -> String? {
        let trimmed = trimWhitespace(rawName)
        guard !trimmed.isEmpty,
              trimmed.count <= maxFileNameChars,
              trimmed.utf8.count <= maxFileNameUtf8Bytes else {
            return nil
        }
        if trimmed == "." || trimmed == ".." {
            return nil
        }
        if trimmed.hasPrefix(".") || trimmed.hasSuffix(".") {
            return nil
        }
        if trimmed.contains("..") {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            if isUnsafeScalar(scalar) || forbiddenChars.contains(scalar) {
                return nil
            }
        }
        return trimmed
    }

    /// Normalizes a user-picked iOS filename for uploading to Android `/sdcard/Download/YueYao/`.
    /// Preserves already-valid filenames verbatim; otherwise replaces forbidden characters,
    /// strips unsafe control/bidi chars and leading/trailing dots, and truncates overlong UTF-8
    /// stems while preserving the file extension.
    static func sanitizeOutgoingFileName(_ rawName: String) -> String {
        if let alreadySafe = sanitizeIncomingFileName(rawName) {
            return alreadySafe
        }
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(rawName.unicodeScalars.count)
        for scalar in rawName.unicodeScalars {
            if isUnsafeScalar(scalar) {
                continue
            }
            if forbiddenChars.contains(scalar) {
                scalars.append("_")
            } else {
                scalars.append(scalar)
            }
        }
        var cleaned = trimWhitespace(String(String.UnicodeScalarView(scalars)))
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: ".")
        }
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        while cleaned.hasSuffix(".") {
            cleaned.removeLast()
        }
        cleaned = trimWhitespace(cleaned)
        if cleaned.isEmpty {
            return "file.bin"
        }

        // Fit within both character count and UTF-8 byte budget while preserving extension if possible
        cleaned = truncateToBudget(cleaned, maxChars: maxFileNameChars, maxUtf8Bytes: maxFileNameUtf8Bytes)
        return sanitizeIncomingFileName(cleaned) ?? "file.bin"
    }

    private static func truncateToBudget(_ name: String, maxChars: Int, maxUtf8Bytes: Int) -> String {
        if name.count <= maxChars && name.utf8.count <= maxUtf8Bytes {
            return name
        }
        let dotIdx = name.lastIndex(of: ".")
        let stem: String
        let ext: String
        if let idx = dotIdx, idx > name.startIndex, idx < name.index(before: name.endIndex) {
            let candidateExt = String(name[idx...])
            if candidateExt.utf8.count <= 32 && candidateExt.count <= 16 {
                stem = String(name[..<idx])
                ext = candidateExt
            } else {
                stem = name
                ext = ""
            }
        } else {
            stem = name
            ext = ""
        }

        let allowedStemChars = max(1, maxChars - ext.count)
        let allowedStemBytes = max(1, maxUtf8Bytes - ext.utf8.count)
        var out = ""
        var charCount = 0
        var byteCount = 0
        for ch in stem {
            let chBytes = String(ch).utf8.count
            if charCount + 1 > allowedStemChars || byteCount + chBytes > allowedStemBytes {
                break
            }
            out.append(ch)
            charCount += 1
            byteCount += chBytes
        }
        while out.hasSuffix(".") || out.hasSuffix(" ") {
            out.removeLast()
        }
        if out.isEmpty {
            out = "file"
        }
        return out + ext
    }

    /// Validates incoming download `file-offer` fields. Returns nil if valid, or a protocol detail error string.
    static func validateDownloadOffer(size: Int64, sha256: String, name: String) -> String? {
        if size < 0 || !isValidSha256Hex(sha256) {
            return "invalid-offer"
        }
        if sanitizeIncomingFileName(name) == nil {
            return "invalid-filename"
        }
        return nil
    }

    /// Validates server-returned resume offset in `file-accept`.
    static func validateAcceptOffset(_ offset: Int64, totalSize: Int64) -> Bool {
        return offset >= 0 && offset <= totalSize
    }

    /// Deterministic hidden `.part` staging filename for resumable transfers.
    static func stagingPartFileName(sha256: String, safeName: String) -> String {
        let lower = sha256.lowercased()
        let prefix: String
        if isValidSha256Hex(lower) {
            prefix = String(lower.prefix(12))
        } else {
            prefix = "nosha"
        }
        return ".yueyao-\(prefix)-\(safeName).part"
    }

    /// Computes accurate MB/s transfer speed using only bytes transferred in the current attempt
    /// (excludes already-present `initialOffset` bytes on resumed transfers).
    static func computeSpeedMBps(transferredBytes: Int64, initialOffset: Int64, elapsedSeconds: TimeInterval) -> Double {
        let delta = max(0, transferredBytes - max(0, initialOffset))
        guard delta > 0 else { return 0.0 }
        let safeElapsed = max(0.05, elapsedSeconds)
        return (Double(delta) / (1024.0 * 1024.0)) / safeElapsed
    }

    /// Picks a conflict-free local destination URL (`name.ext`, `name (1).ext`, `name (2).ext`, ...).
    static func uniqueLocalURL(in dir: URL, preferredName: String, fileManager: FileManager = .default) -> URL {
        let safeName = sanitizeIncomingFileName(preferredName) ?? sanitizeOutgoingFileName(preferredName)
        let base = dir.appendingPathComponent(safeName)
        if !fileManager.fileExists(atPath: base.path) {
            return base
        }
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        for n in 1...999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return dir.appendingPathComponent("\(UUID().uuidString)-\(safeName)")
    }

    /// Lazily prunes abandoned `.yueyao-*.part` staging files older than `maxAgeSeconds`.
    @discardableResult
    static func pruneStalePartFiles(
        in dir: URL,
        maxAgeSeconds: TimeInterval = defaultStalePartMaxAgeSeconds,
        keepFileName: String? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> Int {
        guard maxAgeSeconds > 0,
              let entries = try? fileManager.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                  options: []
              ) else {
            return 0
        }
        let cutoff = now.addingTimeInterval(-maxAgeSeconds)
        var deleted = 0
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix(".yueyao-"), name.hasSuffix(".part") else { continue }
            if let keep = keepFileName, keep == name { continue }
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date else { continue }
            if mtime < cutoff {
                if (try? fileManager.removeItem(at: url)) != nil {
                    deleted += 1
                }
            }
        }
        return deleted
    }

    static func localizedDetail(_ detail: String?) -> String {
        let raw = detail ?? ""
        switch raw {
        case "device-locked": return "手机当前处于锁屏状态，请先解锁后再访问文件"
        case "storage-unavailable": return "手机存储目录暂不可用（请确认手机已解锁）"
        case "invalid-filename": return "文件名包含非法字符或超过长度限制"
        case "invalid-offer": return "文件传输元数据无效"
        case "invalid-path": return "目标路径校验失败"
        case "invalid-offset", "offset-mismatch": return "文件分片偏移异常，已中止"
        case "invalid-chunk": return "收到无效空分片，已中止"
        case "insufficient-space": return "手机存储空间不足"
        case "file-not-found": return "手机端未找到该文件"
        case "file-changed": return "文件在传输期间发生变化，请重试"
        case "sha256-mismatch": return "SHA-256 校验不一致"
        case "ack-timeout": return "传输确认超时，请检查网络后重试"
        case "rename-failed", "save-failed": return "保存文件失败"
        case "read-error": return "读取本地文件失败"
        case "disk-write-error": return "写入本地暂存文件失败"
        case "seek-failed": return "断点续传定位失败"
        case "user-cancelled", "client-cancelled": return "已取消"
        case "": return "未知原因"
        default: return raw
        }
    }
}
