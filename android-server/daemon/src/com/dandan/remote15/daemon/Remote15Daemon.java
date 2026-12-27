package com.dandan.remote15.daemon;

import android.os.Looper;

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
 * Remote15 Phase 1 (M1) app_process daemon.
 * Usage:
 *   app_process -Djava.class.path=<jar> / com.dandan.remote15.daemon.Remote15Daemon <tokenFile> [port]
 */
public final class Remote15Daemon {
    private static final int TARGET_SHORT_SIDE = 720;
    private static final int DEFAULT_FPS = 60;
    private static final int DEFAULT_BITRATE_BPS = 6_000_000;
    private static final int AUTH_TIMEOUT_MS = 10_000;
    private static final int SESSION_READ_TIMEOUT_MS = 30_000;

    private final byte[] token;
    private final int port;
    private final DeviceState deviceState;
    private final InputInjector inputInjector;
    private final AtomicBoolean clientActive = new AtomicBoolean(false);
    private final SecureRandom random = new SecureRandom();

    public Remote15Daemon(byte[] token, int port) throws Exception {
        this.token = token;
        this.port = port;
        this.deviceState = new DeviceState();
        this.inputInjector = new InputInjector(deviceState);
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

    private void handleClient(Socket socket, String peer) {
        log("Client connected: " + peer);
        ScreenEncoder encoder = null;
        final Object writeLock = new Object();
        try {
            socket.setTcpNoDelay(true);
            socket.setSoTimeout(AUTH_TIMEOUT_MS);

            DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
            DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream(), 65536));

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

            // 4. Start screen capture + H.264 encoder
            int[] encSize = DeviceState.computeEncodeSize(info.width, info.height, TARGET_SHORT_SIDE);
            encoder = new ScreenEncoder(encSize[0], encSize[1], DEFAULT_FPS, DEFAULT_BITRATE_BPS, new ScreenEncoder.Listener() {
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
            });
            encoder.start();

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
                        encoder.requestKeyFrame();
                        break;
                    case Protocol.MSG_TEXT:
                    case Protocol.MSG_CLIPBOARD:
                    case Protocol.MSG_SET_QUALITY:
                        log("Received unimplemented M1 message type=0x"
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
            if (encoder != null) {
                encoder.stop();
            }
            inputInjector.cancelAllTouches();
            try { socket.close(); } catch (IOException ignored) {}
            clientActive.set(false);
            log("Client cleaned up: " + peer);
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
}
