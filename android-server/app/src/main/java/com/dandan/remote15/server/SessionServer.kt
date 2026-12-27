package com.dandan.remote15.server

import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * TCP 会话服务：只监听局域网/Tailscale（部署时用防火墙限定来源，见 magisk-module）。
 * 握手：hello(challenge) -> auth(HMAC) -> device-info -> video-config -> frames。
 */
class SessionServer(private val token: ByteArray) {
    @Volatile var running = false
        private set

    fun start() {
        running = true
        Thread {
            ServerSocket(Protocol.PORT).use { server ->
                while (running) {
                    val client = server.accept()
                    Thread { handle(client) }.start()
                }
            }
        }.start()
    }

    private fun handle(socket: Socket) {
        socket.use {
            val input = DataInputStream(it.getInputStream())
            val output = DataOutputStream(it.getOutputStream())
            val challenge = ByteArray(32).also { SecureRandom().nextBytes(it) }
            writeFrame(output, Protocol.MSG_HELLO, challenge)
            val (type, payload) = readFrame(input) ?: return
            val ok = type == Protocol.MSG_AUTH && verify(payload, challenge)
            writeFrame(output, Protocol.MSG_AUTH_RESULT, byteArrayOf(if (ok) 1 else 0))
            if (!ok) return
            // TODO(Phase1): device-info -> CaptureEncoder 推流；循环读 touch/key/text/ping
        }
    }

    private fun verify(response: ByteArray, challenge: ByteArray): Boolean {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(token, "HmacSHA256"))
        return java.security.MessageDigest.isEqual(mac.doFinal(challenge), response)
    }

    private fun writeFrame(out: DataOutputStream, type: Byte, payload: ByteArray) {
        out.write(Protocol.MAGIC); out.writeByte(Protocol.VERSION.toInt())
        out.writeByte(type.toInt()); out.writeInt(payload.size); out.write(payload); out.flush()
    }

    private fun readFrame(input: DataInputStream): Pair<Byte, ByteArray>? {
        val magic = ByteArray(2); input.readFully(magic)
        if (!magic.contentEquals(Protocol.MAGIC)) return null
        val version = input.readByte(); if (version != Protocol.VERSION) return null
        val type = input.readByte()
        val len = input.readInt(); require(len in 0..16_777_216)
        val payload = ByteArray(len); input.readFully(payload)
        return type to payload
    }

    fun stop() { running = false }
}
