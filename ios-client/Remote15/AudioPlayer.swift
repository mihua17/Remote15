import Foundation
import AVFoundation
import AudioToolbox

/// Low-latency AAC-LC audio decoder and playback engine using AVAudioEngine + AVAudioConverter.
/// Includes a small jitter buffer (~64ms prebuffer, max ~256ms cap) and coarse A/V timestamp sync.
/// Volume follows iOS system volume.
final class AudioPlayer {
    private let queue = DispatchQueue(label: "com.dandan.remote15.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()

    private var inputFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var engineAttached = false
    private var isStarted = false
    private var isMuted = false

    private let prebufferFrames = 3       // ~64 ms @ 48kHz / 1024 samples
    private let maxQueuedBuffers = 12     // ~256 ms hard ceiling
    private let maxAvLagUs: Int64 = 250_000
    private var scheduledBuffers = 0
    private var configuredSampleRate = 0
    private var configuredChannels = 0
    private var interruptionObserver: NSObjectProtocol?

    init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }
    }

    deinit {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        stop()
    }

    func configure(sampleRate: Int, channels: Int, asc: Data?) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard sampleRate > 0, channels > 0 else { return }
            if self.configuredSampleRate == sampleRate,
               self.configuredChannels == channels,
               self.converter != nil,
               self.engine.isRunning {
                return
            }

            self.teardownEngineLocked()

            var inDesc = AudioStreamBasicDescription(
                mSampleRate: Double(sampleRate),
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
                mBytesPerPacket: 0,
                mFramesPerPacket: 1024,
                mBytesPerFrame: 0,
                mChannelsPerFrame: UInt32(channels),
                mBitsPerChannel: 0,
                mReserved: 0
            )
            guard let inFmt = AVAudioFormat(streamDescription: &inDesc),
                  let outFmt = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: Double(sampleRate),
                    channels: AVAudioChannelCount(channels),
                    interleaved: false
                  ),
                  let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
                return
            }

            if let asc = asc, !asc.isEmpty {
                conv.magicCookie = asc
            }

            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setPreferredIOBufferDuration(0.01)
                try session.setActive(true)

                if !self.engineAttached {
                    self.engine.attach(self.playerNode)
                    self.engineAttached = true
                }
                self.engine.connect(self.playerNode, to: self.engine.mainMixerNode, format: outFmt)
                self.playerNode.volume = self.isMuted ? 0.0 : 1.0
                self.engine.prepare()
                try self.engine.start()

                self.inputFormat = inFmt
                self.outputFormat = outFmt
                self.converter = conv
                self.configuredSampleRate = sampleRate
                self.configuredChannels = channels
                self.scheduledBuffers = 0
                self.isStarted = false
            } catch {
                self.teardownEngineLocked()
            }
        }
    }

    func enqueue(aacData: Data, ptsUs: Int64, latestVideoPtsUs: Int64) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isMuted,
                  !aacData.isEmpty,
                  let inFmt = self.inputFormat,
                  let outFmt = self.outputFormat,
                  let conv = self.converter else {
                return
            }

            // Coarse A/V sync & bounded jitter queue: drop stale packets if lagging >250ms or queue saturated
            if self.scheduledBuffers >= self.maxQueuedBuffers {
                return
            }
            if latestVideoPtsUs > 0 && ptsUs > 0 && (latestVideoPtsUs - ptsUs) > self.maxAvLagUs {
                return
            }

            if !self.engine.isRunning {
                do {
                    try self.engine.start()
                } catch {
                    return
                }
            }

            let compressed = AVAudioCompressedBuffer(
                format: inFmt,
                packetCapacity: 1,
                maximumPacketSize: aacData.count
            )
            compressed.packetCount = 1
            compressed.byteLength = UInt32(aacData.count)
            aacData.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(compressed.data, src, aacData.count)
                }
            }
            if let descs = compressed.packetDescriptions {
                descs[0] = AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(aacData.count)
                )
            }

            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: 1024) else {
                return
            }

            var provided = false
            var convError: NSError?
            let status = conv.convert(to: pcmBuffer, error: &convError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return compressed
            }

            guard status != .error, convError == nil, pcmBuffer.frameLength > 0 else {
                return
            }

            self.scheduledBuffers += 1
            self.playerNode.scheduleBuffer(pcmBuffer) { [weak self] in
                self?.queue.async {
                    guard let self = self else { return }
                    self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                }
            }

            if !self.isStarted && self.scheduledBuffers >= self.prebufferFrames {
                self.playerNode.play()
                self.isStarted = true
            } else if self.isStarted && !self.playerNode.isPlaying {
                self.playerNode.play()
            }
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isMuted = muted
            self.playerNode.volume = muted ? 0.0 : 1.0
            if muted {
                self.playerNode.stop()
                self.scheduledBuffers = 0
                self.isStarted = false
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.teardownEngineLocked()
        }
    }

    private func teardownEngineLocked() {
        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        converter = nil
        inputFormat = nil
        outputFormat = nil
        configuredSampleRate = 0
        configuredChannels = 0
        scheduledBuffers = 0
        isStarted = false
    }

    private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        queue.async { [weak self] in
            guard let self = self else { return }
            switch type {
            case .began:
                self.playerNode.pause()
            case .ended:
                if self.converter != nil && !self.isMuted {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    try? self.engine.start()
                    if self.isStarted {
                        self.playerNode.play()
                    }
                }
            @unknown default:
                break
            }
        }
    }
}
