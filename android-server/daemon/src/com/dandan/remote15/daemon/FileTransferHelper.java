package com.dandan.remote15.daemon;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Locale;

/**
 * Pure JDK file-transfer utilities for YueYao v1.1.0+:
 * - Strict filename sanitization (rejects path traversal, separators, control chars, hidden dotfiles)
 * - Canonical directory containment check
 * - Documented overwrite policy: default auto-rename on conflict (`name (1).ext`), explicit overwrite optional
 * - Deterministic `.yueyao-<sha12>-<name>.part` staging naming for resume & atomic finalize
 * - Streaming SHA-256 hashing without loading entire files into RAM
 */
public final class FileTransferHelper {
    public static final String DEFAULT_TRANSFER_DIR = "/sdcard/Download/YueYao";
    public static final int DEFAULT_CHUNK_SIZE = 131_072; // 128 KB
    public static final int MIN_CHUNK_SIZE = 16_384;      // 16 KB
    public static final int MAX_CHUNK_SIZE = 262_144;     // 256 KB
    public static final int DEFAULT_WINDOW_CHUNKS = 4;    // 512 KB bounded in-flight
    public static final int MAX_WINDOW_CHUNKS = 8;
    public static final int MAX_FILENAME_CHARS = 200;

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

    /**
     * Validates and sanitizes a single path segment filename.
     * Returns null if the filename is unsafe (empty, contains path separators or `..`,
     * starts with `.`, contains control characters, or exceeds MAX_FILENAME_CHARS).
     */
    public static String sanitizeFileName(String rawName) {
        if (rawName == null) {
            return null;
        }
        String trimmed = rawName.trim();
        if (trimmed.isEmpty() || trimmed.length() > MAX_FILENAME_CHARS) {
            return null;
        }
        if (".".equals(trimmed) || "..".equals(trimmed)) {
            return null;
        }
        if (trimmed.startsWith(".")) {
            return null;
        }
        if (trimmed.contains("..")) {
            return null;
        }
        for (int i = 0; i < trimmed.length(); i++) {
            char c = trimmed.charAt(i);
            if (c == '/' || c == '\\' || c == '\0' || c < 0x20 || c == 0x7F) {
                return null;
            }
            if (c == ':' || c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|') {
                return null;
            }
        }
        return trimmed;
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
     * - overwrite=true: returns the exact sanitized target path for atomic replace.
     */
    public static File resolveTargetFile(File baseDir, String safeName, boolean overwrite) throws IOException {
        File direct = resolveSafeChild(baseDir, safeName);
        if (direct == null) {
            return null;
        }
        if (overwrite || !direct.exists()) {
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
     * Builds the deterministic hidden staging `.part` filename for an upload.
     * Hidden dotfiles are excluded from file-list responses and allow safe resume across reconnects.
     */
    public static File stagingPartFile(File baseDir, String sha256Hex, String safeName) {
        String prefix = (sha256Hex != null && sha256Hex.length() >= 12)
                ? sha256Hex.substring(0, 12).toLowerCase(Locale.US)
                : "nosha";
        return new File(baseDir, ".yueyao-" + prefix + "-" + safeName + ".part");
    }

    public static boolean isValidSha256Hex(String hex) {
        if (hex == null || hex.length() != 64) {
            return false;
        }
        for (int i = 0; i < 64; i++) {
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
        byte[] buf = new byte[65536];
        long total = 0L;
        try (FileInputStream fis = new FileInputStream(file)) {
            while (maxBytes < 0 || total < maxBytes) {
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
        MessageDigest md = newSha256();
        feedFileIntoDigest(file, md, -1L);
        return toHex(md.digest());
    }
}
