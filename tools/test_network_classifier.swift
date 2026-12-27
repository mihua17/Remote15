import Foundation

/// Standalone Swift test suite for ios-client/Remote15/NetworkClassifier.swift.
/// Compile & run from repository root:
///   swiftc ios-client/Remote15/NetworkClassifier.swift tools/test_network_classifier.swift -o build/test_network_classifier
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

    static func main() {
        print("=== YueYao NetworkClassifier Decision-Table & Preference Tests ===")

        let homeWifi24 = LocalIPv4Interface(ip: "192.168.50.10", netmask: "255.255.255.0")
        let corpWifi16 = LocalIPv4Interface(ip: "10.20.1.5", netmask: "255.255.0.0")
        let officeWifi172 = LocalIPv4Interface(ip: "172.16.4.12", netmask: "255.255.252.0")

        // 1. Same-subnet private => sameLan
        expect(
            NetworkClassifier.classify(targetHost: "192.168.50.88", localWifi: homeWifi24),
            .sameLan,
            "192.168.50.88 with en0 192.168.50.10/24 => sameLan"
        )
        expect(
            NetworkClassifier.classify(targetHost: "  192.168.50.254 \n", localWifi: homeWifi24),
            .sameLan,
            "trimmed same-subnet private => sameLan"
        )
        expect(
            NetworkClassifier.classify(targetHost: "10.20.99.42", localWifi: corpWifi16),
            .sameLan,
            "10.20.99.42 with en0 10.20.1.5/16 => sameLan"
        )
        expect(
            NetworkClassifier.classify(targetHost: "172.16.7.200", localWifi: officeWifi172),
            .sameLan,
            "172.16.7.200 with en0 172.16.4.12/22 => sameLan"
        )

        // 2. Tailscale 100.x => remote (even if Wi-Fi is connected or hypothetically 100.x mask)
        expect(
            NetworkClassifier.classify(targetHost: "100.64.12.34", localWifi: homeWifi24),
            .remote,
            "Tailscale 100.64.12.34 with Wi-Fi on => remote"
        )
        expect(
            NetworkClassifier.classify(
                targetHost: "100.101.202.5",
                localWifi: LocalIPv4Interface(ip: "100.101.202.1", netmask: "255.255.255.0")
            ),
            .remote,
            "Tailscale 100.x is CGNAT not RFC1918 => remote"
        )

        // 3. Private address in a different subnet => remote
        expect(
            NetworkClassifier.classify(targetHost: "192.168.51.88", localWifi: homeWifi24),
            .remote,
            "192.168.51.88 vs en0 192.168.50.10/24 (different /24) => remote"
        )
        expect(
            NetworkClassifier.classify(targetHost: "10.0.0.5", localWifi: homeWifi24),
            .remote,
            "10.0.0.5 vs en0 192.168.50.10/24 => remote"
        )
        expect(
            NetworkClassifier.classify(targetHost: "172.16.8.1", localWifi: officeWifi172),
            .remote,
            "172.16.8.1 vs en0 172.16.4.12/22 (outside /22) => remote"
        )

        // 4. No Wi-Fi IP (cellular / offline / nil en0) => remote
        expect(
            NetworkClassifier.classify(targetHost: "192.168.50.88", localWifi: nil),
            .remote,
            "private 192.168.50.88 with nil Wi-Fi => remote"
        )
        expect(
            NetworkClassifier.classify(targetHost: "100.64.12.34", localWifi: nil),
            .remote,
            "Tailscale 100.64.12.34 with nil Wi-Fi => remote"
        )

        // 5. Boundary & malformed cases => remote
        expect(
            NetworkClassifier.classify(
                targetHost: "172.15.0.1",
                localWifi: LocalIPv4Interface(ip: "172.15.0.2", netmask: "255.255.255.0")
            ),
            .remote,
            "172.15.0.1 (non-RFC1918) => remote"
        )
        expect(
            NetworkClassifier.classify(
                targetHost: "172.32.0.1",
                localWifi: LocalIPv4Interface(ip: "172.32.0.2", netmask: "255.255.255.0")
            ),
            .remote,
            "172.32.0.1 (non-RFC1918) => remote"
        )
        expect(
            NetworkClassifier.classify(
                targetHost: "127.0.0.1",
                localWifi: LocalIPv4Interface(ip: "127.0.0.2", netmask: "255.0.0.0")
            ),
            .remote,
            "127.0.0.1 loopback => remote"
        )
        expect(
            NetworkClassifier.classify(targetHost: "example.local", localWifi: homeWifi24),
            .remote,
            "hostname example.local => remote"
        )
        expect(
            NetworkClassifier.classify(
                targetHost: "192.168.50.88",
                localWifi: LocalIPv4Interface(ip: "192.168.50.10", netmask: "0.0.0.0")
            ),
            .remote,
            "invalid zero netmask => remote"
        )

        // 6. Daemon LAN IP cross-check hint
        expect(
            NetworkClassifier.daemonSharesLocalSubnetWhileRemote(
                targetHost: "100.64.12.34",
                localWifi: homeWifi24,
                daemonLanIp: "192.168.50.88"
            ),
            true,
            "cross-check detects daemon shares local Wi-Fi subnet while connected via 100.x"
        )
        expect(
            NetworkClassifier.daemonSharesLocalSubnetWhileRemote(
                targetHost: "192.168.50.88",
                localWifi: homeWifi24,
                daemonLanIp: "192.168.50.88"
            ),
            false,
            "cross-check hint is false when already connected via sameLan"
        )
        expect(
            NetworkClassifier.daemonSharesLocalSubnetWhileRemote(
                targetHost: "100.64.12.34",
                localWifi: homeWifi24,
                daemonLanIp: "192.168.99.88"
            ),
            false,
            "cross-check hint is false when daemon LAN IP is on different subnet"
        )

        // 7. Default policies & per-route manual override isolation
        let autoSnap = RoutePreferenceSnapshot.autoAll
        expect(autoSnap.resolvedQualityPreset(for: .sameLan), "native", "sameLan auto quality => native (原画)")
        expect(autoSnap.resolvedFps(for: .sameLan), 120, "sameLan auto fps => 120")
        expect(autoSnap.resolvedAudio(for: .sameLan), true, "sameLan auto audio => ON")

        expect(autoSnap.resolvedQualityPreset(for: .remote), "720p", "remote auto quality => 720p")
        expect(autoSnap.resolvedFps(for: .remote), 60, "remote auto fps => 60")
        expect(autoSnap.resolvedAudio(for: .remote), false, "remote auto audio => OFF")

        // Simulate separate buckets: manual 480p+30fps+on on remote MUST NOT affect sameLan auto defaults
        let prefsByRoute: [NetworkRoute: RoutePreferenceSnapshot] = [
            .sameLan: .autoAll,
            .remote: RoutePreferenceSnapshot(quality: "480p", fps: "30", audio: "on")
        ]
        expect(prefsByRoute[.sameLan]!.resolvedQualityPreset(for: .sameLan), "native", "sameLan unaffected by remote manual 480p")
        expect(prefsByRoute[.sameLan]!.resolvedFps(for: .sameLan), 120, "sameLan unaffected by remote manual 30fps")
        expect(prefsByRoute[.sameLan]!.resolvedAudio(for: .sameLan), true, "sameLan unaffected by remote audio")
        expect(prefsByRoute[.remote]!.resolvedQualityPreset(for: .remote), "480p", "remote manual 480p wins over auto")
        expect(prefsByRoute[.remote]!.resolvedFps(for: .remote), 30, "remote manual 30fps wins over auto")
        expect(prefsByRoute[.remote]!.resolvedAudio(for: .remote), true, "remote manual audio ON wins over auto")

        // Labels
        expect(NetworkRoute.sameLan.label, "同局域网", "sameLan label")
        expect(NetworkRoute.remote.label, "远程", "remote label")

        print("Summary: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}
