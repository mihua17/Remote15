package com.dandan.remote15.daemon;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Pure JDK unit & loopback integration tests for YueYao v1.1.0 daemon transport,
 * lock-screen security, and file-transfer primitives:
 * - SessionWriter strict 4-lane priority (P0 control/pong > P1 audio > P2 video > P3 file chunks)
 * - SessionWriter bounded video queue & keyframe-aware drop policy
 * - SessionWriter bounded P3 file queue backpressure (lossless, never drops chunks)
 * - SessionWriter write-stall timeout (dead-client detection)
 * - FrameChannelReader timeout resilience without partial-frame desync
 * - LockScreenRateLimiter min-interval, burst cap + cooldown, and unlock reset
 * - FileTransferHelper sanitization (UTF-8 byte limits, bidi/control, trailing dot), conflict move, stale .part prune
 * - FileTransferSession end-to-end TCP loopback tests (locked refusal, upload/download, resume, cancel, errors, uint32 IDs)
 */
public final class TestDaemonTransport {
    private static int passed = 0;
    private static int failed = 0;

    private static void expect(boolean cond, String label) {
        if (cond) {
            passed++;
            System.out.println("  PASS: " + label);
        } else {
            failed++;
            System.out.println("  FAIL: " + label);
        }
    }

    private static SocketChannel[] loopbackPair() throws IOException {
        try (ServerSocketChannel srv = ServerSocketChannel.open()) {
            srv.bind(new InetSocketAddress("127.0.0.1", 0));
            SocketChannel client = SocketChannel.open(srv.getLocalAddress());
            SocketChannel server = srv.accept();
            client.socket().setTcpNoDelay(true);
            server.socket().setTcpNoDelay(true);
            client.configureBlocking(false);
            server.configureBlocking(false);
            return new SocketChannel[]{server, client};
        }
    }

    private static byte[] jsonBytes(Object... kv) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i + 1 < kv.length; i += 2) {
            m.put(String.valueOf(kv[i]), kv[i + 1]);
        }
        return FileTransferJson.encodeObject(m).getBytes(StandardCharsets.UTF_8);
    }

    private static Map<String, Object> parseJson(byte[] payload) {
        return FileTransferJson.parseObject(new String(payload, StandardCharsets.UTF_8));
    }

    private static byte[] chunkPayload(long transferId, long offset, byte[] data, int off, int len) {
        ByteBuffer buf = ByteBuffer.allocate(12 + len).order(ByteOrder.BIG_ENDIAN);
        buf.putInt((int) transferId);
        buf.putLong(offset);
        if (len > 0) {
            buf.put(data, off, len);
        }
        return buf.array();
    }

    private static String sha256Hex(byte[] data) {
        MessageDigest md = FileTransferHelper.newSha256();
        md.update(data);
        return FileTransferHelper.toHex(md.digest());
    }

    private static void deleteTree(File dir) {
        if (dir == null || !dir.exists()) return;
        File[] list = dir.listFiles();
        if (list != null) {
            for (File c : list) {
                if (c.isDirectory()) {
                    deleteTree(c);
                } else {
                    c.delete();
                }
            }
        }
        dir.delete();
    }

    private static void testPriorityAndVideoDrop() throws Exception {
        SocketChannel[] pair = loopbackPair();
        SocketChannel server = pair[0];
        SocketChannel client = pair[1];
        AtomicInteger recoveryKfCalls = new AtomicInteger(0);

        SessionWriter writer = new SessionWriter(
                server,
                "test-prio",
                new SessionWriter.Callbacks() {
                    @Override public void onWriterError(String reason, Throwable cause) {}
                    @Override public void onRequestRecoveryKeyframe(String reason) { recoveryKfCalls.incrementAndGet(); }
                    @Override public void onCongestionSignal(boolean congested) {}
                },
                64, 4, 2, 128 * 1024, 3000L
        );

        byte[] pFrame = new byte[1024];
        byte[] kfData = new byte[2048];
        writer.enqueueVideo(1000L, true, kfData);
        writer.enqueueVideo(2000L, false, pFrame);
        writer.enqueueVideo(3000L, false, pFrame);
        writer.enqueueVideo(4000L, false, pFrame);
        writer.enqueueAudio(1500L, new byte[]{1, 2, 3});
        writer.enqueueControl(Protocol.MSG_PONG, new byte[]{0, 0, 0, 42});

        expect(writer.getDroppedVideoFrames() == 2, "bounded video queue dropped 2 excess P-frames");
        expect(writer.isDroppingUntilKeyframe(), "droppingUntilKeyframe set after video overflow");

        writer.enqueueVideo(5000L, true, kfData);
        expect(writer.getDroppedVideoFrames() == 4, "fresh IDR replaced 2 stale queued video frames");
        expect(!writer.isDroppingUntilKeyframe(), "fresh IDR cleared droppingUntilKeyframe");

        boolean fileQueued = writer.enqueueFileChunk(
                Protocol.encodeFileChunkBuffer(7, 0L, new byte[]{9, 8, 7, 6}, 4),
                500L
        );
        expect(fileQueued, "P3 file chunk enqueued cleanly");

        writer.start();
        try (FrameChannelReader reader = new FrameChannelReader(client)) {
            List<Byte> types = new ArrayList<>();
            for (int i = 0; i < 4; i++) {
                FrameChannelReader.ReadResult r = reader.readFrame(2000);
                if (r.frame != null) {
                    types.add(r.frame.type);
                }
            }
            expect(types.size() == 4, "received all 4 prioritized frames across P0..P3");
            expect(types.get(0) == Protocol.MSG_PONG, "P0 control (PONG) drained BEFORE audio, video & file");
            expect(types.get(1) == Protocol.MSG_AUDIO_FRAME, "P1 audio drained BEFORE video & file");
            expect(types.get(2) == Protocol.MSG_VIDEO_FRAME, "P2 video (latest IDR) drained BEFORE file");
            expect(types.get(3) == Protocol.MSG_FILE_CHUNK, "P3 file chunk drained LAST (strict lowest priority)");
            expect(writer.getSentFileChunks() == 1, "sentFileChunks counter incremented");
        } finally {
            writer.close();
            server.close();
            client.close();
        }
    }

    private static void testFileQueueBoundedBackpressure() throws Exception {
        SocketChannel[] pair = loopbackPair();
        SocketChannel server = pair[0];
        SocketChannel client = pair[1];

        SessionWriter writer = new SessionWriter(
                server,
                "test-file-bp",
                new SessionWriter.Callbacks() {
                    @Override public void onWriterError(String reason, Throwable cause) {}
                    @Override public void onRequestRecoveryKeyframe(String reason) {}
                    @Override public void onCongestionSignal(boolean congested) {}
                },
                64, 4, 4, 256 * 1024, 2, 3000L
        );

        byte[] chunk = new byte[1024];
        expect(writer.enqueueFileChunk(Protocol.encodeFileChunkBuffer(1, 0L, chunk, chunk.length), 100L),
                "file queue accepts chunk 1/2");
        expect(writer.enqueueFileChunk(Protocol.encodeFileChunkBuffer(1, 1024L, chunk, chunk.length), 100L),
                "file queue accepts chunk 2/2");
        expect(!writer.enqueueFileChunk(Protocol.encodeFileChunkBuffer(1, 2048L, chunk, chunk.length), 80L),
                "bounded P3 file queue applies backpressure when full (maxFileQueue=2)");

        writer.start();
        AtomicBoolean thirdQueued = new AtomicBoolean(false);
        Thread producer = new Thread(() -> {
            boolean ok = writer.enqueueFileChunk(Protocol.encodeFileChunkBuffer(1, 2048L, chunk, chunk.length), 1500L);
            thirdQueued.set(ok);
        });
        producer.start();

        try (FrameChannelReader reader = new FrameChannelReader(client)) {
            int got = 0;
            for (int i = 0; i < 3; i++) {
                FrameChannelReader.ReadResult r = reader.readFrame(2000);
                if (r.frame != null && r.frame.type == Protocol.MSG_FILE_CHUNK) {
                    got++;
                }
            }
            producer.join(1500);
            expect(thirdQueued.get(), "3rd file chunk unblocked & enqueued once writer drained");
            expect(got == 3, "all 3 P3 file chunks delivered losslessly");
        } finally {
            writer.close();
            server.close();
            client.close();
        }
    }

    private static void testLockScreenRateLimiter() {
        AtomicLong clock = new AtomicLong(1000L);
        LockScreenRateLimiter lim = new LockScreenRateLimiter(200L, 4, 5000L, 3000L, clock::get);

        expect(lim.tryAcquire().allowed, "lock-screen event #1 allowed");
        clock.addAndGet(50L);
        LockScreenRateLimiter.Decision dFast = lim.tryAcquire();
        expect(!dFast.allowed && "min-interval".equals(dFast.reason),
                "rapid tap (<200ms) rejected with min-interval");

        clock.addAndGet(150L);
        expect(lim.tryAcquire().allowed, "lock-screen event #2 allowed after >=200ms");
        clock.addAndGet(250L);
        expect(lim.tryAcquire().allowed, "lock-screen event #3 allowed");
        clock.addAndGet(250L);
        expect(lim.tryAcquire().allowed, "lock-screen event #4 allowed (reaches burst cap 4)");

        clock.addAndGet(300L);
        LockScreenRateLimiter.Decision dBurst = lim.tryAcquire();
        expect(!dBurst.allowed && "burst-cooldown".equals(dBurst.reason) && dBurst.retryAfterMs == 3000L,
                "5th event within burst window triggers 3000ms burst-cooldown");

        clock.addAndGet(1500L);
        expect(!lim.tryAcquire().allowed, "event during cooldown still rejected");

        clock.addAndGet(1500L);
        expect(lim.tryAcquire().allowed, "event allowed after cooldown expires");

        lim.reset();
        expect(lim.tryAcquire().allowed, "immediate event allowed after unlock reset()");
    }

    private static void testFileTransferHelperSecurityAndHash() throws Exception {
        expect("photo_01.jpg".equals(FileTransferHelper.sanitizeFileName("photo_01.jpg")),
                "normal filename accepted");
        expect("中文文件 (测试).pdf".equals(FileTransferHelper.sanitizeFileName("中文文件 (测试).pdf")),
                "UTF-8 filename accepted");
        expect(FileTransferHelper.sanitizeFileName("../secret.txt") == null, "path traversal '..' rejected");
        expect(FileTransferHelper.sanitizeFileName("a/b.txt") == null, "forward slash rejected");
        expect(FileTransferHelper.sanitizeFileName("a\\b.txt") == null, "backslash rejected");
        expect(FileTransferHelper.sanitizeFileName(".hidden") == null, "leading dot hidden file rejected");
        expect(FileTransferHelper.sanitizeFileName("trailing.") == null, "trailing dot rejected");
        expect(FileTransferHelper.sanitizeFileName("bad\0name") == null, "NUL byte rejected");
        expect(FileTransferHelper.sanitizeFileName("spoof\u202Etxt.exe") == null, "Unicode BiDi override rejected");
        expect(FileTransferHelper.sanitizeFileName("c1\u0085ctrl.txt") == null, "C1 ISO control char rejected");
        expect(FileTransferHelper.sanitizeFileName("") == null, "empty filename rejected");

        // 70 CJK chars = 210 UTF-8 bytes > 200B budget (would overflow 255B with .yueyao-<12>-...part)
        StringBuilder longCjk = new StringBuilder();
        for (int i = 0; i < 70; i++) longCjk.append('月');
        longCjk.append(".bin");
        expect(FileTransferHelper.sanitizeFileName(longCjk.toString()) == null,
                "CJK filename > 200 UTF-8 bytes rejected to prevent FUSE ENAMETOOLONG");

        File tmpDir = Files.createTempDirectory("yueyao-ft-test").toFile();
        try {
            File f1 = FileTransferHelper.resolveTargetFile(tmpDir, "sample.bin", false);
            expect(f1 != null && "sample.bin".equals(f1.getName()), "first file keeps original name");
            try (FileOutputStream fos = new FileOutputStream(f1)) {
                fos.write("hello-yueyao-v1.1.0".getBytes(StandardCharsets.UTF_8));
            }
            File f2 = FileTransferHelper.resolveTargetFile(tmpDir, "sample.bin", false);
            expect(f2 != null && "sample (1).bin".equals(f2.getName()),
                    "default overwrite=false auto-renames conflict to 'sample (1).bin'");
            File f3 = FileTransferHelper.resolveTargetFile(tmpDir, "sample.bin", true);
            expect(f3 != null && "sample.bin".equals(f3.getName()),
                    "explicit overwrite=true resolves exact target path");

            // Existing directory must not be resolved for overwrite
            File subDir = new File(tmpDir, "adir");
            subDir.mkdir();
            expect(FileTransferHelper.resolveTargetFile(tmpDir, "adir", true) == null,
                    "overwrite=true refuses existing directory target");

            // movePartToTarget safe rename & overwrite
            File partA = FileTransferHelper.stagingPartFile(tmpDir, "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789", "sample.bin");
            Files.write(partA.toPath(), "v2-payload".getBytes(StandardCharsets.UTF_8));
            File movedNoOverwrite = FileTransferHelper.movePartToTarget(partA, tmpDir, "sample.bin", false);
            expect(movedNoOverwrite != null && "sample (1).bin".equals(movedNoOverwrite.getName()),
                    "movePartToTarget(overwrite=false) preserves original and saves 'sample (1).bin'");
            expect("hello-yueyao-v1.1.0".equals(Files.readString(f1.toPath())),
                    "original sample.bin intact after non-overwrite move");

            File partB = FileTransferHelper.stagingPartFile(tmpDir, "1111111111111111111111111111111111111111111111111111111111111111", "sample.bin");
            Files.write(partB.toPath(), "v3-overwritten".getBytes(StandardCharsets.UTF_8));
            File movedOverwrite = FileTransferHelper.movePartToTarget(partB, tmpDir, "sample.bin", true);
            expect(movedOverwrite != null && "sample.bin".equals(movedOverwrite.getName())
                    && "v3-overwritten".equals(Files.readString(f1.toPath())),
                    "movePartToTarget(overwrite=true) replaces sample.bin atomically");

            // Stale .part pruning keeps fresh .part, keepFile, and regular files
            File oldPart = new File(tmpDir, ".yueyao-000000000000-old.bin.part");
            File keptOldPart = new File(tmpDir, ".yueyao-111111111111-keep.bin.part");
            File freshPart = new File(tmpDir, ".yueyao-222222222222-fresh.bin.part");
            Files.write(oldPart.toPath(), new byte[]{1});
            Files.write(keptOldPart.toPath(), new byte[]{2});
            Files.write(freshPart.toPath(), new byte[]{3});
            long tenDaysAgo = System.currentTimeMillis() - (10L * 24L * 3600L * 1000L);
            oldPart.setLastModified(tenDaysAgo);
            keptOldPart.setLastModified(tenDaysAgo);
            int pruned = FileTransferHelper.pruneStalePartFiles(tmpDir, FileTransferHelper.DEFAULT_STALE_PART_MAX_AGE_MS, keptOldPart);
            expect(pruned == 1 && !oldPart.exists() && keptOldPart.exists() && freshPart.exists() && f1.exists(),
                    "pruneStalePartFiles deletes only expired non-active .part files");

            String sha = FileTransferHelper.computeFileSha256(f1);
            expect(FileTransferHelper.isValidSha256Hex(sha), "streaming SHA-256 outputs valid 64-hex digest");
            expect(FileTransferHelper.computeFileSha256(f1, () -> true) == null,
                    "cancellable SHA-256 aborts early and returns null when cancelled");
        } finally {
            deleteTree(tmpDir);
        }
    }

    private static void testFileTransferSessionLoopback() throws Exception {
        File tmpDir = Files.createTempDirectory("yueyao-fts-e2e").toFile();
        SocketChannel[] pair = loopbackPair();
        SocketChannel server = pair[0];
        SocketChannel client = pair[1];
        AtomicBoolean locked = new AtomicBoolean(true);

        SessionWriter writer = new SessionWriter(
                server,
                "test-fts",
                new SessionWriter.Callbacks() {
                    @Override public void onWriterError(String reason, Throwable cause) {}
                    @Override public void onRequestRecoveryKeyframe(String reason) {}
                    @Override public void onCongestionSignal(boolean congested) {}
                }
        );
        writer.start();

        FileTransferSession session = new FileTransferSession(
                "test-fts",
                locked::get,
                writer,
                tmpDir,
                msg -> {},
                600L // short ACK timeout for testing ack-timeout behavior
        );

        try (FrameChannelReader reader = new FrameChannelReader(client)) {
            // 1. Locked-state refusal for list, offer, and get
            session.handleListRequest();
            FrameChannelReader.ReadResult rListLocked = reader.readFrame(2000);
            expect(rListLocked.frame != null && rListLocked.frame.type == Protocol.MSG_FILE_LIST_RESP,
                    "locked file-list returns FILE_LIST_RESP");
            Map<String, Object> listLocked = parseJson(rListLocked.frame.payload);
            expect(!FileTransferJson.optBoolean(listLocked, "ok", true)
                    && "device-locked".equals(FileTransferJson.optString(listLocked, "detail", "")),
                    "locked file-list refused with device-locked");

            byte[] sampleData = new byte[40_000];
            for (int i = 0; i < sampleData.length; i++) sampleData[i] = (byte) ((i * 31) & 0xFF);
            String sampleSha = sha256Hex(sampleData);

            session.handleFileOffer(jsonBytes(
                    "transferId", 10L, "name", "demo.bin", "size", (long) sampleData.length,
                    "sha256", sampleSha, "chunkSize", 16384, "overwrite", false
            ));
            FrameChannelReader.ReadResult rOfferLocked = reader.readFrame(2000);
            Map<String, Object> offerLocked = parseJson(rOfferLocked.frame.payload);
            expect(rOfferLocked.frame.type == Protocol.MSG_FILE_ACCEPT
                    && !FileTransferJson.optBoolean(offerLocked, "ok", true)
                    && "device-locked".equals(FileTransferJson.optString(offerLocked, "detail", "")),
                    "locked file-offer refused with device-locked");

            session.handleFileGet(jsonBytes("transferId", 11L, "name", "demo.bin", "chunkSize", 16384));
            FrameChannelReader.ReadResult rGetLocked = reader.readFrame(2000);
            Map<String, Object> getLocked = parseJson(rGetLocked.frame.payload);
            expect(rGetLocked.frame.type == Protocol.MSG_FILE_CANCEL
                    && "device-locked".equals(FileTransferJson.optString(getLocked, "reason", "")),
                    "locked file-get refused with device-locked");

            // Unlock device for normal transfer tests
            locked.set(false);

            // 2. Upload with uint32 high-bit transferId (0x80000005L) + SHA-256 verification
            long highTid = 0x80000005L;
            session.handleFileOffer(jsonBytes(
                    "transferId", highTid, "name", "demo.bin", "size", (long) sampleData.length,
                    "sha256", sampleSha, "chunkSize", 16384, "overwrite", false
            ));
            Map<String, Object> acc1 = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optBoolean(acc1, "ok", false)
                    && FileTransferJson.optLong(acc1, "transferId", -1L) == highTid
                    && FileTransferJson.optLong(acc1, "offset", -1L) == 0L,
                    "upload accepted with uint32 high-bit transferId (0x80000005)");

            // Send in 3 chunks
            session.handleFileChunk(chunkPayload(highTid, 0L, sampleData, 0, 16384));
            Map<String, Object> ack1 = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optLong(ack1, "receivedBytes", -1L) == 16384L, "chunk 1 acked (16384B)");

            session.handleFileChunk(chunkPayload(highTid, 16384L, sampleData, 16384, 16384));
            Map<String, Object> ack2 = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optLong(ack2, "receivedBytes", -1L) == 32768L, "chunk 2 acked (32768B)");

            session.handleFileChunk(chunkPayload(highTid, 32768L, sampleData, 32768, sampleData.length - 32768));
            Map<String, Object> ack3 = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optLong(ack3, "receivedBytes", -1L) == sampleData.length, "chunk 3 acked (full size)");

            FrameChannelReader.ReadResult doneFrame1 = reader.readFrame(2000);
            Map<String, Object> done1 = parseJson(doneFrame1.frame.payload);
            expect(doneFrame1.frame.type == Protocol.MSG_FILE_DONE
                    && FileTransferJson.optBoolean(done1, "ok", false)
                    && sampleSha.equals(FileTransferJson.optString(done1, "sha256", ""))
                    && "demo.bin".equals(FileTransferJson.optString(done1, "savedName", "")),
                    "upload finalized with matching SHA-256 and savedName=demo.bin");

            // 3. Conflict auto-rename when overwrite=false + empty 0-byte upload
            String emptySha = sha256Hex(new byte[0]);
            session.handleFileOffer(jsonBytes(
                    "transferId", 20L, "name", "demo.bin", "size", 0L,
                    "sha256", emptySha, "chunkSize", 16384, "overwrite", false
            ));
            Map<String, Object> accEmpty = parseJson(reader.readFrame(2000).frame.payload);
            Map<String, Object> doneEmpty = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optBoolean(accEmpty, "ok", false)
                    && FileTransferJson.optBoolean(doneEmpty, "ok", false)
                    && "demo (1).bin".equals(FileTransferJson.optString(doneEmpty, "savedName", "")),
                    "0-byte upload auto-renamed conflict to 'demo (1).bin' and finalized immediately");

            // 4. Interrupted upload resume via .part -> re-offer resumes at exact mid-offset!
            session.handleFileOffer(jsonBytes(
                    "transferId", 30L, "name", "resumable.bin", "size", (long) sampleData.length,
                    "sha256", sampleSha, "chunkSize", 16384, "overwrite", true
            ));
            reader.readFrame(2000); // accept(offset=0)
            session.handleFileChunk(chunkPayload(30L, 0L, sampleData, 0, 16384));
            reader.readFrame(2000); // ack(16384)

            // Re-offer same file under new transferId (simulating reconnect without cancel) -> must resume at 16384
            session.handleFileOffer(jsonBytes(
                    "transferId", 31L, "name", "resumable.bin", "size", (long) sampleData.length,
                    "sha256", sampleSha, "chunkSize", 16384, "overwrite", true
            ));
            Map<String, Object> accResume = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optBoolean(accResume, "ok", false)
                    && FileTransferJson.optBoolean(accResume, "resumed", false)
                    && FileTransferJson.optLong(accResume, "offset", -1L) == 16384L,
                    "re-offer resumed from existing .part at offset=16384");

            session.handleFileChunk(chunkPayload(31L, 16384L, sampleData, 16384, sampleData.length - 16384));
            reader.readFrame(2000); // ack
            Map<String, Object> doneResume = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optBoolean(doneResume, "ok", false)
                    && sampleSha.equals(FileTransferJson.optString(doneResume, "sha256", "")),
                    "resumed upload verified full-file SHA-256 across .part boundary");

            // 5. Complete .part already on disk (existing == size): valid SHA finalizes immediately; bad SHA resets to 0
            File preCompletePart = FileTransferHelper.stagingPartFile(tmpDir, sampleSha, "already_done.bin");
            Files.write(preCompletePart.toPath(), sampleData);
            session.handleFileOffer(jsonBytes(
                    "transferId", 32L, "name", "already_done.bin", "size", (long) sampleData.length,
                    "sha256", sampleSha, "chunkSize", 16384, "overwrite", true
            ));
            Map<String, Object> accFullPart = parseJson(reader.readFrame(2000).frame.payload);
            Map<String, Object> doneFullPart = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optBoolean(accFullPart, "ok", false)
                    && FileTransferJson.optLong(accFullPart, "offset", -1L) == sampleData.length
                    && FileTransferJson.optBoolean(doneFullPart, "ok", false),
                    "complete valid .part on disk finalizes immediately without re-sending");

            File corruptFullPart = FileTransferHelper.stagingPartFile(tmpDir, sampleSha, "corrupt_part.bin");
            byte[] badBytes = Arrays.copyOf(sampleData, sampleData.length);
            badBytes[0] ^= 0xFF;
            Files.write(corruptFullPart.toPath(), badBytes);
            session.handleFileOffer(jsonBytes(
                    "transferId", 33L, "name", "corrupt_part.bin", "size", (long) sampleData.length,
                    "sha256", sampleSha, "chunkSize", 16384, "overwrite", true
            ));
            Map<String, Object> accCorruptReset = parseJson(reader.readFrame(2000).frame.payload);
            expect(FileTransferJson.optBoolean(accCorruptReset, "ok", false)
                    && !FileTransferJson.optBoolean(accCorruptReset, "resumed", true)
                    && FileTransferJson.optLong(accCorruptReset, "offset", -1L) == 0L,
                    "corrupted complete .part discarded and restarted cleanly at offset=0");

            // Explicit cancel deletes active .part
            session.handleFileCancel(jsonBytes("transferId", 33L, "reason", "user-cancelled"));
            // Send list request to synchronize with recvExecutor queue
            session.handleListRequest();
            reader.readFrame(2000);
            expect(!corruptFullPart.exists(), "explicit file-cancel deleted active .part file");

            // 6. Error states: zero-byte chunk on non-empty upload & SHA-256 mismatch
            session.handleFileOffer(jsonBytes(
                    "transferId", 40L, "name", "zero_chunk.bin", "size", 100L,
                    "sha256", sampleSha, "chunkSize", 16384, "overwrite", true
            ));
            reader.readFrame(2000); // accept
            session.handleFileChunk(chunkPayload(40L, 0L, new byte[0], 0, 0));
            Map<String, Object> doneZeroChunk = parseJson(reader.readFrame(2000).frame.payload);
            expect(!FileTransferJson.optBoolean(doneZeroChunk, "ok", true)
                    && "invalid-chunk".equals(FileTransferJson.optString(doneZeroChunk, "detail", "")),
                    "0-byte chunk on non-empty upload rejected with invalid-chunk");

            session.handleFileOffer(jsonBytes(
                    "transferId", 41L, "name", "bad_sha.bin", "size", (long) badBytes.length,
                    "sha256", sampleSha, "chunkSize", 65536, "overwrite", true
            ));
            reader.readFrame(2000); // accept
            session.handleFileChunk(chunkPayload(41L, 0L, badBytes, 0, badBytes.length));
            reader.readFrame(2000); // ack
            Map<String, Object> doneBadSha = parseJson(reader.readFrame(2000).frame.payload);
            expect(!FileTransferJson.optBoolean(doneBadSha, "ok", true)
                    && "sha256-mismatch".equals(FileTransferJson.optString(doneBadSha, "detail", "")),
                    "SHA-256 mismatch detected and reported with detail=sha256-mismatch");
            expect(!new File(tmpDir, "bad_sha.bin").exists(), "corrupt upload never moved to final filename");

            // 7. Download with resume offset + SHA-256 verification
            session.handleFileGet(jsonBytes("transferId", 50L, "name", "demo.bin", "chunkSize", 16384));
            FrameChannelReader.ReadResult dlOfferFrame = reader.readFrame(2000);
            Map<String, Object> dlOffer = parseJson(dlOfferFrame.frame.payload);
            expect(dlOfferFrame.frame.type == Protocol.MSG_FILE_OFFER
                    && FileTransferJson.optLong(dlOffer, "size", -1L) == sampleData.length
                    && sampleSha.equals(FileTransferJson.optString(dlOffer, "sha256", "")),
                    "download file-offer reports exact size and SHA-256");

            // Accept starting at offset=16384 (resumed download!)
            session.handleFileAccept(jsonBytes(
                    "transferId", 50L, "ok", true, "offset", 16384L, "resumed", true, "windowChunks", 4
            ));
            byte[] receivedRest = new byte[sampleData.length - 16384];
            int recPos = 0;
            while (recPos < receivedRest.length) {
                FrameChannelReader.ReadResult cf = reader.readFrame(2000);
                expect(cf.frame != null && cf.frame.type == Protocol.MSG_FILE_CHUNK, "received download chunk");
                ByteBuffer bb = ByteBuffer.wrap(cf.frame.payload).order(ByteOrder.BIG_ENDIAN);
                long tid = bb.getInt() & 0xFFFFFFFFL;
                long off = bb.getLong();
                int len = cf.frame.payload.length - 12;
                expect(tid == 50L && off == 16384L + recPos, "download chunk offset sequential (" + off + ")");
                System.arraycopy(cf.frame.payload, 12, receivedRest, recPos, len);
                recPos += len;
                session.handleFileAck(jsonBytes("transferId", 50L, "receivedBytes", 16384L + recPos));
            }
            expect(Arrays.equals(receivedRest, Arrays.copyOfRange(sampleData, 16384, sampleData.length)),
                    "resumed download bytes match original file tail byte-for-byte");
            session.handleFileDone(jsonBytes("transferId", 50L, "ok", true, "sha256", sampleSha, "size", (long) sampleData.length));

            // 8. Download when file is truncated before streaming -> cancels with file-changed (no silent hang!)
            File shrinkFile = new File(tmpDir, "shrink.bin");
            Files.write(shrinkFile.toPath(), sampleData);
            session.handleFileGet(jsonBytes("transferId", 51L, "name", "shrink.bin", "chunkSize", 16384));
            reader.readFrame(2000); // file-offer
            // Truncate file on disk before client accepts
            try (RandomAccessFile raf = new RandomAccessFile(shrinkFile, "rw")) {
                raf.setLength(100);
            }
            session.handleFileAccept(jsonBytes("transferId", 51L, "ok", true, "offset", 0L, "windowChunks", 4));
            FrameChannelReader.ReadResult shrinkCancel = reader.readFrame(2000);
            Map<String, Object> shrinkCancelMap = parseJson(shrinkCancel.frame.payload);
            expect(shrinkCancel.frame.type == Protocol.MSG_FILE_CANCEL
                    && "file-changed".equals(FileTransferJson.optString(shrinkCancelMap, "reason", "")),
                    "truncated file during download emits file-cancel(file-changed) instead of hanging");

            // 9. Lock transition between file-get offer and file-accept -> refused with device-locked!
            session.handleFileGet(jsonBytes("transferId", 52L, "name", "demo.bin", "chunkSize", 16384));
            reader.readFrame(2000); // file-offer
            locked.set(true);
            session.handleFileAccept(jsonBytes("transferId", 52L, "ok", true, "offset", 0L, "windowChunks", 4));
            FrameChannelReader.ReadResult lockAcceptCancel = reader.readFrame(2000);
            Map<String, Object> lockAcceptMap = parseJson(lockAcceptCancel.frame.payload);
            expect(lockAcceptCancel.frame.type == Protocol.MSG_FILE_CANCEL
                    && "device-locked".equals(FileTransferJson.optString(lockAcceptMap, "reason", "")),
                    "device locked before file-accept refuses download with file-cancel(device-locked)");
            locked.set(false);

            // 10. Download ACK timeout cancels cleanly and clears activeDownload
            byte[] bigForTimeout = new byte[16384 * 3];
            File bigFile = new File(tmpDir, "ack_timeout.bin");
            Files.write(bigFile.toPath(), bigForTimeout);
            session.handleFileGet(jsonBytes("transferId", 53L, "name", "ack_timeout.bin", "chunkSize", 16384));
            reader.readFrame(2000); // file-offer
            // Accept with windowChunks=1 and NEVER send file-ack -> triggers 600ms ack-timeout!
            session.handleFileAccept(jsonBytes("transferId", 53L, "ok", true, "offset", 0L, "windowChunks", 1));
            boolean sawAckTimeout = false;
            long deadline = System.currentTimeMillis() + 3000L;
            while (System.currentTimeMillis() < deadline) {
                FrameChannelReader.ReadResult rf = reader.readFrame(1000);
                if (rf.frame != null && rf.frame.type == Protocol.MSG_FILE_CANCEL) {
                    Map<String, Object> cm = parseJson(rf.frame.payload);
                    if ("ack-timeout".equals(FileTransferJson.optString(cm, "reason", ""))) {
                        sawAckTimeout = true;
                        break;
                    }
                }
            }
            expect(sawAckTimeout, "stalled download without ACKs emits file-cancel(ack-timeout)");

            // 11. Mid-upload device lock aborts with device-locked and preserves .part for post-unlock resume
            byte[] midLockData = new byte[16384 * 2];
            for (int i = 0; i < midLockData.length; i++) {
                midLockData[i] = (byte) ((i * 53 + 7) & 0xFF);
            }
            String midLockSha = sha256Hex(midLockData);
            session.handleFileOffer(jsonBytes(
                    "transferId", 54L,
                    "name", "midlock_up.bin",
                    "size", midLockData.length,
                    "sha256", midLockSha,
                    "chunkSize", 16384,
                    "overwrite", false
            ));
            FrameChannelReader.ReadResult mlAccept = reader.readFrame(2000);
            expect(mlAccept.frame != null && mlAccept.frame.type == Protocol.MSG_FILE_ACCEPT
                    && FileTransferJson.optBoolean(parseJson(mlAccept.frame.payload), "ok", false),
                    "mid-lock upload accepted while unlocked");
            session.handleFileChunk(chunkPayload(54L, 0L, midLockData, 0, 16384));
            FrameChannelReader.ReadResult mlAck = reader.readFrame(2000);
            expect(mlAck.frame != null && mlAck.frame.type == Protocol.MSG_FILE_ACK,
                    "mid-lock upload first chunk acked before lock");

            // Device locks before second chunk arrives
            locked.set(true);
            session.handleFileChunk(chunkPayload(54L, 16384L, midLockData, 16384, midLockData.length - 16384));
            FrameChannelReader.ReadResult mlDone = reader.readFrame(2000);
            Map<String, Object> mlDoneMap = parseJson(mlDone.frame.payload);
            expect(mlDone.frame.type == Protocol.MSG_FILE_DONE
                    && !FileTransferJson.optBoolean(mlDoneMap, "ok", true)
                    && "device-locked".equals(FileTransferJson.optString(mlDoneMap, "detail", "")),
                    "mid-upload device lock aborts chunk with FILE_DONE(detail=device-locked)");
            File midLockPart = FileTransferHelper.stagingPartFile(tmpDir, midLockSha, "midlock_up.bin");
            expect(midLockPart.isFile() && midLockPart.length() == 16384L,
                    "mid-upload device lock preserves .part for post-unlock resume");
            expect(FileTransferHelper.isSafeStagingPartFile(tmpDir, midLockPart),
                    "isSafeStagingPartFile accepts valid staging .part inside transferDir");
            File outsidePart = new File(tmpDir.getParentFile(), ".yueyao-000000000000-escape.part");
            expect(!FileTransferHelper.isSafeStagingPartFile(tmpDir, outsidePart),
                    "isSafeStagingPartFile rejects path outside transferDir");

            // Unlock and resume cleanly from 16384
            locked.set(false);
            session.handleFileOffer(jsonBytes(
                    "transferId", 55L,
                    "name", "midlock_up.bin",
                    "size", midLockData.length,
                    "sha256", midLockSha,
                    "chunkSize", 16384,
                    "overwrite", false
            ));
            FrameChannelReader.ReadResult mlResumeAccept = reader.readFrame(2000);
            Map<String, Object> mlResumeMap = parseJson(mlResumeAccept.frame.payload);
            expect(FileTransferJson.optBoolean(mlResumeMap, "ok", false)
                    && FileTransferJson.optBoolean(mlResumeMap, "resumed", false)
                    && FileTransferJson.optLong(mlResumeMap, "offset", -1L) == 16384L,
                    "re-offer after unlock resumes mid-locked upload from offset=16384");
            session.handleFileChunk(chunkPayload(55L, 16384L, midLockData, 16384, midLockData.length - 16384));
            reader.readFrame(2000); // ack
            FrameChannelReader.ReadResult mlFinal = reader.readFrame(2000);
            Map<String, Object> mlFinalMap = parseJson(mlFinal.frame.payload);
            expect(mlFinal.frame.type == Protocol.MSG_FILE_DONE
                    && FileTransferJson.optBoolean(mlFinalMap, "ok", false)
                    && midLockSha.equals(FileTransferJson.optString(mlFinalMap, "sha256", "")),
                    "resumed upload after unlock completes with verified SHA-256");

            // 12. Mid-download device lock aborts streaming with file-cancel(device-locked)
            byte[] midDlData = new byte[16384 * 3];
            File midDlFile = new File(tmpDir, "midlock_dl.bin");
            Files.write(midDlFile.toPath(), midDlData);
            session.handleFileGet(jsonBytes("transferId", 56L, "name", "midlock_dl.bin", "chunkSize", 16384));
            reader.readFrame(2000); // file-offer
            // Accept with windowChunks=1 so stream pauses after chunk 1 waiting for ACK
            session.handleFileAccept(jsonBytes("transferId", 56L, "ok", true, "offset", 0L, "windowChunks", 1));
            FrameChannelReader.ReadResult dlChunk1 = reader.readFrame(2000);
            expect(dlChunk1.frame != null && dlChunk1.frame.type == Protocol.MSG_FILE_CHUNK,
                    "mid-lock download delivers chunk 1 while unlocked");
            // Lock device, then send ACK to release window -> stream loop must abort with device-locked!
            locked.set(true);
            session.handleFileAck(jsonBytes("transferId", 56L, "receivedBytes", 16384L));
            FrameChannelReader.ReadResult dlLockCancel = reader.readFrame(2000);
            Map<String, Object> dlLockCancelMap = parseJson(dlLockCancel.frame.payload);
            expect(dlLockCancel.frame != null
                    && dlLockCancel.frame.type == Protocol.MSG_FILE_CANCEL
                    && "device-locked".equals(FileTransferJson.optString(dlLockCancelMap, "reason", "")),
                    "mid-download device lock aborts stream with file-cancel(device-locked)");
            locked.set(false);
        } finally {
            session.close();
            writer.close();
            server.close();
            client.close();
            deleteTree(tmpDir);
        }
    }

    private static void testWriteStallTimeout() throws Exception {
        SocketChannel[] pair = loopbackPair();
        SocketChannel server = pair[0];
        SocketChannel client = pair[1];
        try {
            server.socket().setSendBufferSize(16384);
            client.socket().setReceiveBufferSize(16384);
        } catch (Throwable ignored) {}

        CountDownLatch errLatch = new CountDownLatch(1);
        AtomicReference<String> errMsg = new AtomicReference<>("");

        SessionWriter writer = new SessionWriter(
                server,
                "test-stall",
                new SessionWriter.Callbacks() {
                    @Override public void onWriterError(String reason, Throwable cause) {
                        errMsg.set(reason + ":" + (cause != null ? cause.getMessage() : ""));
                        errLatch.countDown();
                    }
                    @Override public void onRequestRecoveryKeyframe(String reason) {}
                    @Override public void onCongestionSignal(boolean congested) {}
                },
                64, 4, 2, 128 * 1024, 1200L
        );
        writer.start();

        byte[] bigFrame = new byte[128 * 1024];
        long start = System.currentTimeMillis();
        while (!errLatch.await(15, TimeUnit.MILLISECONDS) && System.currentTimeMillis() - start < 6000L) {
            writer.enqueueVideo(System.nanoTime() / 1000L, true, bigFrame);
        }
        long elapsed = System.currentTimeMillis() - start;
        expect(errLatch.getCount() == 0, "write-stall timeout fired on unreadable client (" + elapsed + "ms, " + errMsg.get() + ")");
        expect(writer.isClosed(), "writer marked closed after write-stall timeout");

        writer.close();
        server.close();
        client.close();
    }

    private static void testFrameChannelReaderPartialTimeout() throws Exception {
        SocketChannel[] pair = loopbackPair();
        SocketChannel server = pair[0];
        SocketChannel client = pair[1];

        try (FrameChannelReader reader = new FrameChannelReader(server)) {
            ByteBuffer full = Protocol.encodeFrameBuffer(Protocol.MSG_SET_QUALITY, "{\"preset\":\"native\"}".getBytes(StandardCharsets.UTF_8));
            byte[] all = new byte[full.remaining()];
            full.get(all);

            client.write(ByteBuffer.wrap(all, 0, 5));
            FrameChannelReader.ReadResult r1 = reader.readFrame(120);
            expect(r1.timeout, "partial header produces clean TIMEOUT");

            client.write(ByteBuffer.wrap(all, 5, 6));
            FrameChannelReader.ReadResult r2 = reader.readFrame(120);
            expect(r2.timeout, "partial payload produces clean TIMEOUT without losing bytes");

            client.write(ByteBuffer.wrap(all, 11, all.length - 11));
            FrameChannelReader.ReadResult r3 = reader.readFrame(1000);
            expect(!r3.timeout && !r3.eof && r3.frame != null, "complete frame assembled after multiple partial timeouts");
            expect(r3.frame != null && r3.frame.type == Protocol.MSG_SET_QUALITY, "assembled frame has exact type MSG_SET_QUALITY");
            expect(r3.frame != null && new String(r3.frame.payload, StandardCharsets.UTF_8).equals("{\"preset\":\"native\"}"),
                    "assembled frame payload matches byte-for-byte");
        } finally {
            server.close();
            client.close();
        }
    }

    public static void main(String[] args) throws Exception {
        System.out.println("=== YueYao v1.1.0 Daemon Transport, Lock-Screen & File-Transfer Unit Tests ===");
        testPriorityAndVideoDrop();
        testFileQueueBoundedBackpressure();
        testWriteStallTimeout();
        testFrameChannelReaderPartialTimeout();
        testLockScreenRateLimiter();
        testFileTransferHelperSecurityAndHash();
        testFileTransferSessionLoopback();
        System.out.println("Summary: " + passed + " passed, " + failed + " failed");
        if (failed > 0) {
            System.exit(1);
        }
    }
}
