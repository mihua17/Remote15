package com.dandan.remote15.daemon;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.SelectionKey;
import java.nio.channels.Selector;
import java.nio.channels.SocketChannel;

/**
 * Incremental non-blocking frame reader for Remote15 protocol v1 over a SocketChannel.
 *
 * Unlike blocking DataInputStream.readFully() with short SoTimeout, a read timeout here NEVER
 * discards partially received header/payload bytes and NEVER desynchronizes TCP framing.
 */
public final class FrameChannelReader implements AutoCloseable {
    public static final class ReadResult {
        public static final ReadResult TIMEOUT = new ReadResult(null, false, true);
        public static final ReadResult EOF = new ReadResult(null, true, false);

        public final Protocol.Frame frame;
        public final boolean eof;
        public final boolean timeout;

        private ReadResult(Protocol.Frame frame, boolean eof, boolean timeout) {
            this.frame = frame;
            this.eof = eof;
            this.timeout = timeout;
        }

        public static ReadResult frame(Protocol.Frame frame) {
            return new ReadResult(frame, false, false);
        }
    }

    private final SocketChannel channel;
    private final Selector selector;
    private final SelectionKey readKey;

    private final byte[] headerBuf = new byte[8];
    private int headerPos = 0;

    private boolean readingPayload = false;
    private byte currentType = 0;
    private byte[] payloadBuf = null;
    private int payloadPos = 0;

    private final ByteBuffer ioBuf = ByteBuffer.allocate(16384);

    public FrameChannelReader(SocketChannel channel) throws IOException {
        this.channel = channel;
        this.selector = Selector.open();
        this.readKey = channel.register(selector, SelectionKey.OP_READ);
        this.ioBuf.limit(0); // empty initially
    }

    /**
     * Reads the next complete protocol v1 frame within timeoutMs.
     * Returns ReadResult.TIMEOUT if the deadline expires cleanly (preserving any partial bytes),
     * ReadResult.EOF if the peer closed the connection, or ReadResult.frame(...) when complete.
     */
    public ReadResult readFrame(long timeoutMs) throws IOException {
        long deadlineMs = System.currentTimeMillis() + Math.max(1L, timeoutMs);
        while (true) {
            Protocol.Frame ready = consumeBuffered();
            if (ready != null) {
                return ReadResult.frame(ready);
            }

            long remaining = deadlineMs - System.currentTimeMillis();
            if (remaining <= 0) {
                return ReadResult.TIMEOUT;
            }

            ioBuf.clear();
            int n = channel.read(ioBuf);
            if (n < 0) {
                return ReadResult.EOF;
            }
            if (n > 0) {
                ioBuf.flip();
                continue;
            }

            // No bytes immediately available -> wait via Selector up to remaining deadline
            ioBuf.limit(0);
            int readyCount = selector.select(Math.min(remaining, 200L));
            if (readyCount > 0) {
                selector.selectedKeys().clear();
            }
            if (!channel.isOpen() || !readKey.isValid()) {
                return ReadResult.EOF;
            }
        }
    }

    public void wakeup() {
        try {
            selector.wakeup();
        } catch (Throwable ignored) {}
    }

    @Override
    public void close() {
        try { readKey.cancel(); } catch (Throwable ignored) {}
        try { selector.close(); } catch (IOException ignored) {}
    }

    private Protocol.Frame consumeBuffered() throws IOException {
        while (ioBuf.hasRemaining()) {
            if (!readingPayload) {
                int need = 8 - headerPos;
                int take = Math.min(need, ioBuf.remaining());
                ioBuf.get(headerBuf, headerPos, take);
                headerPos += take;
                if (headerPos < 8) {
                    return null;
                }
                if (headerBuf[0] != Protocol.MAGIC_0 || headerBuf[1] != Protocol.MAGIC_1) {
                    throw new IOException(String.format("Invalid magic: 0x%02x 0x%02x", headerBuf[0], headerBuf[1]));
                }
                if (headerBuf[2] != Protocol.VERSION) {
                    throw new IOException("Unsupported protocol version: " + (headerBuf[2] & 0xFF));
                }
                currentType = headerBuf[3];
                int len = ((headerBuf[4] & 0xFF) << 24)
                        | ((headerBuf[5] & 0xFF) << 16)
                        | ((headerBuf[6] & 0xFF) << 8)
                        | (headerBuf[7] & 0xFF);
                if (len < 0 || len > Protocol.MAX_PAYLOAD_BYTES) {
                    throw new IOException("Invalid payload length: " + len);
                }
                if (len == 0) {
                    headerPos = 0;
                    return new Protocol.Frame(currentType, new byte[0]);
                }
                payloadBuf = new byte[len];
                payloadPos = 0;
                readingPayload = true;
            } else {
                int need = payloadBuf.length - payloadPos;
                int take = Math.min(need, ioBuf.remaining());
                ioBuf.get(payloadBuf, payloadPos, take);
                payloadPos += take;
                if (payloadPos < payloadBuf.length) {
                    return null;
                }
                Protocol.Frame frame = new Protocol.Frame(currentType, payloadBuf);
                headerPos = 0;
                readingPayload = false;
                payloadBuf = null;
                payloadPos = 0;
                return frame;
            }
        }
        return null;
    }
}
