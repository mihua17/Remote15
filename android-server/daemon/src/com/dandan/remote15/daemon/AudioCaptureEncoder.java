package com.dandan.remote15.daemon;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.media.MediaRecorder;
import android.os.Build;
import android.util.Base64;

import org.json.JSONObject;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Captures system playback audio via AudioRecord (REMOTE_SUBMIX, 48kHz stereo PCM16)
 * and encodes raw AAC-LC frames (~128kbps) via MediaCodec for native iOS playback.
 * Any failure degrades gracefully to video-only without crashing the daemon.
 */
public final class AudioCaptureEncoder {
    public static final int SAMPLE_RATE = 48_000;
    public static final int CHANNELS = 2;
    public static final int BITRATE_BPS = 128_000;
    private static final int AAC_SAMPLES_PER_FRAME = 1024;
    private static final int PCM_FRAME_BYTES = AAC_SAMPLES_PER_FRAME * CHANNELS * 2; // 4096 bytes = 21.33ms

    public interface Listener {
        void onAudioConfig(byte[] jsonPayload) throws Exception;
        void onAudioFrame(long ptsUs, byte[] aacData) throws Exception;
        void onAudioFailed(String reason);
    }

    private final Listener listener;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private volatile AudioRecord audioRecord;
    private volatile MediaCodec codec;
    private Thread captureThread;
    private Thread outputThread;
    private volatile boolean configSent = false;

    public AudioCaptureEncoder(Listener listener) {
        this.listener = listener;
    }

    public boolean isRunning() {
        return running.get();
    }

    public void start() throws Exception {
        if (!running.compareAndSet(false, true)) {
            return;
        }
        configSent = false;
        try {
            AudioRecord ar = createRemoteSubmixRecord();
            if (ar.getState() != AudioRecord.STATE_INITIALIZED) {
                ar.release();
                throw new IllegalStateException("AudioRecord not initialized (state=" + ar.getState() + ")");
            }
            this.audioRecord = ar;

            MediaCodec mc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC);
            MediaFormat fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, CHANNELS);
            fmt.setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC);
            fmt.setInteger(MediaFormat.KEY_BIT_RATE, BITRATE_BPS);
            fmt.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, PCM_FRAME_BYTES * 4);
            mc.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            mc.start();
            this.codec = mc;

            ar.startRecording();
            if (ar.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                throw new IllegalStateException("AudioRecord failed to enter RECORDSTATE_RECORDING");
            }

            captureThread = new Thread(this::captureLoop, "remote15-audio-in");
            outputThread = new Thread(this::outputLoop, "remote15-audio-out");
            captureThread.start();
            outputThread.start();
            Remote15Daemon.log("AudioCaptureEncoder started: REMOTE_SUBMIX "
                    + SAMPLE_RATE + "Hz " + CHANNELS + "ch AAC-LC " + (BITRATE_BPS / 1000) + "kbps");
        } catch (Throwable t) {
            running.set(false);
            releaseResources();
            if (t instanceof Exception) {
                throw (Exception) t;
            }
            throw new RuntimeException(t);
        }
    }

    private static AudioRecord createRemoteSubmixRecord() throws Exception {
        AudioAttributes.Builder attrBuilder = new AudioAttributes.Builder();
        Method setInternalPreset = AudioAttributes.Builder.class.getMethod("setInternalCapturePreset", int.class);
        setInternalPreset.invoke(attrBuilder, MediaRecorder.AudioSource.REMOTE_SUBMIX);
        AudioAttributes attrs = attrBuilder.build();

        AudioFormat audioFormat = new AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                .build();

        int minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT);
        int bufSize = Math.max(Math.max(minBuf, PCM_FRAME_BYTES) * 4, SAMPLE_RATE * CHANNELS * 2 / 10);

        AudioRecord.Builder builder = new AudioRecord.Builder();
        Method setAudioAttributes = AudioRecord.Builder.class.getMethod("setAudioAttributes", AudioAttributes.class);
        setAudioAttributes.invoke(builder, attrs);
        builder.setAudioFormat(audioFormat)
                .setBufferSizeInBytes(bufSize);

        if (Build.VERSION.SDK_INT >= 31) {
            builder.setContext(new FakeShellContext());
        }
        return builder.build();
    }

    public void stop() {
        if (!running.getAndSet(false)) {
            return;
        }
        AudioRecord ar = this.audioRecord;
        if (ar != null) {
            try { ar.stop(); } catch (Throwable ignored) {}
        }
        Thread inT = this.captureThread;
        Thread outT = this.outputThread;
        if (inT != null && inT != Thread.currentThread()) {
            inT.interrupt();
            try { inT.join(1000); } catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
        }
        if (outT != null && outT != Thread.currentThread()) {
            outT.interrupt();
            try { outT.join(1000); } catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
        }
        releaseResources();
        Remote15Daemon.log("AudioCaptureEncoder stopped");
    }

    private void releaseResources() {
        AudioRecord ar = this.audioRecord;
        this.audioRecord = null;
        if (ar != null) {
            try { ar.stop(); } catch (Throwable ignored) {}
            try { ar.release(); } catch (Throwable ignored) {}
        }
        MediaCodec mc = this.codec;
        this.codec = null;
        if (mc != null) {
            try { mc.stop(); } catch (Throwable ignored) {}
            try { mc.release(); } catch (Throwable ignored) {}
        }
    }

    private void captureLoop() {
        byte[] pcmBuf = new byte[PCM_FRAME_BYTES];
        long pcmFrames = 0;
        int peakAbs = 0;
        double sumSq = 0.0;
        long totalSamples = 0;
        try {
            while (running.get()) {
                AudioRecord ar = this.audioRecord;
                MediaCodec mc = this.codec;
                if (ar == null || mc == null) break;

                int filled = 0;
                while (filled < pcmBuf.length && running.get()) {
                    int n = ar.read(pcmBuf, filled, pcmBuf.length - filled);
                    if (n > 0) {
                        filled += n;
                    } else if (n < 0) {
                        throw new IllegalStateException("AudioRecord.read error: " + n);
                    }
                }
                if (!running.get() || filled <= 0) break;

                // Track PCM energy stats cleanly for diagnostics
                for (int i = 0; i + 1 < filled; i += 2) {
                    int sample = (short) ((pcmBuf[i] & 0xFF) | (pcmBuf[i + 1] << 8));
                    int abs = Math.abs(sample);
                    if (abs > peakAbs) peakAbs = abs;
                    sumSq += (double) sample * (double) sample;
                    totalSamples++;
                }

                long ptsUs = System.nanoTime() / 1000L;
                int inIdx = mc.dequeueInputBuffer(50_000L);
                if (inIdx >= 0) {
                    ByteBuffer inBuf = mc.getInputBuffer(inIdx);
                    if (inBuf != null) {
                        inBuf.clear();
                        int toPut = Math.min(filled, inBuf.remaining());
                        inBuf.put(pcmBuf, 0, toPut);
                        mc.queueInputBuffer(inIdx, 0, toPut, ptsUs, 0);
                        pcmFrames++;
                    }
                }
            }
        } catch (Throwable t) {
            if (running.getAndSet(false)) {
                Remote15Daemon.log("WARN: Audio capture loop failed (degrading to video-only): " + t);
                releaseResources();
                listener.onAudioFailed(t.getClass().getSimpleName() + ": " + t.getMessage());
            }
        } finally {
            double rms = totalSamples > 0 ? Math.sqrt(sumSq / totalSamples) : 0.0;
            Remote15Daemon.log(String.format(
                    java.util.Locale.US,
                    "Audio capture loop exited (pcmChunks=%d, peak=%d, rms=%.2f)",
                    pcmFrames, peakAbs, rms
            ));
        }
    }

    private void outputLoop() {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long encodedFrames = 0;
        try {
            while (running.get()) {
                MediaCodec mc = this.codec;
                if (mc == null) break;

                int outIdx = mc.dequeueOutputBuffer(info, 50_000L);
                if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                    continue;
                } else if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    MediaFormat outFmt = mc.getOutputFormat();
                    ByteBuffer csd0 = outFmt.getByteBuffer("csd-0");
                    if (csd0 != null && !configSent) {
                        ByteBuffer dup = csd0.duplicate();
                        byte[] asc = new byte[dup.remaining()];
                        dup.get(asc);
                        emitAudioConfig(asc);
                    }
                } else if (outIdx >= 0) {
                    try {
                        ByteBuffer outBuf = mc.getOutputBuffer(outIdx);
                        if (outBuf != null && info.size > 0) {
                            byte[] data = new byte[info.size];
                            outBuf.position(info.offset);
                            outBuf.limit(info.offset + info.size);
                            outBuf.get(data);

                            boolean isConfig = (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0;
                            if (isConfig) {
                                if (!configSent) {
                                    emitAudioConfig(data);
                                }
                            } else {
                                if (!configSent) {
                                    emitAudioConfig(null);
                                }
                                listener.onAudioFrame(info.presentationTimeUs, data);
                                encodedFrames++;
                            }
                        }
                    } finally {
                        mc.releaseOutputBuffer(outIdx, false);
                    }
                    if ((info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        break;
                    }
                }
            }
        } catch (Throwable t) {
            if (running.getAndSet(false)) {
                Remote15Daemon.log("WARN: Audio output loop failed (degrading to video-only): " + t);
                releaseResources();
                listener.onAudioFailed(t.getClass().getSimpleName() + ": " + t.getMessage());
            }
        } finally {
            Remote15Daemon.log("Audio output loop exited (aacFrames=" + encodedFrames + ")");
        }
    }

    private void emitAudioConfig(byte[] asc) throws Exception {
        JSONObject cfg = new JSONObject();
        cfg.put("codec", "aac-lc");
        cfg.put("sampleRate", SAMPLE_RATE);
        cfg.put("channels", CHANNELS);
        cfg.put("bitrateBps", BITRATE_BPS);
        if (asc != null && asc.length > 0) {
            cfg.put("asc", Base64.encodeToString(asc, Base64.NO_WRAP));
        }
        listener.onAudioConfig(cfg.toString().getBytes(StandardCharsets.UTF_8));
        configSent = true;
        Remote15Daemon.log("Sent audio-config: aac-lc " + SAMPLE_RATE + "Hz " + CHANNELS + "ch"
                + (asc != null ? (" asc=" + asc.length + "B") : ""));
    }
}
