import Foundation

/// Standalone Swift unit test suite for YueYao v1.1.1 display layout & touch mapping:
/// - All 4 orientation combinations (Android portrait/landscape x iPhone portrait/landscape)
/// - Full-screen status-bar region touch mapping (top-edge tap -> Android status bar y range)
/// - Black-bar rejection on initial touch down (never mis-tap Android from letterbox/pillarbox)
/// - Safe clamping for active drag / secondary pinch fingers (requireInside == false)
/// - Daemon resolution/rotation handling (swapped dims, rotation flag, stale deviceInfo + updated videoConfig)
/// - Rotate-to-landscape hint predicate
///
/// Compile & run from repository root:
///   swiftc ios-client/Remote15/DisplayLayoutMath.swift tools/test_display_layout.swift -o build/test_display_layout
///   ./build/test_display_layout
@main
struct TestDisplayLayout {
    static var passed = 0
    static var failed = 0

    static func expect<T: Equatable>(_ actual: T, _ expected: T, _ label: String, line: Int = #line) {
        if actual == expected {
            passed += 1
            print("  PASS: \(label)")
        } else {
            failed += 1
            print("  FAIL (line \(line)): \(label) -> got \(actual), expected \(expected)")
        }
    }

    static func expectTrue(_ condition: Bool, _ label: String, line: Int = #line) {
        expect(condition, true, label, line: line)
    }

    static func expectNear(_ actual: Double, _ expected: Double, tol: Double = 0.5, _ label: String, line: Int = #line) {
        if abs(actual - expected) <= tol {
            passed += 1
            print("  PASS: \(label)")
        } else {
            failed += 1
            print("  FAIL (line \(line)): \(label) -> got \(actual), expected \(expected) (±\(tol))")
        }
    }

    static func main() {
        print("=== YueYao v1.1.1 Display Layout & Touch Mapping Tests ===")

        // Reference devices: Xiaomi 15 (1200x2670, 720p encode 720x1602) & iPhone 15 Pro (393x852)
        let androidPortrait = DisplaySize(width: 1200, height: 2670)
        let androidLandscape = DisplaySize(width: 2670, height: 1200)
        let videoPortrait720 = DisplaySize(width: 720, height: 1602)
        let videoLandscape720 = DisplaySize(width: 1602, height: 720)
        let iphonePortrait = DisplaySize(width: 393, height: 852)
        let iphoneLandscape = DisplaySize(width: 852, height: 393)

        // 1. Daemon resolution & rotation resolution
        let geoPortrait = DisplayLayoutMath.resolveDisplayGeometry(
            deviceInfoWidth: 1200, deviceInfoHeight: 2670, deviceInfoRotation: 0,
            videoConfigWidth: 720, videoConfigHeight: 1602
        )
        expect(geoPortrait.androidDisplaySize, androidPortrait, "portrait deviceInfo + portrait videoConfig => 1200x2670")
        expect(geoPortrait.videoFrameSize, videoPortrait720, "portrait videoFrameSize => 720x1602")
        expect(geoPortrait.videoLayerRotationDegrees, 0, "upright VirtualDisplay stream needs 0 deg layer rotation")

        let geoLandscapeSwapped = DisplayLayoutMath.resolveDisplayGeometry(
            deviceInfoWidth: 2670, deviceInfoHeight: 1200, deviceInfoRotation: 1,
            videoConfigWidth: 1602, videoConfigHeight: 720
        )
        expect(geoLandscapeSwapped.androidDisplaySize, androidLandscape, "landscape deviceInfo + landscape videoConfig => 2670x1200")
        expect(geoLandscapeSwapped.videoFrameSize, videoLandscape720, "landscape videoFrameSize => 1602x720")
        expect(geoLandscapeSwapped.videoLayerRotationDegrees, 0, "swapped landscape stream needs 0 deg layer rotation")

        let geoStaleDeviceInfoToLandscape = DisplayLayoutMath.resolveDisplayGeometry(
            deviceInfoWidth: 1200, deviceInfoHeight: 2670, deviceInfoRotation: 0,
            videoConfigWidth: 1602, videoConfigHeight: 720
        )
        expect(geoStaleDeviceInfoToLandscape.androidDisplaySize, androidLandscape, "stale portrait deviceInfo + landscape videoConfig => swaps touch space to 2670x1200")

        let geoStaleDeviceInfoBackToPortrait = DisplayLayoutMath.resolveDisplayGeometry(
            deviceInfoWidth: 2670, deviceInfoHeight: 1200, deviceInfoRotation: 1,
            videoConfigWidth: 720, videoConfigHeight: 1602
        )
        expect(geoStaleDeviceInfoBackToPortrait.androidDisplaySize, androidPortrait, "stale landscape deviceInfo + portrait videoConfig => restores touch space to 1200x2670")

        let geoRotationFlagOnly = DisplayLayoutMath.resolveDisplayGeometry(
            deviceInfoWidth: 1200, deviceInfoHeight: 2670, deviceInfoRotation: 3,
            videoConfigWidth: nil, videoConfigHeight: nil
        )
        expect(geoRotationFlagOnly.androidDisplaySize, androidLandscape, "unswapped deviceInfo + rotation=3 (no videoConfig yet) => swaps to 2670x1200")

        // 2. Combo 1: Android Portrait x iPhone Portrait
        let rectPP = DisplayLayoutMath.videoContentRect(container: iphonePortrait, video: videoPortrait720)
        expectNear(rectPP.y, 0.0, tol: 0.1, "PP: fills full height starting at top edge y=0")
        expectNear(rectPP.height, 852.0, tol: 0.1, "PP: height equals full screen 852pt")
        expectNear(rectPP.width, 382.92, tol: 0.5, "PP: aspect-fit width ~382.9pt")

        // Status bar tap at top edge (y=10pt -> Android status bar ~31px, well within 0..115px)
        let ppTopTap = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 196.5, y: 10.0),
            container: iphonePortrait,
            video: videoPortrait720,
            androidDisplay: androidPortrait,
            requireInside: true
        )
        expectTrue(ppTopTap != nil, "PP: top-edge status bar tap is accepted")
        expectNear(ppTopTap!.x, 600.0, tol: 1.0, "PP: horizontal center maps to Android x=600")
        expectTrue(ppTopTap!.y >= 0.0 && ppTopTap!.y < 110.0, "PP: top-edge tap (y=10pt) maps into Android status bar range (<110px)")

        let ppVeryTopTap = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 196.5, y: 0.0),
            container: iphonePortrait,
            video: videoPortrait720,
            androidDisplay: androidPortrait,
            requireInside: true
        )
        expectTrue(ppVeryTopTap != nil && ppVeryTopTap!.y == 0.0, "PP: y=0 physical top edge maps to Android y=0 for notification shade pull-down")

        let ppCenter = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 196.5, y: 426.0),
            container: iphonePortrait,
            video: videoPortrait720,
            androidDisplay: androidPortrait,
            requireInside: true
        )
        expectNear(ppCenter!.x, 600.0, tol: 1.0, "PP: center x -> 600")
        expectNear(ppCenter!.y, 1335.0, tol: 1.0, "PP: center y -> 1335")

        // 3. Combo 2: Android Landscape x iPhone Landscape (full-screen aspect-fit)
        let rectLL = DisplayLayoutMath.videoContentRect(container: iphoneLandscape, video: videoLandscape720)
        expectNear(rectLL.x, 0.0, tol: 0.1, "LL: fills full width starting at x=0")
        expectNear(rectLL.width, 852.0, tol: 0.1, "LL: width equals full screen 852pt")
        expectNear(rectLL.height, 382.92, tol: 0.5, "LL: aspect-fit height ~382.9pt (fills ~97.4% of 393pt)")
        expectNear(rectLL.y, 5.04, tol: 0.5, "LL: centered vertically with ~5pt hairline margin")

        let llTopEdgeTap = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 426.0, y: 12.0),
            container: iphoneLandscape,
            video: videoLandscape720,
            androidDisplay: androidLandscape,
            requireInside: true
        )
        expectTrue(llTopEdgeTap != nil, "LL: top-edge status bar tap is accepted")
        expectNear(llTopEdgeTap!.x, 1335.0, tol: 1.0, "LL: center x maps to Android landscape x=1335")
        expectTrue(llTopEdgeTap!.y >= 0.0 && llTopEdgeTap!.y < 100.0, "LL: top-edge tap maps into Android landscape status bar range (<100px)")

        let llHairlineBezelTop = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 426.0, y: 2.0),
            container: iphoneLandscape,
            video: videoLandscape720,
            androidDisplay: androidLandscape,
            requireInside: true
        )
        expectTrue(llHairlineBezelTop != nil && llHairlineBezelTop!.y == 0.0, "LL: hairline top bezel pull-down (y=2pt) clamps cleanly to Android y=0")

        let llBottomRight = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 852.0, y: rectLL.maxY),
            container: iphoneLandscape,
            video: videoLandscape720,
            androidDisplay: androidLandscape,
            requireInside: true
        )
        expectNear(llBottomRight!.x, 2669.0, tol: 1.0, "LL: bottom-right x maps to 2669")
        expectNear(llBottomRight!.y, 1199.0, tol: 1.0, "LL: bottom-right y maps to 1199")

        // 4. Combo 3: Android Landscape x iPhone Portrait (width fills, vertically centered, black bars top/bottom)
        let rectLP = DisplayLayoutMath.videoContentRect(container: iphonePortrait, video: videoLandscape720)
        expectNear(rectLP.x, 0.0, tol: 0.1, "LP: width fills from x=0")
        expectNear(rectLP.width, 393.0, tol: 0.1, "LP: width equals full portrait width 393pt")
        expectNear(rectLP.height, 176.63, tol: 0.5, "LP: height ~176.6pt preserving landscape aspect ratio")
        expectNear(rectLP.y, (852.0 - rectLP.height) * 0.5, tol: 0.1, "LP: vertically centered")

        // Black bars above and below MUST be ignored on initial tap
        expect(
            DisplayLayoutMath.mapTouchToAndroid(
                point: DisplayPoint(x: 196.5, y: 50.0),
                container: iphonePortrait,
                video: videoLandscape720,
                androidDisplay: androidLandscape,
                requireInside: true
            ),
            nil,
            "LP: tap in top black bar (y=50pt) is ignored"
        )
        expect(
            DisplayLayoutMath.mapTouchToAndroid(
                point: DisplayPoint(x: 196.5, y: rectLP.minY - 5.0),
                container: iphonePortrait,
                video: videoLandscape720,
                androidDisplay: androidLandscape,
                requireInside: true
            ),
            nil,
            "LP: tap 5pt above landscape strip (still in black bar) is ignored"
        )
        expect(
            DisplayLayoutMath.mapTouchToAndroid(
                point: DisplayPoint(x: 196.5, y: 780.0),
                container: iphonePortrait,
                video: videoLandscape720,
                androidDisplay: androidLandscape,
                requireInside: true
            ),
            nil,
            "LP: tap in bottom black bar (y=780pt) is ignored"
        )

        // Tap at top of landscape strip maps into Android status bar range
        let lpStatusBarTap = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 196.5, y: rectLP.minY + 4.0),
            container: iphonePortrait,
            video: videoLandscape720,
            androidDisplay: androidLandscape,
            requireInside: true
        )
        expectTrue(lpStatusBarTap != nil, "LP: tap inside top of centered landscape picture is accepted")
        expectNear(lpStatusBarTap!.x, 1335.0, tol: 1.0, "LP: center x maps to Android 1335")
        expectTrue(lpStatusBarTap!.y >= 0.0 && lpStatusBarTap!.y < 100.0, "LP: top of landscape picture maps into Android status bar range (<100px)")

        // Active drag moving into black bar clamps safely without dropping
        let lpDraggedOut = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 196.5, y: 100.0),
            container: iphonePortrait,
            video: videoLandscape720,
            androidDisplay: androidLandscape,
            requireInside: false
        )
        expectTrue(lpDraggedOut != nil && lpDraggedOut!.y == 0.0, "LP: active drag moving into top black bar clamps safely to y=0")

        // 5. Combo 4: Android Portrait x iPhone Landscape (height fills, horizontally centered, black bars left/right)
        let rectPL = DisplayLayoutMath.videoContentRect(container: iphoneLandscape, video: videoPortrait720)
        expectNear(rectPL.y, 0.0, tol: 0.1, "PL: height fills from y=0")
        expectNear(rectPL.height, 393.0, tol: 0.1, "PL: height equals full landscape height 393pt")
        expectNear(rectPL.width, 176.63, tol: 0.5, "PL: width ~176.6pt preserving portrait aspect ratio")
        expectNear(rectPL.x, (852.0 - rectPL.width) * 0.5, tol: 0.1, "PL: horizontally centered")

        // Left & right black bars MUST be ignored on initial tap
        expect(
            DisplayLayoutMath.mapTouchToAndroid(
                point: DisplayPoint(x: 100.0, y: 196.5),
                container: iphoneLandscape,
                video: videoPortrait720,
                androidDisplay: androidPortrait,
                requireInside: true
            ),
            nil,
            "PL: tap in left black bar (x=100pt) is ignored"
        )
        expect(
            DisplayLayoutMath.mapTouchToAndroid(
                point: DisplayPoint(x: 750.0, y: 196.5),
                container: iphoneLandscape,
                video: videoPortrait720,
                androidDisplay: androidPortrait,
                requireInside: true
            ),
            nil,
            "PL: tap in right black bar (x=750pt) is ignored"
        )

        // Tap at top edge of centered portrait picture maps into Android status bar range
        let plStatusBarTap = DisplayLayoutMath.mapTouchToAndroid(
            point: DisplayPoint(x: 426.0, y: 8.0),
            container: iphoneLandscape,
            video: videoPortrait720,
            androidDisplay: androidPortrait,
            requireInside: true
        )
        expectTrue(plStatusBarTap != nil, "PL: top-edge tap inside portrait strip is accepted")
        expectNear(plStatusBarTap!.x, 600.0, tol: 1.0, "PL: center x maps to Android x=600")
        expectTrue(plStatusBarTap!.y >= 0.0 && plStatusBarTap!.y < 100.0, "PL: top-edge tap (y=8pt) maps into Android status bar range (<100px)")

        // 6. Rotate-to-landscape hint predicate (true ONLY when Android is landscape and iPhone is portrait)
        expect(DisplayLayoutMath.shouldShowRotateToLandscapeHint(androidDisplay: androidPortrait, container: iphonePortrait), false, "hint off: Android portrait + iPhone portrait")
        expect(DisplayLayoutMath.shouldShowRotateToLandscapeHint(androidDisplay: androidLandscape, container: iphoneLandscape), false, "hint off: Android landscape + iPhone landscape")
        expect(DisplayLayoutMath.shouldShowRotateToLandscapeHint(androidDisplay: androidLandscape, container: iphonePortrait), true, "hint ON: Android landscape + iPhone portrait")
        expect(DisplayLayoutMath.shouldShowRotateToLandscapeHint(androidDisplay: androidPortrait, container: iphoneLandscape), false, "hint off: Android portrait + iPhone landscape")

        print("Summary: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}
