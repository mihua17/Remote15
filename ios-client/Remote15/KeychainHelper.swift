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

enum ConnectionPreferences {
    private static let hostKey = "remote15.host"
    private static let portKey = "remote15.port"
    private static let qualityPrefKey = "remote15.qualityPref"
    private static let audioPrefKey = "remote15.audioPref"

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

    static func loadQualityPreference() -> RemoteProtocol.QualityPreference {
        guard let raw = UserDefaults.standard.string(forKey: qualityPrefKey),
              let pref = RemoteProtocol.QualityPreference(rawValue: raw) else {
            return .auto
        }
        return pref
    }

    static func saveQualityPreference(_ pref: RemoteProtocol.QualityPreference) {
        UserDefaults.standard.set(pref.rawValue, forKey: qualityPrefKey)
    }

    static func loadAudioPreference() -> RemoteProtocol.AudioPreference {
        guard let raw = UserDefaults.standard.string(forKey: audioPrefKey),
              let pref = RemoteProtocol.AudioPreference(rawValue: raw) else {
            return .auto
        }
        return pref
    }

    static func saveAudioPreference(_ pref: RemoteProtocol.AudioPreference) {
        UserDefaults.standard.set(pref.rawValue, forKey: audioPrefKey)
    }
}
