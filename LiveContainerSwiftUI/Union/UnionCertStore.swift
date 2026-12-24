//
//  UnionCertStore.swift
//  Union
//
//  Stores imported signing certificates (.p12 + provisioning profile) so apps
//  can be signed and installed with a paid/developer certificate instead of (or
//  as well as) the Apple Account signer — the "Feather-style" path. Several can
//  be stored at once; one is chosen as the active signer.
//

import Foundation
import Security

/// Metadata for one imported certificate. The .p12 and .mobileprovision bytes
/// live in files next to it; the .p12 password lives in the keychain.
struct UnionImportedCert: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var teamID: String?
    var expiresAt: Date?
    var addedAt: Date = Date()

    var isExpired: Bool { expiresAt.map { $0 < Date() } ?? false }
}

final class UnionCertStore: ObservableObject {
    static let shared = UnionCertStore()

    @Published private(set) var certs: [UnionImportedCert]
    /// nil → sign with the Apple Account (the default). Otherwise the imported
    /// certificate to sign Home Screen installs with.
    @Published var activeCertID: UUID? {
        didSet { UserDefaults.standard.set(activeCertID?.uuidString, forKey: Self.activeKey) }
    }

    private static let listKey = "UnionImportedCerts"
    private static let activeKey = "UnionActiveCertID"

    static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Union/Certs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.listKey),
           let list = try? JSONDecoder().decode([UnionImportedCert].self, from: data) {
            certs = list
        } else {
            certs = []
        }
        if let s = UserDefaults.standard.string(forKey: Self.activeKey) {
            let id = UUID(uuidString: s)
            // only keep it active if the cert still exists
            activeCertID = certs.contains { $0.id == id } ? id : nil
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(certs) {
            UserDefaults.standard.set(data, forKey: Self.listKey)
        }
    }

    func p12URL(_ id: UUID) -> URL { Self.dir.appendingPathComponent("\(id.uuidString).p12") }
    func provisionURL(_ id: UUID) -> URL { Self.dir.appendingPathComponent("\(id.uuidString).mobileprovision") }

    var active: UnionImportedCert? { activeCertID.flatMap { id in certs.first { $0.id == id } } }

    /// Validate and store a certificate. Throws with a readable message if the
    /// .p12 can't be opened with the given password.
    @discardableResult
    func add(name: String, p12: Data, password: String, provision: Data) throws -> UnionImportedCert {
        let wrapper: LCCertWrapper
        do {
            wrapper = try LCCertWrapper.certificate(withPKCS12Data: p12, password: password)
        } catch {
            throw NSError(domain: "Union", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Couldn't read the certificate (.p12). Wrong password? (\(error.localizedDescription))"])
        }
        let label = name.trimmingCharacters(in: .whitespaces)
        let cert = UnionImportedCert(name: label.isEmpty ? (wrapper.organizationalUnit ?? "Certificate") : label,
                                     teamID: wrapper.organizationalUnit,
                                     expiresAt: wrapper.notValidAfter)
        try p12.write(to: p12URL(cert.id))
        try provision.write(to: provisionURL(cert.id))
        setPassword(password, for: cert.id)
        certs.append(cert)
        persist()
        return cert
    }

    func remove(_ cert: UnionImportedCert) {
        try? FileManager.default.removeItem(at: p12URL(cert.id))
        try? FileManager.default.removeItem(at: provisionURL(cert.id))
        deletePassword(for: cert.id)
        certs.removeAll { $0.id == cert.id }
        if activeCertID == cert.id { activeCertID = nil }
        persist()
    }

    /// Everything needed to sign with a cert: its files + password.
    func material(for id: UUID) -> (p12: Data, password: String, provision: Data)? {
        guard let p12 = try? Data(contentsOf: p12URL(id)),
              let provision = try? Data(contentsOf: provisionURL(id)) else { return nil }
        return (p12, password(for: id) ?? "", provision)
    }

    // MARK: - Password keychain storage

    private func pwAccount(_ id: UUID) -> String { "xyz.litnis.union.cert.\(id.uuidString)" }

    private func setPassword(_ pw: String, for id: UUID) {
        let account = pwAccount(id)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(pw.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    func password(for id: UUID) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrAccount as String: pwAccount(id),
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func deletePassword(for id: UUID) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrAccount as String: pwAccount(id)] as CFDictionary)
    }
}
