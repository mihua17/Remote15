package com.dandan.remote15.daemon;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Pure JDK unit tests for YueYao v1.0.1 daemon transport primitives:
 * - SessionWriter strict priority (P0 control/pong > P1 audio > P2 video)
 * - SessionWriter bounded video queue & keyframe-aware drop policy
 * - SessionWriter write-stall timeout (dead-client detection)
 * - FrameChannelReader timeout resilience without partial-frame desync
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

        writer.start();
        try (FrameChannelReader reader = new FrameChannelReader(client)) {
            List<Byte> types = new ArrayList<>();
            for (int i = 0; i < 3; i++) {
                FrameChannelReader.ReadResult r = reader.readFrame(2000);
                if (r.frame != null) {
                    types.add(r.frame.type);
                }
            }
            expect(types.size() == 3, "received all 3 prioritized frames");
            expect(types.get(0) == Protocol.MSG_PONG, "P0 control (PONG) drained BEFORE audio & video");
            expect(types.get(1) == Protocol.MSG_AUDIO_FRAME, "P1 audio drained BEFORE video");
            expect(types.get(2) == Protocol.MSG_VIDEO_FRAME, "P2 video (latest IDR) drained after control & audio");
        } finally {
            writer.close();
            server.close();
            client.close();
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
        System.out.println("=== YueYao v1.0.1 Daemon Transport Unit Tests ===");
        testPriorityAndVideoDrop();
        testWriteStallTimeout();
        testFrameChannelReaderPartialTimeout();
        System.out.println("Summary: " + passed + " passed, " + failed + " failed");
        if (failed > 0) {
            System.exit(1);
        }
    }
}
