import Foundation
import Combine

/// Persisted host/port history entry for quick reconnection.
/// Token is never stored here (kept exclusively in Keychain).
struct ConnectionHistoryEntry: Codable, Identifiable, Equatable {
    enum HostTag: String {
        case lan = "局域网"
        case tailscale = "Tailscale"
        case host = "主机"
    }

    let host: String
    let port: UInt16
    let lastConnectedAt: Date

    var id: String {
        "\(host.lowercased()):\(port)"
    }

    var tag: HostTag {
        Self.classifyTag(host: host)
    }

    /// Computes live route classification (同局域网 / 远程) against the current Wi-Fi interface,
    /// incorporating cached daemon LAN info from the last successful connection when available.
    func route(localWifi: LocalIPv4Interface?, cachedEntry: HostLanCacheEntry? = nil) -> NetworkRoute {
        NetworkClassifier.classify(targetHost: host, localWifi: localWifi, cachedEntry: cachedEntry)
    }

    static func classifyTag(host: String) -> HostTag {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ip = NetworkClassifier.parseIPv4(trimmed) {
            if NetworkClassifier.isPrivateRFC1918(ip) {
                return .lan
            }
            if (ip & 0xFFC0_0000) == 0x6440_0000 { // 100.64.0.0/10 Tailscale CGNAT
                return .tailscale
            }
        }
        if trimmed.hasPrefix("100.") {
            return .tailscale
        }
        return .host
    }
}

/// Stores up to 10 most-recently-connected hosts in UserDefaults (most-recent first, deduplicated).
final class ConnectionHistoryStore: ObservableObject {
    static let maxEntries = 10
    private static let storageKey = "remote15.hostHistory"

    @Published private(set) var entries: [ConnectionHistoryEntry] = []

    init() {
        entries = Self.loadFromDefaults()
    }

    func record(host: String, port: UInt16) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0 else { return }

        let key = "\(cleanHost.lowercased()):\(port)"
        entries.removeAll { $0.id == key }
        let entry = ConnectionHistoryEntry(host: cleanHost, port: port, lastConnectedAt: Date())
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        saveToDefaults()
    }

    func delete(at offsets: IndexSet) {
        for index in offsets.sorted(by: >) where entries.indices.contains(index) {
            entries.remove(at: index)
        }
        saveToDefaults()
    }

    func clearAll() {
        entries.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
    }

    private func saveToDefaults() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    private static func loadFromDefaults() -> [ConnectionHistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([ConnectionHistoryEntry].self, from: data) else {
            return []
        }
        return Array(decoded.prefix(maxEntries))
    }
}
