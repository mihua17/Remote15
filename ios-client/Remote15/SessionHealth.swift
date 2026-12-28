import Foundation

/// Pure, testable session health primitives for YueYao v1.0.1+:
/// - Activity-aware heartbeat evaluation (never kills an active video/audio stream solely on pong age)
/// - Device-info handshake timeout policy (3s after Auth OK)
/// - O(1) amortized protocol v1 frame buffer cursor (avoids per-frame Data copies at 120fps)
enum SessionHealth {
    static let pingIntervalSeconds: TimeInterval = 2.0
    static let heartbeatTimeoutSeconds: TimeInterval = 6.0
    static let deviceInfoTimeoutSeconds: TimeInterval = 3.0
    static let delayedPongLogIntervalSeconds: TimeInterval = 4.0

    enum HeartbeatVerdict: Equatable {
        case healthy
        case pongDelayedMediaActive(pongAge: TimeInterval, mediaAge: TimeInterval)
        case timedOut(pongAge: TimeInterval, mediaAge: TimeInterval)
    }

    /// Evaluates connection liveness from BOTH pong recency and inbound media/frame recency.
    /// Declares timeout ONLY when pong AND inbound media activity are BOTH stale beyond `timeoutSeconds`.
    static func evaluateHeartbeat(
        now: Date,
        lastPongDate: Date,
        lastInboundMediaDate: Date,
        timeoutSeconds: TimeInterval = heartbeatTimeoutSeconds
    ) -> HeartbeatVerdict {
        let pongAge = max(0, now.timeIntervalSince(lastPongDate))
        let mediaAge = max(0, now.timeIntervalSince(lastInboundMediaDate))
        if pongAge > timeoutSeconds {
            if mediaAge > timeoutSeconds {
                return .timedOut(pongAge: pongAge, mediaAge: mediaAge)
            }
            return .pongDelayedMediaActive(pongAge: pongAge, mediaAge: mediaAge)
        }
        return .healthy
    }

    /// Evaluates whether the post-auth `device-info` handshake frame has timed out.
    static func isDeviceInfoTimedOut(
        now: Date,
        authOkDate: Date,
        receivedDeviceInfo: Bool,
        timeoutSeconds: TimeInterval = deviceInfoTimeoutSeconds
    ) -> Bool {
        guard !receivedDeviceInfo else { return false }
        return now.timeIntervalSince(authOkDate) >= timeoutSeconds
    }
}

/// Amortized O(1) incremental parser for YueYao protocol v1 binary framing (`'R' '1' ver type len[4] payload`).
/// Avoids O(N^2) buffer copying when multiple 120fps video/audio frames coalesce in a single TCP read.
struct FrameBufferCursor {
    enum ParseResult: Equatable {
        case frame(rawType: UInt8, payload: Data)
        case needMoreData
        case invalidMagic
        case unsupportedVersion(UInt8)
        case invalidLength(Int)
    }

    private static let magic0: UInt8 = 0x52 // 'R'
    private static let magic1: UInt8 = 0x31 // '1'
    private static let protocolVersion: UInt8 = 1
    private static let maxPayloadBytes: Int = 16 * 1024 * 1024
    private static let compactThresholdBytes: Int = 65536

    private var storage = Data()
    private var readOffset: Int = 0

    var unreadCount: Int {
        max(0, storage.count - readOffset)
    }

    mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        if readOffset >= storage.count {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        storage.append(chunk)
    }

    mutating func reset(keepingCapacity: Bool = false) {
        storage.removeAll(keepingCapacity: keepingCapacity)
        readOffset = 0
    }

    mutating func nextFrame() -> ParseResult {
        guard unreadCount >= 8 else {
            return .needMoreData
        }
        let base = storage.startIndex + readOffset
        let m0 = storage[base]
        let m1 = storage[base + 1]
        let ver = storage[base + 2]
        let rawType = storage[base + 3]

        if m0 != Self.magic0 || m1 != Self.magic1 {
            return .invalidMagic
        }
        if ver != Self.protocolVersion {
            return .unsupportedVersion(ver)
        }

        let length = Int(
            (UInt32(storage[base + 4]) << 24)
                | (UInt32(storage[base + 5]) << 16)
                | (UInt32(storage[base + 6]) << 8)
                | UInt32(storage[base + 7])
        )
        if length < 0 || length > Self.maxPayloadBytes {
            return .invalidLength(length)
        }
        guard unreadCount >= 8 + length else {
            return .needMoreData
        }

        let payloadStart = base + 8
        let payloadEnd = payloadStart + length
        let payload = length == 0 ? Data() : Data(storage[payloadStart..<payloadEnd])
        readOffset += 8 + length

        if readOffset >= storage.count {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= Self.compactThresholdBytes && readOffset * 2 >= storage.count {
            storage = Data(storage[(storage.startIndex + readOffset)..<storage.endIndex])
            readOffset = 0
        }

        return .frame(rawType: rawType, payload: payload)
    }
}
