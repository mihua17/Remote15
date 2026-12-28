import SwiftUI
import UIKit

/// Transparent UIKit multi-touch overlay that maps aspect-fit letterboxed touch coordinates
/// to Android display pixels across all 4 orientation combinations and emits full multi-pointer
/// lifecycles (down/move/up/cancel) for concurrent fingers (up to 10 pointers).
struct TouchCaptureView: UIViewRepresentable {
    var androidDisplaySize: DisplaySize
    var videoFrameSize: DisplaySize
    var onTouch: (RemoteProtocol.TouchAction, UInt8, Float, Float) -> Void

    func makeUIView(context: Context) -> TouchOverlayUIView {
        let view = TouchOverlayUIView()
        view.updateGeometry(androidDisplaySize: androidDisplaySize, videoFrameSize: videoFrameSize)
        view.onTouch = onTouch
        return view
    }

    func updateUIView(_ uiView: TouchOverlayUIView, context: Context) {
        uiView.updateGeometry(androidDisplaySize: androidDisplaySize, videoFrameSize: videoFrameSize)
        uiView.onTouch = onTouch
    }
}

final class TouchOverlayUIView: UIView {
    private var androidDisplaySize: DisplaySize = DisplayLayoutMath.defaultAndroidSize
    private var videoFrameSize: DisplaySize = DisplayLayoutMath.defaultAndroidSize
    private var lastLayoutBoundsSize: CGSize = .zero
    var onTouch: ((RemoteProtocol.TouchAction, UInt8, Float, Float) -> Void)?

    private struct ActiveTouch {
        let pointerId: UInt8
        weak var touch: UITouch?
        var lastX: Float
        var lastY: Float
    }

    private var activePointers: [ObjectIdentifier: ActiveTouch] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true
        isExclusiveTouch = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    func updateGeometry(androidDisplaySize: DisplaySize, videoFrameSize: DisplaySize) {
        let orientationChanged = self.androidDisplaySize.isLandscape != androidDisplaySize.isLandscape
            || self.videoFrameSize.isLandscape != videoFrameSize.isLandscape
        self.androidDisplaySize = androidDisplaySize
        self.videoFrameSize = videoFrameSize
        if orientationChanged {
            cancelAllActivePointers()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.size.width - lastLayoutBoundsSize.width) > 1.0
            || abs(bounds.size.height - lastLayoutBoundsSize.height) > 1.0 {
            let hadPriorLayout = lastLayoutBoundsSize.width > 1.0 && lastLayoutBoundsSize.height > 1.0
            lastLayoutBoundsSize = bounds.size
            if hadPriorLayout {
                cancelAllActivePointers()
            }
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            cancelAllActivePointers()
        }
    }

    private func allocatePointerId() -> UInt8? {
        let used = Set(activePointers.values.map(\.pointerId))
        for candidate: UInt8 in 0..<10 {
            if !used.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Maps full-screen view-local touch location to Android logical pixel coordinates.
    /// Initial finger touches (`requireInside == true`) inside real black letterbox/pillarbox bars
    /// are ignored so they never mis-tap Android; flush top/side edges (including Android status bar)
    /// map accurately. Active dragged pointers and secondary pinch fingers clamp safely.
    private func mapToAndroidPixels(_ point: CGPoint, requireInside: Bool) -> (Float, Float)? {
        let container = DisplaySize(width: Double(bounds.width), height: Double(bounds.height))
        guard let mapped = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: Double(point.x), y: Double(point.y)),
            container: container,
            video: videoFrameSize,
            androidDisplay: androidDisplaySize,
            requireInside: requireInside
        ) else {
            return nil
        }
        return (Float(mapped.x), Float(mapped.y))
    }

    /// Removes any lingering pointer whose UITouch has already ended/cancelled or been deallocated.
    private func pruneStaleTouches() {
        var staleKeys: [ObjectIdentifier] = []
        for (key, entry) in activePointers {
            guard let t = entry.touch else {
                staleKeys.append(key)
                continue
            }
            if t.phase == .ended || t.phase == .cancelled {
                staleKeys.append(key)
            }
        }
        for key in staleKeys {
            if let removed = activePointers.removeValue(forKey: key) {
                onTouch?(.cancel, removed.pointerId, removed.lastX, removed.lastY)
            }
        }
    }

    private func cancelAllActivePointers() {
        guard !activePointers.isEmpty else { return }
        let snapshot = Array(activePointers.values)
        activePointers.removeAll()
        for entry in snapshot {
            onTouch?(.cancel, entry.pointerId, entry.lastX, entry.lastY)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        pruneStaleTouches()
        // Deterministic ordering when multiple fingers touch down in the same frame
        let ordered = touches.sorted { a, b in
            let pa = a.location(in: self)
            let pb = b.location(in: self)
            return pa.x != pb.x ? pa.x < pb.x : pa.y < pb.y
        }
        for touch in ordered {
            let key = ObjectIdentifier(touch)
            let requireInside = activePointers.isEmpty
            guard activePointers[key] == nil,
                  let coords = mapToAndroidPixels(touch.location(in: self), requireInside: requireInside),
                  let pid = allocatePointerId() else {
                continue
            }
            activePointers[key] = ActiveTouch(pointerId: pid, touch: touch, lastX: coords.0, lastY: coords.1)
            onTouch?(.down, pid, coords.0, coords.1)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard var entry = activePointers[key],
                  let coords = mapToAndroidPixels(touch.location(in: self), requireInside: false) else {
                continue
            }
            if abs(coords.0 - entry.lastX) < 0.25 && abs(coords.1 - entry.lastY) < 0.25 {
                continue
            }
            entry.lastX = coords.0
            entry.lastY = coords.1
            activePointers[key] = entry
            onTouch?(.move, entry.pointerId, coords.0, coords.1)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let entry = activePointers.removeValue(forKey: key) else {
                continue
            }
            let coords = mapToAndroidPixels(touch.location(in: self), requireInside: false) ?? (entry.lastX, entry.lastY)
            onTouch?(.up, entry.pointerId, coords.0, coords.1)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let entry = activePointers.removeValue(forKey: key) else {
                continue
            }
            let coords = mapToAndroidPixels(touch.location(in: self), requireInside: false) ?? (entry.lastX, entry.lastY)
            onTouch?(.cancel, entry.pointerId, coords.0, coords.1)
        }
    }
}
