import Foundation

/// Edge to which the floating remote toolbar or collapsed moon ball snaps upon release.
enum ToolbarDockEdge: String, Codable, Equatable, CaseIterable {
    case top
    case bottom
    case left
    case right
}

/// Persisted orientation-independent normalized dock coordinate.
/// - For `.top` / `.bottom`: `fraction` in `[0, 1]` maps `[minX, maxX]`.
/// - For `.left` / `.right`: `fraction` in `[0, 1]` maps `[minY, maxY]`.
struct SavedToolbarPosition: Codable, Equatable {
    var edge: ToolbarDockEdge
    var fraction: Double

    static let defaultPortrait = SavedToolbarPosition(edge: .bottom, fraction: 0.5)
    static let defaultLandscape = SavedToolbarPosition(edge: .bottom, fraction: 0.5)
}

struct ToolbarPoint: Equatable {
    var x: Double
    var y: Double
}

struct ToolbarSize: Equatable {
    var width: Double
    var height: Double
}

struct ToolbarInsets: Equatable {
    var top: Double
    var leading: Double
    var bottom: Double
    var trailing: Double

    static let zero = ToolbarInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
}

/// Pure, platform-independent geometry math for dragging, safe-area clamping,
/// nearest-edge snapping, and drag-vs-tap movement threshold checks.
enum ToolbarLayoutMath {
    static let defaultMargin: Double = 10.0
    static let moonDragThreshold: Double = 12.0
    static let handleDragThreshold: Double = 8.0

    struct SafeBounds: Equatable {
        let minX: Double
        let maxX: Double
        let minY: Double
        let maxY: Double
    }

    static func safeBounds(
        container: ToolbarSize,
        insets: ToolbarInsets,
        itemSize: ToolbarSize,
        margin: Double = defaultMargin
    ) -> SafeBounds {
        let halfW = max(1.0, itemSize.width) / 2.0
        let halfH = max(1.0, itemSize.height) / 2.0

        let rawMinX = insets.leading + margin + halfW
        let rawMaxX = container.width - insets.trailing - margin - halfW
        let minX: Double
        let maxX: Double
        if rawMinX <= rawMaxX {
            minX = rawMinX
            maxX = rawMaxX
        } else {
            let midX = container.width / 2.0
            minX = midX
            maxX = midX
        }

        let rawMinY = insets.top + margin + halfH
        let rawMaxY = container.height - insets.bottom - margin - halfH
        let minY: Double
        let maxY: Double
        if rawMinY <= rawMaxY {
            minY = rawMinY
            maxY = rawMaxY
        } else {
            let midY = container.height / 2.0
            minY = midY
            maxY = midY
        }

        return SafeBounds(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    static func clamp(_ value: Double, min lo: Double, max hi: Double) -> Double {
        Swift.max(lo, Swift.min(hi, value))
    }

    static func clampPoint(
        _ point: ToolbarPoint,
        container: ToolbarSize,
        insets: ToolbarInsets,
        itemSize: ToolbarSize,
        margin: Double = defaultMargin
    ) -> ToolbarPoint {
        let b = safeBounds(container: container, insets: insets, itemSize: itemSize, margin: margin)
        return ToolbarPoint(
            x: clamp(point.x, min: b.minX, max: b.maxX),
            y: clamp(point.y, min: b.minY, max: b.maxY)
        )
    }

    static func center(
        for saved: SavedToolbarPosition,
        container: ToolbarSize,
        insets: ToolbarInsets,
        itemSize: ToolbarSize,
        margin: Double = defaultMargin
    ) -> ToolbarPoint {
        let b = safeBounds(container: container, insets: insets, itemSize: itemSize, margin: margin)
        let f = clamp(saved.fraction, min: 0.0, max: 1.0)
        switch saved.edge {
        case .top:
            return ToolbarPoint(x: b.minX + (b.maxX - b.minX) * f, y: b.minY)
        case .bottom:
            return ToolbarPoint(x: b.minX + (b.maxX - b.minX) * f, y: b.maxY)
        case .left:
            return ToolbarPoint(x: b.minX, y: b.minY + (b.maxY - b.minY) * f)
        case .right:
            return ToolbarPoint(x: b.maxX, y: b.minY + (b.maxY - b.minY) * f)
        }
    }

    /// Snaps a released center point to the nearest of the four safe edges (top, bottom, left, right).
    /// When the item nearly spans the container horizontally (e.g. expanded toolbar in portrait),
    /// vertical top/bottom snapping still takes priority when near the top/bottom band, while
    /// middle drops dock cleanly along the left/right vertical rail so bottom controls stay uncovered.
    static func snapToNearestEdge(
        center: ToolbarPoint,
        container: ToolbarSize,
        insets: ToolbarInsets,
        itemSize: ToolbarSize,
        margin: Double = defaultMargin
    ) -> (SavedToolbarPosition, ToolbarPoint) {
        let b = safeBounds(container: container, insets: insets, itemSize: itemSize, margin: margin)
        let cx = clamp(center.x, min: b.minX, max: b.maxX)
        let cy = clamp(center.y, min: b.minY, max: b.maxY)

        let dLeft = cx - b.minX
        let dRight = b.maxX - cx
        let dTop = cy - b.minY
        let dBottom = b.maxY - cy

        let spanX = b.maxX - b.minX
        let spanY = b.maxY - b.minY

        let chosenEdge: ToolbarDockEdge
        if spanX < 40.0 {
            // Wide horizontal bar (e.g. expanded toolbar in narrow portrait):
            // snap to top/bottom when within 22% of top or bottom edge, otherwise dock on nearest side at current y.
            let topBottomBand = max(44.0, spanY * 0.22)
            if dTop <= topBottomBand && dTop <= dBottom {
                chosenEdge = .top
            } else if dBottom <= topBottomBand {
                chosenEdge = .bottom
            } else {
                chosenEdge = (dLeft <= dRight) ? .left : .right
            }
        } else {
            // Standard 4-edge nearest distance snap (moon ball or landscape toolbar)
            let candidates: [(ToolbarDockEdge, Double)] = [
                (.bottom, dBottom),
                (.top, dTop),
                (.left, dLeft),
                (.right, dRight)
            ]
            chosenEdge = candidates.min(by: { $0.1 < $1.1 })?.0 ?? .bottom
        }

        let fraction: Double
        switch chosenEdge {
        case .top, .bottom:
            fraction = spanX > 0.5 ? clamp((cx - b.minX) / spanX, min: 0.0, max: 1.0) : 0.5
        case .left, .right:
            fraction = spanY > 0.5 ? clamp((cy - b.minY) / spanY, min: 0.0, max: 1.0) : 0.5
        }

        let saved = SavedToolbarPosition(edge: chosenEdge, fraction: fraction)
        let snapped = Self.center(for: saved, container: container, insets: insets, itemSize: itemSize, margin: margin)
        return (saved, snapped)
    }

    static func isDragTriggered(dx: Double, dy: Double, threshold: Double) -> Bool {
        hypot(dx, dy) >= threshold
    }
}

/// Persists remembered floating toolbar position separately for portrait and landscape orientations.
enum ToolbarPositionStore {
    private static let portraitKey = "remote15.toolbarPos.portrait"
    private static let landscapeKey = "remote15.toolbarPos.landscape"

    static func key(isLandscape: Bool) -> String {
        isLandscape ? landscapeKey : portraitKey
    }

    static func load(isLandscape: Bool, defaults: UserDefaults = .standard) -> SavedToolbarPosition {
        let k = key(isLandscape: isLandscape)
        guard let data = defaults.data(forKey: k),
              let decoded = try? JSONDecoder().decode(SavedToolbarPosition.self, from: data) else {
            return isLandscape ? .defaultLandscape : .defaultPortrait
        }
        return SavedToolbarPosition(
            edge: decoded.edge,
            fraction: ToolbarLayoutMath.clamp(decoded.fraction, min: 0.0, max: 1.0)
        )
    }

    static func save(_ pos: SavedToolbarPosition, isLandscape: Bool, defaults: UserDefaults = .standard) {
        let clamped = SavedToolbarPosition(
            edge: pos.edge,
            fraction: ToolbarLayoutMath.clamp(pos.fraction, min: 0.0, max: 1.0)
        )
        if let data = try? JSONEncoder().encode(clamped) {
            defaults.set(data, forKey: key(isLandscape: isLandscape))
        }
    }
}
