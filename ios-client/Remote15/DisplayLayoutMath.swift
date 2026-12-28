import Foundation

/// Pure, platform-independent 2D size in logical points or Android display pixels.
struct DisplaySize: Equatable {
    var width: Double
    var height: Double

    var isValid: Bool {
        width > 0 && height > 0 && width.isFinite && height.isFinite
    }

    var isLandscape: Bool {
        width > height
    }
}

/// Pure, platform-independent 2D point.
struct DisplayPoint: Equatable {
    var x: Double
    var y: Double
}

/// Pure, platform-independent rectangle in container coordinates.
struct DisplayRect: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var minX: Double { x }
    var maxX: Double { x + width }
    var minY: Double { y }
    var maxY: Double { y + height }
}

/// Resolved Android logical display geometry and live video frame aspect ratio.
struct ResolvedDisplayGeometry: Equatable {
    /// Logical Android pixel coordinate space expected by InputManager (e.g. 1200x2670 or 2670x1200).
    let androidDisplaySize: DisplaySize
    /// Decoded video stream pixel dimensions matching AVSampleBufferDisplayLayer's aspect-fit frame.
    let videoFrameSize: DisplaySize
    /// Extra client-side rotation in degrees (0, 90, 180, 270) when a server sends unrotated frames.
    /// Android's DisplayManager VirtualDisplay mirrors display 0 upright, so swapped streams stay 0.
    let videoLayerRotationDegrees: Int

    var isAndroidLandscape: Bool {
        androidDisplaySize.isLandscape
    }
}

/// Pure geometry math for full-screen aspect-fit video layout and multi-orientation touch mapping.
enum DisplayLayoutMath {
    static let defaultAndroidSize = DisplaySize(width: 1200, height: 2670)

    /// Margins smaller than or equal to this threshold (in points) represent slight screen aspect
    /// ratio differences (e.g. 19.5:9 iPhone vs 20:9 Xiaomi 15, ~5pt) rather than visible letterbox
    /// black bars, so bezel-edge swipes (status bar pull-down, edge back gesture) clamp cleanly.
    /// Larger margins (> 8pt, e.g. landscape-in-portrait black bars) are strictly ignored on touch down.
    static let defaultBezelTolerance: Double = 8.0

    /// Resolves Android logical display dimensions (for touch injection) and video aspect ratio
    /// from daemon-reported `device-info` and `video-config`.
    ///
    /// Rules:
    /// - Base physical short/long sides come from `device-info` (falling back to `video-config` or 1200x2670).
    /// - When `video-config` reports valid non-square dimensions, its orientation (width > height vs
    ///   width < height) is treated as the live stream orientation so even a daemon that updates
    ///   `video-config` without resending `device-info` maps touches accurately in both orientations.
    /// - When `video-config` is unavailable, `device-info` swapped dimensions (`width > height`) or
    ///   an unswapped `rotation` flag (`1` or `3`) both resolve to landscape `(long, short)`.
    static func resolveDisplayGeometry(
        deviceInfoWidth: Int?,
        deviceInfoHeight: Int?,
        deviceInfoRotation: Int?,
        videoConfigWidth: Int?,
        videoConfigHeight: Int?,
        fallbackSize: DisplaySize = defaultAndroidSize
    ) -> ResolvedDisplayGeometry {
        let validDevice: DisplaySize? = {
            if let w = deviceInfoWidth, let h = deviceInfoHeight, w > 0, h > 0 {
                return DisplaySize(width: Double(w), height: Double(h))
            }
            return nil
        }()

        let validVideo: DisplaySize? = {
            if let w = videoConfigWidth, let h = videoConfigHeight, w > 0, h > 0 {
                return DisplaySize(width: Double(w), height: Double(h))
            }
            return nil
        }()

        let baseRef = validDevice ?? validVideo ?? fallbackSize
        let baseShort = min(baseRef.width, baseRef.height)
        let baseLong = max(baseRef.width, baseRef.height)

        let normalizedRotation: Int = {
            let r = deviceInfoRotation ?? 0
            return ((r % 4) + 4) % 4
        }()
        let rotationIndicatesLandscape = (normalizedRotation == 1 || normalizedRotation == 3)

        let isLandscape: Bool
        if let v = validVideo, v.width != v.height {
            isLandscape = v.width > v.height
        } else if let d = validDevice {
            if d.width > d.height {
                isLandscape = true
            } else if d.width < d.height && rotationIndicatesLandscape {
                isLandscape = true
            } else {
                isLandscape = false
            }
        } else {
            isLandscape = rotationIndicatesLandscape
        }

        let androidSize = isLandscape
            ? DisplaySize(width: baseLong, height: baseShort)
            : DisplaySize(width: baseShort, height: baseLong)

        let videoSize: DisplaySize
        if let v = validVideo {
            videoSize = v
        } else {
            videoSize = androidSize
        }

        return ResolvedDisplayGeometry(
            androidDisplaySize: androidSize,
            videoFrameSize: videoSize,
            videoLayerRotationDegrees: 0
        )
    }

    /// Computes the exact aspect-fit rectangle of `video` centered inside `container`,
    /// matching `AVLayerVideoGravity.resizeAspect`.
    static func videoContentRect(container: DisplaySize, video: DisplaySize) -> DisplayRect {
        guard container.isValid, video.isValid else {
            return DisplayRect(x: 0, y: 0, width: 0, height: 0)
        }
        let scale = min(container.width / video.width, container.height / video.height)
        let cw = video.width * scale
        let ch = video.height * scale
        let ox = (container.width - cw) * 0.5
        let oy = (container.height - ch) * 0.5
        return DisplayRect(x: ox, y: oy, width: cw, height: ch)
    }

    /// Maps a point in full-screen container coordinates to Android logical pixel coordinates.
    ///
    /// - When `requireInside == true` (initial touch down):
    ///   - Any touch inside a real black letterbox/pillarbox bar (`margin > bezelTolerance`) returns `nil`
    ///     so black-bar taps never mis-tap Android UI.
    ///   - Edges flush with the physical screen (or hairline aspect margins `<= bezelTolerance`, e.g.
    ///     top status bar edge) accept bezel touches and clamp cleanly into `[0, androidDisplay - 1]`.
    /// - When `requireInside == false` (active drag move/up/cancel or secondary pinch finger):
    ///   - Always clamps safely into `[0, androidDisplay - 1]` so gestures never drop or stick.
    static func mapTouchToAndroid(
        point: DisplayPoint,
        container: DisplaySize,
        video: DisplaySize,
        androidDisplay: DisplaySize,
        requireInside: Bool,
        bezelTolerance: Double = defaultBezelTolerance
    ) -> DisplayPoint? {
        guard point.x.isFinite, point.y.isFinite, androidDisplay.isValid else {
            return nil
        }
        let rect = videoContentRect(container: container, video: video)
        guard rect.width > 0, rect.height > 0 else {
            return nil
        }

        if requireInside {
            let leftMargin = rect.minX
            let rightMargin = container.width - rect.maxX
            let topMargin = rect.minY
            let bottomMargin = container.height - rect.maxY

            let allowedMinX = (leftMargin > bezelTolerance) ? rect.minX : -2.0
            let allowedMaxX = (rightMargin > bezelTolerance) ? rect.maxX : (container.width + 2.0)
            let allowedMinY = (topMargin > bezelTolerance) ? rect.minY : -2.0
            let allowedMaxY = (bottomMargin > bezelTolerance) ? rect.maxY : (container.height + 2.0)

            guard point.x >= allowedMinX,
                  point.x <= allowedMaxX,
                  point.y >= allowedMinY,
                  point.y <= allowedMaxY else {
                return nil
            }
        }

        let normX = min(max((point.x - rect.minX) / rect.width, 0.0), 1.0)
        let normY = min(max((point.y - rect.minY) / rect.height, 0.0), 1.0)

        let maxX = max(0.0, androidDisplay.width - 1.0)
        let maxY = max(0.0, androidDisplay.height - 1.0)

        let ax = min(max(normX * androidDisplay.width, 0.0), maxX)
        let ay = min(max(normY * androidDisplay.height, 0.0), maxY)
        return DisplayPoint(x: ax, y: ay)
    }

    /// Returns true when Android is showing a landscape UI while iPhone is still held in portrait.
    static func shouldShowRotateToLandscapeHint(
        androidDisplay: DisplaySize,
        container: DisplaySize
    ) -> Bool {
        androidDisplay.isValid && container.isValid && androidDisplay.isLandscape && !container.isLandscape
    }
}
