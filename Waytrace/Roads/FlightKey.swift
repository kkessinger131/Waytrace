import Foundation
import Security

/// The FlightAware AeroAPI key, kept in this iPhone's Keychain: it isn't in backups, exports,
/// logs or the settings file. Readable while the phone is locked (after its first unlock), so
/// the daily road map can look a flight up in the background.
enum FlightKey {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "waytrace.flightaware",
        kSecAttrAccount: "aeroapi",
    ]

    static func load() -> String {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return "" }
        return String(decoding: d, as: UTF8.self)
    }

    /// Saves the key (an empty one removes it). False if the Keychain refused.
    static func save(_ key: String) -> Bool {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let removed = SecItemDelete(query as CFDictionary)
        guard removed == errSecSuccess || removed == errSecItemNotFound else { return false }
        if k.isEmpty { return true }
        var q = query
        q[kSecValueData] = Data(k.utf8)
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
