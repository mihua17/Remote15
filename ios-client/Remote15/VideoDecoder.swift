import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import SwiftUI
import UIKit

/// Hardware H.264 decoder/renderer backed by AVSampleBufferDisplayLayer.
/// Accepts raw or Annex-B SPS/PPS to build CMVideoFormatDescription, converts Annex-B
/// frame NAL units to 4-byte length-prefixed AVCC, and enqueues CMSampleBuffers with
/// immediate display attachment for minimal latency.
final class VideoDecoder {
    private let queue = DispatchQueue(label: "com.dandan.remote15.video", qos: .userInteractive)
    private let pendingLock = NSLock()
    private var pendingFrames: Int = 0
    private var droppingUntilKeyframe: Bool = false
    private let maxPendingFrames: Int = 6
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var formatDescription: CMVideoFormatDescription?
    private var lastSps: Data?
    private var lastPps: Data?
    private var lastWidth: Int = 0
    private var lastHeight: Int = 0
    private var awaitingKeyframe = true
    private var lastErrorRequestTime: Date = .distantPast
    private var failureObserver: NSObjectProtocol?

    var onRequestKeyframe: (() -> Void)?

    deinit {
        if let observer = failureObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func attach(layer: AVSampleBufferDisplayLayer) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if let old = self.failureObserver {
                NotificationCenter.default.removeObserver(old)
                self.failureObserver = nil
            }
            self.displayLayer = layer
            self.awaitingKeyframe = true
            self.failureObserver = NotificationCenter.default.addObserver(
                forName: .AVSampleBufferDisplayLayerFailedToDecode,
                object: layer,
                queue: nil
            ) { [weak self] _ in
                self?.handleLayerDecodeError()
            }
        }
    }

    func configure(sps: Data, pps: Data, width: Int = 0, height: Int = 0) {
        let cleanSps = Self.extractSingleNal(from: sps, expectedType: 7) ?? Self.stripStartCode(sps)
        let cleanPps = Self.extractSingleNal(from: pps, expectedType: 8) ?? Self.stripStartCode(pps)
        guard !cleanSps.isEmpty, !cleanPps.isEmpty else { return }

        queue.async { [weak self] in
            guard let self = self else { return }
            if self.lastSps == cleanSps,
               self.lastPps == cleanPps,
               self.lastWidth == width,
               self.lastHeight == height,
               self.formatDescription != nil {
                return
            }
            guard let desc = Self.makeFormatDescription(sps: cleanSps, pps: cleanPps) else {
                self.triggerKeyframeRequest()
                return
            }
            let dimensionsChanged = (self.lastWidth != 0 && self.lastHeight != 0)
                && (self.lastWidth != width || self.lastHeight != height)
            self.lastSps = cleanSps
            self.lastPps = cleanPps
            self.lastWidth = width
            self.lastHeight = height
            self.formatDescription = desc
            self.awaitingKeyframe = true
            if let layer = self.displayLayer {
                if dimensionsChanged {
                    layer.flushAndRemoveImage()
                } else {
                    layer.flush()
                }
            }
        }
    }

    func decode(annexB: Data, ptsUs: Int64, keyFrame: Bool) {
        var shouldRequestKf = false
        pendingLock.lock()
        if keyFrame {
            droppingUntilKeyframe = false
        } else if droppingUntilKeyframe || pendingFrames >= maxPendingFrames {
            if !droppingUntilKeyframe {
                droppingUntilKeyframe = true
                shouldRequestKf = true
            }
            pendingLock.unlock()
            if shouldRequestKf {
                queue.async { [weak self] in
                    self?.triggerKeyframeRequest()
                }
            }
            return
        }
        pendingFrames += 1
        pendingLock.unlock()

        queue.async { [weak self] in
            guard let self = self else { return }
            defer {
                self.pendingLock.lock()
                self.pendingFrames = max(0, self.pendingFrames - 1)
                self.pendingLock.unlock()
            }
            let nals = Self.splitAnnexBNals(annexB)
            guard !nals.isEmpty else { return }

            // Update or initialize format description if inline SPS/PPS arrive (including resolution changes)
            var inlineSps: Data?
            var inlinePps: Data?
            for nal in nals where !nal.isEmpty {
                let nalType = nal[nal.startIndex] & 0x1F
                if nalType == 7 { inlineSps = nal }
                else if nalType == 8 { inlinePps = nal }
            }
            if let s = inlineSps ?? self.lastSps,
               let p = inlinePps ?? self.lastPps,
               (self.formatDescription == nil || (inlineSps != nil && inlineSps != self.lastSps) || (inlinePps != nil && inlinePps != self.lastPps)),
               let desc = Self.makeFormatDescription(sps: s, pps: p) {
                let changed = (self.formatDescription != nil) && (s != self.lastSps || p != self.lastPps)
                self.lastSps = s
                self.lastPps = p
                self.formatDescription = desc
                if changed {
                    self.displayLayer?.flush()
                }
            }

            guard let formatDesc = self.formatDescription, let layer = self.displayLayer else {
                return
            }

            if layer.status == .failed {
                layer.flush()
                self.awaitingKeyframe = true
                self.triggerKeyframeRequest()
            }

            var isIdr = keyFrame
            var avcc = Data()
            avcc.reserveCapacity(annexB.count + nals.count * 4)

            for nal in nals where !nal.isEmpty {
                let nalType = nal[nal.startIndex] & 0x1F
                if nalType == 7 || nalType == 8 || nalType == 9 {
                    continue
                }
                if nalType == 5 {
                    isIdr = true
                }
                var lengthBE = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &lengthBE) { avcc.append(contentsOf: $0) }
                avcc.append(nal)
            }

            guard !avcc.isEmpty else { return }

            if self.awaitingKeyframe {
                guard isIdr else { return }
                self.awaitingKeyframe = false
            }

            guard let sampleBuffer = Self.makeSampleBuffer(
                avccData: avcc,
                formatDescription: formatDesc,
                ptsUs: ptsUs,
                keyFrame: isIdr
            ) else {
                self.handleLayerDecodeError()
                return
            }

            if layer.isReadyForMoreMediaData {
                layer.enqueue(sampleBuffer)
            } else if isIdr {
                layer.flush()
                layer.enqueue(sampleBuffer)
            }
        }
    }

    func reset(removeImage: Bool) {
        pendingLock.lock()
        droppingUntilKeyframe = false
        pendingLock.unlock()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.formatDescription = nil
            self.lastSps = nil
            self.lastPps = nil
            self.lastWidth = 0
            self.lastHeight = 0
            self.awaitingKeyframe = true
            if let layer = self.displayLayer {
                if removeImage {
                    layer.flushAndRemoveImage()
                } else {
                    layer.flush()
                }
            }
        }
    }

    private func handleLayerDecodeError() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.displayLayer?.flush()
            self.awaitingKeyframe = true
            self.triggerKeyframeRequest()
        }
    }

    private func triggerKeyframeRequest() {
        let now = Date()
        guard now.timeIntervalSince(lastErrorRequestTime) >= 1.0 else { return }
        lastErrorRequestTime = now
        let cb = onRequestKeyframe
        DispatchQueue.main.async {
            cb?()
        }
    }

    private static func makeFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &desc
                        )
                    }
                }
            }
        }
        return status == noErr ? desc : nil
    }

    private static func makeSampleBuffer(
        avccData: Data,
        formatDescription: CMVideoFormatDescription,
        ptsUs: Int64,
        keyFrame: Bool
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let block = blockBuffer else {
            return nil
        }

        let copyStatus = avccData.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return OSStatus(-1) }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: avccData.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avccData.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sb = sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(keyFrame ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }
        return sb
    }

    private static func stripStartCode(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        if bytes.count >= 4 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 1 {
            return Data(bytes.dropFirst(4))
        }
        if bytes.count >= 3 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 1 {
            return Data(bytes.dropFirst(3))
        }
        return data
    }

    private static func extractSingleNal(from data: Data, expectedType: UInt8) -> Data? {
        for nal in splitAnnexBNals(data) where !nal.isEmpty {
            if (nal[nal.startIndex] & 0x1F) == expectedType {
                return nal
            }
        }
        return nil
    }

    private static func splitAnnexBNals(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count > 0 else { return [] }

        var starts: [(prefixStart: Int, nalStart: Int)] = []
        var i = 0
        while i + 2 < count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, i + 3))
                    i += 3
                    continue
                } else if i + 3 < count && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, i + 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }

        if starts.isEmpty {
            return [data]
        }

        var result: [Data] = []
        result.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let nalStart = starts[idx].nalStart
            let nalEnd = (idx + 1 < starts.count) ? starts[idx + 1].prefixStart : count
            if nalEnd > nalStart {
                result.append(Data(bytes[nalStart..<nalEnd]))
            }
        }
        return result
    }
}

final class SampleBufferDisplayUIView: UIView {
    let displayLayer = AVSampleBufferDisplayLayer()
    var rotationDegrees: Int = 0 {
        didSet {
            if oldValue != rotationDegrees {
                setNeedsLayout()
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayer()
    }

    private func configureLayer() {
        backgroundColor = .black
        clipsToBounds = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(displayLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.videoGravity = .resizeAspect
        let normalized = ((rotationDegrees % 360) + 360) % 360
        if normalized == 0 {
            displayLayer.transform = CATransform3DIdentity
            displayLayer.bounds = bounds
            displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        } else {
            let radians = CGFloat(normalized) * .pi / 180.0
            let swapped = (normalized == 90 || normalized == 270)
            let layerSize = swapped ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
            displayLayer.bounds = CGRect(origin: .zero, size: layerSize)
            displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            displayLayer.transform = CATransform3DMakeRotation(radians, 0, 0, 1)
        }
        CATransaction.commit()
    }
}

struct VideoDisplayView: UIViewRepresentable {
    let decoder: VideoDecoder
    var rotationDegrees: Int = 0

    func makeUIView(context: Context) -> SampleBufferDisplayUIView {
        let view = SampleBufferDisplayUIView()
        view.rotationDegrees = rotationDegrees
        decoder.attach(layer: view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: SampleBufferDisplayUIView, context: Context) {
        uiView.displayLayer.videoGravity = .resizeAspect
        if uiView.rotationDegrees != rotationDegrees {
            uiView.rotationDegrees = rotationDegrees
            uiView.setNeedsLayout()
        }
    }
}
