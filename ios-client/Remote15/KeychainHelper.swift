import Foundation
import Security

/// Minimal Keychain wrapper for persisting the pairing token without storing it in plaintext UserDefaults.
enum KeychainHelper {
    private static let service = "com.dandan.remote15"
    private static let tokenAccount = "pairing-token"

    static func saveToken(_ token: String) {
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tokenAccount
        ]
        SecItemDelete(query as CFDictionary)
        guard !token.isEmpty else { return }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    static func loadToken() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: tokenAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }
}

/// Persists host/port and per-route (sameLan vs remote) preferences separately.
/// Uses dedicated per-route keys (`remote15.pref.<route>.*`) so manual overrides
/// on remote never overwrite same-LAN defaults (and legacy global keys cannot poison LAN defaults).
enum ConnectionPreferences {
    private static let hostKey = "remote15.host"
    private static let portKey = "remote15.port"

    private static func qualityKey(for route: NetworkRoute) -> String {
        "remote15.pref.\(route.rawValue).quality"
    }

    private static func fpsKey(for route: NetworkRoute) -> String {
        "remote15.pref.\(route.rawValue).fps"
    }

    private static func audioKey(for route: NetworkRoute) -> String {
        "remote15.pref.\(route.rawValue).audio"
    }

    static func loadHost() -> String {
        UserDefaults.standard.string(forKey: hostKey) ?? ""
    }

    static func loadPort() -> String {
        let stored = UserDefaults.standard.integer(forKey: portKey)
        if stored > 0 && stored <= 65535 {
            return String(stored)
        }
        return String(RemoteProtocol.defaultPort)
    }

    static func save(host: String, port: UInt16) {
        UserDefaults.standard.set(host, forKey: hostKey)
        UserDefaults.standard.set(Int(port), forKey: portKey)
    }

    static func loadQualityPreference(for route: NetworkRoute) -> RemoteProtocol.QualityPreference {
        guard let raw = UserDefaults.standard.string(forKey: qualityKey(for: route)),
              let pref = RemoteProtocol.QualityPreference(rawValue: raw) else {
            return .auto
        }
        return pref
    }

    static func saveQualityPreference(_ pref: RemoteProtocol.QualityPreference, for route: NetworkRoute) {
        UserDefaults.standard.set(pref.rawValue, forKey: qualityKey(for: route))
    }

    static func loadFpsPreference(for route: NetworkRoute) -> RemoteProtocol.FpsPreference {
        guard let raw = UserDefaults.standard.string(forKey: fpsKey(for: route)),
              let pref = RemoteProtocol.FpsPreference(rawValue: raw) else {
            return .auto
        }
        return pref
    }

    static func saveFpsPreference(_ pref: RemoteProtocol.FpsPreference, for route: NetworkRoute) {
        UserDefaults.standard.set(pref.rawValue, forKey: fpsKey(for: route))
    }

    static func loadAudioPreference(for route: NetworkRoute) -> RemoteProtocol.AudioPreference {
        guard let raw = UserDefaults.standard.string(forKey: audioKey(for: route)),
              let pref = RemoteProtocol.AudioPreference(rawValue: raw) else {
            return .auto
        }
        return pref
    }

    static func saveAudioPreference(_ pref: RemoteProtocol.AudioPreference, for route: NetworkRoute) {
        UserDefaults.standard.set(pref.rawValue, forKey: audioKey(for: route))
    }

    static func loadSnapshot(for route: NetworkRoute) -> RoutePreferenceSnapshot {
        RoutePreferenceSnapshot(
            quality: loadQualityPreference(for: route).rawValue,
            fps: loadFpsPreference(for: route).rawValue,
            audio: loadAudioPreference(for: route).rawValue
        )
    }
}
