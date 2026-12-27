package com.dandan.remote15.daemon;

import android.os.Looper;

import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicBoolean;

import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * Remote15 (月遥) Android app_process daemon.
 * Usage:
 *   app_process -Djava.class.path=<jar> / com.dandan.remote15.daemon.Remote15Daemon <tokenFile> [port]
 */
public final class Remote15Daemon {
    private static final int DEFAULT_SHORT_SIDE = 720;
    private static final int DEFAULT_FPS = 60;
    private static final int DEFAULT_BITRATE_BPS = 6_000_000;
    private static final int MIN_FPS = 15;
    private static final int MAX_FPS = 60;
    private static final int MIN_BITRATE_BPS = 500_000;
    private static final int MAX_BITRATE_BPS = 20_000_000;
    private static final int AUTH_TIMEOUT_MS = 10_000;
    private static final int SESSION_READ_TIMEOUT_MS = 30_000;

    private final byte[] token;
    private final int port;
    private final DeviceState deviceState;
    private final InputInjector inputInjector;
    private final PseudoScreenOff pseudoScreenOff;
    private final AtomicBoolean clientActive = new AtomicBoolean(false);
    private final SecureRandom random = new SecureRandom();

    public Remote15Daemon(byte[] token, int port) throws Exception {
        this.token = token;
        this.port = port;
        this.deviceState = new DeviceState();
        this.inputInjector = new InputInjector(deviceState);
        this.pseudoScreenOff = new PseudoScreenOff();
        Runtime.getRuntime().addShutdownHook(new Thread(pseudoScreenOff::restoreIfNeeded, "remote15-shutdown"));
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
        DeviceState.DisplayInfoSnapshot snap = deviceState.query();
        log("Starting Remote15 daemon on port " + port
                + " (device=" + snap.model + " " + snap.width + "x" + snap.height
                + " rot=" + snap.rotation + " locked=" + snap.locked + ")");

        try (ServerSocket server = new ServerSocket()) {
            server.setReuseAddress(true);
            server.bind(new InetSocketAddress(port));
            log("Listening on 0.0.0.0:" + port);

            while (true) {
                Socket client = server.accept();
                String peer = String.valueOf(client.getRemoteSocketAddress());
                if (!clientActive.compareAndSet(false, true)) {
                    log("Rejecting concurrent client from " + peer + " (session already active)");
                    try { client.close(); } catch (IOException ignored) {}
                    continue;
                }
                Thread t = new Thread(() -> handleClient(client, peer), "remote15-client");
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

    private void handleClient(Socket socket, String peer) {
        log("Client connected: " + peer);
        final Object writeLock = new Object();
        final Object encoderLock = new Object();
        final Object audioLock = new Object();
        final ScreenEncoder[] encoderRef = new ScreenEncoder[1];
        final AudioCaptureEncoder[] audioRef = new AudioCaptureEncoder[1];
        try {
            socket.setTcpNoDelay(true);
            socket.setSoTimeout(AUTH_TIMEOUT_MS);

            DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
            DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream(), 131072));

            // 1. Hello challenge
            byte[] challenge = new byte[32];
            random.nextBytes(challenge);
            synchronized (writeLock) {
                Protocol.writeFrame(out, Protocol.MSG_HELLO, challenge);
            }

            // 2. Auth response
            Protocol.Frame authFrame = Protocol.readFrame(in);
            boolean authed = authFrame != null
                    && authFrame.type == Protocol.MSG_AUTH
                    && verifyHmac(authFrame.payload, challenge);
            synchronized (writeLock) {
                Protocol.writeFrame(out, Protocol.MSG_AUTH_RESULT, new byte[]{(byte) (authed ? 1 : 0)});
            }
            if (!authed) {
                log("Auth FAILED for " + peer + " — closing connection");
                return;
            }
            log("Auth OK for " + peer);

            socket.setSoTimeout(SESSION_READ_TIMEOUT_MS);

            // 3. Device info
            DeviceState.DisplayInfoSnapshot info = deviceState.query();
            byte[] infoBytes = info.toJson().toString().getBytes(StandardCharsets.UTF_8);
            synchronized (writeLock) {
                Protocol.writeFrame(out, Protocol.MSG_DEVICE_INFO, infoBytes);
            }
            log("Sent device-info: " + info.model + " " + info.width + "x" + info.height
                    + " rot=" + info.rotation + " locked=" + info.locked);

            final ScreenEncoder.Listener encoderListener = new ScreenEncoder.Listener() {
                @Override
                public void onVideoConfig(byte[] jsonPayload) throws Exception {
                    synchronized (writeLock) {
                        Protocol.writeFrame(out, Protocol.MSG_VIDEO_CONFIG, jsonPayload);
                    }
                }

                @Override
                public void onVideoFrame(long ptsUs, boolean keyFrame, byte[] annexB) throws Exception {
                    synchronized (writeLock) {
                        Protocol.writeVideoFrame(out, ptsUs, keyFrame, annexB);
                    }
                }

                @Override
                public void onEncoderError(Throwable t) {
                    try { socket.close(); } catch (IOException ignored) {}
                }
            };

            // 4. Start initial screen capture + H.264 encoder (default 720p; client may switch via set-quality)
            int[] initSize = DeviceState.computeEncodeSize(info.width, info.height, DEFAULT_SHORT_SIDE);
            synchronized (encoderLock) {
                ScreenEncoder enc = new ScreenEncoder(initSize[0], initSize[1], DEFAULT_FPS, DEFAULT_BITRATE_BPS, encoderListener);
                enc.start();
                encoderRef[0] = enc;
            }

            // 5. Control / heartbeat loop
            while (!socket.isClosed()) {
                Protocol.Frame frame = Protocol.readFrame(in);
                if (frame == null) {
                    log("Client EOF: " + peer);
                    break;
                }
                switch (frame.type) {
                    case Protocol.MSG_TOUCH:
                        inputInjector.handleTouchPayload(frame.payload);
                        break;
                    case Protocol.MSG_KEY:
                        inputInjector.handleKeyPayload(frame.payload);
                        break;
                    case Protocol.MSG_PING:
                        synchronized (writeLock) {
                            Protocol.writeFrame(out, Protocol.MSG_PONG, frame.payload);
                        }
                        break;
                    case Protocol.MSG_PONG:
                        break;
                    case Protocol.MSG_REQUEST_KEYFRAME:
                        synchronized (encoderLock) {
                            if (encoderRef[0] != null) {
                                encoderRef[0].requestKeyFrame();
                            }
                        }
                        break;
                    case Protocol.MSG_SET_QUALITY:
                        handleSetQuality(frame.payload, encoderLock, encoderRef, encoderListener);
                        break;
                    case Protocol.MSG_SET_SCREEN_OFF:
                        handleSetScreenOff(frame.payload, writeLock, out);
                        break;
                    case Protocol.MSG_SET_AUDIO:
                        handleSetAudio(frame.payload, audioLock, audioRef, writeLock, out);
                        break;
                    case Protocol.MSG_TEXT:
                    case Protocol.MSG_CLIPBOARD:
                        log("Received unimplemented message type=0x"
                                + Integer.toHexString(frame.type & 0xFF) + " (ignored)");
                        break;
                    default:
                        // Protocol rule: ignore unknown types for forward compatibility
                        break;
                }
            }
        } catch (Throwable t) {
            log("Session ended for " + peer + ": " + t.getClass().getSimpleName() + ": " + t.getMessage());
        } finally {
            synchronized (audioLock) {
                if (audioRef[0] != null) {
                    audioRef[0].stop();
                    audioRef[0] = null;
                }
            }
            synchronized (encoderLock) {
                if (encoderRef[0] != null) {
                    encoderRef[0].stop();
                    encoderRef[0] = null;
                }
            }
            inputInjector.cancelAllTouches();
            pseudoScreenOff.restoreIfNeeded();
            try { socket.close(); } catch (IOException ignored) {}
            clientActive.set(false);
            log("Client cleaned up: " + peer);
        }
    }

    private void handleSetQuality(
            byte[] payload,
            Object encoderLock,
            ScreenEncoder[] encoderRef,
            ScreenEncoder.Listener listener
    ) {
        try {
            JSONObject obj = new JSONObject(new String(payload, StandardCharsets.UTF_8));
            DeviceState.DisplayInfoSnapshot snap = deviceState.query();
            int nativeShort = Math.min(snap.width, snap.height);

            int reqWidth = obj.optInt("width", DEFAULT_SHORT_SIDE);
            int targetShort = (reqWidth <= 0) ? nativeShort : clamp(reqWidth, 240, nativeShort);
            int reqFps = clamp(obj.optInt("fps", DEFAULT_FPS), MIN_FPS, MAX_FPS);
            int reqBitrate = clamp(obj.optInt("bitrateBps", defaultBitrateForWidth(targetShort)), MIN_BITRATE_BPS, MAX_BITRATE_BPS);
            String preset = obj.optString("preset", "");

            int[] encSize = DeviceState.computeEncodeSize(snap.width, snap.height, targetShort);
            synchronized (encoderLock) {
                ScreenEncoder cur = encoderRef[0];
                if (cur != null
                        && cur.getWidth() == encSize[0]
                        && cur.getHeight() == encSize[1]
                        && cur.getFps() == reqFps
                        && cur.getBitrateBps() == reqBitrate) {
                    log("set-quality matches current encoder (" + encSize[0] + "x" + encSize[1]
                            + " @" + reqFps + "fps " + (reqBitrate / 1_000_000.0) + "Mbps) — requesting keyframe");
                    cur.requestKeyFrame();
                    return;
                }
                log("Switching quality" + (preset.isEmpty() ? "" : " [" + preset + "]") + ": "
                        + encSize[0] + "x" + encSize[1] + " @" + reqFps + "fps "
                        + (reqBitrate / 1_000_000.0) + "Mbps");
                if (cur != null) {
                    cur.stop();
                    encoderRef[0] = null;
                }
                ScreenEncoder next = new ScreenEncoder(encSize[0], encSize[1], reqFps, reqBitrate, listener);
                next.start();
                encoderRef[0] = next;
            }
        } catch (Throwable t) {
            log("ERROR: set-quality failed: " + t);
        }
    }

    private void handleSetScreenOff(byte[] payload, Object writeLock, DataOutputStream out) {
        boolean wantOff = payload != null && payload.length >= 1 && payload[0] != 0;
        PseudoScreenOff.StateResult res = pseudoScreenOff.setScreenOff(wantOff);
        try {
            synchronized (writeLock) {
                Protocol.writeFrame(out, Protocol.MSG_SCREEN_OFF_STATE, res.toJsonBytes());
            }
        } catch (IOException e) {
            log("WARN: failed to send screen-off-state: " + e.getMessage());
        }
    }

    private void handleSetAudio(
            byte[] payload,
            Object audioLock,
            AudioCaptureEncoder[] audioRef,
            Object writeLock,
            DataOutputStream out
    ) {
        boolean wantAudio = payload != null && payload.length >= 1 && payload[0] != 0;
        synchronized (audioLock) {
            if (!wantAudio) {
                if (audioRef[0] != null) {
                    audioRef[0].stop();
                    audioRef[0] = null;
                }
                sendAudioState(writeLock, out, false, true, "stopped");
                return;
            }
            if (audioRef[0] != null && audioRef[0].isRunning()) {
                sendAudioState(writeLock, out, true, true, "already-running");
                return;
            }
            try {
                AudioCaptureEncoder audio = new AudioCaptureEncoder(new AudioCaptureEncoder.Listener() {
                    @Override
                    public void onAudioConfig(byte[] jsonPayload) throws Exception {
                        synchronized (writeLock) {
                            Protocol.writeFrame(out, Protocol.MSG_AUDIO_CONFIG, jsonPayload);
                        }
                    }

                    @Override
                    public void onAudioFrame(long ptsUs, byte[] aacData) throws Exception {
                        synchronized (writeLock) {
                            Protocol.writeAudioFrame(out, ptsUs, aacData);
                        }
                    }

                    @Override
                    public void onAudioFailed(String reason) {
                        synchronized (audioLock) {
                            audioRef[0] = null;
                        }
                        sendAudioState(writeLock, out, false, false, reason);
                    }
                });
                audio.start();
                audioRef[0] = audio;
                sendAudioState(writeLock, out, true, true, "streaming");
            } catch (Throwable t) {
                audioRef[0] = null;
                String reason = t.getClass().getSimpleName() + ": " + t.getMessage();
                log("WARN: Audio start failed (continuing video-only): " + reason);
                sendAudioState(writeLock, out, false, false, reason);
            }
        }
    }

    private static void sendAudioState(Object writeLock, DataOutputStream out, boolean enabled, boolean ok, String detail) {
        try {
            JSONObject obj = new JSONObject();
            obj.put("enabled", enabled);
            obj.put("ok", ok);
            if (detail != null && !detail.isEmpty()) {
                obj.put("detail", detail);
            }
            byte[] bytes = obj.toString().getBytes(StandardCharsets.UTF_8);
            synchronized (writeLock) {
                Protocol.writeFrame(out, Protocol.MSG_AUDIO_STATE, bytes);
            }
        } catch (Throwable ignored) {}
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
}
