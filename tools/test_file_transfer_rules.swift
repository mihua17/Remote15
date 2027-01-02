import Foundation

/// Standalone Swift unit test suite for YueYao file-transfer hardening rules (`FileTransferRules.swift`):
/// - Strict incoming filename sanitization (traversal, separators, hidden dotfiles, trailing dots,
///   control & Unicode BiDi override chars, UTF-8 byte budget for Android FUSE 255B limit)
/// - Outgoing filename normalization (preserves valid names, sanitizes forbidden chars, truncates long CJK stems preserving ext)
/// - SHA-256 hex validation, download offer & accept offset validation
/// - Accurate MB/s speed math excluding resumed initialOffset bytes
/// - Conflict-free local download URL resolution & stale `.yueyao-*.part` pruning
/// - Localized error detail mapping (including device-locked, insufficient-space, file-changed, ack-timeout)
///
/// Compile & run from repository root:
///   swiftc ios-client/Remote15/FileTransferRules.swift tools/test_file_transfer_rules.swift -o build/test_file_transfer_rules
///   ./build/test_file_transfer_rules
@main
struct TestFileTransferRules {
    static var passed = 0
    static var failed = 0

    static func expect<T: Equatable>(_ actual: T, _ expected: T, _ label: String, line: Int = #line) {
        if actual == expected {
            passed += 1
            print("  PASS: \(label)")
        } else {
            failed += 1
            print("  FAIL (line \(line)): \(label) -> got \(actual), expected \(expected)")
        }
    }

    static func expectTrue(_ condition: Bool, _ label: String, line: Int = #line) {
        expect(condition, true, label, line: line)
    }

    static func expectNear(_ actual: Double, _ expected: Double, tol: Double = 0.05, _ label: String, line: Int = #line) {
        if abs(actual - expected) <= tol {
            passed += 1
            print("  PASS: \(label)")
        } else {
            failed += 1
            print("  FAIL (line \(line)): \(label) -> got \(actual), expected \(expected) (±\(tol))")
        }
    }

    static func main() {
        print("=== YueYao File Transfer Rules Unit Tests ===")

        let validSha = String(repeating: "a1b2c3d4", count: 8)

        // 1. Incoming filename sanitization
        expect(FileTransferRules.sanitizeIncomingFileName("photo_01.jpg"), "photo_01.jpg", "normal ASCII filename accepted")
        expect(FileTransferRules.sanitizeIncomingFileName("中文报告 (2027).pdf"), "中文报告 (2027).pdf", "UTF-8 filename accepted")
        expect(FileTransferRules.sanitizeIncomingFileName("../escape.txt"), nil, "traversal '..' rejected")
        expect(FileTransferRules.sanitizeIncomingFileName("dir/file.txt"), nil, "forward slash rejected")
        expect(FileTransferRules.sanitizeIncomingFileName("dir\\file.txt"), nil, "backslash rejected")
        expect(FileTransferRules.sanitizeIncomingFileName(".hidden"), nil, "leading dot rejected")
        expect(FileTransferRules.sanitizeIncomingFileName("trailing."), nil, "trailing dot rejected")
        expect(FileTransferRules.sanitizeIncomingFileName("bad\0null.bin"), nil, "NUL byte rejected")
        expect(FileTransferRules.sanitizeIncomingFileName("bad:colon.txt"), nil, "colon rejected")
        expect(FileTransferRules.sanitizeIncomingFileName("spoof\u{202E}txt.exe"), nil, "BiDi override char rejected")
        expect(FileTransferRules.sanitizeIncomingFileName(""), nil, "empty string rejected")

        let overlongCjk = String(repeating: "月", count: 70) + ".mp4" // 214 UTF-8 bytes > 200B
        expect(FileTransferRules.sanitizeIncomingFileName(overlongCjk), nil, "overlong CJK filename (>200 UTF-8 bytes) rejected")

        // 2. Outgoing filename normalization
        expect(FileTransferRules.sanitizeOutgoingFileName("正常文件_1.png"), "正常文件_1.png", "valid outgoing filename unchanged")
        expect(FileTransferRules.sanitizeOutgoingFileName("photo 12:30?.jpg"), "photo 12_30_.jpg", "forbidden chars normalized to underscores")
        expect(FileTransferRules.sanitizeOutgoingFileName("...secret..file..."), "secret.file", "leading/trailing/double dots cleaned")
        expect(FileTransferRules.sanitizeOutgoingFileName("..."), "file.bin", "all-dots fallback to file.bin")

        let truncatedCjk = FileTransferRules.sanitizeOutgoingFileName(overlongCjk)
        expectTrue(truncatedCjk.hasSuffix(".mp4"), "overlong CJK outgoing name preserves .mp4 extension")
        expectTrue(truncatedCjk.utf8.count <= FileTransferRules.maxFileNameUtf8Bytes, "overlong CJK outgoing name fits UTF-8 byte budget")
        expectTrue(FileTransferRules.sanitizeIncomingFileName(truncatedCjk) == truncatedCjk, "normalized outgoing name passes strict incoming check")

        // 3. SHA-256, offer, accept offset & clamping
        expectTrue(FileTransferRules.isValidSha256Hex(validSha), "valid 64-hex SHA-256 accepted")
        expectTrue(FileTransferRules.isValidSha256Hex(validSha.uppercased()), "uppercase 64-hex SHA-256 accepted")
        expect(FileTransferRules.isValidSha256Hex("abc123"), false, "short SHA-256 rejected")
        expect(FileTransferRules.isValidSha256Hex(String(repeating: "g", count: 64)), false, "non-hex SHA-256 rejected")

        expect(FileTransferRules.validateDownloadOffer(size: 1024, sha256: validSha, name: "ok.bin"), nil, "valid download offer passes")
        expect(FileTransferRules.validateDownloadOffer(size: -1, sha256: validSha, name: "ok.bin"), "invalid-offer", "negative size rejected")
        expect(FileTransferRules.validateDownloadOffer(size: 1024, sha256: "bad", name: "ok.bin"), "invalid-offer", "invalid sha256 rejected")
        expect(FileTransferRules.validateDownloadOffer(size: 1024, sha256: validSha, name: "../x"), "invalid-filename", "unsafe offer filename rejected")

        expect(FileTransferRules.validateAcceptOffset(0, totalSize: 100), true, "offset=0 valid")
        expect(FileTransferRules.validateAcceptOffset(100, totalSize: 100), true, "offset=totalSize valid (complete .part)")
        expect(FileTransferRules.validateAcceptOffset(-1, totalSize: 100), false, "negative offset rejected")
        expect(FileTransferRules.validateAcceptOffset(101, totalSize: 100), false, "offset > totalSize rejected")

        expect(FileTransferRules.clampChunkSize(0), FileTransferRules.defaultChunkSize, "chunkSize=0 defaults to 128KB")
        expect(FileTransferRules.clampChunkSize(1024), FileTransferRules.minChunkSize, "small chunkSize clamped to 16KB")
        expect(FileTransferRules.clampChunkSize(999_999), FileTransferRules.maxChunkSize, "huge chunkSize clamped to 256KB")

        // 4. Resume-accurate speed math
        let resumedSpeed = FileTransferRules.computeSpeedMBps(
            transferredBytes: 100 * 1024 * 1024,
            initialOffset: 90 * 1024 * 1024,
            elapsedSeconds: 2.0
        )
        expectNear(resumedSpeed, 5.0, tol: 0.01, "resumed speed computes only delta bytes (10 MiB / 2s = 5.0 MB/s)")
        expectNear(
            FileTransferRules.computeSpeedMBps(transferredBytes: 50, initialOffset: 50, elapsedSeconds: 1.0),
            0.0,
            tol: 0.001,
            "zero delta bytes yields 0.0 MB/s"
        )

        // 5. Staging naming, uniqueLocalURL & stale .part pruning
        let partName = FileTransferRules.stagingPartFileName(sha256: validSha.uppercased(), safeName: "video.mp4")
        expect(partName, ".yueyao-a1b2c3d4a1b2-video.mp4.part", "deterministic lowercase staging .part name")

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yueyao-swift-ft-test-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let u1 = FileTransferRules.uniqueLocalURL(in: tmpDir, preferredName: "note.txt")
            expect(u1.lastPathComponent, "note.txt", "first local file keeps original name")
            try Data("hello".utf8).write(to: u1)

            let u2 = FileTransferRules.uniqueLocalURL(in: tmpDir, preferredName: "note.txt")
            expect(u2.lastPathComponent, "note (1).txt", "conflict auto-renames to 'note (1).txt'")

            let oldPart = tmpDir.appendingPathComponent(".yueyao-000000000000-stale.bin.part")
            let keepPart = tmpDir.appendingPathComponent(".yueyao-111111111111-keep.bin.part")
            let freshPart = tmpDir.appendingPathComponent(".yueyao-222222222222-fresh.bin.part")
            try Data([1]).write(to: oldPart)
            try Data([2]).write(to: keepPart)
            try Data([3]).write(to: freshPart)

            let now = Date()
            let tenDaysAgo = now.addingTimeInterval(-10 * 24 * 3600)
            try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: oldPart.path)
            try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: keepPart.path)

            let pruned = FileTransferRules.pruneStalePartFiles(
                in: tmpDir,
                maxAgeSeconds: FileTransferRules.defaultStalePartMaxAgeSeconds,
                keepFileName: keepPart.lastPathComponent,
                now: now
            )
            expect(pruned, 1, "pruned exactly 1 stale .part file")
            expect(!FileManager.default.fileExists(atPath: oldPart.path), true, "stale .part deleted")
            expect(FileManager.default.fileExists(atPath: keepPart.path), true, "active keepFileName preserved")
            expect(FileManager.default.fileExists(atPath: freshPart.path), true, "fresh .part preserved")
            expect(FileManager.default.fileExists(atPath: u1.path), true, "regular user file preserved")
        } catch {
            failed += 1
            print("  FAIL: temp directory test threw error: \(error)")
        }

        // 6. Localized error details
        expectTrue(FileTransferRules.localizedDetail("device-locked").contains("锁屏"), "device-locked localized message")
        expectTrue(FileTransferRules.localizedDetail("insufficient-space").contains("空间"), "insufficient-space localized message")
        expectTrue(FileTransferRules.localizedDetail("file-changed").contains("变化"), "file-changed localized message")
        expectTrue(FileTransferRules.localizedDetail("ack-timeout").contains("超时"), "ack-timeout localized message")

        print("Summary: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}
