import Foundation

/// Standalone Swift test suite for YueYao v1.0.0 core logic:
/// - NetworkClassifier (preliminary + cached homepage pre-judgment + post-connect real same-LAN detection)
/// - HostLanCacheStore (per-host UserDefaults persistence across app launches, RFC1918 filtering, cache update)
/// - ResolvedSessionSettings (auto upgrade to 原画/120fps/audio ON vs manual selections never overridden)
/// - DiagnosticLogStore (500-entry ring buffer, disk persistence across launches, token redaction, cache logs without IPs, plain-text export)
/// - ToolbarLayoutMath & ToolbarPositionStore (4-edge snapping, safe-area clamping, per-orientation memory, drag threshold)
///
/// Compile & run from repository root:
///   swiftc ios-client/Remote15/NetworkClassifier.swift ios-client/Remote15/DiagnosticLogStore.swift ios-client/Remote15/ToolbarLayoutMath.swift tools/test_network_classifier.swift -o build/test_network_classifier
///   ./build/test_network_classifier
/// (Uses RFC 5737 / synthetic example private IPs only; never real user IPs.)
@main
struct TestNetworkClassifier {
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

    /// Pure UTF-8 byte search (avoids Foundation NSString bridge bugs on Windows Swift runtimes).
    static func utf8Contains(_ haystack: String, _ needle: String) -> Bool {
        let h = Array(haystack.utf8)
        let n = Array(needle.utf8)
        guard !n.isEmpty, h.count >= n.count else { return false }
        for i in 0...(h.count - n.count) {
            var match = true
            for j in 0..<n.count {
                if h[i + j] != n[j] {
                    match = false
                    break
                }
            }
            if match { return true }
        }
        return false
    }

    static func main() {
        print("=== YueYao v1.0.0 Same-LAN Cache, Classifier, Diagnostic Log & Toolbar Math Tests ===")

        let homeWifi24 = LocalIPv4Interface(ip: "192.168.50.10", netmask: "255.255.255.0")
        let corpWifi16 = LocalIPv4Interface(ip: "10.20.1.5", netmask: "255.255.0.0")
        let officeWifi172 = LocalIPv4Interface(ip: "172.16.4.12", netmask: "255.255.252.0")

        // 1. Pre-connect (preliminary) classification
        expect(
            NetworkClassifier.classify(targetHost: "192.168.50.88", localWifi: homeWifi24),
            .sameLan,
            "pre-connect: 192.168.50.88 with en0 192.168.50.10/24 => preliminary sameLan"
        )
        expect(
            NetworkClassifier.classify(targetHost: "  192.168.50.254 \n", localWifi: homeWifi24),
            .sameLan,
            "pre-connect: trimmed same-subnet private => preliminary sameLan"
        )
        expect(
            NetworkClassifier.classify(targetHost: "10.20.99.42", localWifi: corpWifi16),
            .sameLan,
            "pre-connect: 10.20.99.42 with en0 10.20.1.5/16 => preliminary sameLan"
        )
        expect(
            NetworkClassifier.classify(targetHost: "172.16.7.200", localWifi: officeWifi172),
            .sameLan,
            "pre-connect: 172.16.7.200 with en0 172.16.4.12/22 => preliminary sameLan"
        )
        expect(
            NetworkClassifier.classify(targetHost: "100.64.12.34", localWifi: homeWifi24),
            .remote,
            "pre-connect: Tailscale 100.64.12.34 => preliminary remote"
        )
        expect(
            NetworkClassifier.classify(targetHost: "192.168.51.88", localWifi: homeWifi24),
            .remote,
            "pre-connect: dialed LAN IP on different /24 => preliminary remote"
        )
        expect(
            NetworkClassifier.classify(targetHost: "192.168.50.88", localWifi: nil),
            .remote,
            "pre-connect: no Wi-Fi en0 => preliminary remote"
        )
        expect(
            NetworkClassifier.classify(targetHost: "example.local", localWifi: homeWifi24),
            .remote,
            "pre-connect: hostname => preliminary remote"
        )
        expect(
            NetworkClassifier.classify(
                targetHost: "127.0.0.1",
                localWifi: LocalIPv4Interface(ip: "127.0.0.2", netmask: "255.0.0.0")
            ),
            .remote,
            "pre-connect: loopback 127.0.0.1 => remote"
        )
        expect(
            NetworkClassifier.classify(
                targetHost: "172.15.0.1",
                localWifi: LocalIPv4Interface(ip: "172.15.0.2", netmask: "255.255.255.0")
            ),
            .remote,
            "pre-connect: non-RFC1918 172.15.0.1 => remote"
        )
        expect(
            NetworkClassifier.classify(
                targetHost: "192.168.50.88",
                localWifi: LocalIPv4Interface(ip: "192.168.50.10", netmask: "0.0.0.0")
            ),
            .remote,
            "pre-connect: invalid zero netmask => remote"
        )

        // 2. Post-connect REAL same-LAN detection table (Fix 1 core cases)
        // 2a. Tailscale 100.x dialed, daemon reports wlan IP in same subnet => UPGRADE to sameLan!
        let tsSameSubnet = NetworkClassifier.evaluatePostConnect(
            dialedHost: "100.64.12.34",
            localWifi: homeWifi24,
            daemonLanIps: ["192.168.50.88"],
            legacyDaemonLanIp: "192.168.50.88"
        )
        expect(tsSameSubnet.route, .sameLan, "post-connect: Tailscale 100.x dialed + daemon wlan in same subnet => sameLan")
        expect(tsSameSubnet.isPreliminary, false, "post-connect: isPreliminary is false")
        expect(tsSameSubnet.matchedDaemonLanIp, "192.168.50.88", "post-connect: records matched daemon LAN IP")
        expectTrue(!tsSameSubnet.steps.isEmpty, "post-connect: records diagnostic detection steps")

        // 2b. Tailscale 100.x dialed, daemon reports multiple wlan IPs (e.g. wlan2 + wlan0) => matches 2nd IP => sameLan
        let tsMultiIface = NetworkClassifier.evaluatePostConnect(
            dialedHost: "100.100.55.12",
            localWifi: homeWifi24,
            daemonLanIps: ["10.99.10.5", "192.168.50.88"]
        )
        expect(tsMultiIface.route, .sameLan, "post-connect: Tailscale dialed + 2nd daemon wlan IP matches en0 => sameLan")
        expect(tsMultiIface.matchedDaemonLanIp, "192.168.50.88", "post-connect: matched 2nd daemon IP")

        // 2c. Tailscale 100.x dialed, daemon reports wlan IP in DIFFERENT subnet => remote
        let tsDiffSubnet = NetworkClassifier.evaluatePostConnect(
            dialedHost: "100.64.12.34",
            localWifi: homeWifi24,
            daemonLanIps: ["192.168.99.88"]
        )
        expect(tsDiffSubnet.route, .remote, "post-connect: Tailscale dialed + daemon wlan in different subnet => remote")
        expect(tsDiffSubnet.matchedDaemonLanIp, nil, "post-connect: no matched IP when different subnet")

        // 2d. Tailscale 100.x dialed, iPhone on cellular (no en0 Wi-Fi) => remote
        let tsNoWifi = NetworkClassifier.evaluatePostConnect(
            dialedHost: "100.64.12.34",
            localWifi: nil,
            daemonLanIps: ["192.168.50.88"]
        )
        expect(tsNoWifi.route, .remote, "post-connect: Tailscale dialed + no Wi-Fi (en0=nil) => remote")

        // 2e. Dialed LAN IP, but DIFFERENT subnet (routed VPN / VLAN) => remote
        let dialedLanDiffSubnet = NetworkClassifier.evaluatePostConnect(
            dialedHost: "192.168.51.88",
            localWifi: homeWifi24,
            daemonLanIps: ["192.168.51.88"]
        )
        expect(dialedLanDiffSubnet.route, .remote, "post-connect: dialed LAN IP 192.168.51.88 != en0 192.168.50.10/24 => remote")

        // 2f. Dialed LAN IP on different subnet with empty daemonLanIps => still remote
        let dialedLanDiffLegacy = NetworkClassifier.evaluatePostConnect(
            dialedHost: "192.168.51.88",
            localWifi: homeWifi24,
            daemonLanIps: []
        )
        expect(dialedLanDiffLegacy.route, .remote, "post-connect: dialed LAN IP different subnet (legacy empty lanIps) => remote")

        // 2g. Daemon only includes Tailscale 100.x / loopback 127.0.0.1 (must be excluded) => remote
        let bogusDaemonIps = NetworkClassifier.evaluatePostConnect(
            dialedHost: "100.64.12.34",
            localWifi: LocalIPv4Interface(ip: "100.64.12.1", netmask: "255.255.255.0"),
            daemonLanIps: ["100.64.12.34", "127.0.0.1", "169.254.1.2"]
        )
        expect(bogusDaemonIps.route, .remote, "post-connect: excludes Tailscale 100.x, loopback 127.x, link-local => remote")

        // 2h. Backward compatibility: legacy daemon sends only single `lanIp`, no `lanIps` array
        let legacySingleLanIp = NetworkClassifier.evaluatePostConnect(
            dialedHost: "100.64.12.34",
            localWifi: homeWifi24,
            daemonLanIps: nil,
            legacyDaemonLanIp: "192.168.50.88"
        )
        expect(legacySingleLanIp.route, .sameLan, "post-connect: legacy daemon with only lanIp (nil lanIps) => sameLan")

        // 2i. Legacy daemon sends no LAN IP at all, dialed direct LAN IP in same subnet => fallback sameLan
        let legacyDirectFallback = NetworkClassifier.evaluatePostConnect(
            dialedHost: "192.168.50.88",
            localWifi: homeWifi24,
            daemonLanIps: nil,
            legacyDaemonLanIp: nil
        )
        expect(legacyDirectFallback.route, .sameLan, "post-connect: legacy daemon with no lanIp + direct same-subnet dialed => sameLan")

        // 2j. Direct LAN IP + same subnet + daemon lanIps matches => sameLan
        let directSameLan = NetworkClassifier.evaluatePostConnect(
            dialedHost: "192.168.50.88",
            localWifi: homeWifi24,
            daemonLanIps: ["192.168.50.88"]
        )
        expect(directSameLan.route, .sameLan, "post-connect: direct LAN IP + same subnet => sameLan")

        // 3. Auto upgrade vs manual override preservation (ResolvedSessionSettings)
        let sameLanAuto = ResolvedSessionSettings.resolve(route: .sameLan, routePref: .autoAll)
        expect(sameLanAuto.qualityPreset, "native", "sameLan auto => native (原画)")
        expect(sameLanAuto.fps, 120, "sameLan auto => 120fps")
        expect(sameLanAuto.audioEnabled, true, "sameLan auto => audio ON")
        expect(sameLanAuto.qualityIsAuto, true, "sameLan auto => qualityIsAuto=true")

        let remoteAuto = ResolvedSessionSettings.resolve(route: .remote, routePref: .autoAll)
        expect(remoteAuto.qualityPreset, "720p", "remote auto => 720p")
        expect(remoteAuto.fps, 60, "remote auto => 60fps")
        expect(remoteAuto.audioEnabled, false, "remote auto => audio OFF")

        // Manual preferences in sameLan bucket MUST NOT be overridden when upgrading from preliminary remote -> sameLan
        let sameLanManualPref = RoutePreferenceSnapshot(quality: "720p", fps: "90", audio: "off")
        let upgradedWithManual = ResolvedSessionSettings.resolve(route: .sameLan, routePref: sameLanManualPref)
        expect(upgradedWithManual.qualityPreset, "720p", "sameLan manual quality 720p never overridden by auto")
        expect(upgradedWithManual.fps, 90, "sameLan manual fps 90 never overridden by auto")
        expect(upgradedWithManual.audioEnabled, false, "sameLan manual audio OFF never overridden by auto")
        expect(upgradedWithManual.qualityIsAuto, false, "manual quality flagged as manual")

        // In-session manual override MUST NOT be overridden on later device-info (e.g. screen rotation)
        let inSessionManual = SessionManualOverrides(quality: "480p", fps: 30, audio: false)
        let afterRotation = ResolvedSessionSettings.resolve(
            route: .sameLan,
            routePref: .autoAll,
            sessionManual: inSessionManual
        )
        expect(afterRotation.qualityPreset, "480p", "in-session manual 480p survives post-connect/rotation update")
        expect(afterRotation.fps, 30, "in-session manual 30fps survives post-connect/rotation update")
        expect(afterRotation.audioEnabled, false, "in-session manual audio OFF survives post-connect/rotation update")

        // Remote manual preferences stay isolated from sameLan auto defaults
        let prefsByRoute: [NetworkRoute: RoutePreferenceSnapshot] = [
            .sameLan: .autoAll,
            .remote: RoutePreferenceSnapshot(quality: "480p", fps: "30", audio: "on")
        ]
        let upgradedFromRemoteManual = ResolvedSessionSettings.resolve(route: tsSameSubnet.route, routePref: prefsByRoute[tsSameSubnet.route]!)
        expect(upgradedFromRemoteManual.qualityPreset, "native", "Tailscale->sameLan uses sameLan auto (native), unaffected by remote manual 480p")
        expect(upgradedFromRemoteManual.fps, 120, "Tailscale->sameLan uses sameLan auto (120fps)")
        expect(upgradedFromRemoteManual.audioEnabled, true, "Tailscale->sameLan uses sameLan auto (audio ON)")

        // 4. DiagnosticLogStore tests (500-entry ring buffer, persistence across launches, NEVER log token)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("yueyao-diag-test-\(UUID().uuidString)", isDirectory: true)
        let logFile = tmpDir.appendingPathComponent("diag.json")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store1 = DiagnosticLogStore(storageURL: logFile, maxEntries: 500)
        store1.registerSensitiveToken("super_secret_token_98765")
        for i in 1...520 {
            store1.logSync(.rtt, "sample #\(i) rtt=\(i % 25)ms")
        }
        store1.logSync(.error, "accidental leak super_secret_token_98765 must be scrubbed")
        expect(store1.entries.count, 500, "DiagnosticLogStore caps ring buffer at 500 entries")
        expectTrue(!utf8Contains(store1.entries.last!.message, "super_secret_token_98765"), "DiagnosticLogStore scrubs sensitive token")
        expectTrue(utf8Contains(store1.entries.last!.message, "[REDACTED]"), "DiagnosticLogStore replaces sensitive token with [REDACTED]")

        // Reload in a brand-new instance (simulating app relaunch)
        let store2 = DiagnosticLogStore(storageURL: logFile, maxEntries: 500)
        expect(store2.entries.count, 500, "DiagnosticLogStore persists all 500 entries across launches")
        expect(store2.entries.first?.message, "sample #22 rtt=22ms", "DiagnosticLogStore trims oldest entries FIFO")

        let exported = store2.exportPlainText(
            appVersion: "1.0.0",
            liveWifi: homeWifi24,
            lastDialedHost: "100.64.12.34",
            lastDaemonLanIps: ["192.168.50.88"],
            lastVerdict: tsSameSubnet.summary
        )
        expectTrue(utf8Contains(exported, "192.168.50.10/255.255.255.0"), "export contains en0 IP/mask")
        expectTrue(utf8Contains(exported, "100.64.12.34"), "export contains dialed host")
        expectTrue(utf8Contains(exported, "192.168.50.88"), "export contains daemon LAN IPs")
        expectTrue(!utf8Contains(exported, "super_secret_token_98765"), "export NEVER contains token")

        // 5. ToolbarLayoutMath & ToolbarPositionStore tests (Fix 3)
        let portraitContainer = ToolbarSize(width: 393, height: 760)
        let landscapeContainer = ToolbarSize(width: 760, height: 372)
        let moonSize = ToolbarSize(width: 46, height: 46)
        let barSize = ToolbarSize(width: 344, height: 46)
        let insets = ToolbarInsets(top: 4, leading: 6, bottom: 4, trailing: 6)

        // Moon ball snaps to all 4 nearest edges
        let (snapTop, ptTop) = ToolbarLayoutMath.snapToNearestEdge(
            center: ToolbarPoint(x: 200, y: 40),
            container: portraitContainer,
            insets: insets,
            itemSize: moonSize,
            margin: 6
        )
        expect(snapTop.edge, .top, "moon ball near top snaps to .top")
        expectTrue(abs(ptTop.y - (4 + 6 + 23)) < 0.01, "moon ball snapped top y respects safe margin")

        let (snapRight, ptRight) = ToolbarLayoutMath.snapToNearestEdge(
            center: ToolbarPoint(x: 360, y: 380),
            container: portraitContainer,
            insets: insets,
            itemSize: moonSize,
            margin: 6
        )
        expect(snapRight.edge, .right, "moon ball near right snaps to .right")
        expectTrue(abs(ptRight.x - (393 - 6 - 6 - 23)) < 0.01, "moon ball snapped right x respects safe margin")

        let (snapLeft, _) = ToolbarLayoutMath.snapToNearestEdge(
            center: ToolbarPoint(x: 30, y: 350),
            container: portraitContainer,
            insets: insets,
            itemSize: moonSize,
            margin: 6
        )
        expect(snapLeft.edge, .left, "moon ball near left snaps to .left")

        let (snapBottom, _) = ToolbarLayoutMath.snapToNearestEdge(
            center: ToolbarPoint(x: 180, y: 730),
            container: portraitContainer,
            insets: insets,
            itemSize: moonSize,
            margin: 6
        )
        expect(snapBottom.edge, .bottom, "moon ball near bottom snaps to .bottom")

        // Expanded toolbar in narrow portrait: near top snaps to top; middle docks at side (uncovers bottom buttons!)
        let (barTop, _) = ToolbarLayoutMath.snapToNearestEdge(
            center: ToolbarPoint(x: 196, y: 60),
            container: portraitContainer,
            insets: insets,
            itemSize: barSize,
            margin: 6
        )
        expect(barTop.edge, .top, "expanded portrait toolbar dragged near top snaps to .top")

        let (barMid, ptBarMid) = ToolbarLayoutMath.snapToNearestEdge(
            center: ToolbarPoint(x: 190, y: 380),
            container: portraitContainer,
            insets: insets,
            itemSize: barSize,
            margin: 6
        )
        expectTrue(barMid.edge == .left || barMid.edge == .right, "expanded portrait toolbar dropped in middle docks vertically away from bottom")
        expectTrue(abs(ptBarMid.y - 380) < 1.0, "expanded portrait toolbar preserves vertical y when docked on side")

        // Expanded toolbar in landscape: wide horizontal span allows snapping to all 4 edges + stays inside bounds
        let (landRight, ptLandRight) = ToolbarLayoutMath.snapToNearestEdge(
            center: ToolbarPoint(x: 700, y: 180),
            container: landscapeContainer,
            insets: insets,
            itemSize: barSize,
            margin: 6
        )
        expect(landRight.edge, .right, "landscape expanded toolbar near right edge snaps to .right")
        expectTrue(ptLandRight.x + barSize.width / 2 <= landscapeContainer.width - 11.9, "landscape toolbar never clips off right edge")

        // Drag threshold prevents accidental tap/drag conflict
        expect(ToolbarLayoutMath.isDragTriggered(dx: 4, dy: 5, threshold: ToolbarLayoutMath.moonDragThreshold), false, "small 6.4pt jitter stays tap (<12pt threshold)")
        expect(ToolbarLayoutMath.isDragTriggered(dx: 10, dy: 8, threshold: ToolbarLayoutMath.moonDragThreshold), true, "12.8pt movement triggers drag (>=12pt threshold)")

        // Per-orientation UserDefaults persistence isolation
        let suiteName = "yueyao.toolbar.test.\(UUID().uuidString)"
        if let testDefaults = UserDefaults(suiteName: suiteName) {
            defer { testDefaults.removePersistentDomain(forName: suiteName) }
            ToolbarPositionStore.save(SavedToolbarPosition(edge: .top, fraction: 0.25), isLandscape: false, defaults: testDefaults)
            ToolbarPositionStore.save(SavedToolbarPosition(edge: .right, fraction: 0.75), isLandscape: true, defaults: testDefaults)
            expect(ToolbarPositionStore.load(isLandscape: false, defaults: testDefaults), SavedToolbarPosition(edge: .top, fraction: 0.25), "portrait toolbar position persisted separately")
            expect(ToolbarPositionStore.load(isLandscape: true, defaults: testDefaults), SavedToolbarPosition(edge: .right, fraction: 0.75), "landscape toolbar position persisted separately")
        }

        // 6. Homepage pre-judgment with cached daemon LAN info (v1.0.0 bug fix)
        let cacheSuiteName = "yueyao.lancache.test.\(UUID().uuidString)"
        if let cacheDefaults = UserDefaults(suiteName: cacheSuiteName) {
            defer { cacheDefaults.removePersistentDomain(forName: cacheSuiteName) }

            let tsHost = "100.64.12.34"
            let otherSubnetWifi = LocalIPv4Interface(ip: "192.168.99.10", netmask: "255.255.255.0")

            // (c) No cache -> original pre-judgment unchanged
            let cacheStore1 = HostLanCacheStore(defaults: cacheDefaults)
            expect(cacheStore1.entry(for: tsHost), nil, "homepage cache: initially no cache for Tailscale host")

            let noCacheTsEval = NetworkClassifier.evaluatePreliminary(
                dialedHost: tsHost,
                localWifi: homeWifi24,
                cachedEntry: cacheStore1.entry(for: tsHost)
            )
            expect(noCacheTsEval.route, .remote, "no cache: Tailscale host keeps original pre-judgment => remote")
            expect(noCacheTsEval.cacheStatus, .noCache, "no cache: cacheStatus == .noCache")
            let noCacheSettings = ResolvedSessionSettings.resolve(route: noCacheTsEval.route, routePref: .autoAll)
            expect(noCacheSettings.qualityPreset, "720p", "no cache: auto quality defaults to 720p")
            expect(noCacheSettings.fps, 60, "no cache: auto fps defaults to 60")
            expect(noCacheSettings.audioEnabled, false, "no cache: auto audio defaults to OFF")

            let noCacheDirectLanEval = NetworkClassifier.evaluatePreliminary(
                dialedHost: "192.168.50.88",
                localWifi: homeWifi24,
                cachedEntry: cacheStore1.entry(for: "192.168.50.88")
            )
            expect(noCacheDirectLanEval.route, .sameLan, "no cache: direct same-subnet LAN IP keeps original pre-judgment => sameLan")
            expect(noCacheDirectLanEval.cacheStatus, .noCache, "no cache: direct LAN IP reports cacheStatus == .noCache")

            // Simulate successful connection over Tailscale at home: authoritative post-connect updates cache
            // Also include non-RFC1918 IPs to verify cache sanitizes strictly to RFC1918 private IPv4
            let postHome = NetworkClassifier.evaluatePostConnect(
                dialedHost: tsHost,
                localWifi: homeWifi24,
                daemonLanIps: ["100.64.12.34", "127.0.0.1", "192.168.50.88"]
            )
            expect(postHome.route, .sameLan, "post-connect authoritative check upgrades Tailscale -> sameLan")
            cacheStore1.update(host: "  \(tsHost)  ", daemonLanIps: postHome.daemonLanIps, route: postHome.route)

            // Simulate app relaunch: fresh HostLanCacheStore reads persisted cache from UserDefaults
            let cacheStore2 = HostLanCacheStore(defaults: cacheDefaults)
            let reloadedEntry = cacheStore2.entry(for: tsHost)
            expectTrue(reloadedEntry != nil, "cache persists across app launches in UserDefaults")
            expect(reloadedEntry?.daemonLanIps, ["192.168.50.88"], "cache stores only sanitized RFC1918 daemon LAN IPs")
            expect(reloadedEntry?.lastRoute, .sameLan, "cache persists real post-connect verdict (.sameLan)")

            // (a) Cached same-network -> homepage directly shows same-LAN & 原画 / 120fps / audio ON
            let cacheHitEval = NetworkClassifier.evaluatePreliminary(
                dialedHost: tsHost,
                localWifi: homeWifi24,
                cachedEntry: reloadedEntry
            )
            expect(cacheHitEval.route, .sameLan, "cached same-network: Tailscale host homepage pre-judgment => sameLan")
            expect(cacheHitEval.cacheStatus, .cacheHit, "cached same-network: cacheStatus == .cacheHit")
            expect(cacheHitEval.matchedDaemonLanIp, "192.168.50.88", "cached same-network: matches cached daemon LAN IP")
            let cacheHitSettings = ResolvedSessionSettings.resolve(route: cacheHitEval.route, routePref: .autoAll)
            expect(cacheHitSettings.qualityPreset, "native", "cached same-network: homepage auto defaults to native (原画)")
            expect(cacheHitSettings.fps, 120, "cached same-network: homepage auto defaults to 120fps")
            expect(cacheHitSettings.audioEnabled, true, "cached same-network: homepage auto defaults to audio ON")

            // History item classification synced with same cache
            let historyRouteAtHome = NetworkClassifier.classify(
                targetHost: tsHost,
                localWifi: homeWifi24,
                cachedEntry: cacheStore2.entry(for: tsHost)
            )
            expect(historyRouteAtHome, .sameLan, "cached same-network: history item label syncs to sameLan")

            // Manual per-route preferences NOT polluted when homepage uses cached sameLan
            let isolatedPrefs: [NetworkRoute: RoutePreferenceSnapshot] = [
                .sameLan: .autoAll,
                .remote: RoutePreferenceSnapshot(quality: "480p", fps: "30", audio: "off")
            ]
            let homeWithRemoteManual = ResolvedSessionSettings.resolve(
                route: cacheHitEval.route,
                routePref: isolatedPrefs[cacheHitEval.route]!
            )
            expect(homeWithRemoteManual.qualityPreset, "native", "cached sameLan auto unaffected by saved remote manual 480p")
            expect(homeWithRemoteManual.fps, 120, "cached sameLan auto unaffected by saved remote manual 30fps")
            expect(homeWithRemoteManual.audioEnabled, true, "cached sameLan auto unaffected by saved remote manual audio OFF")

            let sameLanManualSnapshot = RoutePreferenceSnapshot(quality: "720p", fps: "90", audio: "off")
            let homeWithSameLanManual = ResolvedSessionSettings.resolve(
                route: cacheHitEval.route,
                routePref: sameLanManualSnapshot
            )
            expect(homeWithSameLanManual.qualityPreset, "720p", "cached sameLan preserves explicit sameLan manual quality 720p")
            expect(homeWithSameLanManual.fps, 90, "cached sameLan preserves explicit sameLan manual fps 90")
            expect(homeWithSameLanManual.audioEnabled, false, "cached sameLan preserves explicit sameLan manual audio OFF")

            // (b) Subnet changed -> cache invalidated for display, falls back to existing pre-judgment (remote / 720p)
            let subnetChangedEval = NetworkClassifier.evaluatePreliminary(
                dialedHost: tsHost,
                localWifi: otherSubnetWifi,
                cachedEntry: reloadedEntry
            )
            expect(subnetChangedEval.route, .remote, "subnet changed: Tailscale host falls back to remote")
            expect(subnetChangedEval.cacheStatus, .cacheInvalidated, "subnet changed: cacheStatus == .cacheInvalidated")
            let subnetChangedSettings = ResolvedSessionSettings.resolve(route: subnetChangedEval.route, routePref: .autoAll)
            expect(subnetChangedSettings.qualityPreset, "720p", "subnet changed: falls back to 720p default")
            expect(subnetChangedSettings.fps, 60, "subnet changed: falls back to 60fps default")
            expect(subnetChangedSettings.audioEnabled, false, "subnet changed: falls back to audio OFF default")

            let historyRouteAway = NetworkClassifier.classify(
                targetHost: tsHost,
                localWifi: otherSubnetWifi,
                cachedEntry: cacheStore2.entry(for: tsHost)
            )
            expect(historyRouteAway, .remote, "subnet changed: history item label syncs to remote")

            // Wi-Fi turned off (cellular, en0 == nil) -> cache invalidated, falls back to remote
            let noWifiInvalidatedEval = NetworkClassifier.evaluatePreliminary(
                dialedHost: tsHost,
                localWifi: nil,
                cachedEntry: reloadedEntry
            )
            expect(noWifiInvalidatedEval.route, .remote, "Wi-Fi unavailable: cached entry invalidated => remote")
            expect(noWifiInvalidatedEval.cacheStatus, .cacheInvalidated, "Wi-Fi unavailable: cacheStatus == .cacheInvalidated")

            // Post-connect authoritative recheck updates cache when daemon moved to another subnet
            let postMoved = NetworkClassifier.evaluatePostConnect(
                dialedHost: tsHost,
                localWifi: homeWifi24,
                daemonLanIps: ["10.20.30.40"]
            )
            expect(postMoved.route, .remote, "post-connect authoritative check overrides stale cache when daemon moved")
            cacheStore2.update(host: tsHost, daemonLanIps: postMoved.daemonLanIps, route: postMoved.route)
            let afterMovedEval = NetworkClassifier.evaluatePreliminary(
                dialedHost: tsHost,
                localWifi: homeWifi24,
                cachedEntry: cacheStore2.entry(for: tsHost)
            )
            expect(afterMovedEval.route, .remote, "updated cache reflects daemon's new subnet => remote on home Wi-Fi")
            expect(afterMovedEval.cacheStatus, .cacheInvalidated, "updated cache mismatched with home en0 => cacheInvalidated")

            // Diagnostic log records cache_hit / cache_invalidated / no_cache WITHOUT real IP literals
            let cacheLogFile = tmpDir.appendingPathComponent("cache-diag.json")
            let cacheLogStore = DiagnosticLogStore(storageURL: cacheLogFile, maxEntries: 50)
            cacheLogStore.logSync(.detect, cacheHitEval.cacheDiagnosticMessage ?? "")
            cacheLogStore.logSync(.detect, subnetChangedEval.cacheDiagnosticMessage ?? "")
            cacheLogStore.logSync(.detect, noCacheTsEval.cacheDiagnosticMessage ?? "")
            let cacheExport = cacheLogStore.exportPlainText(appVersion: "1.0.0")
            expectTrue(utf8Contains(cacheExport, "cache_hit"), "diagnostic log records cache_hit")
            expectTrue(utf8Contains(cacheExport, "cache_invalidated (subnet changed)"), "diagnostic log records cache_invalidated (subnet changed)")
            expectTrue(utf8Contains(cacheExport, "no_cache"), "diagnostic log records no_cache")
            expectTrue(!utf8Contains(cacheExport, tsHost), "cache diagnostic log omits dialed IP")
            expectTrue(!utf8Contains(cacheExport, "192.168.50.88"), "cache diagnostic log omits daemon LAN IP")
            expectTrue(!utf8Contains(cacheExport, "192.168.50.10"), "cache diagnostic log omits en0 Wi-Fi IP")
            expectTrue(!utf8Contains(cacheExport, "192.168.99.10"), "cache diagnostic log omits changed en0 Wi-Fi IP")
        }

        // Labels
        expect(NetworkRoute.sameLan.label, "同局域网", "sameLan label")
        expect(NetworkRoute.remote.label, "远程", "remote label")

        // 7. v1.0.1 SessionHealth: activity-aware heartbeat, 3s device-info timeout, O(1) FrameBufferCursor
        print("=== YueYao v1.0.1 SessionHealth & FrameBufferCursor Tests ===")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        expect(
            SessionHealth.evaluateHeartbeat(
                now: t0.addingTimeInterval(2.5),
                lastPongDate: t0,
                lastInboundMediaDate: t0.addingTimeInterval(2.4)
            ),
            .healthy,
            "heartbeat: fresh pong & media => healthy"
        )
        expect(
            SessionHealth.evaluateHeartbeat(
                now: t0.addingTimeInterval(8.0),
                lastPongDate: t0,
                lastInboundMediaDate: t0.addingTimeInterval(7.75)
            ),
            .pongDelayedMediaActive(pongAge: 8.0, mediaAge: 0.25),
            "heartbeat: pong >6s stale BUT media active 0.25s ago => keep alive (pongDelayedMediaActive)"
        )
        expect(
            SessionHealth.evaluateHeartbeat(
                now: t0.addingTimeInterval(12.0),
                lastPongDate: t0.addingTimeInterval(5.0),
                lastInboundMediaDate: t0.addingTimeInterval(11.5)
            ),
            .pongDelayedMediaActive(pongAge: 7.0, mediaAge: 0.5),
            "heartbeat: pong 7s stale with active 120fps frames => keep alive"
        )
        expect(
            SessionHealth.evaluateHeartbeat(
                now: t0.addingTimeInterval(7.0),
                lastPongDate: t0,
                lastInboundMediaDate: t0.addingTimeInterval(0.5)
            ),
            .timedOut(pongAge: 7.0, mediaAge: 6.5),
            "heartbeat: BOTH pong (7s) and media (6.5s) stale >6s => timedOut"
        )
        expect(
            SessionHealth.evaluateHeartbeat(
                now: t0.addingTimeInterval(6.0),
                lastPongDate: t0,
                lastInboundMediaDate: t0
            ),
            .healthy,
            "heartbeat: exact boundary 6.0s is not yet >6.0s => healthy"
        )

        // Device-info 3s timeout
        expect(
            SessionHealth.isDeviceInfoTimedOut(now: t0.addingTimeInterval(2.9), authOkDate: t0, receivedDeviceInfo: false),
            false,
            "device-info timeout: 2.9s after Auth OK => not timed out"
        )
        expect(
            SessionHealth.isDeviceInfoTimedOut(now: t0.addingTimeInterval(3.0), authOkDate: t0, receivedDeviceInfo: false),
            true,
            "device-info timeout: >=3.0s after Auth OK without device-info => timed out"
        )
        expect(
            SessionHealth.isDeviceInfoTimedOut(now: t0.addingTimeInterval(10.0), authOkDate: t0, receivedDeviceInfo: true),
            false,
            "device-info timeout: already received device-info => never times out"
        )

        // O(1) FrameBufferCursor: partial chunks, coalesced frames, empty payload, compaction, invalid headers
        func makeFrame(type: UInt8, payload: Data, version: UInt8 = 1, magic: [UInt8] = [0x52, 0x31]) -> Data {
            var d = Data(magic)
            d.append(version)
            d.append(type)
            var lenBE = UInt32(payload.count).bigEndian
            withUnsafeBytes(of: &lenBE) { d.append(contentsOf: $0) }
            d.append(payload)
            return d
        }

        var cursor = FrameBufferCursor()
        let f1 = makeFrame(type: 0x03, payload: Data([1]))
        let f2 = makeFrame(type: 0x04, payload: Data("{\"model\":\"test\"}".utf8))
        let f3 = makeFrame(type: 0x31, payload: Data([0, 0, 0, 7]))
        let f4 = makeFrame(type: 0x32, payload: Data()) // 0-byte payload
        let combined = f1 + f2 + f3 + f4

        // Feed split across arbitrary small chunks (3 bytes at a time)
        var parsed: [(UInt8, Data)] = []
        var idx = 0
        while idx < combined.count {
            let end = min(combined.count, idx + 3)
            cursor.append(Data(combined[idx..<end]))
            idx = end
            drainLoop: while true {
                switch cursor.nextFrame() {
                case .frame(let t, let p):
                    parsed.append((t, p))
                case .needMoreData:
                    break drainLoop
                default:
                    expectTrue(false, "FrameBufferCursor valid stream error")
                    break drainLoop
                }
            }
        }
        expect(parsed.count, 4, "FrameBufferCursor parses 4 coalesced frames split into 3B chunks")
        expect(parsed[0].0, UInt8(0x03), "FrameBufferCursor frame 0 type == authResult")
        expect(parsed[1].0, UInt8(0x04), "FrameBufferCursor frame 1 type == deviceInfo")
        expect(parsed[2].0, UInt8(0x31), "FrameBufferCursor frame 2 type == pong")
        expect(parsed[3].0, UInt8(0x32), "FrameBufferCursor frame 3 type == empty payload frame")
        expect(parsed[3].1.count, 0, "FrameBufferCursor frame 3 payload is empty")
        expect(cursor.unreadCount, 0, "FrameBufferCursor unreadCount returns to 0 after full drain")

        // Compaction test (>64KB burst of frames)
        var bigBurst = Data()
        let bigPayload = Data(repeating: 0xAA, count: 20_000)
        for seq: UInt8 in 0..<6 {
            var p = bigPayload
            p[0] = seq
            bigBurst.append(makeFrame(type: 0x11, payload: p))
        }
        cursor.append(bigBurst)
        var burstCount = 0
        var burstSeqOk = true
        while case .frame(let t, let p) = cursor.nextFrame() {
            if t != 0x11 || p.count != 20_000 || p[0] != UInt8(burstCount) {
                burstSeqOk = false
            }
            burstCount += 1
        }
        expect(burstCount, 6, "FrameBufferCursor drains >120KB burst across compaction threshold")
        expectTrue(burstSeqOk, "FrameBufferCursor preserves exact byte order across compaction")

        // Invalid magic & unsupported version
        cursor.reset()
        cursor.append(makeFrame(type: 0x01, payload: Data(), magic: [0x00, 0x00]))
        expect(cursor.nextFrame(), .invalidMagic, "FrameBufferCursor detects invalid magic")

        cursor.reset()
        cursor.append(makeFrame(type: 0x01, payload: Data(), version: 9))
        expect(cursor.nextFrame(), .unsupportedVersion(9), "FrameBufferCursor detects unsupported version")

        print("Summary: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}
