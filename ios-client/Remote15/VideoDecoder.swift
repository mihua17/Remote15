import Foundation
import VideoToolbox
import AVFoundation

/// H.264 硬解（骨架）。
/// MVP 路线：SPS/PPS 建 CMVideoFormatDescription，帧封装 CMSampleBuffer
/// 送 AVSampleBufferDisplayLayer；延迟不满意再换 VTDecompressionSession + Metal。
final class VideoDecoder {
    // TODO(Phase1): configure(sps:pps:) / decode(annexB:ptsUs:keyFrame:)
}
