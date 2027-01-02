package com.dandan.remote15.daemon;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;

/**
 * Per-session bidirectional file transfer handler (YueYao v1.1.0+).
 *
 * Design guarantees:
 * - Lazy access to /sdcard/Download/YueYao/ (NEVER touches CE storage at daemon boot -> BFU-safe).
 * - Refuses file listing/transfer while keyguard is locked (CE storage / lockscreen security).
 * - Dedicated background executors for upload disk writes and download disk reads so socket read loop,
 *   heartbeat, audio, and video are never blocked.
 * - Outbound file chunks are written via SessionWriter P3 lowest-priority bounded queue + receiver
 *   sliding-window credit ACKs so heartbeat/video/audio are never starved.
 * - Streaming SHA-256 verification on both ends and resume via deterministic `.yueyao-*.part` files.
 * - Pure-JDK implementation (zero Android framework / org.json dependencies) for direct JVM testing.
 */
public final class FileTransferSession {
    private static final long CREDIT_WAIT_SLICE_MS = 100L;
    private static final long CREDIT_STALL_TIMEOUT_MS = 30_000L;
    private static final long WRITER_ENQUEUE_TIMEOUT_MS = 250L;
    private static final int MAX_RECENT_CANCELLED_IDS = 64;

    private final String peer;
    private final BooleanSupplier keyguardLockedSupplier;
    private final SessionWriter writer;
    private final File transferDir;
    private final Consumer<String> logger;
    private final long creditStallTimeoutMs;

    private final ExecutorService recvExecutor;
    private final ExecutorService sendExecutor;
    private final AtomicBoolean closed = new AtomicBoolean(false);
    private final ConcurrentHashMap<Long, Long> recentlyCancelledIds = new ConcurrentHashMap<>();

    // Upload (Client -> Android) state, accessed on recvExecutor (guarded by uploadLock for cancel/close)
    private final Object uploadLock = new Object();
    private InboundUpload activeUpload = null;

    // Download (Android -> Client) state
    private final Object downloadLock = new Object();
    private OutboundDownload activeDownload = null;

    private static final class InboundUpload {
        final long transferId;
        final String safeName;
        final long totalSize;
        final String expectedSha256;
        final boolean overwrite;
        final File partFile;
        final MessageDigest digest;
        final long startMs;
        FileOutputStream fos;
        long receivedBytes;
        volatile boolean cancelled = false;

        InboundUpload(
                long transferId,
                String safeName,
                long totalSize,
                String expectedSha256,
                boolean overwrite,
                File partFile,
                MessageDigest digest,
                FileOutputStream fos,
                long initialBytes
        ) {
            this.transferId = transferId;
            this.safeName = safeName;
            this.totalSize = totalSize;
            this.expectedSha256 = expectedSha256;
            this.overwrite = overwrite;
            this.partFile = partFile;
            this.digest = digest;
            this.fos = fos;
            this.receivedBytes = initialBytes;
            this.startMs = System.currentTimeMillis();
        }
    }

    private static final class OutboundDownload {
        final long transferId;
        final File file;
        final String safeName;
        final long totalSize;
        final String sha256;
        final int chunkSize;
        final long startMs = System.currentTimeMillis();
        long ackedBytes = 0L;
        long sentBytes = 0L;
        int windowChunks = FileTransferHelper.DEFAULT_WINDOW_CHUNKS;
        boolean accepted = false;
        volatile boolean cancelled = false;
        volatile boolean finishedSending = false;

        OutboundDownload(long transferId, File file, String safeName, long totalSize, String sha256, int chunkSize) {
            this.transferId = transferId;
            this.file = file;
            this.safeName = safeName;
            this.totalSize = totalSize;
            this.sha256 = sha256;
            this.chunkSize = chunkSize;
        }
    }

    public FileTransferSession(String peer, BooleanSupplier keyguardLockedSupplier, SessionWriter writer, Consumer<String> logger) {
        this(peer, keyguardLockedSupplier, writer, resolveTransferDir(), logger, CREDIT_STALL_TIMEOUT_MS);
    }

    public FileTransferSession(
            String peer,
            BooleanSupplier keyguardLockedSupplier,
            SessionWriter writer,
            File transferDir,
            Consumer<String> logger
    ) {
        this(peer, keyguardLockedSupplier, writer, transferDir, logger, CREDIT_STALL_TIMEOUT_MS);
    }

    public FileTransferSession(
            String peer,
            BooleanSupplier keyguardLockedSupplier,
            SessionWriter writer,
            File transferDir,
            Consumer<String> logger,
            long creditStallTimeoutMs
    ) {
        this.peer = peer;
        this.keyguardLockedSupplier = keyguardLockedSupplier != null ? keyguardLockedSupplier : () -> false;
        this.writer = writer;
        this.transferDir = transferDir;
        this.logger = logger != null ? logger : msg -> {};
        this.creditStallTimeoutMs = Math.max(200L, creditStallTimeoutMs);
        this.recvExecutor = Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "remote15-frecv-" + peer);
            t.setDaemon(true);
            return t;
        });
        this.sendExecutor = Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "remote15-fsend-" + peer);
            t.setDaemon(true);
            return t;
        });
    }

    private static File resolveTransferDir() {
        String prop = System.getProperty("remote15.fileTransferDir");
        if (prop != null && !prop.trim().isEmpty()) {
            return new File(prop.trim());
        }
        return new File(FileTransferHelper.DEFAULT_TRANSFER_DIR);
    }

    private void log(String msg) {
        try {
            logger.accept(msg);
        } catch (Throwable ignored) {}
    }

    private void recordCancelledId(long transferId) {
        if (!FileTransferHelper.isValidTransferId(transferId)) {
            return;
        }
        if (recentlyCancelledIds.size() >= MAX_RECENT_CANCELLED_IDS) {
            recentlyCancelledIds.clear();
        }
        recentlyCancelledIds.put(transferId, System.currentTimeMillis());
    }

    private boolean isCancelledId(long transferId) {
        return recentlyCancelledIds.containsKey(transferId);
    }

    public void handleListRequest() {
        if (closed.get()) return;
        recvExecutor.execute(this::doListFiles);
    }

    public void handleFileOffer(byte[] payload) {
        if (closed.get()) return;
        recvExecutor.execute(() -> doInboundOffer(payload));
    }

    public void handleFileChunk(byte[] payload) {
        if (closed.get()) return;
        recvExecutor.execute(() -> doInboundChunk(payload));
    }

    public void handleFileGet(byte[] payload) {
        if (closed.get()) return;
        sendExecutor.execute(() -> doOutboundGet(payload));
    }

    /**
     * Handled inline (O(1) non-blocking) so download credit & accept wake up sendExecutor immediately.
     */
    public void handleFileAccept(byte[] payload) {
        if (closed.get() || payload == null) return;
        try {
            Map<String, Object> obj = FileTransferJson.parseObject(new String(payload, StandardCharsets.UTF_8));
            long transferId = FileTransferJson.optLong(obj, "transferId", -1L);
            boolean ok = FileTransferJson.optBoolean(obj, "ok", false);
            long offset = FileTransferJson.optLong(obj, "offset", 0L);
            int window = FileTransferHelper.clampWindowChunks(
                    FileTransferJson.optInt(obj, "windowChunks", FileTransferHelper.DEFAULT_WINDOW_CHUNKS)
            );

            OutboundDownload dlToStart = null;
            String cancelReason = null;
            synchronized (downloadLock) {
                if (activeDownload == null || activeDownload.transferId != transferId) {
                    return;
                }
                if (!ok) {
                    String detail = FileTransferJson.optString(obj, "detail", "rejected");
                    log("File download rejected (" + peer + ", id=" + transferId + "): " + detail);
                    activeDownload.cancelled = true;
                    activeDownload = null;
                    downloadLock.notifyAll();
                    return;
                }
                if (activeDownload.accepted) {
                    return;
                }
                if (keyguardLockedSupplier.getAsBoolean()) {
                    activeDownload.cancelled = true;
                    activeDownload = null;
                    downloadLock.notifyAll();
                    cancelReason = "device-locked";
                } else if (offset < 0L || offset > activeDownload.totalSize) {
                    activeDownload.cancelled = true;
                    activeDownload = null;
                    downloadLock.notifyAll();
                    cancelReason = "invalid-offset";
                } else {
                    activeDownload.accepted = true;
                    activeDownload.windowChunks = window;
                    activeDownload.ackedBytes = offset;
                    activeDownload.sentBytes = offset;
                    dlToStart = activeDownload;
                    downloadLock.notifyAll();
                }
            }

            if (cancelReason != null) {
                writer.clearFileQueue();
                sendFileCancel(transferId, cancelReason);
                return;
            }

            if (dlToStart != null) {
                final OutboundDownload dl = dlToStart;
                final long startOffset = dl.ackedBytes;
                sendExecutor.execute(() -> streamOutboundFile(dl, startOffset));
            }
        } catch (Throwable t) {
            log("WARN: invalid file-accept (" + peer + "): " + t.getMessage());
        }
    }

    /**
     * Handled inline (O(1) non-blocking) to replenish sliding window credit immediately.
     */
    public void handleFileAck(byte[] payload) {
        if (closed.get() || payload == null) return;
        try {
            Map<String, Object> obj = FileTransferJson.parseObject(new String(payload, StandardCharsets.UTF_8));
            long transferId = FileTransferJson.optLong(obj, "transferId", -1L);
            long acked = FileTransferJson.optLong(obj, "receivedBytes",
                    FileTransferJson.optLong(obj, "nextOffset", -1L));
            if (acked < 0L) return;
            synchronized (downloadLock) {
                if (activeDownload != null && activeDownload.transferId == transferId) {
                    long clampedAck = Math.min(acked, activeDownload.totalSize);
                    if (clampedAck > activeDownload.ackedBytes) {
                        activeDownload.ackedBytes = clampedAck;
                    }
                    downloadLock.notifyAll();
                }
            }
        } catch (Throwable ignored) {}
    }

    public void handleFileDone(byte[] payload) {
        if (closed.get() || payload == null) return;
        try {
            Map<String, Object> obj = FileTransferJson.parseObject(new String(payload, StandardCharsets.UTF_8));
            long transferId = FileTransferJson.optLong(obj, "transferId", -1L);
            boolean ok = FileTransferJson.optBoolean(obj, "ok", false);
            String detail = FileTransferJson.optString(obj, "detail", "");
            synchronized (downloadLock) {
                if (activeDownload != null && activeDownload.transferId == transferId) {
                    long elapsedMs = Math.max(1L, System.currentTimeMillis() - activeDownload.startMs);
                    double mbps = (activeDownload.totalSize / (1024.0 * 1024.0)) / (elapsedMs / 1000.0);
                    log(String.format(
                            Locale.US,
                            "File download finished (%s, id=%d, name=%s, size=%dB, %.2fs, %.2f MB/s, ok=%s%s)",
                            peer, transferId, activeDownload.safeName, activeDownload.totalSize,
                            elapsedMs / 1000.0, mbps, ok, detail.isEmpty() ? "" : ", detail=" + detail
                    ));
                    activeDownload = null;
                    downloadLock.notifyAll();
                }
            }
        } catch (Throwable ignored) {}
    }

    public void handleFileCancel(byte[] payload) {
        if (closed.get()) return;
        long transferId = -1L;
        String reason = "client-cancelled";
        try {
            if (payload != null && payload.length > 0) {
                Map<String, Object> obj = FileTransferJson.parseObject(new String(payload, StandardCharsets.UTF_8));
                transferId = FileTransferJson.optLong(obj, "transferId", -1L);
                reason = FileTransferJson.optString(obj, "reason", reason);
            }
        } catch (Throwable ignored) {}

        recordCancelledId(transferId);

        // Cancel outbound download immediately (non-blocking)
        boolean clearedDownload = false;
        synchronized (downloadLock) {
            if (activeDownload != null && (transferId < 0L || activeDownload.transferId == transferId)) {
                log("File download cancelled (" + peer + ", id=" + activeDownload.transferId
                        + ", reason=" + reason + ")");
                activeDownload.cancelled = true;
                activeDownload = null;
                clearedDownload = true;
                downloadLock.notifyAll();
            }
        }
        if (clearedDownload) {
            writer.clearFileQueue();
        }

        // Cancel inbound upload and delete .part on explicit cancel
        final long targetId = transferId;
        final String cancelReason = reason;
        synchronized (uploadLock) {
            if (activeUpload != null && (targetId < 0L || activeUpload.transferId == targetId)) {
                activeUpload.cancelled = true;
            }
        }
        recvExecutor.execute(() -> cancelActiveUpload(targetId, cancelReason, true));
    }

    public void close() {
        if (!closed.compareAndSet(false, true)) {
            return;
        }
        synchronized (downloadLock) {
            if (activeDownload != null) {
                activeDownload.cancelled = true;
                activeDownload = null;
            }
            downloadLock.notifyAll();
        }
        writer.clearFileQueue();
        // On disconnect, close upload stream cleanly while preserving `.part` for resume!
        synchronized (uploadLock) {
            if (activeUpload != null) {
                activeUpload.cancelled = true;
                closeQuietly(activeUpload.fos);
                activeUpload.fos = null;
                activeUpload = null;
            }
        }
        recvExecutor.shutdownNow();
        sendExecutor.shutdownNow();
        try { recvExecutor.awaitTermination(500, TimeUnit.MILLISECONDS); } catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
        try { sendExecutor.awaitTermination(500, TimeUnit.MILLISECONDS); } catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
    }

    private File ensureWritableTransferDir() {
        if (!transferDir.exists()) {
            transferDir.mkdirs();
        }
        if (!transferDir.isDirectory() || !transferDir.canRead()) {
            return null;
        }
        return transferDir;
    }

    private void doListFiles() {
        try {
            if (keyguardLockedSupplier.getAsBoolean()) {
                sendListResp(false, null, "device-locked");
                return;
            }
            File dir = ensureWritableTransferDir();
            if (dir == null) {
                sendListResp(false, null, "storage-unavailable");
                return;
            }
            File keepPart;
            synchronized (uploadLock) {
                keepPart = activeUpload != null ? activeUpload.partFile : null;
            }
            FileTransferHelper.pruneStalePartFiles(dir, FileTransferHelper.DEFAULT_STALE_PART_MAX_AGE_MS, keepPart);

            File[] children = dir.listFiles();
            if (children == null) {
                sendListResp(false, null, "storage-list-failed");
                return;
            }
            Arrays.sort(children, new Comparator<File>() {
                @Override
                public int compare(File a, File b) {
                    return Long.compare(b.lastModified(), a.lastModified());
                }
            });
            List<Object> files = new ArrayList<>();
            for (File f : children) {
                if (Files.isSymbolicLink(f.toPath()) || !f.isFile()) continue;
                String name = f.getName();
                if (name.startsWith(".")) continue; // exclude hidden .yueyao-*.part staging files
                Map<String, Object> item = new LinkedHashMap<>();
                item.put("name", name);
                item.put("size", f.length());
                item.put("mtimeMs", f.lastModified());
                files.add(item);
            }
            sendListResp(true, files, "ok");
        } catch (Throwable t) {
            log("WARN: file-list failed (" + peer + "): " + t.getMessage());
            sendListResp(false, null, t.getClass().getSimpleName() + ": " + t.getMessage());
        }
    }

    private void doInboundOffer(byte[] payload) {
        long transferId = -1L;
        try {
            Map<String, Object> obj = FileTransferJson.parseObject(new String(payload, StandardCharsets.UTF_8));
            transferId = FileTransferJson.optLong(obj, "transferId", -1L);
            String rawName = FileTransferJson.optString(obj, "name", "");
            long size = FileTransferJson.optLong(obj, "size", -1L);
            String sha256 = FileTransferJson.optString(obj, "sha256", "").trim().toLowerCase(Locale.US);
            boolean overwrite = FileTransferJson.optBoolean(obj, "overwrite", false);

            if (keyguardLockedSupplier.getAsBoolean()) {
                sendFileAccept(transferId, false, 0L, false, "", "device-locked");
                return;
            }
            if (!FileTransferHelper.isValidTransferId(transferId)
                    || size < 0L
                    || !FileTransferHelper.isValidSha256Hex(sha256)) {
                sendFileAccept(transferId, false, 0L, false, "", "invalid-offer");
                return;
            }
            if (isCancelledId(transferId)) {
                recentlyCancelledIds.remove(transferId);
                return;
            }
            String safeName = FileTransferHelper.sanitizeFileName(rawName);
            if (safeName == null) {
                sendFileAccept(transferId, false, 0L, false, "", "invalid-filename");
                return;
            }
            File dir = ensureWritableTransferDir();
            if (dir == null || !dir.canWrite()) {
                sendFileAccept(transferId, false, 0L, false, "", "storage-unavailable");
                return;
            }
            File targetPreview = FileTransferHelper.resolveTargetFile(dir, safeName, overwrite);
            if (targetPreview == null) {
                sendFileAccept(transferId, false, 0L, false, "", "invalid-path");
                return;
            }

            // Close any stale previous upload (keep its .part if different file)
            cancelActiveUpload(-1L, "replaced-by-new-offer", false);

            File partFile = FileTransferHelper.stagingPartFile(dir, sha256, safeName);
            if (!FileTransferHelper.isSafeStagingPartFile(dir, partFile)) {
                sendFileAccept(transferId, false, 0L, false, "", "invalid-path");
                return;
            }
            FileTransferHelper.pruneStalePartFiles(dir, FileTransferHelper.DEFAULT_STALE_PART_MAX_AGE_MS, partFile);

            MessageDigest md = FileTransferHelper.newSha256();
            long resumeOffset = 0L;
            boolean resumed = false;
            final long tidFinal = transferId;

            if (size > 0L && partFile.isFile()) {
                long existing = partFile.length();
                if (existing > 0L && existing < size) {
                    long hashed = FileTransferHelper.feedFileIntoDigest(
                            partFile, md, existing, () -> closed.get() || isCancelledId(tidFinal)
                    );
                    if (hashed < 0L) {
                        recentlyCancelledIds.remove(tidFinal);
                        return;
                    }
                    resumeOffset = hashed;
                    resumed = resumeOffset > 0L;
                } else if (existing == size) {
                    // Complete .part left over from a disconnect right before file-done:
                    // verify SHA-256; if valid, finalize immediately, otherwise discard corrupted .part.
                    MessageDigest verifyMd = FileTransferHelper.newSha256();
                    long hashed = FileTransferHelper.feedFileIntoDigest(
                            partFile, verifyMd, size, () -> closed.get() || isCancelledId(tidFinal)
                    );
                    if (hashed < 0L) {
                        recentlyCancelledIds.remove(tidFinal);
                        return;
                    }
                    String existingSha = FileTransferHelper.toHex(verifyMd.digest());
                    if (existingSha.equalsIgnoreCase(sha256)) {
                        log(String.format(
                                Locale.US,
                                "File upload already complete in .part (%s, id=%d, name=%s, size=%dB)",
                                peer, transferId, safeName, size
                        ));
                        sendFileAccept(transferId, true, size, true, targetPreview.getName(), "ok");
                        finalizeCompletedPart(transferId, safeName, size, overwrite, partFile, existingSha, System.currentTimeMillis());
                        return;
                    } else {
                        partFile.delete();
                    }
                } else {
                    partFile.delete();
                }
            } else if (partFile.exists()) {
                partFile.delete();
            }

            long remainingBytes = Math.max(0L, size - resumeOffset);
            long usableSpace = dir.getUsableSpace();
            if (usableSpace > 0L && remainingBytes > usableSpace) {
                sendFileAccept(transferId, false, 0L, false, "", "insufficient-space");
                return;
            }

            if (closed.get() || isCancelledId(transferId)) {
                recentlyCancelledIds.remove(transferId);
                return;
            }

            FileOutputStream fos = new FileOutputStream(partFile, resumed);
            InboundUpload up = new InboundUpload(
                    transferId, safeName, size, sha256, overwrite, partFile, md, fos, resumeOffset
            );
            synchronized (uploadLock) {
                activeUpload = up;
            }

            log(String.format(
                    Locale.US,
                    "File upload accepted (%s, id=%d, name=%s, size=%dB, offset=%dB, resumed=%s)",
                    peer, transferId, safeName, size, resumeOffset, resumed
            ));
            sendFileAccept(transferId, true, resumeOffset, resumed, targetPreview.getName(), "ok");

            if (size == 0L) {
                finalizeInboundUpload(up);
            }
        } catch (Throwable t) {
            log("WARN: file-offer handling failed (" + peer + "): " + t.getMessage());
            sendFileAccept(transferId, false, 0L, false, "", t.getClass().getSimpleName() + ": " + t.getMessage());
        }
    }

    private void doInboundChunk(byte[] payload) {
        if (payload == null || payload.length < 12) {
            return;
        }
        ByteBuffer hdr = ByteBuffer.wrap(payload, 0, 12).order(ByteOrder.BIG_ENDIAN);
        long transferId = hdr.getInt() & 0xFFFFFFFFL;
        long offset = hdr.getLong();
        int dataLen = payload.length - 12;

        InboundUpload up;
        synchronized (uploadLock) {
            up = activeUpload;
        }
        if (up == null || up.cancelled || up.transferId != transferId) {
            return;
        }

        if (keyguardLockedSupplier.getAsBoolean()) {
            log("File upload aborted due to device lock (" + peer + ", id=" + transferId + ")");
            sendFileDone(transferId, false, "", up.receivedBytes, "", "device-locked");
            cancelActiveUpload(transferId, "device-locked", false);
            return;
        }

        if (dataLen == 0 && up.totalSize > 0L) {
            log("WARN: empty file-chunk for non-empty upload (" + peer + ", id=" + transferId + ")");
            sendFileDone(transferId, false, "", up.receivedBytes, "", "invalid-chunk");
            cancelActiveUpload(transferId, "invalid-chunk", true);
            return;
        }

        if (offset != up.receivedBytes || dataLen < 0 || up.receivedBytes + dataLen > up.totalSize) {
            log("WARN: file-chunk offset/size mismatch (" + peer + ", id=" + transferId
                    + ", expected=" + up.receivedBytes + ", got=" + offset + ", len=" + dataLen + ")");
            sendFileDone(transferId, false, "", up.receivedBytes, "", "offset-mismatch");
            cancelActiveUpload(transferId, "offset-mismatch", true);
            return;
        }

        try {
            if (dataLen > 0) {
                up.fos.write(payload, 12, dataLen);
                up.digest.update(payload, 12, dataLen);
                up.receivedBytes += dataLen;
            }
            sendFileAck(transferId, up.receivedBytes);
            if (up.receivedBytes == up.totalSize) {
                finalizeInboundUpload(up);
            }
        } catch (Throwable t) {
            log("WARN: file-chunk write error (" + peer + ", id=" + transferId + "): " + t.getMessage());
            sendFileDone(transferId, false, "", up.receivedBytes, "", "io-error: " + t.getMessage());
            cancelActiveUpload(transferId, "io-error", false);
        }
    }

    private void finalizeInboundUpload(InboundUpload up) {
        synchronized (uploadLock) {
            if (activeUpload == up) {
                activeUpload = null;
            }
        }
        FileOutputStream fos = up.fos;
        up.fos = null;
        if (fos != null) {
            try {
                fos.flush();
                fos.close();
            } catch (IOException e) {
                up.partFile.delete();
                log("WARN: file upload close/flush failed (" + peer + ", id=" + up.transferId + "): " + e.getMessage());
                sendFileDone(up.transferId, false, "", up.receivedBytes, "", "io-error: " + e.getMessage());
                return;
            }
        }

        String actualSha = FileTransferHelper.toHex(up.digest.digest());
        if (!actualSha.equalsIgnoreCase(up.expectedSha256)) {
            up.partFile.delete();
            log("WARN: file upload SHA-256 mismatch (" + peer + ", id=" + up.transferId
                    + ", expected=" + up.expectedSha256 + ", actual=" + actualSha + ")");
            sendFileDone(up.transferId, false, actualSha, up.receivedBytes, "", "sha256-mismatch");
            return;
        }

        finalizeCompletedPart(up.transferId, up.safeName, up.totalSize, up.overwrite, up.partFile, actualSha, up.startMs);
    }

    private void finalizeCompletedPart(
            long transferId,
            String safeName,
            long totalSize,
            boolean overwrite,
            File partFile,
            String actualSha,
            long startMs
    ) {
        try {
            File target = FileTransferHelper.movePartToTarget(partFile, transferDir, safeName, overwrite);
            if (target == null) {
                partFile.delete();
                sendFileDone(transferId, false, actualSha, totalSize, "", "rename-failed");
                return;
            }
            long elapsedMs = Math.max(1L, System.currentTimeMillis() - startMs);
            double mbps = (totalSize / (1024.0 * 1024.0)) / (elapsedMs / 1000.0);
            log(String.format(
                    Locale.US,
                    "File upload complete (%s, id=%d, saved=%s, size=%dB, %.2fs, %.2f MB/s, sha256=OK)",
                    peer, transferId, target.getName(), totalSize, elapsedMs / 1000.0, mbps
            ));
            sendFileDone(transferId, true, actualSha, totalSize, target.getName(), "ok");
        } catch (Throwable t) {
            partFile.delete();
            sendFileDone(transferId, false, actualSha, totalSize, "", "finalize-error: " + t.getMessage());
        }
    }

    private void cancelActiveUpload(long targetId, String reason, boolean deletePart) {
        InboundUpload prev;
        synchronized (uploadLock) {
            if (activeUpload == null || (targetId >= 0L && activeUpload.transferId != targetId)) {
                return;
            }
            prev = activeUpload;
            activeUpload = null;
        }
        prev.cancelled = true;
        closeQuietly(prev.fos);
        prev.fos = null;
        if (deletePart && prev.partFile.exists()) {
            prev.partFile.delete();
        }
        log("File upload closed (" + peer + ", id=" + prev.transferId
                + ", reason=" + reason + ", deletedPart=" + deletePart + ")");
    }

    private void doOutboundGet(byte[] payload) {
        long transferId = -1L;
        try {
            Map<String, Object> obj = FileTransferJson.parseObject(new String(payload, StandardCharsets.UTF_8));
            transferId = FileTransferJson.optLong(obj, "transferId", -1L);
            String rawName = FileTransferJson.optString(obj, "name", "");
            int chunkSize = FileTransferHelper.clampChunkSize(
                    FileTransferJson.optInt(obj, "chunkSize", FileTransferHelper.DEFAULT_CHUNK_SIZE)
            );

            if (keyguardLockedSupplier.getAsBoolean()) {
                sendFileCancel(transferId, "device-locked");
                return;
            }
            if (!FileTransferHelper.isValidTransferId(transferId)) {
                sendFileCancel(transferId, "invalid-request");
                return;
            }
            if (isCancelledId(transferId)) {
                recentlyCancelledIds.remove(transferId);
                return;
            }
            File dir = ensureWritableTransferDir();
            if (dir == null) {
                sendFileCancel(transferId, "storage-unavailable");
                return;
            }
            File file = FileTransferHelper.resolveSafeChild(dir, rawName);
            if (file == null || !file.isFile() || !file.canRead()) {
                sendFileCancel(transferId, "file-not-found");
                return;
            }

            long size = file.length();
            final long tidFinal = transferId;
            String sha256 = FileTransferHelper.computeFileSha256(file, () -> closed.get() || isCancelledId(tidFinal));
            if (sha256 == null || closed.get() || isCancelledId(transferId)) {
                recentlyCancelledIds.remove(transferId);
                return;
            }
            // Re-check lock state after potentially long SHA-256 hash
            if (keyguardLockedSupplier.getAsBoolean()) {
                sendFileCancel(transferId, "device-locked");
                return;
            }
            // Re-check file size stability after hashing
            if (file.length() != size) {
                sendFileCancel(transferId, "file-changed");
                return;
            }

            OutboundDownload dl = new OutboundDownload(transferId, file, file.getName(), size, sha256, chunkSize);

            boolean replacedPrev = false;
            synchronized (downloadLock) {
                if (activeDownload != null) {
                    activeDownload.cancelled = true;
                    replacedPrev = true;
                }
                activeDownload = dl;
                downloadLock.notifyAll();
            }
            if (replacedPrev) {
                writer.clearFileQueue();
            }

            Map<String, Object> offer = new LinkedHashMap<>();
            offer.put("transferId", transferId);
            offer.put("name", dl.safeName);
            offer.put("size", size);
            offer.put("sha256", sha256);
            offer.put("chunkSize", chunkSize);
            writer.enqueueControl(Protocol.MSG_FILE_OFFER, FileTransferJson.encodeObject(offer).getBytes(StandardCharsets.UTF_8));
            log(String.format(
                    Locale.US,
                    "File download offered (%s, id=%d, name=%s, size=%dB, chunk=%dB)",
                    peer, transferId, dl.safeName, size, chunkSize
            ));
        } catch (Throwable t) {
            log("WARN: file-get failed (" + peer + "): " + t.getMessage());
            sendFileCancel(transferId, t.getClass().getSimpleName() + ": " + t.getMessage());
        }
    }

    private void streamOutboundFile(OutboundDownload dl, long startOffset) {
        byte[] buf = new byte[dl.chunkSize];
        try (RandomAccessFile raf = new RandomAccessFile(dl.file, "r")) {
            if (raf.length() < dl.totalSize) {
                abortOutboundDownload(dl, "file-changed");
                return;
            }
            raf.seek(startOffset);
            long offset = startOffset;
            long windowBytes = (long) dl.windowChunks * (long) dl.chunkSize;

            while (!closed.get() && !dl.cancelled && offset < dl.totalSize) {
                // Bounded in-flight credit check against receiver ACKs
                long stallStart = System.currentTimeMillis();
                boolean timedOut = false;
                synchronized (downloadLock) {
                    while (!closed.get() && !dl.cancelled && (offset - dl.ackedBytes) >= windowBytes) {
                        if (System.currentTimeMillis() - stallStart >= creditStallTimeoutMs) {
                            timedOut = true;
                            dl.cancelled = true;
                            if (activeDownload == dl) {
                                activeDownload = null;
                            }
                            downloadLock.notifyAll();
                            break;
                        }
                        downloadLock.wait(CREDIT_WAIT_SLICE_MS);
                    }
                }
                if (timedOut) {
                    log("WARN: file download ACK timeout (" + peer + ", id=" + dl.transferId + ")");
                    writer.clearFileQueue();
                    sendFileCancel(dl.transferId, "ack-timeout");
                    return;
                }
                if (closed.get() || dl.cancelled) {
                    return;
                }
                if (keyguardLockedSupplier.getAsBoolean()) {
                    log("File download aborted due to device lock (" + peer + ", id=" + dl.transferId + ")");
                    abortOutboundDownload(dl, "device-locked");
                    return;
                }

                int toRead = (int) Math.min((long) dl.chunkSize, dl.totalSize - offset);
                int read = raf.read(buf, 0, toRead);
                if (read <= 0) {
                    // File shrank/truncated mid-download -> explicitly cancel instead of leaving peer hanging!
                    abortOutboundDownload(dl, "file-changed");
                    return;
                }
                ByteBuffer pkt = Protocol.encodeFileChunkBuffer((int) dl.transferId, offset, buf, read);

                // Enqueue into SessionWriter P3 lowest-priority queue (yields to P0 control/pong, P1 audio, P2 video)
                boolean enqueued = false;
                long enqueueStallStart = System.currentTimeMillis();
                while (!closed.get() && !dl.cancelled && !writer.isClosed()) {
                    if (keyguardLockedSupplier.getAsBoolean()) {
                        log("File download aborted due to device lock (" + peer + ", id=" + dl.transferId + ")");
                        abortOutboundDownload(dl, "device-locked");
                        return;
                    }
                    if (writer.enqueueFileChunk(pkt, WRITER_ENQUEUE_TIMEOUT_MS)) {
                        enqueued = true;
                        break;
                    }
                    if (System.currentTimeMillis() - enqueueStallStart >= creditStallTimeoutMs) {
                        log("WARN: file download writer queue stall timeout (" + peer + ", id=" + dl.transferId + ")");
                        abortOutboundDownload(dl, "ack-timeout");
                        return;
                    }
                }
                if (!enqueued) {
                    return;
                }
                offset += read;
                synchronized (downloadLock) {
                    dl.sentBytes = offset;
                }
            }
            dl.finishedSending = true;
        } catch (InterruptedException ie) {
            Thread.currentThread().interrupt();
        } catch (Throwable t) {
            if (!closed.get() && !dl.cancelled) {
                log("WARN: file download stream error (" + peer + ", id=" + dl.transferId + "): " + t.getMessage());
                abortOutboundDownload(dl, "io-error: " + t.getMessage());
            }
        }
    }

    private void abortOutboundDownload(OutboundDownload dl, String reason) {
        synchronized (downloadLock) {
            dl.cancelled = true;
            if (activeDownload == dl) {
                activeDownload = null;
            }
            downloadLock.notifyAll();
        }
        writer.clearFileQueue();
        sendFileCancel(dl.transferId, reason);
    }

    private void sendListResp(boolean ok, List<Object> files, String detail) {
        try {
            Map<String, Object> obj = new LinkedHashMap<>();
            obj.put("ok", ok);
            obj.put("dir", transferDir.getPath());
            obj.put("files", files != null ? files : new ArrayList<>());
            if (detail != null && !detail.isEmpty()) {
                obj.put("detail", detail);
            }
            writer.enqueueControl(Protocol.MSG_FILE_LIST_RESP, FileTransferJson.encodeObject(obj).getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileAccept(long transferId, boolean ok, long offset, boolean resumed, String savedName, String detail) {
        try {
            Map<String, Object> obj = new LinkedHashMap<>();
            obj.put("transferId", transferId);
            obj.put("ok", ok);
            obj.put("offset", offset);
            obj.put("resumed", resumed);
            obj.put("windowChunks", FileTransferHelper.DEFAULT_WINDOW_CHUNKS);
            if (savedName != null && !savedName.isEmpty()) {
                obj.put("savedName", savedName);
            }
            if (detail != null && !detail.isEmpty()) {
                obj.put("detail", detail);
            }
            writer.enqueueControl(Protocol.MSG_FILE_ACCEPT, FileTransferJson.encodeObject(obj).getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileAck(long transferId, long receivedBytes) {
        try {
            Map<String, Object> obj = new LinkedHashMap<>();
            obj.put("transferId", transferId);
            obj.put("receivedBytes", receivedBytes);
            obj.put("nextOffset", receivedBytes);
            obj.put("creditChunks", 1);
            writer.enqueueControl(Protocol.MSG_FILE_ACK, FileTransferJson.encodeObject(obj).getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileDone(long transferId, boolean ok, String sha256, long size, String savedName, String detail) {
        try {
            Map<String, Object> obj = new LinkedHashMap<>();
            obj.put("transferId", transferId);
            obj.put("ok", ok);
            if (sha256 != null && !sha256.isEmpty()) {
                obj.put("sha256", sha256);
            }
            obj.put("size", size);
            if (savedName != null && !savedName.isEmpty()) {
                obj.put("savedName", savedName);
            }
            if (detail != null && !detail.isEmpty()) {
                obj.put("detail", detail);
            }
            writer.enqueueControl(Protocol.MSG_FILE_DONE, FileTransferJson.encodeObject(obj).getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileCancel(long transferId, String reason) {
        try {
            Map<String, Object> obj = new LinkedHashMap<>();
            obj.put("transferId", transferId);
            obj.put("reason", reason != null ? reason : "cancelled");
            writer.enqueueControl(Protocol.MSG_FILE_CANCEL, FileTransferJson.encodeObject(obj).getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private static void closeQuietly(FileOutputStream fos) {
        if (fos != null) {
            try { fos.flush(); } catch (IOException ignored) {}
            try { fos.close(); } catch (IOException ignored) {}
        }
    }
}
