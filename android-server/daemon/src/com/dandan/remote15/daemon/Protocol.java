package com.dandan.remote15.daemon;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/**
 * Remote15 (月遥) protocol v1 constants and frame I/O.
 * Matches protocol/PROTOCOL.md exactly.
 */
public final class Protocol {
    public static final int DEFAULT_PORT = 28183;
    public static final byte VERSION = 1;
    public static final byte MAGIC_0 = 0x52; // 'R'
    public static final byte MAGIC_1 = 0x31; // '1'
    public static final int MAX_PAYLOAD_BYTES = 16 * 1024 * 1024;

    public static final byte MSG_HELLO = 0x01;
    public static final byte MSG_AUTH = 0x02;
    public static final byte MSG_AUTH_RESULT = 0x03;
    public static final byte MSG_DEVICE_INFO = 0x04;

    public static final byte MSG_VIDEO_CONFIG = 0x10;
    public static final byte MSG_VIDEO_FRAME = 0x11;
    public static final byte MSG_AUDIO_CONFIG = 0x12;
    public static final byte MSG_AUDIO_FRAME = 0x13;

    public static final byte MSG_TOUCH = 0x20;
    public static final byte MSG_KEY = 0x21;
    public static final byte MSG_TEXT = 0x22;
    public static final byte MSG_CLIPBOARD = 0x23;
    public static final byte MSG_GET_CLIPBOARD = 0x24;
    public static final byte MSG_CLIPBOARD_STATE = 0x25;

    public static final byte MSG_PING = 0x30;
    public static final byte MSG_PONG = 0x31;
    public static final byte MSG_REQUEST_KEYFRAME = 0x32;
    public static final byte MSG_SET_QUALITY = 0x33;
    public static final byte MSG_SET_SCREEN_OFF = 0x34;
    public static final byte MSG_SCREEN_OFF_STATE = 0x35;
    public static final byte MSG_SET_AUDIO = 0x36;
    public static final byte MSG_AUDIO_STATE = 0x37;
    public static final byte MSG_SET_FPS = 0x38;
    public static final byte MSG_FPS_STATE = 0x39;
    public static final byte MSG_STATS = 0x3F;

    public static final byte MSG_FILE_LIST_REQ = 0x40;
    public static final byte MSG_FILE_LIST_RESP = 0x41;
    public static final byte MSG_FILE_OFFER = 0x42;
    public static final byte MSG_FILE_ACCEPT = 0x43;
    public static final byte MSG_FILE_CHUNK = 0x44;
    public static final byte MSG_FILE_ACK = 0x45;
    public static final byte MSG_FILE_DONE = 0x46;
    public static final byte MSG_FILE_CANCEL = 0x47;
    public static final byte MSG_FILE_GET = 0x48;

    public static final int TOUCH_DOWN = 0;
    public static final int TOUCH_MOVE = 1;
    public static final int TOUCH_UP = 2;
    public static final int TOUCH_CANCEL = 3;

    public static final int KEY_DOWN = 0;
    public static final int KEY_UP = 1;

    private Protocol() {}

    public static final class Frame {
        public final byte type;
        public final byte[] payload;

        public Frame(byte type, byte[] payload) {
            this.type = type;
            this.payload = payload;
        }
    }

    public static ByteBuffer encodeFrameBuffer(byte type, byte[] payload) {
        int len = payload == null ? 0 : payload.length;
        ByteBuffer buf = ByteBuffer.allocate(8 + len).order(ByteOrder.BIG_ENDIAN);
        buf.put(MAGIC_0);
        buf.put(MAGIC_1);
        buf.put(VERSION);
        buf.put(type);
        buf.putInt(len);
        if (len > 0) {
            buf.put(payload);
        }
        buf.flip();
        return buf;
    }

    public static ByteBuffer encodeVideoFrameBuffer(long ptsUs, boolean keyFrame, byte[] annexB) {
        int annexLen = annexB == null ? 0 : annexB.length;
        int payloadLen = 9 + annexLen;
        ByteBuffer buf = ByteBuffer.allocate(8 + payloadLen).order(ByteOrder.BIG_ENDIAN);
        buf.put(MAGIC_0);
        buf.put(MAGIC_1);
        buf.put(VERSION);
        buf.put(MSG_VIDEO_FRAME);
        buf.putInt(payloadLen);
        buf.putLong(ptsUs);
        buf.put((byte) (keyFrame ? 1 : 0));
        if (annexLen > 0) {
            buf.put(annexB);
        }
        buf.flip();
        return buf;
    }

    public static ByteBuffer encodeAudioFrameBuffer(long ptsUs, byte[] aacData) {
        int aacLen = aacData == null ? 0 : aacData.length;
        int payloadLen = 8 + aacLen;
        ByteBuffer buf = ByteBuffer.allocate(8 + payloadLen).order(ByteOrder.BIG_ENDIAN);
        buf.put(MAGIC_0);
        buf.put(MAGIC_1);
        buf.put(VERSION);
        buf.put(MSG_AUDIO_FRAME);
        buf.putInt(payloadLen);
        buf.putLong(ptsUs);
        if (aacLen > 0) {
            buf.put(aacData);
        }
        buf.flip();
        return buf;
    }

    public static ByteBuffer encodeFileChunkBuffer(int transferId, long offset, byte[] data, int len) {
        int chunkLen = (data == null || len <= 0) ? 0 : Math.min(len, data.length);
        int payloadLen = 12 + chunkLen;
        ByteBuffer buf = ByteBuffer.allocate(8 + payloadLen).order(ByteOrder.BIG_ENDIAN);
        buf.put(MAGIC_0);
        buf.put(MAGIC_1);
        buf.put(VERSION);
        buf.put(MSG_FILE_CHUNK);
        buf.putInt(payloadLen);
        buf.putInt(transferId);
        buf.putLong(offset);
        if (chunkLen > 0) {
            buf.put(data, 0, chunkLen);
        }
        buf.flip();
        return buf;
    }

    public static void writeFrame(DataOutputStream out, byte type, byte[] payload) throws IOException {
        byte[] header = new byte[8];
        header[0] = MAGIC_0;
        header[1] = MAGIC_1;
        header[2] = VERSION;
        header[3] = type;
        int len = payload == null ? 0 : payload.length;
        header[4] = (byte) ((len >>> 24) & 0xFF);
        header[5] = (byte) ((len >>> 16) & 0xFF);
        header[6] = (byte) ((len >>> 8) & 0xFF);
        header[7] = (byte) (len & 0xFF);
        out.write(header);
        if (len > 0) {
            out.write(payload);
        }
        out.flush();
    }

    public static void writeVideoFrame(DataOutputStream out, long ptsUs, boolean keyFrame, byte[] annexB) throws IOException {
        int payloadLen = 9 + annexB.length;
        ByteBuffer buf = ByteBuffer.allocate(8 + 9).order(ByteOrder.BIG_ENDIAN);
        buf.put(MAGIC_0);
        buf.put(MAGIC_1);
        buf.put(VERSION);
        buf.put(MSG_VIDEO_FRAME);
        buf.putInt(payloadLen);
        buf.putLong(ptsUs);
        buf.put((byte) (keyFrame ? 1 : 0));
        out.write(buf.array());
        if (annexB.length > 0) {
            out.write(annexB);
        }
        out.flush();
    }

    public static void writeAudioFrame(DataOutputStream out, long ptsUs, byte[] aacData) throws IOException {
        int payloadLen = 8 + aacData.length;
        ByteBuffer buf = ByteBuffer.allocate(8 + 8).order(ByteOrder.BIG_ENDIAN);
        buf.put(MAGIC_0);
        buf.put(MAGIC_1);
        buf.put(VERSION);
        buf.put(MSG_AUDIO_FRAME);
        buf.putInt(payloadLen);
        buf.putLong(ptsUs);
        out.write(buf.array());
        if (aacData.length > 0) {
            out.write(aacData);
        }
        out.flush();
    }

    public static Frame readFrame(DataInputStream in) throws IOException {
        byte[] header = new byte[8];
        try {
            in.readFully(header);
        } catch (EOFException e) {
            return null;
        }
        if (header[0] != MAGIC_0 || header[1] != MAGIC_1) {
            throw new IOException(String.format("Invalid magic: 0x%02x 0x%02x", header[0], header[1]));
        }
        if (header[2] != VERSION) {
            throw new IOException("Unsupported protocol version: " + (header[2] & 0xFF));
        }
        byte type = header[3];
        int len = ((header[4] & 0xFF) << 24)
                | ((header[5] & 0xFF) << 16)
                | ((header[6] & 0xFF) << 8)
                | (header[7] & 0xFF);
        if (len < 0 || len > MAX_PAYLOAD_BYTES) {
            throw new IOException("Invalid payload length: " + len);
        }
        byte[] payload = new byte[len];
        if (len > 0) {
            in.readFully(payload);
        }
        return new Frame(type, payload);
    }
}
