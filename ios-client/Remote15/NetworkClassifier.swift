import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Connection route classification determined from target host and iOS Wi-Fi (en0) subnet.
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

/// IPv4 address + subnet mask snapshot of the local Wi-Fi interface (en0).
struct LocalIPv4Interface: Equatable {
    let ip: String
    let netmask: String
}

/// Pure, testable same-LAN subnet classifier and iOS en0 Wi-Fi interface reader.
///
/// Decision rules:
/// 1. Target host must be a strict RFC1918 private IPv4 address (10/8, 172.16/12, 192.168/16).
///    Tailscale CGNAT (100.64.0.0/10), public IPs, loopback, hostnames -> `.remote`.
/// 2. Local Wi-Fi (en0) must have a valid IPv4 address + contiguous non-zero netmask.
///    If nil (cellular / no Wi-Fi) -> `.remote`.
/// 3. `(targetIP & netmask) == (wifiIP & netmask)` -> `.sameLan`; different subnet -> `.remote`.
enum NetworkClassifier {
    static func classify(targetHost: String, localWifi: LocalIPv4Interface?) -> NetworkRoute {
        let trimmed = targetHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let targetIP = parseIPv4(trimmed), isPrivateRFC1918(targetIP) else {
            return .remote
        }
        guard let wifi = localWifi,
              let wifiIP = parseIPv4(wifi.ip.trimmingCharacters(in: .whitespacesAndNewlines)),
              let mask = parseIPv4(wifi.netmask.trimmingCharacters(in: .whitespacesAndNewlines)),
              isValidNetmask(mask) else {
            return .remote
        }
        return (targetIP & mask) == (wifiIP & mask) ? .sameLan : .remote
    }

    /// Cross-checks daemon-reported `lanIp` against iPhone's local Wi-Fi subnet.
    /// Returns true only when currently classified as `.remote` (e.g., via Tailscale 100.x)
    /// while the daemon's own LAN IP actually shares our Wi-Fi subnet (helpful UI hint;
    /// never overrides the active route classification).
    static func daemonSharesLocalSubnetWhileRemote(
        targetHost: String,
        localWifi: LocalIPv4Interface?,
        daemonLanIp: String?
    ) -> Bool {
        guard classify(targetHost: targetHost, localWifi: localWifi) == .remote,
              let lanIp = daemonLanIp, !lanIp.isEmpty else {
            return false
        }
        return classify(targetHost: lanIp, localWifi: localWifi) == .sameLan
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
            // Disallow leading zeros like "01" (except single "0")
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

    /// RFC1918 private IPv4 ranges only: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16.
    /// Explicitly excludes CGNAT 100.64.0.0/10 (Tailscale), loopback 127/8, link-local 169.254/16.
    static func isPrivateRFC1918(_ ip: UInt32) -> Bool {
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true } // 10.0.0.0/8
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true } // 172.16.0.0/12
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true } // 192.168.0.0/16
        return false
    }

    /// Checks that an IPv4 netmask is non-zero, non-all-ones (optional /32 excluded for subnet),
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
