package com.dandan.remote15.daemon;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.SelectionKey;
import java.nio.channels.Selector;
import java.nio.channels.SocketChannel;
import java.util.ArrayDeque;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * Dedicated non-blocking priority socket writer for a single Remote15 session.
 *
 * Guarantees:
 * - Strict 4-lane priority: Control/Heartbeat (P0) > Audio (P1) > Video (P2) > File Chunks (P3).
 * - Producers (encoder, audio, read loop) NEVER block on socket I/O; enqueue is O(1) in-memory.
 * - Bounded file chunk queue (P3) applies backpressure ONLY to the background file-transfer thread
 *   and yields whenever higher-priority lanes have frames or congestion/backpressure is active.
 * - Bounded video queue. Under socket write backpressure OR end-to-end
 *   congestion (e.g. Tailscale userspace loopback queue), drops non-keyframes cleanly until the
 *   next IDR keyframe and requests a recovery keyframe once backpressure clears.
 * - Exact write-stall timeout (dead-client detection) via NIO Selector OP_WRITE so a half-open
 *   or permanently paused client can never wedge the writer thread.
 */
public final class SessionWriter {
    public interface Callbacks {
        void onWriterError(String reason, Throwable cause);
        void onRequestRecoveryKeyframe(String reason);
        void onCongestionSignal(boolean congested);
    }

    public static final int DEFAULT_MAX_CONTROL_QUEUE = 256;
    public static final int DEFAULT_MAX_AUDIO_QUEUE = 16;
    public static final int DEFAULT_MAX_VIDEO_FRAMES = 16;
    public static final int DEFAULT_MAX_VIDEO_BYTES = 1024 * 1024;
    public static final int DEFAULT_MAX_FILE_QUEUE = 4;
    public static final long DEFAULT_WRITE_STALL_TIMEOUT_MS = 8_000L;
    private static final long WRITE_BACKPRESSURE_STALL_MS = 250L;
    private static final long BACKPRESSURE_WRITE_THRESHOLD_MS = 250L;
    private static final long RECOVERY_KF_MIN_INTERVAL_MS = 1500L;

    private static final class VideoItem {
        final ByteBuffer packet;
        final boolean keyFrame;
        final int bytes;

        VideoItem(ByteBuffer packet, boolean keyFrame) {
            this.packet = packet;
            this.keyFrame = keyFrame;
            this.bytes = packet.remaining();
        }
    }

    private final SocketChannel channel;
    private final String peer;
    private final Callbacks callbacks;
    private final int maxControlQueue;
    private final int maxAudioQueue;
    private final int maxVideoFrames;
    private final int maxVideoBytes;
    private final int maxFileQueue;
    private final long writeStallTimeoutMs;

    private final Object queueLock = new Object();
    private final ArrayDeque<ByteBuffer> controlQueue = new ArrayDeque<>();
    private final ArrayDeque<ByteBuffer> audioQueue = new ArrayDeque<>();
    private final ArrayDeque<VideoItem> videoQueue = new ArrayDeque<>();
    private final ArrayDeque<ByteBuffer> fileQueue = new ArrayDeque<>();
    private int videoQueueBytes = 0;
    private boolean droppingUntilKeyframe = false;
    private boolean needRecoveryKeyframe = false;
    private boolean externalCongested = false;
    private boolean writeBackpressured = false;
    private long lastBackpressureMs = 0L;
    private long lastRecoveryKfRequestMs = 0L;
    private long lastCongestedKeyframeSentMs = 0L;
    private static final long CONGESTED_KEYFRAME_MIN_INTERVAL_MS = 1200L;

    private final AtomicBoolean closed = new AtomicBoolean(false);
    private final AtomicLong droppedVideoFrames = new AtomicLong(0);
    private final AtomicLong droppedAudioFrames = new AtomicLong(0);
    private final AtomicLong sentVideoFrames = new AtomicLong(0);
    private final AtomicLong sentAudioFrames = new AtomicLong(0);
    private final AtomicLong sentControlFrames = new AtomicLong(0);
    private final AtomicLong sentFileChunks = new AtomicLong(0);
    private final AtomicLong sentBytes = new AtomicLong(0);

    private volatile Selector writeSelector;
    private final Thread writerThread;

    public SessionWriter(SocketChannel channel, String peer, Callbacks callbacks) {
        this(
                channel,
                peer,
                callbacks,
                DEFAULT_MAX_CONTROL_QUEUE,
                DEFAULT_MAX_AUDIO_QUEUE,
                DEFAULT_MAX_VIDEO_FRAMES,
                DEFAULT_MAX_VIDEO_BYTES,
                DEFAULT_WRITE_STALL_TIMEOUT_MS
        );
    }

    public SessionWriter(
            SocketChannel channel,
            String peer,
            Callbacks callbacks,
            int maxControlQueue,
            int maxAudioQueue,
            int maxVideoFrames,
            int maxVideoBytes,
            long writeStallTimeoutMs
    ) {
        this(
                channel,
                peer,
                callbacks,
                maxControlQueue,
                maxAudioQueue,
                maxVideoFrames,
                maxVideoBytes,
                DEFAULT_MAX_FILE_QUEUE,
                writeStallTimeoutMs
        );
    }

    public SessionWriter(
            SocketChannel channel,
            String peer,
            Callbacks callbacks,
            int maxControlQueue,
            int maxAudioQueue,
            int maxVideoFrames,
            int maxVideoBytes,
            int maxFileQueue,
            long writeStallTimeoutMs
    ) {
        this.channel = channel;
        this.peer = peer;
        this.callbacks = callbacks;
        this.maxControlQueue = Math.max(16, maxControlQueue);
        this.maxAudioQueue = Math.max(2, maxAudioQueue);
        this.maxVideoFrames = Math.max(1, maxVideoFrames);
        this.maxVideoBytes = Math.max(64 * 1024, maxVideoBytes);
        this.maxFileQueue = Math.max(1, maxFileQueue);
        this.writeStallTimeoutMs = Math.max(1000L, writeStallTimeoutMs);
        this.writerThread = new Thread(this::writeLoop, "remote15-writer-" + peer);
    }

    public void start() {
        writerThread.start();
    }

    public boolean isClosed() {
        return closed.get();
    }

    public long getDroppedVideoFrames() {
        return droppedVideoFrames.get();
    }

    public long getDroppedAudioFrames() {
        return droppedAudioFrames.get();
    }

    public long getSentVideoFrames() {
        return sentVideoFrames.get();
    }

    public long getSentBytes() {
        return sentBytes.get();
    }

    public long getSentControlFrames() {
        return sentControlFrames.get();
    }

    public long getSentFileChunks() {
        return sentFileChunks.get();
    }

    public int getFileQueueLength() {
        synchronized (queueLock) {
            return fileQueue.size();
        }
    }

    /**
     * Waits briefly for all currently queued P0 control frames to be written to the socket
     * (used before closing after auth rejection so auth-result=0 is delivered reliably).
     */
    public void awaitControlDrain(long timeoutMs) {
        long deadline = System.currentTimeMillis() + Math.max(1L, timeoutMs);
        synchronized (queueLock) {
            while (!closed.get() && !controlQueue.isEmpty()) {
                long rem = deadline - System.currentTimeMillis();
                if (rem <= 0) break;
                try {
                    queueLock.wait(Math.min(rem, 20L));
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
        }
    }

    public int getVideoQueueLength() {
        synchronized (queueLock) {
            return videoQueue.size();
        }
    }

    public boolean isDroppingUntilKeyframe() {
        synchronized (queueLock) {
            return droppingUntilKeyframe;
        }
    }

    /**
     * External congestion hint (e.g. from end-to-end RTT / unanswered server ping age when
     * proxied through Tailscale userspace loopback). When true, drops non-keyframes until
     * congestion subsides and then requests a clean IDR keyframe.
     */
    public void setExternalCongested(boolean congested) {
        boolean requestKf = false;
        synchronized (queueLock) {
            if (this.externalCongested == congested) {
                return;
            }
            this.externalCongested = congested;
            if (congested) {
                if (!videoQueue.isEmpty()) {
                    droppedVideoFrames.addAndGet(videoQueue.size());
                    videoQueue.clear();
                    videoQueueBytes = 0;
                }
                droppingUntilKeyframe = true;
                needRecoveryKeyframe = true;
            } else if (droppingUntilKeyframe && !writeBackpressured) {
                requestKf = shouldRequestRecoveryKeyframeLocked(System.currentTimeMillis());
            }
            if (!congested) {
                queueLock.notifyAll();
            }
        }
        if (requestKf && callbacks != null) {
            callbacks.onRequestRecoveryKeyframe("congestion-cleared");
        }
    }

    /**
     * Enqueues a P0 control/heartbeat message (never dropped by video/audio load).
     */
    public boolean enqueueControl(byte type, byte[] payload) {
        if (closed.get()) {
            return false;
        }
        ByteBuffer pkt = Protocol.encodeFrameBuffer(type, payload);
        boolean overflow = false;
        synchronized (queueLock) {
            if (closed.get()) {
                return false;
            }
            // When video-config changes (quality/fps switch), discard stale video frames from previous config
            if (type == Protocol.MSG_VIDEO_CONFIG && !videoQueue.isEmpty()) {
                droppedVideoFrames.addAndGet(videoQueue.size());
                videoQueue.clear();
                videoQueueBytes = 0;
                droppingUntilKeyframe = false;
            }
            if (controlQueue.size() >= maxControlQueue) {
                overflow = true;
            } else {
                controlQueue.addLast(pkt);
                queueLock.notifyAll();
            }
        }
        if (overflow) {
            failWriter("control-queue-overflow", new IOException("Control queue exceeded " + maxControlQueue));
            return false;
        }
        return true;
    }

    /**
     * Enqueues a P1 audio frame. Drops the oldest queued audio frame if saturated.
     */
    public void enqueueAudio(long ptsUs, byte[] aacData) {
        if (closed.get() || aacData == null) {
            return;
        }
        ByteBuffer pkt = Protocol.encodeAudioFrameBuffer(ptsUs, aacData);
        synchronized (queueLock) {
            if (closed.get()) {
                return;
            }
            while (audioQueue.size() >= maxAudioQueue) {
                audioQueue.pollFirst();
                droppedAudioFrames.incrementAndGet();
            }
            audioQueue.addLast(pkt);
            queueLock.notifyAll();
        }
    }

    /**
     * Enqueues a P2 video frame with strict bounds and keyframe-aware backpressure dropping.
     */
    public void enqueueVideo(long ptsUs, boolean keyFrame, byte[] annexB) {
        if (closed.get() || annexB == null) {
            return;
        }
        ByteBuffer pkt = Protocol.encodeVideoFrameBuffer(ptsUs, keyFrame, annexB);
        int frameBytes = pkt.remaining();
        boolean triggerCongestedCallback = false;

        synchronized (queueLock) {
            if (closed.get()) {
                return;
            }
            if (keyFrame) {
                long nowMs = System.currentTimeMillis();
                // While actively congested, rate-limit IDR frames so downstream proxies (e.g. Tailscale loopback)
                // can actually drain their Recv-Q instead of refilling on every keyframe.
                if ((writeBackpressured || externalCongested)
                        && (nowMs - lastCongestedKeyframeSentMs) < CONGESTED_KEYFRAME_MIN_INTERVAL_MS) {
                    droppedVideoFrames.incrementAndGet();
                    droppingUntilKeyframe = true;
                    needRecoveryKeyframe = true;
                    return;
                }
                if (writeBackpressured || externalCongested) {
                    lastCongestedKeyframeSentMs = nowMs;
                }
                // Fresh IDR replaces stale queued video frames to minimize latency
                if (!videoQueue.isEmpty()) {
                    droppedVideoFrames.addAndGet(videoQueue.size());
                    videoQueue.clear();
                    videoQueueBytes = 0;
                }
                droppingUntilKeyframe = false;
                needRecoveryKeyframe = false;
                videoQueue.addLast(new VideoItem(pkt, true));
                videoQueueBytes = frameBytes;
                queueLock.notifyAll();
                return;
            }

            // Non-keyframe (P-frame)
            if (droppingUntilKeyframe || writeBackpressured || externalCongested) {
                droppedVideoFrames.incrementAndGet();
                droppingUntilKeyframe = true;
                needRecoveryKeyframe = true;
                return;
            }

            if (videoQueue.size() >= maxVideoFrames
                    || (videoQueueBytes + frameBytes > maxVideoBytes && !videoQueue.isEmpty())) {
                // Backpressure detected on video queue: drop this P-frame and wait for next IDR
                droppedVideoFrames.incrementAndGet();
                droppingUntilKeyframe = true;
                needRecoveryKeyframe = true;
                triggerCongestedCallback = true;
                return;
            }

            videoQueue.addLast(new VideoItem(pkt, false));
            videoQueueBytes += frameBytes;
            queueLock.notifyAll();
        }

        if (triggerCongestedCallback && callbacks != null) {
            callbacks.onCongestionSignal(true);
        }
    }

    /**
     * Enqueues a P3 lowest-priority file chunk packet (never dropped; blocks only the
     * dedicated background file-sender thread up to timeoutMs when the bounded queue is full).
     */
    public boolean enqueueFileChunk(ByteBuffer packet, long timeoutMs) {
        if (closed.get() || packet == null) {
            return false;
        }
        long deadline = System.currentTimeMillis() + Math.max(1L, timeoutMs);
        synchronized (queueLock) {
            while (!closed.get() && fileQueue.size() >= maxFileQueue) {
                long rem = deadline - System.currentTimeMillis();
                if (rem <= 0L) {
                    return false;
                }
                try {
                    queueLock.wait(Math.min(rem, 50L));
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                    return false;
                }
            }
            if (closed.get()) {
                return false;
            }
            fileQueue.addLast(packet);
            queueLock.notifyAll();
            return true;
        }
    }

    public void clearFileQueue() {
        synchronized (queueLock) {
            if (!fileQueue.isEmpty()) {
                fileQueue.clear();
                queueLock.notifyAll();
            }
        }
    }

    public void close() {
        if (!closed.compareAndSet(false, true)) {
            return;
        }
        synchronized (queueLock) {
            controlQueue.clear();
            audioQueue.clear();
            videoQueue.clear();
            fileQueue.clear();
            videoQueueBytes = 0;
            queueLock.notifyAll();
        }
        Selector sel = this.writeSelector;
        if (sel != null) {
            try { sel.wakeup(); } catch (Throwable ignored) {}
        }
        if (Thread.currentThread() != writerThread) {
            writerThread.interrupt();
            try {
                writerThread.join(1000);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private boolean shouldRequestRecoveryKeyframeLocked(long nowMs) {
        if (!needRecoveryKeyframe && !droppingUntilKeyframe) {
            return false;
        }
        if (nowMs - lastRecoveryKfRequestMs < RECOVERY_KF_MIN_INTERVAL_MS) {
            return false;
        }
        lastRecoveryKfRequestMs = nowMs;
        needRecoveryKeyframe = false;
        return true;
    }

    private void writeLoop() {
        Selector selector = null;
        try {
            selector = Selector.open();
            this.writeSelector = selector;

            while (!closed.get()) {
                ByteBuffer nextPacket = null;
                int lane = -1; // 0=control, 1=audio, 2=video, 3=file
                synchronized (queueLock) {
                    while (!closed.get()) {
                        if (!controlQueue.isEmpty()) {
                            nextPacket = controlQueue.pollFirst();
                            lane = 0;
                            break;
                        }
                        if (!audioQueue.isEmpty()) {
                            nextPacket = audioQueue.pollFirst();
                            lane = 1;
                            break;
                        }
                        if (!videoQueue.isEmpty()) {
                            VideoItem vi = videoQueue.pollFirst();
                            videoQueueBytes = Math.max(0, videoQueueBytes - vi.bytes);
                            nextPacket = vi.packet;
                            lane = 2;
                            break;
                        }
                        if (!fileQueue.isEmpty()) {
                            long now = System.currentTimeMillis();
                            if (writeBackpressured && (now - lastBackpressureMs) >= 350L) {
                                writeBackpressured = false;
                            }
                            if (!writeBackpressured && !externalCongested) {
                                nextPacket = fileQueue.pollFirst();
                                lane = 3;
                                queueLock.notifyAll();
                                break;
                            }
                        }
                        queueLock.wait(100);
                    }
                    if (closed.get()) {
                        break;
                    }
                }
                if (nextPacket == null) {
                    continue;
                }

                long startMs = System.currentTimeMillis();
                int bytesToWrite = nextPacket.remaining();
                boolean hitBackpressure = writeFullyWithTimeout(selector, nextPacket);
                long elapsedMs = System.currentTimeMillis() - startMs;

                sentBytes.addAndGet(bytesToWrite);
                if (lane == 0) {
                    sentControlFrames.incrementAndGet();
                    synchronized (queueLock) {
                        if (controlQueue.isEmpty()) {
                            queueLock.notifyAll();
                        }
                    }
                } else if (lane == 1) {
                    sentAudioFrames.incrementAndGet();
                } else if (lane == 2) {
                    sentVideoFrames.incrementAndGet();
                } else if (lane == 3) {
                    sentFileChunks.incrementAndGet();
                }

                updateBackpressureStateAfterWrite(lane, bytesToWrite, hitBackpressure, elapsedMs);
            }
        } catch (Throwable t) {
            if (!closed.get()) {
                failWriter("write-error", t);
            }
        } finally {
            this.writeSelector = null;
            if (selector != null) {
                try { selector.close(); } catch (IOException ignored) {}
            }
        }
    }

    private boolean writeFullyWithTimeout(Selector selector, ByteBuffer buf) throws IOException {
        long stallStartMs = -1L;
        boolean sustainedBackpressure = false;
        SelectionKey key = null;
        try {
            while (buf.hasRemaining()) {
                if (closed.get()) {
                    throw new IOException("Writer closed");
                }
                int written = channel.write(buf);
                if (written > 0) {
                    stallStartMs = -1L;
                    continue;
                }
                // Kernel SO_SNDBUF temporarily full -> only declare backpressure if stall persists >= 150ms
                // (a brief 1-30ms EAGAIN on a 200KB keyframe is normal TCP pacing, not congestion).
                long now = System.currentTimeMillis();
                if (stallStartMs < 0) {
                    stallStartMs = now;
                } else {
                    long stalledMs = now - stallStartMs;
                    if (stalledMs >= WRITE_BACKPRESSURE_STALL_MS && !sustainedBackpressure) {
                        sustainedBackpressure = true;
                        setWriteBackpressured(true);
                    }
                    if (stalledMs >= writeStallTimeoutMs) {
                        throw new IOException("Socket write stalled for " + stalledMs + "ms (dead/slow client)");
                    }
                }
                if (key == null) {
                    key = channel.register(selector, SelectionKey.OP_WRITE);
                }
                long remaining = Math.max(10L, writeStallTimeoutMs - (now - stallStartMs));
                selector.select(Math.min(50L, remaining));
                selector.selectedKeys().clear();
            }
            return sustainedBackpressure;
        } finally {
            if (key != null) {
                try {
                    key.cancel();
                    selector.selectNow();
                } catch (Throwable ignored) {}
            }
        }
    }

    private void setWriteBackpressured(boolean active) {
        boolean notifyCongested = false;
        long now = System.currentTimeMillis();
        synchronized (queueLock) {
            if (active) {
                lastBackpressureMs = now;
            }
            if (this.writeBackpressured != active) {
                this.writeBackpressured = active;
                if (active) {
                    // Flush stale queued non-keyframes immediately so control/pong moves to front
                    if (!videoQueue.isEmpty()) {
                        droppedVideoFrames.addAndGet(videoQueue.size());
                        videoQueue.clear();
                        videoQueueBytes = 0;
                    }
                    droppingUntilKeyframe = true;
                    needRecoveryKeyframe = true;
                    notifyCongested = true;
                }
            }
        }
        if (notifyCongested && callbacks != null) {
            callbacks.onCongestionSignal(true);
        }
    }

    private void updateBackpressureStateAfterWrite(int lane, int bytesWritten, boolean hitBackpressure, long writeElapsedMs) {
        boolean requestKf = false;
        boolean notifyRecovered = false;
        boolean notifyCongested = false;
        long now = System.currentTimeMillis();

        synchronized (queueLock) {
            if (hitBackpressure || writeElapsedMs >= BACKPRESSURE_WRITE_THRESHOLD_MS) {
                lastBackpressureMs = now;
                if (!writeBackpressured) {
                    writeBackpressured = true;
                    notifyCongested = true;
                }
                if (!videoQueue.isEmpty()) {
                    droppedVideoFrames.addAndGet(videoQueue.size());
                    videoQueue.clear();
                    videoQueueBytes = 0;
                }
                droppingUntilKeyframe = true;
                needRecoveryKeyframe = true;
            } else {
                boolean substantialWrite = (lane == 2 || lane == 3) || (bytesWritten >= 4096);
                boolean cooldownElapsed = (now - lastBackpressureMs) >= 350L;
                if (writeBackpressured && (substantialWrite || cooldownElapsed)) {
                    writeBackpressured = false;
                    notifyRecovered = !externalCongested;
                }
                if (!writeBackpressured && !externalCongested && videoQueue.isEmpty()
                        && (droppingUntilKeyframe || needRecoveryKeyframe)) {
                    requestKf = shouldRequestRecoveryKeyframeLocked(now);
                }
            }
        }

        if (notifyCongested && callbacks != null) {
            callbacks.onCongestionSignal(true);
        }
        if (notifyRecovered && callbacks != null) {
            callbacks.onCongestionSignal(false);
        }
        if (requestKf && callbacks != null) {
            callbacks.onRequestRecoveryKeyframe("backpressure-cleared");
        }
    }

    private void failWriter(String reason, Throwable cause) {
        if (closed.compareAndSet(false, true)) {
            synchronized (queueLock) {
                controlQueue.clear();
                audioQueue.clear();
                videoQueue.clear();
                fileQueue.clear();
                videoQueueBytes = 0;
                queueLock.notifyAll();
            }
            if (callbacks != null) {
                callbacks.onWriterError(reason, cause);
            }
        }
    }
}
