import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Connection route classification determined from iPhone Wi-Fi (en0) subnet
/// and (post-connect) daemon-reported wlan LAN IPv4 addresses.
enum NetworkRoute: String, Codable, Equatable, CaseIterable {
    case sameLan = "sameLan"
    case remote = "remote"

    var label: String {
        switch self {
        case .sameLan: return "同局域网"
        case .remote: return "远程"
        }
    }

    var shortLabel: String {
        switch self {
        case .sameLan: return "同局域网"
        case .remote: return "远程"
        }
    }

    var defaultQualityPreset: String {
        switch self {
        case .sameLan: return "native"
        case .remote: return "720p"
        }
    }

    var defaultFpsValue: Int {
        switch self {
        case .sameLan: return 120
        case .remote: return 60
        }
    }

    var defaultAudioEnabled: Bool {
        switch self {
        case .sameLan: return true
        case .remote: return false
        }
    }
}

/// Pure, testable per-route preference resolution helper.
/// Guarantees:
/// - Manual choice always wins over auto defaults.
/// - Same-LAN and Remote store preferences independently.
/// - Auto defaults never overwrite a persisted manual choice.
struct RoutePreferenceSnapshot: Equatable {
    var quality: String // "auto" | "native" | "720p" | "480p"
    var fps: String     // "auto" | "30" | "60" | "90" | "120"
    var audio: String   // "auto" | "on" | "off"

    static let autoAll = RoutePreferenceSnapshot(quality: "auto", fps: "auto", audio: "auto")

    func resolvedQualityPreset(for route: NetworkRoute) -> String {
        quality == "auto" ? route.defaultQualityPreset : quality
    }

    func resolvedFps(for route: NetworkRoute) -> Int {
        if fps == "auto" {
            return route.defaultFpsValue
        }
        return Int(fps) ?? route.defaultFpsValue
    }

    func resolvedAudio(for route: NetworkRoute) -> Bool {
        switch audio {
        case "on": return true
        case "off": return false
        default: return route.defaultAudioEnabled
        }
    }
}

/// Session-level manual override flags (if user explicitly changed a setting mid-session,
/// later device-info updates such as rotation must never override it).
struct SessionManualOverrides: Equatable {
    var quality: String? // nil = not manually overridden in-session
    var fps: Int?
    var audio: Bool?

    static let none = SessionManualOverrides(quality: nil, fps: nil, audio: nil)
}

/// Resolved effective settings plus source annotations (auto vs manual) for diagnostic logging.
struct ResolvedSessionSettings: Equatable {
    let qualityPreset: String
    let qualityIsAuto: Bool
    let fps: Int
    let fpsIsAuto: Bool
    let audioEnabled: Bool
    let audioIsAuto: Bool

    static func resolve(
        route: NetworkRoute,
        routePref: RoutePreferenceSnapshot,
        sessionManual: SessionManualOverrides = .none
    ) -> ResolvedSessionSettings {
        let q: String
        let qAuto: Bool
        if let manualQ = sessionManual.quality {
            q = manualQ
            qAuto = false
        } else if routePref.quality != "auto" {
            q = routePref.quality
            qAuto = false
        } else {
            q = route.defaultQualityPreset
            qAuto = true
        }

        let f: Int
        let fAuto: Bool
        if let manualF = sessionManual.fps {
            f = manualF
            fAuto = false
        } else if routePref.fps != "auto", let parsed = Int(routePref.fps) {
            f = parsed
            fAuto = false
        } else {
            f = route.defaultFpsValue
            fAuto = true
        }

        let a: Bool
        let aAuto: Bool
        if let manualA = sessionManual.audio {
            a = manualA
            aAuto = false
        } else if routePref.audio == "on" {
            a = true
            aAuto = false
        } else if routePref.audio == "off" {
            a = false
            aAuto = false
        } else {
            a = route.defaultAudioEnabled
            aAuto = true
        }

        return ResolvedSessionSettings(
            qualityPreset: q,
            qualityIsAuto: qAuto,
            fps: f,
            fpsIsAuto: fAuto,
            audioEnabled: a,
            audioIsAuto: aAuto
        )
    }

    var diagnosticDescription: String {
        let qTag = qualityIsAuto ? "auto" : "manual"
        let fTag = fpsIsAuto ? "auto" : "manual"
        let aTag = audioIsAuto ? "auto" : "manual"
        return "quality=\(qualityPreset)(\(qTag)), fps=\(fps)(\(fTag)), audio=\(audioEnabled ? "ON" : "OFF")(\(aTag))"
    }
}

/// IPv4 address + subnet mask snapshot of the local Wi-Fi interface (en0).
struct LocalIPv4Interface: Equatable {
    let ip: String
    let netmask: String

    var displayText: String {
        "\(ip)/\(netmask)"
    }
}

/// Detailed result of preliminary or post-connect route detection, suitable for UI and diagnostic logs.
struct RouteEvaluation: Equatable {
    let route: NetworkRoute
    let isPreliminary: Bool
    let dialedHost: String
    let localWifi: LocalIPv4Interface?
    let daemonLanIps: [String]
    let matchedDaemonLanIp: String?
    let steps: [String]
    let summary: String
}

/// Pure, testable same-LAN subnet classifier and iOS en0 Wi-Fi interface reader.
///
/// Decision rules:
/// Pre-connect (preliminary):
///   1. Local Wi-Fi (en0) must have a valid IPv4 + contiguous netmask; if nil -> `.remote`.
///   2. Dialed host is strict RFC1918 IPv4 in same subnet as en0 -> `.sameLan`;
///      Tailscale 100.x, different-subnet private IP, public IP, loopback, hostname -> `.remote` (preliminary).
///
/// Post-connect (authoritative real verdict after receiving daemon `device-info`):
///   1. If iPhone has no valid Wi-Fi `en0` IPv4+netmask -> `.remote`.
///   2. Collect daemon-reported LAN IPv4 list (`lanIps` + backward-compatible `lanIp`),
///      filtering strictly to RFC1918 private IPv4 (explicitly excluding Tailscale 100.x, loopback 127.x, link-local).
///   3. If any daemon-reported private LAN IP shares iPhone `en0`'s subnet
///      `(daemonIP & mask) == (wifiIP & mask)` -> **`.sameLan`**, even if the dialed host was Tailscale `100.x` or a hostname!
///   4. If daemon reported valid LAN IP(s) and NONE match iPhone `en0` subnet -> **`.remote`**
///      (including when dialed host is a LAN IP on a different subnet).
///   5. If daemon reported NO LAN IPs (e.g. legacy server), fall back to comparing `dialedHost`
///      against iPhone `en0` subnet (different subnet or non-RFC1918 -> `.remote`).
enum NetworkClassifier {
    static func classify(targetHost: String, localWifi: LocalIPv4Interface?) -> NetworkRoute {
        evaluatePreliminary(dialedHost: targetHost, localWifi: localWifi).route
    }

    static func evaluatePreliminary(dialedHost: String, localWifi: LocalIPv4Interface?) -> RouteEvaluation {
        let trimmed = dialedHost.trimmingCharacters(in: .whitespacesAndNewlines)
        var steps: [String] = []
        steps.append("stage=preliminary, dialed=\(trimmed.isEmpty ? "<empty>" : trimmed), en0=\(localWifi?.displayText ?? "none")")

        guard let wifi = localWifi,
              let wifiIP = parseIPv4(wifi.ip.trimmingCharacters(in: .whitespacesAndNewlines)),
              let mask = parseIPv4(wifi.netmask.trimmingCharacters(in: .whitespacesAndNewlines)),
              isValidNetmask(mask) else {
            steps.append("en0 Wi-Fi unavailable or invalid mask -> preliminary remote")
            return RouteEvaluation(
                route: .remote,
                isPreliminary: true,
                dialedHost: trimmed,
                localWifi: localWifi,
                daemonLanIps: [],
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "无 Wi-Fi (en0) → 预判远程"
            )
        }

        guard let targetIP = parseIPv4(trimmed) else {
            steps.append("dialed host is not IPv4 literal -> preliminary remote (awaiting device-info)")
            return RouteEvaluation(
                route: .remote,
                isPreliminary: true,
                dialedHost: trimmed,
                localWifi: wifi,
                daemonLanIps: [],
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "非局域网 IP → 预判远程（连接后复核）"
            )
        }

        if isTailscaleOrCGNAT(targetIP) {
            steps.append("dialed host is Tailscale/CGNAT 100.x -> preliminary remote (will re-check daemon LAN IPs after connect)")
            return RouteEvaluation(
                route: .remote,
                isPreliminary: true,
                dialedHost: trimmed,
                localWifi: wifi,
                daemonLanIps: [],
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "Tailscale 地址 → 预判远程（连接后按设备 LAN IP 复核）"
            )
        }

        guard isPrivateRFC1918(targetIP) else {
            steps.append("dialed IP is non-RFC1918 -> preliminary remote")
            return RouteEvaluation(
                route: .remote,
                isPreliminary: true,
                dialedHost: trimmed,
                localWifi: wifi,
                daemonLanIps: [],
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "非私有地址 → 预判远程"
            )
        }

        let sameSubnet = (targetIP & mask) == (wifiIP & mask)
        if sameSubnet {
            steps.append("dialed RFC1918 matches en0 subnet (\(formatIPv4(wifiIP & mask))) -> preliminary sameLan")
            return RouteEvaluation(
                route: .sameLan,
                isPreliminary: true,
                dialedHost: trimmed,
                localWifi: wifi,
                daemonLanIps: [],
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "目标与 en0 同子网 → 预判同局域网"
            )
        } else {
            steps.append("dialed RFC1918 subnet (\(formatIPv4(targetIP & mask))) != en0 subnet (\(formatIPv4(wifiIP & mask))) -> preliminary remote")
            return RouteEvaluation(
                route: .remote,
                isPreliminary: true,
                dialedHost: trimmed,
                localWifi: wifi,
                daemonLanIps: [],
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "私网跨子网 → 预判远程"
            )
        }
    }

    static func evaluatePostConnect(
        dialedHost: String,
        localWifi: LocalIPv4Interface?,
        daemonLanIps: [String]?,
        legacyDaemonLanIp: String? = nil
    ) -> RouteEvaluation {
        let trimmedHost = dialedHost.trimmingCharacters(in: .whitespacesAndNewlines)

        // Merge daemonLanIps + legacyDaemonLanIp (deduplicated, preserving order)
        var rawReported: [String] = []
        if let list = daemonLanIps {
            for item in list {
                let t = item.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !rawReported.contains(t) {
                    rawReported.append(t)
                }
            }
        }
        if let legacy = legacyDaemonLanIp?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty && !rawReported.contains(legacy) {
            rawReported.append(legacy)
        }

        var steps: [String] = []
        steps.append("stage=post-connect, dialed=\(trimmedHost.isEmpty ? "<empty>" : trimmedHost), en0=\(localWifi?.displayText ?? "none"), daemonLanIps=\(rawReported)")

        guard let wifi = localWifi,
              let wifiIP = parseIPv4(wifi.ip.trimmingCharacters(in: .whitespacesAndNewlines)),
              let mask = parseIPv4(wifi.netmask.trimmingCharacters(in: .whitespacesAndNewlines)),
              isValidNetmask(mask) else {
            steps.append("en0 Wi-Fi unavailable or invalid netmask -> verdict=remote")
            return RouteEvaluation(
                route: .remote,
                isPreliminary: false,
                dialedHost: trimmedHost,
                localWifi: localWifi,
                daemonLanIps: rawReported,
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "未连接 Wi-Fi (en0) → 远程"
            )
        }

        let wifiSubnet = wifiIP & mask
        steps.append("en0 subnet=\(formatIPv4(wifiSubnet)) (mask=\(wifi.netmask))")

        // Filter daemon-reported IPs strictly to valid RFC1918 private IPv4 (exclude 100.x, 127.x, link-local, public)
        var validPrivateDaemonIps: [(String, UInt32)] = []
        for rawIp in rawReported {
            guard let parsed = parseIPv4(rawIp) else {
                steps.append("ignore malformed daemon IP '\(rawIp)'")
                continue
            }
            if isTailscaleOrCGNAT(parsed) || isLoopback(parsed) || !isPrivateRFC1918(parsed) {
                steps.append("exclude non-LAN daemon IP \(rawIp)")
                continue
            }
            validPrivateDaemonIps.append((rawIp, parsed))
        }

        if !validPrivateDaemonIps.isEmpty {
            for (ipStr, parsedIp) in validPrivateDaemonIps {
                let dSubnet = parsedIp & mask
                if dSubnet == wifiSubnet {
                    let viaNote = (ipStr == trimmedHost) ? "direct LAN" : "via dialed \(trimmedHost)"
                    steps.append("MATCH daemon LAN IP \(ipStr) subnet \(formatIPv4(dSubnet)) == en0 subnet \(formatIPv4(wifiSubnet)) (\(viaNote)) -> verdict=sameLan")
                    return RouteEvaluation(
                        route: .sameLan,
                        isPreliminary: false,
                        dialedHost: trimmedHost,
                        localWifi: wifi,
                        daemonLanIps: rawReported,
                        matchedDaemonLanIp: ipStr,
                        steps: steps,
                        summary: ipStr == trimmedHost
                            ? "设备 LAN IP 与 en0 同子网 → 同局域网"
                            : "虽经 \(trimmedHost) 连接，但设备 LAN IP (\(ipStr)) 与 en0 同子网 → 同局域网"
                    )
                } else {
                    steps.append("no-match daemon LAN IP \(ipStr) subnet \(formatIPv4(dSubnet)) != en0 subnet \(formatIPv4(wifiSubnet))")
                }
            }

            // None of daemon's private LAN IPs share iPhone's en0 subnet
            if let dialedIp = parseIPv4(trimmedHost), isPrivateRFC1918(dialedIp) {
                let dialedSubnet = dialedIp & mask
                if dialedSubnet != wifiSubnet {
                    steps.append("dialed LAN IP \(trimmedHost) is also on different subnet (\(formatIPv4(dialedSubnet))) -> verdict=remote")
                } else {
                    steps.append("daemon reported LAN IPs none in en0 subnet -> verdict=remote")
                }
            } else {
                steps.append("no daemon LAN IP matches en0 subnet -> verdict=remote")
            }

            return RouteEvaluation(
                route: .remote,
                isPreliminary: false,
                dialedHost: trimmedHost,
                localWifi: wifi,
                daemonLanIps: rawReported,
                matchedDaemonLanIp: nil,
                steps: steps,
                summary: "设备局域网与 en0 不同子网 → 远程"
            )
        }

        // Legacy fallback: daemon did not report any valid private LAN IP -> compare dialedHost against en0
        steps.append("daemon reported no valid LAN IPs; falling back to dialedHost subnet check")
        if let dialedIp = parseIPv4(trimmedHost), isPrivateRFC1918(dialedIp) {
            let dialedSubnet = dialedIp & mask
            if dialedSubnet == wifiSubnet {
                steps.append("fallback MATCH dialedHost \(trimmedHost) subnet == en0 subnet -> verdict=sameLan")
                return RouteEvaluation(
                    route: .sameLan,
                    isPreliminary: false,
                    dialedHost: trimmedHost,
                    localWifi: wifi,
                    daemonLanIps: rawReported,
                    matchedDaemonLanIp: nil,
                    steps: steps,
                    summary: "服务端未上报 LAN IP，目标地址与 en0 同子网 → 同局域网"
                )
            } else {
                steps.append("fallback dialedHost \(trimmedHost) subnet (\(formatIPv4(dialedSubnet))) != en0 subnet (\(formatIPv4(wifiSubnet))) -> verdict=remote")
            }
        } else {
            steps.append("fallback dialedHost is not RFC1918 -> verdict=remote")
        }

        return RouteEvaluation(
            route: .remote,
            isPreliminary: false,
            dialedHost: trimmedHost,
            localWifi: wifi,
            daemonLanIps: rawReported,
            matchedDaemonLanIp: nil,
            steps: steps,
            summary: "不同子网或非局域网 → 远程"
        )
    }

    /// Strict IPv4 literal parser ("a.b.c.d" -> host-order UInt32).
    static func parseIPv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
                return nil
            }
            if part.count > 1 && part.first == "0" {
                return nil
            }
            guard let octet = UInt32(part), octet <= 255 else {
                return nil
            }
            result = (result << 8) | octet
        }
        return result
    }

    static func formatIPv4(_ ip: UInt32) -> String {
        "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    /// RFC1918 private IPv4 ranges only: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16.
    /// Explicitly excludes CGNAT 100.64.0.0/10 (Tailscale), loopback 127/8, link-local 169.254/16.
    static func isPrivateRFC1918(_ ip: UInt32) -> Bool {
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true } // 10.0.0.0/8
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true } // 172.16.0.0/12
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true } // 192.168.0.0/16
        return false
    }

    static func isTailscaleOrCGNAT(_ ip: UInt32) -> Bool {
        ((ip & 0xFFC0_0000) == 0x6440_0000) || ((ip & 0xFF00_0000) == 0x6400_0000)
    }

    static func isLoopback(_ ip: UInt32) -> Bool {
        (ip & 0xFF00_0000) == 0x7F00_0000
    }

    /// Checks that an IPv4 netmask is non-zero, non-all-ones (/32 excluded for subnet),
    /// and consists of contiguous leading 1-bits followed by 0-bits.
    static func isValidNetmask(_ mask: UInt32) -> Bool {
        guard mask != 0, mask != 0xFFFF_FFFF else { return false }
        let inverted = ~mask
        return (inverted & (inverted &+ 1)) == 0
    }

    /// Reads iPhone's current Wi-Fi IPv4 address + netmask from interface `en0` via `getifaddrs`.
    static func currentWifiInterface() -> LocalIPv4Interface? {
        #if canImport(Darwin)
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return nil
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp, !isLoopback,
                  let namePtr = current.pointee.ifa_name,
                  let addrPtr = current.pointee.ifa_addr,
                  let maskPtr = current.pointee.ifa_netmask,
                  addrPtr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let ifName = String(cString: namePtr)
            guard ifName == "en0" else { continue }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var maskBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))

            var sinAddr = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var sinMask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }

            guard inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil,
                  inet_ntop(AF_INET, &sinMask, &maskBuf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }

            let ipStr = String(cString: ipBuf)
            let maskStr = String(cString: maskBuf)
            if parseIPv4(ipStr) != nil, let m = parseIPv4(maskStr), isValidNetmask(m) {
                return LocalIPv4Interface(ip: ipStr, netmask: maskStr)
            }
        }
        return nil
        #else
        return nil
        #endif
    }
}
