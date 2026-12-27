package com.dandan.remote15.server

/** 与 protocol/PROTOCOL.md 一一对应，改协议先改文档再改这里和 iOS 端。 */
object Protocol {
    const val PORT = 28183
    const val VERSION: Byte = 1
    val MAGIC = byteArrayOf(0x52, 0x31) // 'R1'

    const val MSG_HELLO: Byte = 0x01
    const val MSG_AUTH: Byte = 0x02
    const val MSG_AUTH_RESULT: Byte = 0x03
    const val MSG_DEVICE_INFO: Byte = 0x04
    const val MSG_VIDEO_CONFIG: Byte = 0x10
    const val MSG_VIDEO_FRAME: Byte = 0x11
    const val MSG_TOUCH: Byte = 0x20
    const val MSG_KEY: Byte = 0x21
    const val MSG_TEXT: Byte = 0x22
    const val MSG_CLIPBOARD: Byte = 0x23
    const val MSG_PING: Byte = 0x30
    const val MSG_PONG: Byte = 0x31
    const val MSG_REQUEST_KEYFRAME: Byte = 0x32
    const val MSG_SET_QUALITY: Byte = 0x33
    const val MSG_STATS: Byte = 0x3F
}
