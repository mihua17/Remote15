package com.dandan.remote15.daemon;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Locale;
import java.util.function.BooleanSupplier;

/**
 * Pure JDK file-transfer utilities for YueYao v1.1.0+:
 * - Strict filename sanitization (rejects path traversal, separators, control/bidi chars,
 *   hidden dotfiles, trailing dots, and UTF-8 byte lengths that could exceed 255B with `.part`)
 * - Canonical directory containment check
 * - Documented overwrite policy: default auto-rename on conflict (`name (1).ext`), explicit overwrite optional
 * - Safe atomic move from `.yueyao-<sha12>-<name>.part` without premature deletion on overwrite
 * - Lazy pruning of abandoned stale `.yueyao-*.part` files
 * - Streaming (and cancellable) SHA-256 hashing without loading entire files into RAM
 */
public final class FileTransferHelper {
    public static final String DEFAULT_TRANSFER_DIR = "/sdcard/Download/YueYao";
    public static final int DEFAULT_CHUNK_SIZE = 131_072; // 128 KB
    public static final int MIN_CHUNK_SIZE = 16_384;      // 16 KB
    public static final int MAX_CHUNK_SIZE = 262_144;     // 256 KB
    public static final int DEFAULT_WINDOW_CHUNKS = 4;    // 512 KB bounded in-flight
    public static final int MAX_WINDOW_CHUNKS = 8;
    public static final int MAX_FILENAME_CHARS = 200;
    /**
     * Maximum UTF-8 byte length of a sanitized filename.
     * Android FUSE/ext4/F2FS name limit is 255 bytes; reserving 55 bytes guarantees
     * `.yueyao-<12hex>-<name>.part` (+26B) and conflict suffixes ` (9999)` (+7B) always fit.
     */
    public static final int MAX_FILENAME_UTF8_BYTES = 200;
    public static final long DEFAULT_STALE_PART_MAX_AGE_MS = 7L * 24L * 60L * 60L * 1000L; // 7 days

    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private FileTransferHelper() {}

    public static int clampChunkSize(int requested) {
        if (requested <= 0) {
            return DEFAULT_CHUNK_SIZE;
        }
        return Math.max(MIN_CHUNK_SIZE, Math.min(MAX_CHUNK_SIZE, requested));
    }

    public static int clampWindowChunks(int requested) {
        if (requested <= 0) {
            return DEFAULT_WINDOW_CHUNKS;
        }
        return Math.max(1, Math.min(MAX_WINDOW_CHUNKS, requested));
    }

    public static boolean isValidTransferId(long transferId) {
        return transferId >= 0L && transferId <= 0xFFFFFFFFL;
    }

    /**
     * Validates and sanitizes a single path segment filename.
     * Returns null if the filename is unsafe (empty, contains path separators or `..`,
     * starts/ends with `.`, contains control/bidi chars, or exceeds char/UTF-8 byte limits).
     */
    public static String sanitizeFileName(String rawName) {
        if (rawName == null) {
            return null;
        }
        String trimmed = rawName.trim();
        if (trimmed.isEmpty() || trimmed.length() > MAX_FILENAME_CHARS) {
            return null;
        }
        if (trimmed.getBytes(StandardCharsets.UTF_8).length > MAX_FILENAME_UTF8_BYTES) {
            return null;
        }
        if (".".equals(trimmed) || "..".equals(trimmed)) {
            return null;
        }
        if (trimmed.startsWith(".") || trimmed.endsWith(".")) {
            return null;
        }
        if (trimmed.contains("..")) {
            return null;
        }
        for (int i = 0; i < trimmed.length(); i++) {
            char c = trimmed.charAt(i);
            if (c == '/' || c == '\\' || c == '\0' || c < 0x20 || c == 0x7F || Character.isISOControl(c)) {
                return null;
            }
            if (c == ':' || c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|') {
                return null;
            }
            if (isUnsafeUnicodeFormatChar(c)) {
                return null;
            }
        }
        return trimmed;
    }

    private static boolean isUnsafeUnicodeFormatChar(char c) {
        return (c >= '\u202A' && c <= '\u202E') // BiDi embedding/override
                || (c >= '\u2066' && c <= '\u2069') // BiDi isolate
                || c == '\u200E' || c == '\u200F'   // LRM / RLM
                || c == '\u2028' || c == '\u2029';  // Line/paragraph separator
    }

    /**
     * Resolves a sanitized filename inside baseDir and verifies canonical path containment.
     */
    public static File resolveSafeChild(File baseDir, String rawName) throws IOException {
        String safe = sanitizeFileName(rawName);
        if (safe == null || baseDir == null) {
            return null;
        }
        String baseCanon = baseDir.getCanonicalPath();
        File candidate = new File(baseDir, safe);
        String candCanon = candidate.getCanonicalPath();
        String expectedPrefix = baseCanon.endsWith(File.separator) ? baseCanon : (baseCanon + File.separator);
        if (!candCanon.startsWith(expectedPrefix)) {
            return null;
        }
        return candidate;
    }

    /**
     * Overwrite policy:
     * - overwrite=false (default): preserves existing files by picking `stem (1).ext`, `stem (2).ext`, ...
     * - overwrite=true: returns the exact sanitized target path for atomic replace (rejects existing directories).
     */
    public static File resolveTargetFile(File baseDir, String safeName, boolean overwrite) throws IOException {
        File direct = resolveSafeChild(baseDir, safeName);
        if (direct == null) {
            return null;
        }
        if (overwrite) {
            return direct.isDirectory() ? null : direct;
        }
        if (!direct.exists()) {
            return direct;
        }
        int dot = safeName.lastIndexOf('.');
        String stem;
        String ext;
        if (dot > 0 && dot < safeName.length() - 1) {
            stem = safeName.substring(0, dot);
            ext = safeName.substring(dot);
        } else {
            stem = safeName;
            ext = "";
        }
        for (int n = 1; n <= 9999; n++) {
            String candidateName = stem + " (" + n + ")" + ext;
            File candidate = resolveSafeChild(baseDir, candidateName);
            if (candidate != null && !candidate.exists()) {
                return candidate;
            }
        }
        return null;
    }

    /**
     * Moves a verified staging `.part` file into its final target location inside baseDir.
     * - When overwrite=true: attempts atomic replace without deleting the existing file first;
     *   refuses if target is a directory.
     * - When overwrite=false: never replaces an existing file; retries auto-rename on concurrent conflict.
     */
    public static File movePartToTarget(File partFile, File baseDir, String safeName, boolean overwrite) throws IOException {
        if (partFile == null || !partFile.isFile() || baseDir == null) {
            return null;
        }
        Path src = partFile.toPath();
        if (overwrite) {
            File target = resolveTargetFile(baseDir, safeName, true);
            if (target == null || target.isDirectory()) {
                return null;
            }
            Path dst = target.toPath();
            try {
                Files.move(src, dst, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            } catch (AtomicMoveNotSupportedException e) {
                Files.move(src, dst, StandardCopyOption.REPLACE_EXISTING);
            }
            return target;
        }

        for (int attempt = 0; attempt < 32; attempt++) {
            File target = resolveTargetFile(baseDir, safeName, false);
            if (target == null || target.isDirectory()) {
                return null;
            }
            Path dst = target.toPath();
            try {
                Files.move(src, dst);
                return target;
            } catch (FileAlreadyExistsException e) {
                // Another file appeared concurrently; loop to pick next `stem (n).ext`
            }
        }
        return null;
    }

    /**
     * Builds the deterministic hidden staging `.part` filename for an upload.
     * Hidden dotfiles are excluded from file-list responses and allow safe resume across reconnects.
     */
    public static File stagingPartFile(File baseDir, String sha256Hex, String safeName) {
        String sanitizedName = sanitizeFileName(safeName);
        if (baseDir == null || sanitizedName == null) {
            throw new IllegalArgumentException("Invalid baseDir or filename for staging .part");
        }
        String prefix = "nosha";
        if (sha256Hex != null && sha256Hex.length() >= 12) {
            String candidate = sha256Hex.substring(0, 12).toLowerCase(Locale.US);
            if (isHexString(candidate)) {
                prefix = candidate;
            }
        }
        return new File(baseDir, ".yueyao-" + prefix + "-" + sanitizedName + ".part");
    }

    /**
     * Verifies a staging `.part` path is not a symlink and resolves canonically inside baseDir.
     */
    public static boolean isSafeStagingPartFile(File baseDir, File partFile) throws IOException {
        if (baseDir == null || partFile == null) {
            return false;
        }
        Path partPath = partFile.toPath();
        if (Files.isSymbolicLink(partPath)) {
            return false;
        }
        if (partFile.exists() && !partFile.isFile()) {
            return false;
        }
        String baseCanon = baseDir.getCanonicalPath();
        String partCanon = partFile.getCanonicalPath();
        String expectedPrefix = baseCanon.endsWith(File.separator) ? baseCanon : (baseCanon + File.separator);
        return partCanon.startsWith(expectedPrefix);
    }

    /**
     * Lazily removes abandoned `.yueyao-*.part` staging files older than maxAgeMs.
     * Never deletes normal user files or the optional keepFile.
     */
    public static int pruneStalePartFiles(File baseDir, long maxAgeMs, File keepFile) {
        if (baseDir == null || !baseDir.isDirectory() || maxAgeMs <= 0L) {
            return 0;
        }
        File[] children = baseDir.listFiles();
        if (children == null) {
            return 0;
        }
        long cutoffMs = System.currentTimeMillis() - maxAgeMs;
        String keepName = keepFile != null ? keepFile.getName() : null;
        int deleted = 0;
        for (File f : children) {
            if (!f.isFile()) continue;
            String name = f.getName();
            if (!name.startsWith(".yueyao-") || !name.endsWith(".part")) {
                continue;
            }
            if (keepName != null && keepName.equals(name)) {
                continue;
            }
            long mtime = f.lastModified();
            if (mtime > 0L && mtime < cutoffMs) {
                if (f.delete()) {
                    deleted++;
                }
            }
        }
        return deleted;
    }

    public static boolean isValidSha256Hex(String hex) {
        return hex != null && hex.length() == 64 && isHexString(hex);
    }

    private static boolean isHexString(String hex) {
        for (int i = 0; i < hex.length(); i++) {
            char c = hex.charAt(i);
            boolean ok = (c >= '0' && c <= '9')
                    || (c >= 'a' && c <= 'f')
                    || (c >= 'A' && c <= 'F');
            if (!ok) {
                return false;
            }
        }
        return true;
    }

    public static String toHex(byte[] bytes) {
        char[] out = new char[bytes.length * 2];
        for (int i = 0; i < bytes.length; i++) {
            int v = bytes[i] & 0xFF;
            out[i * 2] = HEX[v >>> 4];
            out[i * 2 + 1] = HEX[v & 0x0F];
        }
        return new String(out);
    }

    public static MessageDigest newSha256() {
        try {
            return MessageDigest.getInstance("SHA-256");
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("SHA-256 unavailable", e);
        }
    }

    /**
     * Streams up to maxBytes (or full file if maxBytes < 0) into a MessageDigest.
     */
    public static long feedFileIntoDigest(File file, MessageDigest md, long maxBytes) throws IOException {
        return feedFileIntoDigest(file, md, maxBytes, null);
    }

    /**
     * Streams up to maxBytes (or full file if maxBytes < 0) into a MessageDigest,
     * aborting early and returning -1L if cancelled becomes true.
     */
    public static long feedFileIntoDigest(File file, MessageDigest md, long maxBytes, BooleanSupplier cancelled)
            throws IOException {
        byte[] buf = new byte[65536];
        long total = 0L;
        try (FileInputStream fis = new FileInputStream(file)) {
            while (maxBytes < 0 || total < maxBytes) {
                if (cancelled != null && cancelled.getAsBoolean()) {
                    return -1L;
                }
                int toRead = buf.length;
                if (maxBytes >= 0) {
                    long rem = maxBytes - total;
                    if (rem < toRead) {
                        toRead = (int) rem;
                    }
                }
                int n = fis.read(buf, 0, toRead);
                if (n < 0) {
                    break;
                }
                if (n > 0) {
                    md.update(buf, 0, n);
                    total += n;
                }
            }
        }
        return total;
    }

    public static String computeFileSha256(File file) throws IOException {
        return computeFileSha256(file, null);
    }

    /**
     * Computes file SHA-256 hex string, or returns null if cancelled became true mid-hash.
     */
    public static String computeFileSha256(File file, BooleanSupplier cancelled) throws IOException {
        MessageDigest md = newSha256();
        long hashed = feedFileIntoDigest(file, md, -1L, cancelled);
        if (hashed < 0L) {
            return null;
        }
        return toHex(md.digest());
    }
}
