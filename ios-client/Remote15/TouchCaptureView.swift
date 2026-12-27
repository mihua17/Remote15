import SwiftUI
import UIKit

/// Transparent UIKit touch overlay that maps aspect-fit letterboxed touch coordinates
/// to Android display pixels and emits down/move/up/cancel with per-finger pointerId.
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

    private var activePointers: [ObjectIdentifier: UInt8] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true
    }

    private func allocatePointerId() -> UInt8? {
        let used = Set(activePointers.values)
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

    private func mapToAndroidPixels(_ point: CGPoint, requireInside: Bool) -> (Float, Float)? {
        let rect = videoContentRect()
        guard rect.width > 0, rect.height > 0 else { return nil }
        if requireInside && !rect.contains(point) {
            return nil
        }
        let clampedX = min(max(point.x - rect.minX, 0), rect.width)
        let clampedY = min(max(point.y - rect.minY, 0), rect.height)
        let ax = Float((clampedX / rect.width) * androidWidth)
        let ay = Float((clampedY / rect.height) * androidHeight)
        return (ax, ay)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard activePointers[key] == nil,
                  let coords = mapToAndroidPixels(touch.location(in: self), requireInside: true),
                  let pid = allocatePointerId() else {
                continue
            }
            activePointers[key] = pid
            onTouch?(.down, pid, coords.0, coords.1)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let pid = activePointers[key],
                  let coords = mapToAndroidPixels(touch.location(in: self), requireInside: false) else {
                continue
            }
            onTouch?(.move, pid, coords.0, coords.1)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let pid = activePointers.removeValue(forKey: key),
                  let coords = mapToAndroidPixels(touch.location(in: self), requireInside: false) else {
                continue
            }
            onTouch?(.up, pid, coords.0, coords.1)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let key = ObjectIdentifier(touch)
            guard let pid = activePointers.removeValue(forKey: key) else {
                continue
            }
            let coords = mapToAndroidPixels(touch.location(in: self), requireInside: false) ?? (0, 0)
            onTouch?(.cancel, pid, coords.0, coords.1)
        }
    }
}
