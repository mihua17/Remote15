package com.dandan.remote15.daemon;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.Comparator;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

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
 */
public final class FileTransferSession {
    private static final long CREDIT_WAIT_SLICE_MS = 100L;
    private static final long CREDIT_STALL_TIMEOUT_MS = 30_000L;
    private static final long WRITER_ENQUEUE_TIMEOUT_MS = 250L;

    private final String peer;
    private final DeviceState deviceState;
    private final SessionWriter writer;
    private final File transferDir;

    private final ExecutorService recvExecutor;
    private final ExecutorService sendExecutor;
    private final AtomicBoolean closed = new AtomicBoolean(false);

    // Upload (Client -> Android) state, accessed on recvExecutor (guarded by uploadLock for cancel/close)
    private final Object uploadLock = new Object();
    private InboundUpload activeUpload = null;

    // Download (Android -> Client) state
    private final Object downloadLock = new Object();
    private OutboundDownload activeDownload = null;

    private static final class InboundUpload {
        final int transferId;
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
                int transferId,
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
        final int transferId;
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

        OutboundDownload(int transferId, File file, String safeName, long totalSize, String sha256, int chunkSize) {
            this.transferId = transferId;
            this.file = file;
            this.safeName = safeName;
            this.totalSize = totalSize;
            this.sha256 = sha256;
            this.chunkSize = chunkSize;
        }
    }

    public FileTransferSession(String peer, DeviceState deviceState, SessionWriter writer) {
        this(peer, deviceState, writer, resolveTransferDir());
    }

    public FileTransferSession(String peer, DeviceState deviceState, SessionWriter writer, File transferDir) {
        this.peer = peer;
        this.deviceState = deviceState;
        this.writer = writer;
        this.transferDir = transferDir;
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
            JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
            int transferId = obj.optInt("transferId", -1);
            boolean ok = obj.optBoolean("ok", false);
            long offset = Math.max(0L, obj.optLong("offset", 0L));
            int window = FileTransferHelper.clampWindowChunks(obj.optInt("windowChunks", FileTransferHelper.DEFAULT_WINDOW_CHUNKS));

            OutboundDownload dlToStart = null;
            synchronized (downloadLock) {
                if (activeDownload == null || activeDownload.transferId != transferId) {
                    return;
                }
                if (!ok) {
                    String detail = obj.optString("detail", "rejected");
                    Remote15Daemon.log("File download rejected (" + peer + ", id=" + transferId + "): " + detail);
                    activeDownload.cancelled = true;
                    activeDownload = null;
                    downloadLock.notifyAll();
                    return;
                }
                if (activeDownload.accepted) {
                    return;
                }
                long clampedOffset = Math.min(offset, activeDownload.totalSize);
                activeDownload.accepted = true;
                activeDownload.windowChunks = window;
                activeDownload.ackedBytes = clampedOffset;
                activeDownload.sentBytes = clampedOffset;
                dlToStart = activeDownload;
                downloadLock.notifyAll();
            }

            if (dlToStart != null) {
                final OutboundDownload dl = dlToStart;
                final long startOffset = dl.ackedBytes;
                sendExecutor.execute(() -> streamOutboundFile(dl, startOffset));
            }
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: invalid file-accept (" + peer + "): " + t.getMessage());
        }
    }

    /**
     * Handled inline (O(1) non-blocking) to replenish sliding window credit immediately.
     */
    public void handleFileAck(byte[] payload) {
        if (closed.get() || payload == null) return;
        try {
            JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
            int transferId = obj.optInt("transferId", -1);
            long acked = obj.optLong("receivedBytes", obj.optLong("nextOffset", -1L));
            if (acked < 0L) return;
            synchronized (downloadLock) {
                if (activeDownload != null && activeDownload.transferId == transferId) {
                    if (acked > activeDownload.ackedBytes) {
                        activeDownload.ackedBytes = acked;
                    }
                    downloadLock.notifyAll();
                }
            }
        } catch (Throwable ignored) {}
    }

    public void handleFileDone(byte[] payload) {
        if (closed.get() || payload == null) return;
        try {
            JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
            int transferId = obj.optInt("transferId", -1);
            boolean ok = obj.optBoolean("ok", false);
            String detail = obj.optString("detail", "");
            synchronized (downloadLock) {
                if (activeDownload != null && activeDownload.transferId == transferId) {
                    long elapsedMs = Math.max(1L, System.currentTimeMillis() - activeDownload.startMs);
                    double mbps = (activeDownload.totalSize / (1024.0 * 1024.0)) / (elapsedMs / 1000.0);
                    Remote15Daemon.log(String.format(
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
        int transferId = -1;
        String reason = "client-cancelled";
        try {
            if (payload != null && payload.length > 0) {
                JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
                transferId = obj.optInt("transferId", -1);
                reason = obj.optString("reason", reason);
            }
        } catch (Throwable ignored) {}

        // Cancel outbound download immediately (non-blocking)
        synchronized (downloadLock) {
            if (activeDownload != null && (transferId < 0 || activeDownload.transferId == transferId)) {
                Remote15Daemon.log("File download cancelled (" + peer + ", id=" + activeDownload.transferId
                        + ", reason=" + reason + ")");
                activeDownload.cancelled = true;
                activeDownload = null;
                writer.clearFileQueue();
                downloadLock.notifyAll();
            }
        }

        // Cancel inbound upload and delete .part on explicit cancel
        final int targetId = transferId;
        final String cancelReason = reason;
        synchronized (uploadLock) {
            if (activeUpload != null && (targetId < 0 || activeUpload.transferId == targetId)) {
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
            if (deviceState.isKeyguardLocked()) {
                sendListResp(false, null, "device-locked");
                return;
            }
            File dir = ensureWritableTransferDir();
            if (dir == null) {
                sendListResp(false, null, "storage-unavailable");
                return;
            }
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
            JSONArray files = new JSONArray();
            for (File f : children) {
                if (!f.isFile()) continue;
                String name = f.getName();
                if (name.startsWith(".")) continue; // exclude hidden .yueyao-*.part staging files
                JSONObject item = new JSONObject();
                item.put("name", name);
                item.put("size", f.length());
                item.put("mtimeMs", f.lastModified());
                files.put(item);
            }
            sendListResp(true, files, "ok");
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: file-list failed (" + peer + "): " + t.getMessage());
            sendListResp(false, null, t.getClass().getSimpleName() + ": " + t.getMessage());
        }
    }

    private void doInboundOffer(byte[] payload) {
        int transferId = -1;
        try {
            JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
            transferId = obj.optInt("transferId", -1);
            String rawName = obj.optString("name", "");
            long size = obj.optLong("size", -1L);
            String sha256 = obj.optString("sha256", "").trim().toLowerCase(Locale.US);
            boolean overwrite = obj.optBoolean("overwrite", false);

            if (deviceState.isKeyguardLocked()) {
                sendFileAccept(transferId, false, 0L, false, "", "device-locked");
                return;
            }
            if (transferId < 0 || size < 0L || !FileTransferHelper.isValidSha256Hex(sha256)) {
                sendFileAccept(transferId, false, 0L, false, "", "invalid-offer");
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
            cancelActiveUpload(-1, "replaced-by-new-offer", false);

            File partFile = FileTransferHelper.stagingPartFile(dir, sha256, safeName);
            MessageDigest md = FileTransferHelper.newSha256();
            long resumeOffset = 0L;
            boolean resumed = false;

            if (size > 0 && partFile.isFile()) {
                long existing = partFile.length();
                if (existing > 0L && existing < size) {
                    FileTransferHelper.feedFileIntoDigest(partFile, md, existing);
                    resumeOffset = existing;
                    resumed = true;
                } else {
                    partFile.delete();
                }
            } else if (partFile.exists()) {
                partFile.delete();
            }

            FileOutputStream fos = new FileOutputStream(partFile, resumed);
            InboundUpload up = new InboundUpload(
                    transferId, safeName, size, sha256, overwrite, partFile, md, fos, resumeOffset
            );
            synchronized (uploadLock) {
                activeUpload = up;
            }

            Remote15Daemon.log(String.format(
                    Locale.US,
                    "File upload accepted (%s, id=%d, name=%s, size=%dB, offset=%dB, resumed=%s)",
                    peer, transferId, safeName, size, resumeOffset, resumed
            ));
            sendFileAccept(transferId, true, resumeOffset, resumed, targetPreview.getName(), "ok");

            if (size == 0L) {
                finalizeInboundUpload(up);
            }
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: file-offer handling failed (" + peer + "): " + t.getMessage());
            sendFileAccept(transferId, false, 0L, false, "", t.getClass().getSimpleName() + ": " + t.getMessage());
        }
    }

    private void doInboundChunk(byte[] payload) {
        if (payload == null || payload.length < 12) {
            return;
        }
        ByteBuffer hdr = ByteBuffer.wrap(payload, 0, 12).order(ByteOrder.BIG_ENDIAN);
        int transferId = hdr.getInt();
        long offset = hdr.getLong();
        int dataLen = payload.length - 12;

        InboundUpload up;
        synchronized (uploadLock) {
            up = activeUpload;
        }
        if (up == null || up.cancelled || up.transferId != transferId) {
            return;
        }

        if (offset != up.receivedBytes || dataLen < 0 || up.receivedBytes + dataLen > up.totalSize) {
            Remote15Daemon.log("WARN: file-chunk offset/size mismatch (" + peer + ", id=" + transferId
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
            Remote15Daemon.log("WARN: file-chunk write error (" + peer + ", id=" + transferId + "): " + t.getMessage());
            sendFileDone(transferId, false, "", up.receivedBytes, "", "io-error: " + t.getMessage());
            cancelActiveUpload(transferId, "io-error", false);
        }
    }

    private void finalizeInboundUpload(InboundUpload up) {
        closeQuietly(up.fos);
        up.fos = null;
        synchronized (uploadLock) {
            if (activeUpload == up) {
                activeUpload = null;
            }
        }
        String actualSha = FileTransferHelper.toHex(up.digest.digest());
        if (!actualSha.equalsIgnoreCase(up.expectedSha256)) {
            up.partFile.delete();
            Remote15Daemon.log("WARN: file upload SHA-256 mismatch (" + peer + ", id=" + up.transferId
                    + ", expected=" + up.expectedSha256 + ", actual=" + actualSha + ")");
            sendFileDone(up.transferId, false, actualSha, up.receivedBytes, "", "sha256-mismatch");
            return;
        }

        try {
            File target = FileTransferHelper.resolveTargetFile(transferDir, up.safeName, up.overwrite);
            if (target == null) {
                up.partFile.delete();
                sendFileDone(up.transferId, false, actualSha, up.receivedBytes, "", "target-resolve-failed");
                return;
            }
            if (up.overwrite && target.exists()) {
                target.delete();
            }
            if (!up.partFile.renameTo(target)) {
                up.partFile.delete();
                sendFileDone(up.transferId, false, actualSha, up.receivedBytes, "", "rename-failed");
                return;
            }
            long elapsedMs = Math.max(1L, System.currentTimeMillis() - up.startMs);
            double mbps = (up.totalSize / (1024.0 * 1024.0)) / (elapsedMs / 1000.0);
            Remote15Daemon.log(String.format(
                    Locale.US,
                    "File upload complete (%s, id=%d, saved=%s, size=%dB, %.2fs, %.2f MB/s, sha256=OK)",
                    peer, up.transferId, target.getName(), up.totalSize, elapsedMs / 1000.0, mbps
            ));
            sendFileDone(up.transferId, true, actualSha, up.totalSize, target.getName(), "ok");
        } catch (Throwable t) {
            up.partFile.delete();
            sendFileDone(up.transferId, false, actualSha, up.receivedBytes, "", "finalize-error: " + t.getMessage());
        }
    }

    private void cancelActiveUpload(int targetId, String reason, boolean deletePart) {
        InboundUpload prev;
        synchronized (uploadLock) {
            if (activeUpload == null || (targetId >= 0 && activeUpload.transferId != targetId)) {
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
        Remote15Daemon.log("File upload closed (" + peer + ", id=" + prev.transferId
                + ", reason=" + reason + ", deletedPart=" + deletePart + ")");
    }

    private void doOutboundGet(byte[] payload) {
        int transferId = -1;
        try {
            JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
            transferId = obj.optInt("transferId", -1);
            String rawName = obj.optString("name", "");
            int chunkSize = FileTransferHelper.clampChunkSize(obj.optInt("chunkSize", FileTransferHelper.DEFAULT_CHUNK_SIZE));

            if (deviceState.isKeyguardLocked()) {
                sendFileCancel(transferId, "device-locked");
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
            String sha256 = FileTransferHelper.computeFileSha256(file);
            OutboundDownload dl = new OutboundDownload(transferId, file, file.getName(), size, sha256, chunkSize);

            synchronized (downloadLock) {
                if (activeDownload != null) {
                    activeDownload.cancelled = true;
                    writer.clearFileQueue();
                }
                activeDownload = dl;
                downloadLock.notifyAll();
            }

            JSONObject offer = new JSONObject();
            offer.put("transferId", transferId);
            offer.put("name", dl.safeName);
            offer.put("size", size);
            offer.put("sha256", sha256);
            offer.put("chunkSize", chunkSize);
            writer.enqueueControl(Protocol.MSG_FILE_OFFER, offer.toString().getBytes(StandardCharsets.UTF_8));
            Remote15Daemon.log(String.format(
                    Locale.US,
                    "File download offered (%s, id=%d, name=%s, size=%dB, chunk=%dB)",
                    peer, transferId, dl.safeName, size, chunkSize
            ));
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: file-get failed (" + peer + "): " + t.getMessage());
            sendFileCancel(transferId, t.getClass().getSimpleName() + ": " + t.getMessage());
        }
    }

    private void streamOutboundFile(OutboundDownload dl, long startOffset) {
        byte[] buf = new byte[dl.chunkSize];
        try (RandomAccessFile raf = new RandomAccessFile(dl.file, "r")) {
            raf.seek(startOffset);
            long offset = startOffset;
            long windowBytes = (long) dl.windowChunks * (long) dl.chunkSize;

            while (!closed.get() && !dl.cancelled && offset < dl.totalSize) {
                // Bounded in-flight credit check against receiver ACKs
                long stallStart = System.currentTimeMillis();
                synchronized (downloadLock) {
                    while (!closed.get() && !dl.cancelled && (offset - dl.ackedBytes) >= windowBytes) {
                        if (System.currentTimeMillis() - stallStart >= CREDIT_STALL_TIMEOUT_MS) {
                            dl.cancelled = true;
                            Remote15Daemon.log("WARN: file download ACK timeout (" + peer + ", id=" + dl.transferId + ")");
                            sendFileCancel(dl.transferId, "ack-timeout");
                            return;
                        }
                        downloadLock.wait(CREDIT_WAIT_SLICE_MS);
                    }
                }
                if (closed.get() || dl.cancelled) {
                    return;
                }

                int read = raf.read(buf, 0, dl.chunkSize);
                if (read <= 0) {
                    break;
                }
                ByteBuffer pkt = Protocol.encodeFileChunkBuffer(dl.transferId, offset, buf, read);

                // Enqueue into SessionWriter P3 lowest-priority queue (yields to P0 control/pong, P1 audio, P2 video)
                boolean enqueued = false;
                while (!closed.get() && !dl.cancelled && !writer.isClosed()) {
                    if (writer.enqueueFileChunk(pkt, WRITER_ENQUEUE_TIMEOUT_MS)) {
                        enqueued = true;
                        break;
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
                Remote15Daemon.log("WARN: file download stream error (" + peer + ", id=" + dl.transferId + "): " + t.getMessage());
                sendFileCancel(dl.transferId, "io-error: " + t.getMessage());
            }
        }
    }

    private void sendListResp(boolean ok, JSONArray files, String detail) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("ok", ok);
            obj.put("dir", transferDir.getPath());
            obj.put("files", files != null ? files : new JSONArray());
            if (detail != null && !detail.isEmpty()) {
                obj.put("detail", detail);
            }
            writer.enqueueControl(Protocol.MSG_FILE_LIST_RESP, obj.toString().getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileAccept(int transferId, boolean ok, long offset, boolean resumed, String savedName, String detail) {
        try {
            JSONObject obj = new JSONObject();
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
            writer.enqueueControl(Protocol.MSG_FILE_ACCEPT, obj.toString().getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileAck(int transferId, long receivedBytes) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("transferId", transferId);
            obj.put("receivedBytes", receivedBytes);
            obj.put("nextOffset", receivedBytes);
            obj.put("creditChunks", 1);
            writer.enqueueControl(Protocol.MSG_FILE_ACK, obj.toString().getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileDone(int transferId, boolean ok, String sha256, long size, String savedName, String detail) {
        try {
            JSONObject obj = new JSONObject();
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
            writer.enqueueControl(Protocol.MSG_FILE_DONE, obj.toString().getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private void sendFileCancel(int transferId, String reason) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("transferId", transferId);
            obj.put("reason", reason != null ? reason : "cancelled");
            writer.enqueueControl(Protocol.MSG_FILE_CANCEL, obj.toString().getBytes(StandardCharsets.UTF_8));
        } catch (Throwable ignored) {}
    }

    private static void closeQuietly(FileOutputStream fos) {
        if (fos != null) {
            try { fos.flush(); } catch (IOException ignored) {}
            try { fos.close(); } catch (IOException ignored) {}
        }
    }
}
