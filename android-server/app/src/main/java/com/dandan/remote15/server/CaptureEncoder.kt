package com.dandan.remote15.server

/**
 * 抓屏 + 硬编。Phase 0 先验证，再填实现：
 * 1. root 下虚拟显示 / SurfaceControl 抓主屏（Android 17 / HyperOS 是否可用）
 * 2. 伪熄屏（背光 0）时合成器是否正常出帧
 * 3. 降级路：MediaProjection（需用户授权）
 * 输出：H.264 Annex-B 帧 + SPS/PPS，回调给 SessionServer。
 */
class CaptureEncoder(
    private val onConfig: (sps: ByteArray, pps: ByteArray, width: Int, height: Int) -> Unit,
    private val onFrame: (ptsUs: Long, keyFrame: Boolean, data: ByteArray) -> Unit,
) {
    @Volatile var running = false
        private set

    fun start(targetWidth: Int = 720, fps: Int = 60, bitrateBps: Int = 6_000_000) {
        // TODO(Phase0/1): 创建编码器 Surface -> 绑定虚拟显示 -> MediaCodec 低延迟模式出帧
        running = true
    }

    fun requestKeyFrame() { /* TODO: MediaCodec PARAMETER_KEY_REQUEST_SYNC_FRAME */ }
    fun stop() { running = false }
}
