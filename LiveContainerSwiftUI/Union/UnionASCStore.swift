//
//  UnionASCStore.swift
//  Union
//
//  Stores an App Store Connect API key (issuer ID, key ID, and the .p8 private
//  key) so Union can talk to App Store Connect / TestFlight. The .p8 lives in
//  the keychain; the two IDs are plain settings.
//

import Foundation
import Security

struct UnionASCKey: Equatable {
    var issuerID: String
    var keyID: String
}

enum UnionASCStore {
    private static let issuerKey = "UnionASCIssuerID"
    private static let keyIDKey = "UnionASCKeyID"
    private static let service = "xyz.litnis.union.asc.p8"
    private static let account = "p8"

    static var current: UnionASCKey? {
        let issuer = (UserDefaults.standard.string(forKey: issuerKey) ?? "").trimmingCharacters(in: .whitespaces)
        let keyID = (UserDefaults.standard.string(forKey: keyIDKey) ?? "").trimmingCharacters(in: .whitespaces)
        guard !issuer.isEmpty, !keyID.isEmpty, p8() != nil else { return nil }
        return UnionASCKey(issuerID: issuer, keyID: keyID)
    }

    static func save(issuerID: String, keyID: String, p8: String) {
        UserDefaults.standard.set(issuerID.trimmingCharacters(in: .whitespaces), forKey: issuerKey)
        UserDefaults.standard.set(keyID.trimmingCharacters(in: .whitespaces), forKey: keyIDKey)
        savePEM(p8)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: issuerKey)
        UserDefaults.standard.removeObject(forKey: keyIDKey)
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
    }

    static func p8() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func savePEM(_ pem: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
        SecItemAdd([kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecValueData as String: Data(pem.utf8),
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary, nil)
    }
}
