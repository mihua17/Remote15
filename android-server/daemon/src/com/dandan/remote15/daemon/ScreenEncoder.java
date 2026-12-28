package com.dandan.remote15.daemon;

import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Bundle;
import android.util.Base64;
import android.view.Surface;

import org.json.JSONObject;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Mirrors display 0 via DisplayManager.createVirtualDisplay onto a MediaCodec H.264 encoder Surface.
 * Supports target frame-rate tiers 30 / 60 / 90 / 120 via KEY_FRAME_RATE, KEY_MAX_FPS_TO_ENCODER,
 * and KEY_OPERATING_RATE (with graceful fallback to base MediaFormat if vendor rejects optional keys).
 */
public final class ScreenEncoder {
    public interface Listener {
        void onVideoConfig(byte[] jsonPayload) throws Exception;
        void onVideoFrame(long ptsUs, boolean keyFrame, byte[] annexB) throws Exception;
        void onEncoderError(Throwable t);
    }

    private final int width;
    private final int height;
    private final int fps;
    private final int bitrateBps;
    private volatile int dynamicBitrateBps;
    private final Listener listener;

    private final AtomicBoolean running = new AtomicBoolean(false);
    private volatile MediaCodec codec;
    private volatile Surface inputSurface;
    private volatile VirtualDisplay virtualDisplay;
    private Thread encoderThread;

    private byte[] cachedSps;
    private byte[] cachedPps;
    private byte[] sentSps;
    private byte[] sentPps;

    public ScreenEncoder(int width, int height, int fps, int bitrateBps, Listener listener) {
        this.width = width;
        this.height = height;
        this.fps = fps;
        this.bitrateBps = bitrateBps;
        this.dynamicBitrateBps = bitrateBps;
        this.listener = listener;
    }

    public int getWidth() { return width; }
    public int getHeight() { return height; }
    public int getFps() { return fps; }
    public int getBitrateBps() { return bitrateBps; }
    public int getDynamicBitrateBps() { return dynamicBitrateBps; }

    public void setDynamicBitrateBps(int targetBps) {
        int clamped = Math.max(500_000, Math.min(bitrateBps, targetBps));
        if (clamped == this.dynamicBitrateBps) {
            return;
        }
        MediaCodec mc = this.codec;
        if (mc != null && running.get()) {
            try {
                Bundle params = new Bundle();
                params.putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, clamped);
                mc.setParameters(params);
                this.dynamicBitrateBps = clamped;
            } catch (Throwable t) {
                Remote15Daemon.log("WARN: setDynamicBitrateBps(" + clamped + ") failed: " + t.getMessage());
            }
        }
    }

    public void start() throws Exception {
        if (!running.compareAndSet(false, true)) {
            return;
        }
        try {
            codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            configureCodec(codec);
            inputSurface = codec.createInputSurface();
            codec.start();
            virtualDisplay = createMirrorVirtualDisplay(width, height, inputSurface);
            Remote15Daemon.log("ScreenEncoder started: " + width + "x" + height
                    + " @" + fps + "fps " + (bitrateBps / 1_000_000.0) + "Mbps");
            encoderThread = new Thread(this::encodeLoop, "remote15-encoder");
            encoderThread.start();
        } catch (Throwable t) {
            running.set(false);
            releaseResources();
            if (t instanceof Exception) {
                throw (Exception) t;
            }
            throw new RuntimeException(t);
        }
    }

    private void configureCodec(MediaCodec mc) {
        MediaFormat full = buildFormat(true, true);
        try {
            mc.configure(full, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            return;
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: Full low-latency+operatingRate MediaCodec configure failed ("
                    + t.getClass().getSimpleName() + "), retrying without operatingRate");
        }
        MediaFormat noOpRate = buildFormat(true, false);
        try {
            mc.configure(noOpRate, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            return;
        } catch (Throwable t) {
            Remote15Daemon.log("WARN: Low-latency MediaCodec configure failed ("
                    + t.getClass().getSimpleName() + "), retrying base format");
        }
        MediaFormat base = buildFormat(false, false);
        mc.configure(base, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
    }

    private MediaFormat buildFormat(boolean includeLowLatency, boolean includeOperatingRate) {
        MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height);
        format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
        format.setInteger(MediaFormat.KEY_BIT_RATE, bitrateBps);
        format.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
        format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);
        format.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000L); // 100ms repeat on static screen
        format.setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, (float) fps);
        if (includeOperatingRate) {
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, fps);
        }
        if (includeLowLatency) {
            format.setInteger(MediaFormat.KEY_PRIORITY, 0); // realtime
            format.setInteger("low-latency", 1);
        }
        return format;
    }

    private static VirtualDisplay createMirrorVirtualDisplay(int w, int h, Surface surface) throws Exception {
        Method m = DisplayManager.class.getDeclaredMethod(
                "createVirtualDisplay",
                String.class, int.class, int.class, int.class, Surface.class
        );
        m.setAccessible(true);
        VirtualDisplay vd = (VirtualDisplay) m.invoke(null, "remote15", w, h, 0, surface);
        if (vd == null) {
            throw new IllegalStateException("DisplayManager.createVirtualDisplay returned null");
        }
        return vd;
    }

    public void requestKeyFrame() {
        MediaCodec mc = this.codec;
        if (mc != null && running.get()) {
            try {
                Bundle params = new Bundle();
                params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
                mc.setParameters(params);
                Remote15Daemon.log("Requested sync/keyframe");
            } catch (Throwable t) {
                Remote15Daemon.log("WARN: requestKeyFrame failed: " + t);
            }
        }
    }

    public void stop() {
        if (!running.getAndSet(false)) {
            return;
        }
        VirtualDisplay vd = this.virtualDisplay;
        this.virtualDisplay = null;
        if (vd != null) {
            try {
                vd.release();
            } catch (Throwable ignored) {}
        }
        MediaCodec mc = this.codec;
        if (mc != null) {
            try {
                mc.signalEndOfInputStream();
            } catch (Throwable ignored) {}
        }
        Thread t = this.encoderThread;
        if (t != null && t != Thread.currentThread()) {
            t.interrupt();
            try {
                t.join(1500);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        releaseResources();
        Remote15Daemon.log("ScreenEncoder stopped");
    }

    private void releaseResources() {
        VirtualDisplay vd = this.virtualDisplay;
        this.virtualDisplay = null;
        if (vd != null) {
            try { vd.release(); } catch (Throwable ignored) {}
        }
        MediaCodec mc = this.codec;
        this.codec = null;
        if (mc != null) {
            try { mc.stop(); } catch (Throwable ignored) {}
            try { mc.release(); } catch (Throwable ignored) {}
        }
        Surface surf = this.inputSurface;
        this.inputSurface = null;
        if (surf != null) {
            try { surf.release(); } catch (Throwable ignored) {}
        }
    }

    private void encodeLoop() {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long frameCount = 0;
        long keyFrameCount = 0;
        try {
            while (running.get()) {
                MediaCodec mc = this.codec;
                if (mc == null) {
                    break;
                }
                int outIndex = mc.dequeueOutputBuffer(info, 50_000L);
                if (outIndex == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    continue;
                } else if (outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    MediaFormat outFmt = mc.getOutputFormat();
                    extractFromBuffer(outFmt.getByteBuffer("csd-0"));
                    extractFromBuffer(outFmt.getByteBuffer("csd-1"));
                    maybeEmitVideoConfig();
                } else if (outIndex >= 0) {
                    try {
                        ByteBuffer outBuf = mc.getOutputBuffer(outIndex);
                        if (outBuf != null && info.size > 0) {
                            byte[] data = new byte[info.size];
                            outBuf.position(info.offset);
                            outBuf.limit(info.offset + info.size);
                            outBuf.get(data);

                            boolean isConfig = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                            if (isConfig) {
                                extractFromBytes(data);
                                maybeEmitVideoConfig();
                            } else {
                                if (sentSps == null || sentPps == null) {
                                    extractFromBytes(data);
                                    maybeEmitVideoConfig();
                                }
                                boolean isKey = (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
                                        || containsNalType(data, 5);
                                listener.onVideoFrame(info.presentationTimeUs, isKey, data);
                                frameCount++;
                                if (isKey) {
                                    keyFrameCount++;
                                }
                            }
                        }
                    } finally {
                        mc.releaseOutputBuffer(outIndex, false);
                    }
                    if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        break;
                    }
                }
            }
        } catch (Throwable t) {
            if (running.get()) {
                Remote15Daemon.log("Encoder loop error: " + t);
                listener.onEncoderError(t);
            }
        } finally {
            Remote15Daemon.log("Encoder loop exited (frames=" + frameCount + ", keyframes=" + keyFrameCount + ")");
        }
    }

    private void extractFromBuffer(ByteBuffer bb) {
        if (bb == null) {
            return;
        }
        ByteBuffer dup = bb.duplicate();
        byte[] bytes = new byte[dup.remaining()];
        dup.get(bytes);
        extractFromBytes(bytes);
    }

    private void extractFromBytes(byte[] annexB) {
        for (byte[] nal : splitAnnexBNals(annexB)) {
            if (nal.length == 0) continue;
            int nalType = nal[0] & 0x1F;
            if (nalType == 7) {
                cachedSps = nal;
            } else if (nalType == 8) {
                cachedPps = nal;
            }
        }
    }

    private void maybeEmitVideoConfig() throws Exception {
        if (cachedSps == null || cachedPps == null) {
            return;
        }
        if (Arrays.equals(cachedSps, sentSps) && Arrays.equals(cachedPps, sentPps)) {
            return;
        }
        JSONObject cfg = new JSONObject();
        cfg.put("codec", "h264");
        cfg.put("width", width);
        cfg.put("height", height);
        cfg.put("fps", fps);
        cfg.put("sps", Base64.encodeToString(cachedSps, Base64.NO_WRAP));
        cfg.put("pps", Base64.encodeToString(cachedPps, Base64.NO_WRAP));
        listener.onVideoConfig(cfg.toString().getBytes(StandardCharsets.UTF_8));
        sentSps = Arrays.copyOf(cachedSps, cachedSps.length);
        sentPps = Arrays.copyOf(cachedPps, cachedPps.length);
        Remote15Daemon.log("Sent video-config: h264 " + width + "x" + height + " @" + fps + "fps"
                + " sps=" + cachedSps.length + "B pps=" + cachedPps.length + "B");
    }

    private static boolean containsNalType(byte[] annexB, int targetType) {
        for (byte[] nal : splitAnnexBNals(annexB)) {
            if (nal.length > 0 && (nal[0] & 0x1F) == targetType) {
                return true;
            }
        }
        return false;
    }

    private static List<byte[]> splitAnnexBNals(byte[] data) {
        List<byte[]> nals = new ArrayList<>();
        if (data == null || data.length == 0) {
            return nals;
        }
        List<int[]> starts = new ArrayList<>();
        int i = 0;
        while (i + 2 < data.length) {
            if (data[i] == 0 && data[i + 1] == 0) {
                if (data[i + 2] == 1) {
                    starts.add(new int[]{i, i + 3});
                    i += 3;
                    continue;
                } else if (i + 3 < data.length && data[i + 2] == 0 && data[i + 3] == 1) {
                    starts.add(new int[]{i, i + 4});
                    i += 4;
                    continue;
                }
            }
            i++;
        }
        if (starts.isEmpty()) {
            nals.add(data);
            return nals;
        }
        for (int s = 0; s < starts.size(); s++) {
            int nalStart = starts.get(s)[1];
            int nalEnd = (s + 1 < starts.size()) ? starts.get(s + 1)[0] : data.length;
            if (nalEnd > nalStart) {
                nals.add(Arrays.copyOfRange(data, nalStart, nalEnd));
            }
        }
        return nals;
    }
}
