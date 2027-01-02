package com.dandan.remote15.daemon;

import android.os.Looper;

import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * Remote15 (月遥) Android app_process daemon.
 * Usage:
 *   app_process -Djava.class.path=<jar> / com.dandan.remote15.daemon.Remote15Daemon <tokenFile> [port]
 *
 * v1.0.1 session/transport architecture:
 * - Non-blocking accept loop with independent async handshake threads (accept never stalls).
 * - Authenticated new sessions immediately preempt any active/zombie session (closing old socket first).
 * - device-info + screen-off-state sent immediately upon Auth OK, independent of encoder/settings.
 * - Strict priority SessionWriter (P0 control/pong > P1 audio > P2 bounded video with keyframe-aware drop)
 *   + SO_SNDBUF cap (256 KB) + TCP_NODELAY + exact write-stall timeout (8s) + delay-based congestion control
 *   for userspace-proxied Tailscale sessions.
 */
public final class Remote15Daemon {
    public static final String VERSION = "1.1.0";
    private static final int DEFAULT_SHORT_SIDE = 720;
    private static final int DEFAULT_FPS = 60;
    private static final int DEFAULT_BITRATE_BPS = 6_000_000;
    private static final int MIN_FPS = 15;
    private static final int MAX_FPS = 120;
    private static final int MIN_BITRATE_BPS = 500_000;
    private static final int MAX_BITRATE_BPS = 24_000_000;
    private static final int SOCKET_SEND_BUFFER_BYTES = 384 * 1024;
    private static final long AUTH_TIMEOUT_MS = 10_000L;
    private static final long INITIAL_CONFIG_WAIT_MS = 450L;
    private static final long SESSION_READ_TIMEOUT_MS = 30_000L;
    private static final long SERVER_PING_CONGESTED_RTT_MS = 350L;
    private static final long SERVER_PING_UNANSWERED_CONGESTED_MS = 500L;
    private static final long SERVER_PING_CLEAR_RTT_MS = 180L;
    private static final long MONITOR_TICK_MS = 250L;
    private static final int SERVER_PING_SEQ_MASK = 0x80000000;

    private final byte[] token;
    private final int port;
    private final DeviceState deviceState;
    private final InputInjector inputInjector;
    private final ClipboardHelper clipboardHelper;
    private final PseudoScreenOff pseudoScreenOff;
    private final SecureRandom random = new SecureRandom();
    private final AtomicLong sessionIdSeq = new AtomicLong(0);
    private final AtomicReference<ClientSession> activeSession = new AtomicReference<>(null);
    private final Object mediaHardwareLock = new Object();
    private ScreenEncoder hardwareEncoder = null;
    private long hardwareEncoderOwnerId = -1L;
    private AudioCaptureEncoder hardwareAudio = null;
    private long hardwareAudioOwnerId = -1L;

    public Remote15Daemon(byte[] token, int port) throws Exception {
        this.token = token;
        this.port = port;
        this.deviceState = new DeviceState();
        this.inputInjector = new InputInjector(deviceState);
        this.clipboardHelper = new ClipboardHelper();
        this.pseudoScreenOff = new PseudoScreenOff();
        // v0.3.1+: pseudo-off state is session-independent and persisted to disk;
        // do NOT restore brightness on daemon exit/restart.
    }

    public static synchronized void log(String msg) {
        String ts = new SimpleDateFormat("yyyy-MM-dd HH:mm:ss.SSS", Locale.US).format(new Date());
        System.out.println("[" + ts + "] [Remote15] " + msg);
        System.out.flush();
    }

    public static void main(String[] args) {
        if (args == null || args.length < 1) {
            System.err.println("Usage: app_process -Djava.class.path=<jar> / "
                    + Remote15Daemon.class.getName() + " <tokenFile> [port]");
            System.exit(2);
            return;
        }
        String tokenPath = args[0];
        int port = Protocol.DEFAULT_PORT;
        if (args.length >= 2) {
            try {
                port = Integer.parseInt(args[1]);
            } catch (NumberFormatException e) {
                System.err.println("Invalid port: " + args[1]);
                System.exit(2);
                return;
            }
        }

        try {
            if (Looper.getMainLooper() == null) {
                Looper.prepareMainLooper();
            }
        } catch (Throwable t) {
            log("WARN: Looper.prepareMainLooper failed: " + t);
        }

        byte[] tokenBytes;
        try {
            tokenBytes = loadToken(tokenPath);
        } catch (Exception e) {
            System.err.println("Failed to read token file: " + e.getMessage());
            System.exit(3);
            return;
        }

        try {
            Remote15Daemon daemon = new Remote15Daemon(tokenBytes, port);
            daemon.serve();
        } catch (Throwable t) {
            log("FATAL: " + t);
            t.printStackTrace(System.err);
            System.exit(1);
        }
    }

    private static byte[] loadToken(String path) throws IOException {
        File f = new File(path);
        if (!f.isFile() || !f.canRead()) {
            throw new IOException("Token file not readable: " + path);
        }
        byte[] raw = new byte[(int) f.length()];
        try (FileInputStream fis = new FileInputStream(f)) {
            int off = 0;
            while (off < raw.length) {
                int r = fis.read(raw, off, raw.length - off);
                if (r < 0) break;
                off += r;
            }
        }
        String trimmed = new String(raw, StandardCharsets.UTF_8).trim();
        if (trimmed.isEmpty()) {
            throw new IOException("Token file is empty: " + path);
        }
        return trimmed.getBytes(StandardCharsets.UTF_8);
    }

    private void serve() throws IOException {
        pseudoScreenOff.applyPersistedStateOnStart();

        DeviceState.DisplayInfoSnapshot snap = deviceState.query();
        log("Starting Remote15 daemon v" + VERSION + " on port " + port
                + " (device=" + snap.model + " " + snap.width + "x" + snap.height
                + " rot=" + snap.rotation + " hz=" + snap.displayRefreshRate
                + " locked=" + snap.locked + " lanIpCount=" + snap.lanIps.size()
                + " screenOff=" + pseudoScreenOff.isOff() + ")");

        try (ServerSocketChannel server = ServerSocketChannel.open()) {
            server.socket().setReuseAddress(true);
            server.socket().bind(new InetSocketAddress(port));
            log("Listening on 0.0.0.0:" + port);

            while (true) {
                SocketChannel client = server.accept();
                long sid = sessionIdSeq.incrementAndGet();
                String peer = "s" + sid + ":port=" + client.socket().getPort();
                Thread t = new Thread(() -> runClientConnection(client, sid, peer), "remote15-client-" + sid);
                t.start();
            }
        }
    }

    private static int defaultBitrateForWidth(int targetShortSide) {
        if (targetShortSide >= 1000) {
            return 14_000_000;
        } else if (targetShortSide >= 640) {
            return 6_000_000;
        } else {
            return 2_500_000;
        }
    }

    private static int clamp(int val, int min, int max) {
        return Math.max(min, Math.min(max, val));
    }

    private static int normalizeFpsTier(int requested) {
        int clamped = clamp(requested, MIN_FPS, MAX_FPS);
        if (clamped >= 105) return 120;
        if (clamped >= 75) return 90;
        if (clamped >= 45) return 60;
        return 30;
    }

    private void runClientConnection(SocketChannel channel, long sid, String peer) {
        log("Client connected (" + peer + ")");
        ClientSession session = null;
        FrameChannelReader reader = null;
        try {
            Socket sock = channel.socket();
            sock.setTcpNoDelay(true);
            sock.setKeepAlive(true);
            try {
                sock.setSendBufferSize(SOCKET_SEND_BUFFER_BYTES);
            } catch (Throwable ignored) {}
            channel.configureBlocking(false);

            reader = new FrameChannelReader(channel);
            session = new ClientSession(sid, peer, channel, reader);
            session.startWriter();

            // 1. Hello challenge (P0 control)
            byte[] challenge = new byte[32];
            random.nextBytes(challenge);
            long helloSentMs = System.currentTimeMillis();
            if (!session.writer.enqueueControl(Protocol.MSG_HELLO, challenge)) {
                return;
            }

            // 2. Auth response (independent of any active session; unauthenticated probes never disturb active client)
            FrameChannelReader.ReadResult authRes = reader.readFrame(AUTH_TIMEOUT_MS);
            if (authRes.eof || authRes.timeout || authRes.frame == null) {
                log("Auth timeout/EOF (" + peer + ")");
                return;
            }
            long handshakeRttMs = Math.max(0L, System.currentTimeMillis() - helloSentMs);
            session.recordHandshakeRtt(handshakeRttMs);
            boolean authed = authRes.frame.type == Protocol.MSG_AUTH
                    && verifyHmac(authRes.frame.payload, challenge);
            session.writer.enqueueControl(Protocol.MSG_AUTH_RESULT, new byte[]{(byte) (authed ? 1 : 0)});
            if (!authed) {
                log("Auth FAILED (" + peer + ") — closing connection");
                session.writer.awaitControlDrain(200L);
                return;
            }
            log("Auth OK (" + peer + ")");

            // 3. Immediately enqueue device-info + screen-off-state BEFORE preempting/waiting on media or encoder start
            DeviceState.DisplayInfoSnapshot info = deviceState.query();
            PseudoScreenOff.StateResult screenState = pseudoScreenOff.getCurrentState();
            if (info.locked) {
                log("LOCKSCREEN_CONNECT (" + peer + ") keyguardShowing=true interactive=" + info.interactive
                        + " screenOff=" + screenState.off);
                if (!info.interactive && !screenState.off) {
                    inputInjector.injectWakeupIfLocked();
                    info = deviceState.query();
                }
            }
            byte[] infoBytes = info.toJson(DEFAULT_FPS, screenState.off, screenState.method)
                    .toString().getBytes(StandardCharsets.UTF_8);
            session.writer.enqueueControl(Protocol.MSG_DEVICE_INFO, infoBytes);
            session.writer.enqueueControl(Protocol.MSG_SCREEN_OFF_STATE, screenState.toJsonBytes());
            // Send an immediate server ping probe before video starts so we learn peer S->C ping support
            // and baseline path RTT (crucial for preventing loopback Recv-Q bufferbloat on Tailscale/DERP).
            session.sendServerPingProbe();
            log("Sent device-info (" + peer + "): " + info.model + " " + info.width + "x" + info.height
                    + " rot=" + info.rotation + " hz=" + info.displayRefreshRate
                    + " locked=" + info.locked + " interactive=" + info.interactive
                    + " lanIpCount=" + info.lanIps.size()
                    + " screenOff=" + screenState.off + " (" + screenState.method + ")");

            // 4. Promote this authenticated session and preempt any previous/zombie session immediately
            ClientSession previous = activeSession.getAndSet(session);
            if (previous != null && previous != session) {
                log("Preempting previous session (" + previous.peer + ") for (" + peer + ")");
                previous.preemptAsync("preempted-by-" + peer);
            }

            // 5. Run session event loop (brief initial-config wait + steady-state control/heartbeat)
            session.runSessionLoop(info);
        } catch (Throwable t) {
            if (session == null || !session.isClosed()) {
                log("Session ended (" + peer + "): " + t.getClass().getSimpleName() + ": " + t.getMessage());
            }
        } finally {
            if (session != null) {
                session.cleanup("session-exit");
            } else {
                if (reader != null) {
                    reader.close();
                }
                try { channel.close(); } catch (IOException ignored) {}
            }
        }
    }

    private boolean verifyHmac(byte[] response, byte[] challenge) {
        if (response == null || response.length != 32) {
            return false;
        }
        try {
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(token, "HmacSHA256"));
            byte[] expected = mac.doFinal(challenge);
            return MessageDigest.isEqual(expected, response);
        } catch (Exception e) {
            log("ERROR: HMAC verification error: " + e);
            return false;
        }
    }

    /**
     * Encapsulates a single authenticated client's socket, priority writer, encoder/audio lifecycle,
     * control worker, and delay-based congestion monitor.
     */
    private final class ClientSession implements SessionWriter.Callbacks {
        final long id;
        final String peer;
        final SocketChannel channel;
        final FrameChannelReader reader;
        final SessionWriter writer;
        final FileTransferSession fileTransfer;

        private final AtomicBoolean closed = new AtomicBoolean(false);
        private final AtomicBoolean cleanedUp = new AtomicBoolean(false);
        private final ExecutorService controlExecutor;
        private final ScheduledExecutorService monitorExecutor;

        private volatile ScreenEncoder encoder;
        private volatile AudioCaptureEncoder audio;
        private volatile boolean encoderRequested = false;
        private volatile boolean lastReportedLocked = false;

        // Server-initiated ping congestion monitor (for Tailscale userspace loopback queue control)
        private final AtomicInteger serverPingSeq = new AtomicInteger(0);
        private final ConcurrentHashMap<Integer, Long> pendingServerPings = new ConcurrentHashMap<>();
        private final AtomicBoolean peerSupportsServerPing = new AtomicBoolean(false);
        private volatile long lastServerRttMs = -1L;
        private volatile long handshakeRttMs = 0L;
        private volatile long minObservedRttMs = Long.MAX_VALUE;
        private volatile boolean delayCongested = false;
        private volatile long lastBitrateAdjustMs = 0L;
        private volatile long monitorTickCount = 0L;

        void recordHandshakeRtt(long rttMs) {
            this.handshakeRttMs = rttMs;
            if (rttMs > 0 && rttMs < this.minObservedRttMs) {
                this.minObservedRttMs = rttMs;
            }
        }

        private final ScreenEncoder.Listener encoderListener = new ScreenEncoder.Listener() {
            @Override
            public void onVideoConfig(byte[] jsonPayload) {
                writer.enqueueControl(Protocol.MSG_VIDEO_CONFIG, jsonPayload);
            }

            @Override
            public void onVideoFrame(long ptsUs, boolean keyFrame, byte[] annexB) {
                writer.enqueueVideo(ptsUs, keyFrame, annexB);
            }

            @Override
            public void onEncoderError(Throwable t) {
                log("Encoder error (" + peer + "): " + t);
                closeTransport("encoder-error");
            }
        };

        ClientSession(long id, String peer, SocketChannel channel, FrameChannelReader reader) {
            this.id = id;
            this.peer = peer;
            this.channel = channel;
            this.reader = reader;
            this.writer = new SessionWriter(channel, peer, this);
            this.fileTransfer = new FileTransferSession(peer, deviceState::isKeyguardLocked, this.writer, Remote15Daemon::log);
            this.controlExecutor = Executors.newSingleThreadExecutor(r -> {
                Thread t = new Thread(r, "remote15-ctrl-" + id);
                t.setDaemon(true);
                return t;
            });
            this.monitorExecutor = Executors.newSingleThreadScheduledExecutor(r -> {
                Thread t = new Thread(r, "remote15-mon-" + id);
                t.setDaemon(true);
                return t;
            });
        }

        void startWriter() {
            writer.start();
        }

        boolean isClosed() {
            return closed.get();
        }

        void closeTransport(String reason) {
            if (closed.compareAndSet(false, true)) {
                log("Closing session transport (" + peer + ", reason=" + reason + ")");
            }
            writer.close();
            reader.wakeup();
            try { channel.close(); } catch (IOException ignored) {}
        }

        void preemptAsync(String reason) {
            // 1. Immediately sever socket & writer so the old session stops sending/blocking in <1ms
            closeTransport(reason);
            // 2. Release media resources asynchronously (serialized via mediaHardwareLock)
            Thread cleaner = new Thread(() -> cleanup(reason), "remote15-cleanup-" + id);
            cleaner.setDaemon(true);
            cleaner.start();
        }

        void cleanup(String reason) {
            closeTransport(reason);
            if (!cleanedUp.compareAndSet(false, true)) {
                return;
            }
            monitorExecutor.shutdownNow();
            fileTransfer.close();
            controlExecutor.shutdownNow();
            try {
                controlExecutor.awaitTermination(800, TimeUnit.MILLISECONDS);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }

            synchronized (mediaHardwareLock) {
                if (hardwareAudioOwnerId == this.id && hardwareAudio != null) {
                    try { hardwareAudio.stop(); } catch (Throwable ignored) {}
                    hardwareAudio = null;
                    hardwareAudioOwnerId = -1L;
                }
                this.audio = null;
                if (hardwareEncoderOwnerId == this.id && hardwareEncoder != null) {
                    try { hardwareEncoder.stop(); } catch (Throwable ignored) {}
                    hardwareEncoder = null;
                    hardwareEncoderOwnerId = -1L;
                }
                this.encoder = null;
            }

            if (activeSession.compareAndSet(this, null)) {
                inputInjector.cancelAllTouches();
            }
            reader.close();
            try { channel.close(); } catch (IOException ignored) {}
            log("Client cleaned up (" + peer + ", droppedVideo=" + writer.getDroppedVideoFrames()
                    + ", droppedAudio=" + writer.getDroppedAudioFrames() + ")");
        }

        @Override
        public void onWriterError(String reason, Throwable cause) {
            log("Writer ended (" + peer + "): " + reason + " - "
                    + (cause != null ? (cause.getClass().getSimpleName() + ": " + cause.getMessage()) : ""));
            closeTransport(reason);
        }

        @Override
        public void onRequestRecoveryKeyframe(String reason) {
            ScreenEncoder enc = this.encoder;
            if (enc != null && !closed.get()) {
                enc.requestKeyFrame();
            }
        }

        @Override
        public void onCongestionSignal(boolean congested) {
            adjustDynamicBitrate(congested);
        }

        private void adjustDynamicBitrate(boolean congested) {
            ScreenEncoder enc = this.encoder;
            if (enc == null || closed.get()) {
                return;
            }
            long now = System.currentTimeMillis();
            if (congested) {
                if (now - lastBitrateAdjustMs < 500L) {
                    return;
                }
                lastBitrateAdjustMs = now;
                int floor = Math.min(enc.getBitrateBps(), 1_000_000);
                int cur = enc.getDynamicBitrateBps();
                int next = Math.max(floor, (int) (cur * 0.72));
                if (next < cur) {
                    enc.setDynamicBitrateBps(next);
                }
            } else {
                if (now - lastBitrateAdjustMs < 1_000L) {
                    return;
                }
                int cur = enc.getDynamicBitrateBps();
                int cap = enc.getBitrateBps();
                if (cur < cap) {
                    lastBitrateAdjustMs = now;
                    int next = Math.min(cap, cur + 1_500_000);
                    enc.setDynamicBitrateBps(next);
                }
            }
        }

        void runSessionLoop(DeviceState.DisplayInfoSnapshot initialInfo) throws IOException {
            this.lastReportedLocked = initialInfo.locked;
            // Fast 250ms congestion check; sends server ping every 500ms, keyguard state delta, and 0x3F stats every 1s
            monitorExecutor.scheduleAtFixedRate(this::onMonitorTick, MONITOR_TICK_MS, MONITOR_TICK_MS, TimeUnit.MILLISECONDS);

            // Brief wait (up to 450ms) for client's initial set-quality / set-fps without corrupting framing
            long initDeadlineMs = System.currentTimeMillis() + INITIAL_CONFIG_WAIT_MS;
            while (!closed.get() && !encoderRequested) {
                long rem = initDeadlineMs - System.currentTimeMillis();
                if (rem <= 0) {
                    break;
                }
                FrameChannelReader.ReadResult rr = reader.readFrame(rem);
                if (rr.eof) {
                    log("Client EOF during init (" + peer + ")");
                    return;
                }
                if (rr.timeout) {
                    break;
                }
                dispatchInboundFrame(rr.frame);
            }

            if (closed.get()) {
                return;
            }

            if (!encoderRequested) {
                encoderRequested = true;
                final int[] initSize = DeviceState.computeEncodeSize(initialInfo.width, initialInfo.height, DEFAULT_SHORT_SIDE);
                submitControl(() -> startDefaultEncoder(initSize[0], initSize[1]));
            }

            // Steady-state control / heartbeat read loop
            while (!closed.get()) {
                FrameChannelReader.ReadResult rr = reader.readFrame(SESSION_READ_TIMEOUT_MS);
                if (rr.eof) {
                    log("Client EOF (" + peer + ")");
                    break;
                }
                if (rr.timeout) {
                    log("Session read idle timeout (" + peer + ")");
                    break;
                }
                dispatchInboundFrame(rr.frame);
            }
        }

        void sendServerPingProbe() {
            if (closed.get()) {
                return;
            }
            long now = System.currentTimeMillis();
            int seq = SERVER_PING_SEQ_MASK | (serverPingSeq.incrementAndGet() & 0x7FFFFFFF);
            pendingServerPings.put(seq, now);
            if (pendingServerPings.size() > 16) {
                pendingServerPings.clear();
                pendingServerPings.put(seq, now);
            }
            ByteBuffer pingPayload = ByteBuffer.allocate(4).order(ByteOrder.BIG_ENDIAN);
            pingPayload.putInt(seq);
            writer.enqueueControl(Protocol.MSG_PING, pingPayload.array());
        }

        private long effectiveCongestThresholdMs() {
            long base = (minObservedRttMs < 2_000L) ? minObservedRttMs : 20L;
            return Math.max(SERVER_PING_CONGESTED_RTT_MS, Math.min(1100L, base + 300L));
        }

        private long effectiveUnansweredThresholdMs() {
            long base = (minObservedRttMs < 2_000L) ? minObservedRttMs : 20L;
            return Math.max(SERVER_PING_UNANSWERED_CONGESTED_MS, Math.min(1200L, base + 350L));
        }

        private long effectiveClearThresholdMs() {
            long base = (minObservedRttMs < 2_000L) ? minObservedRttMs : 20L;
            return Math.max(SERVER_PING_CLEAR_RTT_MS, Math.min(700L, base + 150L));
        }

        private void onMonitorTick() {
            if (closed.get()) {
                return;
            }
            try {
                long tick = ++monitorTickCount;
                long now = System.currentTimeMillis();

                // Check unanswered server pings if peer supports S->C ping/pong
                if (peerSupportsServerPing.get()) {
                    long oldestAge = 0L;
                    for (Map.Entry<Integer, Long> e : pendingServerPings.entrySet()) {
                        long age = now - e.getValue();
                        if (age > 15_000L) {
                            pendingServerPings.remove(e.getKey());
                        } else if (age > oldestAge) {
                            oldestAge = age;
                        }
                    }
                    long unansweredLimit = effectiveUnansweredThresholdMs();
                    long clearLimit = effectiveClearThresholdMs();
                    if (oldestAge >= unansweredLimit) {
                        if (!delayCongested) {
                            delayCongested = true;
                            writer.setExternalCongested(true);
                        }
                        adjustDynamicBitrate(true);
                    } else if (delayCongested && lastServerRttMs >= 0 && lastServerRttMs <= clearLimit
                            && oldestAge < clearLimit) {
                        delayCongested = false;
                        writer.setExternalCongested(false);
                        adjustDynamicBitrate(false);
                    } else if (!delayCongested && lastServerRttMs >= 0 && lastServerRttMs <= clearLimit) {
                        adjustDynamicBitrate(false);
                    }
                }

                // Send lightweight server ping probe every 500ms (24 B/s) and push live keyguard state transitions
                if ((tick % 2L) == 0L) {
                    sendServerPingProbe();
                    boolean curLocked = deviceState.isKeyguardLocked();
                    if (curLocked != lastReportedLocked) {
                        boolean prevLocked = lastReportedLocked;
                        lastReportedLocked = curLocked;
                        if (!curLocked) {
                            inputInjector.onDeviceUnlocked();
                        }
                        log("LOCKSCREEN_STATE (" + peer + ") changed locked=" + prevLocked
                                + "->" + curLocked + " keyguardShowing=" + curLocked);
                        DeviceState.DisplayInfoSnapshot updated = deviceState.query();
                        PseudoScreenOff.StateResult ss = pseudoScreenOff.getCurrentState();
                        ScreenEncoder encCur = this.encoder;
                        int curFps = encCur != null ? encCur.getFps() : DEFAULT_FPS;
                        byte[] bytes = updated.toJson(curFps, ss.off, ss.method)
                                .toString().getBytes(StandardCharsets.UTF_8);
                        writer.enqueueControl(Protocol.MSG_DEVICE_INFO, bytes);
                    }
                }

                // Emit optional 0x3F stats telemetry every 1s (ignored gracefully by v1.0.0 iOS)
                if ((tick % 4L) == 0L) {
                    ScreenEncoder enc = this.encoder;
                    JSONObject st = new JSONObject();
                    st.put("droppedVideoFrames", writer.getDroppedVideoFrames());
                    st.put("droppedAudioFrames", writer.getDroppedAudioFrames());
                    st.put("videoQueueLen", writer.getVideoQueueLength());
                    st.put("sentVideoFrames", writer.getSentVideoFrames());
                    if (enc != null) {
                        st.put("bitrateBps", enc.getDynamicBitrateBps());
                        st.put("targetFps", enc.getFps());
                    }
                    if (lastServerRttMs >= 0) {
                        st.put("rttMs", lastServerRttMs);
                    }
                    writer.enqueueControl(Protocol.MSG_STATS, st.toString().getBytes(StandardCharsets.UTF_8));
                }
            } catch (Throwable ignored) {}
        }

        private void dispatchInboundFrame(Protocol.Frame frame) {
            switch (frame.type) {
                case Protocol.MSG_PING:
                    // Highest-priority immediate P0 pong enqueue (never waits on encoder/audio/media!)
                    writer.enqueueControl(Protocol.MSG_PONG, frame.payload);
                    break;
                case Protocol.MSG_PONG:
                    handleInboundPong(frame.payload);
                    break;
                case Protocol.MSG_TOUCH:
                    inputInjector.handleTouchPayload(frame.payload);
                    break;
                case Protocol.MSG_KEY:
                    inputInjector.handleKeyPayload(frame.payload);
                    break;
                case Protocol.MSG_REQUEST_KEYFRAME: {
                    ScreenEncoder enc = this.encoder;
                    if (enc != null) {
                        enc.requestKeyFrame();
                    }
                    break;
                }
                case Protocol.MSG_SET_QUALITY:
                    encoderRequested = true;
                    submitControl(() -> handleSetQuality(frame.payload));
                    break;
                case Protocol.MSG_SET_FPS:
                    encoderRequested = true;
                    submitControl(() -> handleSetFps(frame.payload));
                    break;
                case Protocol.MSG_SET_AUDIO:
                    submitControl(() -> handleSetAudio(frame.payload));
                    break;
                case Protocol.MSG_SET_SCREEN_OFF:
                    submitControl(() -> handleSetScreenOff(frame.payload));
                    break;
                case Protocol.MSG_TEXT:
                    submitControl(() -> handleText(frame.payload));
                    break;
                case Protocol.MSG_CLIPBOARD:
                    submitControl(() -> handleSetClipboard(frame.payload));
                    break;
                case Protocol.MSG_GET_CLIPBOARD:
                    submitControl(this::handleGetClipboard);
                    break;
                case Protocol.MSG_FILE_LIST_REQ:
                    fileTransfer.handleListRequest();
                    break;
                case Protocol.MSG_FILE_OFFER:
                    fileTransfer.handleFileOffer(frame.payload);
                    break;
                case Protocol.MSG_FILE_ACCEPT:
                    fileTransfer.handleFileAccept(frame.payload);
                    break;
                case Protocol.MSG_FILE_CHUNK:
                    fileTransfer.handleFileChunk(frame.payload);
                    break;
                case Protocol.MSG_FILE_ACK:
                    fileTransfer.handleFileAck(frame.payload);
                    break;
                case Protocol.MSG_FILE_DONE:
                    fileTransfer.handleFileDone(frame.payload);
                    break;
                case Protocol.MSG_FILE_CANCEL:
                    fileTransfer.handleFileCancel(frame.payload);
                    break;
                case Protocol.MSG_FILE_GET:
                    fileTransfer.handleFileGet(frame.payload);
                    break;
                default:
                    // Protocol rule: ignore unknown types for forward compatibility
                    break;
            }
        }

        private void handleInboundPong(byte[] payload) {
            if (payload == null || payload.length < 4) {
                return;
            }
            int seq = ((payload[0] & 0xFF) << 24)
                    | ((payload[1] & 0xFF) << 16)
                    | ((payload[2] & 0xFF) << 8)
                    | (payload[3] & 0xFF);
            Long sentAt = pendingServerPings.remove(seq);
            if (sentAt == null) {
                return;
            }
            peerSupportsServerPing.set(true);
            long rttMs = Math.max(0L, System.currentTimeMillis() - sentAt);
            lastServerRttMs = rttMs;
            if (rttMs < minObservedRttMs) {
                minObservedRttMs = rttMs;
            }
            if (rttMs >= effectiveCongestThresholdMs()) {
                if (!delayCongested) {
                    delayCongested = true;
                    writer.setExternalCongested(true);
                }
                adjustDynamicBitrate(true);
            } else if (rttMs <= effectiveClearThresholdMs()) {
                if (delayCongested) {
                    delayCongested = false;
                    writer.setExternalCongested(false);
                }
                adjustDynamicBitrate(false);
            }
        }

        private void submitControl(Runnable task) {
            if (closed.get()) {
                return;
            }
            try {
                controlExecutor.execute(() -> {
                    if (!closed.get()) {
                        task.run();
                    }
                });
            } catch (Throwable ignored) {}
        }

        private void startDefaultEncoder(int w, int h) {
            synchronized (mediaHardwareLock) {
                if (closed.get() || activeSession.get() != this || this.encoder != null) {
                    return;
                }
                try {
                    stopAnyHardwareEncoderLocked();
                    ScreenEncoder enc = new ScreenEncoder(w, h, DEFAULT_FPS, DEFAULT_BITRATE_BPS, encoderListener);
                    enc.start();
                    hardwareEncoder = enc;
                    hardwareEncoderOwnerId = this.id;
                    this.encoder = enc;
                    sendFpsState(enc.getFps(), enc.getWidth(), enc.getHeight(), enc.getBitrateBps(), true, "default");
                } catch (Throwable t) {
                    log("ERROR: default encoder start failed (" + peer + "): " + t);
                    closeTransport("default-encoder-failed");
                }
            }
        }

        private void stopAnyHardwareEncoderLocked() {
            if (hardwareEncoder != null) {
                try { hardwareEncoder.stop(); } catch (Throwable ignored) {}
                hardwareEncoder = null;
                hardwareEncoderOwnerId = -1L;
            }
        }

        private void stopAnyHardwareAudioLocked() {
            if (hardwareAudio != null) {
                try { hardwareAudio.stop(); } catch (Throwable ignored) {}
                hardwareAudio = null;
                hardwareAudioOwnerId = -1L;
            }
        }

        private void handleSetQuality(byte[] payload) {
            try {
                JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
                DeviceState.DisplayInfoSnapshot snap = deviceState.query();
                int nativeShort = Math.min(snap.width, snap.height);

                int reqWidth = obj.optInt("width", DEFAULT_SHORT_SIDE);
                int targetShort = (reqWidth <= 0) ? nativeShort : clamp(reqWidth, 240, nativeShort);
                ScreenEncoder curSnapshot = this.encoder;
                int defaultFps = (curSnapshot != null) ? curSnapshot.getFps() : DEFAULT_FPS;
                int reqFps = obj.has("fps") ? normalizeFpsTier(obj.optInt("fps", defaultFps)) : defaultFps;
                int reqBitrate = clamp(obj.optInt("bitrateBps", defaultBitrateForWidth(targetShort)), MIN_BITRATE_BPS, MAX_BITRATE_BPS);
                String preset = obj.optString("preset", "");

                int[] encSize = DeviceState.computeEncodeSize(snap.width, snap.height, targetShort);
                synchronized (mediaHardwareLock) {
                    if (closed.get() || activeSession.get() != this) {
                        return;
                    }
                    ScreenEncoder cur = (hardwareEncoderOwnerId == this.id) ? hardwareEncoder : null;
                    if (cur != null
                            && cur.getWidth() == encSize[0]
                            && cur.getHeight() == encSize[1]
                            && cur.getFps() == reqFps
                            && cur.getBitrateBps() == reqBitrate) {
                        log("set-quality matches current encoder (" + encSize[0] + "x" + encSize[1]
                                + " @" + reqFps + "fps " + (reqBitrate / 1_000_000.0) + "Mbps) — requesting keyframe");
                        cur.requestKeyFrame();
                        sendFpsState(reqFps, encSize[0], encSize[1], reqBitrate, true, "unchanged");
                        return;
                    }
                    log("Applying quality" + (preset.isEmpty() ? "" : " [" + preset + "]") + ": "
                            + encSize[0] + "x" + encSize[1] + " @" + reqFps + "fps "
                            + (reqBitrate / 1_000_000.0) + "Mbps");
                    stopAnyHardwareEncoderLocked();
                    this.encoder = null;
                    ScreenEncoder next = new ScreenEncoder(encSize[0], encSize[1], reqFps, reqBitrate, encoderListener);
                    next.start();
                    // If handshake RTT already indicates a relayed/WAN path (e.g. Tailscale DERP before direct
                    // upgrade, >= 100ms RTT), soft-start at 1.5 Mbps instead of blasting 14 Mbps into a
                    // userspace loopback Recv-Q; AIMD ramps smoothly to full targetBitrate if bandwidth allows.
                    long initRtt = (lastServerRttMs >= 0L) ? lastServerRttMs : handshakeRttMs;
                    if (initRtt >= 100L && reqBitrate > 1_500_000) {
                        next.setDynamicBitrateBps(1_500_000);
                    }
                    hardwareEncoder = next;
                    hardwareEncoderOwnerId = this.id;
                    this.encoder = next;
                    sendFpsState(reqFps, encSize[0], encSize[1], reqBitrate, true,
                            preset.isEmpty() ? "set-quality" : preset);
                }
            } catch (Throwable t) {
                log("ERROR: set-quality failed (" + peer + "): " + t);
                sendFpsState(0, 0, 0, 0, false, t.getClass().getSimpleName() + ": " + t.getMessage());
            }
        }

        private void handleSetFps(byte[] payload) {
            try {
                int rawFps;
                if (payload != null && payload.length == 1) {
                    rawFps = payload[0] & 0xFF;
                } else {
                    JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
                    rawFps = obj.optInt("fps", DEFAULT_FPS);
                }
                int targetFps = normalizeFpsTier(rawFps);

                synchronized (mediaHardwareLock) {
                    if (closed.get() || activeSession.get() != this) {
                        return;
                    }
                    ScreenEncoder cur = (hardwareEncoderOwnerId == this.id) ? hardwareEncoder : null;
                    int encW;
                    int encH;
                    int bitrate;
                    if (cur != null) {
                        encW = cur.getWidth();
                        encH = cur.getHeight();
                        bitrate = cur.getBitrateBps();
                        if (cur.getFps() == targetFps) {
                            log("set-fps matches current encoder (@" + targetFps + "fps) — requesting keyframe");
                            cur.requestKeyFrame();
                            sendFpsState(targetFps, encW, encH, bitrate, true, "unchanged");
                            return;
                        }
                        log("Switching fps: " + encW + "x" + encH + " " + cur.getFps() + " -> " + targetFps + "fps");
                    } else {
                        DeviceState.DisplayInfoSnapshot snap = deviceState.query();
                        int[] sz = DeviceState.computeEncodeSize(snap.width, snap.height, DEFAULT_SHORT_SIDE);
                        encW = sz[0];
                        encH = sz[1];
                        bitrate = DEFAULT_BITRATE_BPS;
                        log("Starting encoder via set-fps: " + encW + "x" + encH + " @" + targetFps + "fps");
                    }
                    stopAnyHardwareEncoderLocked();
                    this.encoder = null;
                    ScreenEncoder next = new ScreenEncoder(encW, encH, targetFps, bitrate, encoderListener);
                    next.start();
                    hardwareEncoder = next;
                    hardwareEncoderOwnerId = this.id;
                    this.encoder = next;
                    sendFpsState(targetFps, encW, encH, bitrate, true, "set-fps");
                }
            } catch (Throwable t) {
                log("ERROR: set-fps failed (" + peer + "): " + t);
                sendFpsState(0, 0, 0, 0, false, t.getClass().getSimpleName() + ": " + t.getMessage());
            }
        }

        private void handleSetAudio(byte[] payload) {
            boolean wantAudio = payload != null && payload.length >= 1 && payload[0] != 0;
            synchronized (mediaHardwareLock) {
                if (closed.get() || activeSession.get() != this) {
                    return;
                }
                if (!wantAudio) {
                    if (hardwareAudioOwnerId == this.id) {
                        stopAnyHardwareAudioLocked();
                    }
                    this.audio = null;
                    sendAudioState(false, true, "stopped");
                    return;
                }
                if (hardwareAudioOwnerId == this.id && hardwareAudio != null && hardwareAudio.isRunning()) {
                    sendAudioState(true, true, "already-running");
                    return;
                }
                try {
                    stopAnyHardwareAudioLocked();
                    AudioCaptureEncoder nextAudio = new AudioCaptureEncoder(new AudioCaptureEncoder.Listener() {
                        @Override
                        public void onAudioConfig(byte[] jsonPayload) {
                            writer.enqueueControl(Protocol.MSG_AUDIO_CONFIG, jsonPayload);
                        }

                        @Override
                        public void onAudioFrame(long ptsUs, byte[] aacData) {
                            writer.enqueueAudio(ptsUs, aacData);
                        }

                        @Override
                        public void onAudioFailed(String reason) {
                            synchronized (mediaHardwareLock) {
                                if (hardwareAudioOwnerId == ClientSession.this.id
                                        && hardwareAudio != null && !hardwareAudio.isRunning()) {
                                    hardwareAudio = null;
                                    hardwareAudioOwnerId = -1L;
                                    ClientSession.this.audio = null;
                                }
                            }
                            sendAudioState(false, false, reason);
                        }
                    });
                    nextAudio.start();
                    hardwareAudio = nextAudio;
                    hardwareAudioOwnerId = this.id;
                    this.audio = nextAudio;
                    sendAudioState(true, true, "streaming");
                } catch (Throwable t) {
                    this.audio = null;
                    String reason = t.getClass().getSimpleName() + ": " + t.getMessage();
                    log("WARN: Audio start failed (continuing video-only): " + reason);
                    sendAudioState(false, false, reason);
                }
            }
        }

        private void handleSetScreenOff(byte[] payload) {
            boolean wantOff = payload != null && payload.length >= 1 && payload[0] != 0;
            PseudoScreenOff.StateResult res = pseudoScreenOff.setScreenOff(wantOff);
            writer.enqueueControl(Protocol.MSG_SCREEN_OFF_STATE, res.toJsonBytes());
        }

        private void handleText(byte[] payload) {
            String text = payload != null ? new String(payload, StandardCharsets.UTF_8) : "";
            ClipboardHelper.ClipboardResult res = inputInjector.injectCommitText(text, clipboardHelper);
            sendClipboardState(res.ok, "text", text.length(), res.detail);
        }

        private void handleSetClipboard(byte[] payload) {
            if (deviceState.isKeyguardLocked()) {
                sendClipboardState(false, "set", 0, "device-locked");
                return;
            }
            String text = payload != null ? new String(payload, StandardCharsets.UTF_8) : "";
            inputInjector.bumpClipboardSeq();
            if (text.isEmpty()) {
                boolean cleared = clipboardHelper.clearClipboard();
                log("Clipboard cleared (iPhone->Android): ok=" + cleared);
                sendClipboardState(cleared, "set", 0, cleared ? "cleared" : "clear-failed");
                return;
            }
            ClipboardHelper.ClipboardResult res = clipboardHelper.setClipboardText(text);
            log("Clipboard set (iPhone->Android): ok=" + res.ok + " chars=" + text.length()
                    + (res.ok ? "" : " detail=" + res.detail));
            sendClipboardState(res.ok, "set", text.length(), res.detail);
        }

        private void handleGetClipboard() {
            if (deviceState.isKeyguardLocked()) {
                sendClipboardState(false, "get", 0, "device-locked");
                return;
            }
            ClipboardHelper.ClipboardResult res = clipboardHelper.getClipboardText();
            if (res.ok) {
                byte[] utf8 = (res.text != null ? res.text : "").getBytes(StandardCharsets.UTF_8);
                writer.enqueueControl(Protocol.MSG_CLIPBOARD, utf8);
                log("Clipboard get (Android->iPhone): ok=true chars=" + (res.text != null ? res.text.length() : 0));
                sendClipboardState(true, "get", res.text != null ? res.text.length() : 0, res.detail);
            } else {
                log("Clipboard get (Android->iPhone): ok=false detail=" + res.detail);
                sendClipboardState(false, "get", 0, res.detail);
            }
        }

        private void sendFpsState(int targetFps, int width, int height, int bitrateBps, boolean ok, String detail) {
            try {
                JSONObject obj = new JSONObject();
                obj.put("targetFps", targetFps);
                if (width > 0) obj.put("width", width);
                if (height > 0) obj.put("height", height);
                if (bitrateBps > 0) obj.put("bitrateBps", bitrateBps);
                obj.put("ok", ok);
                if (detail != null && !detail.isEmpty()) {
                    obj.put("detail", detail);
                }
                writer.enqueueControl(Protocol.MSG_FPS_STATE, obj.toString().getBytes(StandardCharsets.UTF_8));
            } catch (Throwable ignored) {}
        }

        private void sendClipboardState(boolean ok, String direction, int length, String detail) {
            try {
                JSONObject obj = new JSONObject();
                obj.put("ok", ok);
                obj.put("direction", direction);
                obj.put("length", length);
                if (detail != null && !detail.isEmpty()) {
                    obj.put("detail", detail);
                }
                writer.enqueueControl(Protocol.MSG_CLIPBOARD_STATE, obj.toString().getBytes(StandardCharsets.UTF_8));
            } catch (Throwable ignored) {}
        }

        private void sendAudioState(boolean enabled, boolean ok, String detail) {
            try {
                JSONObject obj = new JSONObject();
                obj.put("enabled", enabled);
                obj.put("ok", ok);
                if (detail != null && !detail.isEmpty()) {
                    obj.put("detail", detail);
                }
                writer.enqueueControl(Protocol.MSG_AUDIO_STATE, obj.toString().getBytes(StandardCharsets.UTF_8));
            } catch (Throwable ignored) {}
        }
    }
}
