package com.dandan.remote15.daemon;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Pure JDK unit tests for YueYao v1.1.0 daemon transport, lock-screen security, and file-transfer primitives:
 * - SessionWriter strict 4-lane priority (P0 control/pong > P1 audio > P2 video > P3 file chunks)
 * - SessionWriter bounded video queue & keyframe-aware drop policy
 * - SessionWriter bounded P3 file queue backpressure (lossless, never drops chunks)
 * - SessionWriter write-stall timeout (dead-client detection)
 * - FrameChannelReader timeout resilience without partial-frame desync
 * - LockScreenRateLimiter min-interval, burst cap + cooldown, and unlock reset
 * - FileTransferHelper filename sanitization, traversal rejection, conflict policy, and streaming SHA-256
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

        // Enqueue BEFORE starting writer thread so we deterministically verify strict priority ordering
        byte[] pFrame = new byte[1024];
        byte[] kfData = new byte[2048];
        writer.enqueueVideo(1000L, true, kfData);       // queued video #1 (IDR)
        writer.enqueueVideo(2000L, false, pFrame);      // queued video #2 (P)
        writer.enqueueVideo(3000L, false, pFrame);      // exceeds maxVideoFrames=2 -> dropped + droppingUntilKeyframe=true
        writer.enqueueVideo(4000L, false, pFrame);      // dropped because droppingUntilKeyframe=true
        writer.enqueueAudio(1500L, new byte[]{1, 2, 3});
        writer.enqueueControl(Protocol.MSG_PONG, new byte[]{0, 0, 0, 42});

        expect(writer.getDroppedVideoFrames() == 2, "bounded video queue dropped 2 excess P-frames");
        expect(writer.isDroppingUntilKeyframe(), "droppingUntilKeyframe set after video overflow");

        // Enqueue a fresh IDR -> clears stale queued video frames (2) and resets droppingUntilKeyframe
        writer.enqueueVideo(5000L, true, kfData);
        expect(writer.getDroppedVideoFrames() == 4, "fresh IDR replaced 2 stale queued video frames");
        expect(!writer.isDroppingUntilKeyframe(), "fresh IDR cleared droppingUntilKeyframe");

        // Enqueue a P3 file chunk BEFORE starting writer -> must drain LAST after P0, P1, and P2!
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
        // Writer not started -> 3rd chunk must time out (bounded to maxFileQueue=2) instead of growing unbounded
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

        clock.addAndGet(150L); // t=1200
        expect(lim.tryAcquire().allowed, "lock-screen event #2 allowed after >=200ms");
        clock.addAndGet(250L); // t=1450
        expect(lim.tryAcquire().allowed, "lock-screen event #3 allowed");
        clock.addAndGet(250L); // t=1700
        expect(lim.tryAcquire().allowed, "lock-screen event #4 allowed (reaches burst cap 4)");

        clock.addAndGet(300L); // t=2000 -> 5th within 5s window -> triggers 3s cooldown
        LockScreenRateLimiter.Decision dBurst = lim.tryAcquire();
        expect(!dBurst.allowed && "burst-cooldown".equals(dBurst.reason) && dBurst.retryAfterMs == 3000L,
                "5th event within burst window triggers 3000ms burst-cooldown");

        clock.addAndGet(1500L); // t=3500 -> still in cooldown
        expect(!lim.tryAcquire().allowed, "event during cooldown still rejected");

        clock.addAndGet(1500L); // t=5000 -> cooldown expired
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
        expect(FileTransferHelper.sanitizeFileName("bad\0name") == null, "NUL byte rejected");
        expect(FileTransferHelper.sanitizeFileName("") == null, "empty filename rejected");

        File tmpDir = Files.createTempDirectory("yueyao-ft-test").toFile();
        try {
            File f1 = FileTransferHelper.resolveTargetFile(tmpDir, "sample.bin", false);
            expect(f1 != null && "sample.bin".equals(f1.getName()), "first file keeps original name");
            try (FileOutputStream fos = new FileOutputStream(f1)) {
                fos.write("hello-yueyao-v1.1.0".getBytes("UTF-8"));
            }
            File f2 = FileTransferHelper.resolveTargetFile(tmpDir, "sample.bin", false);
            expect(f2 != null && "sample (1).bin".equals(f2.getName()),
                    "default overwrite=false auto-renames conflict to 'sample (1).bin'");
            File f3 = FileTransferHelper.resolveTargetFile(tmpDir, "sample.bin", true);
            expect(f3 != null && "sample.bin".equals(f3.getName()),
                    "explicit overwrite=true resolves exact target path");

            String sha = FileTransferHelper.computeFileSha256(f1);
            expect(FileTransferHelper.isValidSha256Hex(sha), "streaming SHA-256 outputs valid 64-hex digest");
            expect(sha.length() == 64, "SHA-256 hex length is 64");
        } finally {
            File[] list = tmpDir.listFiles();
            if (list != null) {
                for (File c : list) c.delete();
            }
            tmpDir.delete();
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

        // Feed large IDR frames while client NEVER reads -> fills loopback buffer -> triggers 1200ms stall timeout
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
            ByteBuffer full = Protocol.encodeFrameBuffer(Protocol.MSG_SET_QUALITY, "{\"preset\":\"native\"}".getBytes("UTF-8"));
            byte[] all = new byte[full.remaining()];
            full.get(all);

            // Send only first 5 bytes of header, then trigger a read timeout!
            client.write(ByteBuffer.wrap(all, 0, 5));
            FrameChannelReader.ReadResult r1 = reader.readFrame(120);
            expect(r1.timeout, "partial header produces clean TIMEOUT");

            // Send next 6 bytes (rest of header + partial payload), trigger another timeout!
            client.write(ByteBuffer.wrap(all, 5, 6));
            FrameChannelReader.ReadResult r2 = reader.readFrame(120);
            expect(r2.timeout, "partial payload produces clean TIMEOUT without losing bytes");

            // Send remaining bytes -> frame must assemble intact with ZERO desync!
            client.write(ByteBuffer.wrap(all, 11, all.length - 11));
            FrameChannelReader.ReadResult r3 = reader.readFrame(1000);
            expect(!r3.timeout && !r3.eof && r3.frame != null, "complete frame assembled after multiple partial timeouts");
            expect(r3.frame != null && r3.frame.type == Protocol.MSG_SET_QUALITY, "assembled frame has exact type MSG_SET_QUALITY");
            expect(r3.frame != null && new String(r3.frame.payload, "UTF-8").equals("{\"preset\":\"native\"}"),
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
        System.out.println("Summary: " + passed + " passed, " + failed + " failed");
        if (failed > 0) {
            System.exit(1);
        }
    }
}
