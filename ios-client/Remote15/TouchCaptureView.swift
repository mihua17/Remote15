import SwiftUI
import UIKit

/// Transparent UIKit multi-touch overlay that maps aspect-fit letterboxed touch coordinates
/// to Android display pixels and emits full multi-pointer lifecycles (down/move/up/cancel)
/// for concurrent fingers (two-finger pinch zoom, two-finger swipe, up to 10 pointers).
struct TouchCaptureView: UIViewRepresentable {
    var androidWidth: CGFloat
    var androidHeight: CGFloat
    var onTouch: (RemoteProtocol.TouchAction, UInt8, Float, Float) -> Void

    func makeUIView(context: Context) -> TouchOverlayUIView {
        let view = TouchOverlayUIView()
        view.androidWidth = androidWidth
        view.androidHeight = androidHeight
        view.onTouch = onTouch
        return view
    }

    func updateUIView(_ uiView: TouchOverlayUIView, context: Context) {
        uiView.androidWidth = androidWidth
        uiView.androidHeight = androidHeight
        uiView.onTouch = onTouch
    }
}

final class TouchOverlayUIView: UIView {
    var androidWidth: CGFloat = 1200
    var androidHeight: CGFloat = 2670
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

    private func videoContentRect() -> CGRect {
        let vw = bounds.width
        let vh = bounds.height
        guard vw > 0, vh > 0, androidWidth > 0, androidHeight > 0 else {
            return .zero
        }
        let scale = min(vw / androidWidth, vh / androidHeight)
        let cw = androidWidth * scale
        let ch = androidHeight * scale
        let ox = (vw - cw) * 0.5
        let oy = (vh - ch) * 0.5
        return CGRect(x: ox, y: oy, width: cw, height: ch)
    }

    /// Maps view-local touch location to Android pixel coordinates.
    /// Allows a generous 20pt edge forgiveness margin for the initial finger, and always clamps
    /// secondary concurrent fingers (`requireInside == false`) so two-finger pinch near letterbox
    /// edges never drops the second finger.
    private func mapToAndroidPixels(_ point: CGPoint, requireInside: Bool) -> (Float, Float)? {
        let rect = videoContentRect()
        guard rect.width > 0, rect.height > 0 else { return nil }
        if requireInside {
            let tolerantRect = rect.insetBy(dx: -20, dy: -20)
            guard tolerantRect.contains(point) else { return nil }
        }
        let clampedX = min(max(point.x - rect.minX, 0), rect.width)
        let clampedY = min(max(point.y - rect.minY, 0), rect.height)
        let ax = Float((clampedX / rect.width) * androidWidth)
        let ay = Float((clampedY / rect.height) * androidHeight)
        return (ax, ay)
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
