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

/// How healthy a stored certificate is right now. Union uses this to warn before
/// a certificate dies and to automatically fall back to another certificate you
/// own, so apps keep working. It never tries to keep an *invalid* certificate
/// alive — it only reads a certificate's real state and prefers a valid one.
enum UnionCertHealth: Equatable {
    case valid(daysLeft: Int)
    case expiringSoon(daysLeft: Int)
    case expired
    case unreadable     // the .p12 won't open (wrong stored password / corrupt), or its chain is bad
    case missingFiles   // the .p12 / profile isn't on disk

    /// Can this certificate sign an install today?
    var isUsable: Bool {
        switch self { case .valid, .expiringSoon: return true; default: return false }
    }
    var daysLeft: Int? {
        switch self { case .valid(let d), .expiringSoon(let d): return d; default: return nil }
    }
    var label: String {
        switch self {
        case .valid(let d): return "Valid · \(d) day\(d == 1 ? "" : "s") left"
        case .expiringSoon(let d): return "Expiring soon · \(d) day\(d == 1 ? "" : "s") left"
        case .expired: return "Expired"
        case .unreadable: return "Can’t be read"
        case .missingFiles: return "Files missing"
        }
    }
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

    /// Restore a certificate from a backup: writes its files + password and lists
    /// it. If the same certificate (name + team + expiry) is already present, its
    /// files are refreshed in place instead of adding a duplicate.
    @discardableResult
    func restore(name: String, teamID: String?, expiresAt: Date?, p12: Data, password: String, provision: Data) -> UnionImportedCert {
        if let existing = certs.first(where: { $0.name == name && $0.teamID == teamID && $0.expiresAt == expiresAt }) {
            try? p12.write(to: p12URL(existing.id))
            try? provision.write(to: provisionURL(existing.id))
            setPassword(password, for: existing.id)
            return existing
        }
        let cert = UnionImportedCert(name: name, teamID: teamID, expiresAt: expiresAt)
        try? p12.write(to: p12URL(cert.id))
        try? provision.write(to: provisionURL(cert.id))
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

    // MARK: - Health & automatic fallback

    /// The certificate's real state right now. Reads the certificate itself (not
    /// just the cached date) and checks it opens and its chain is sound. This is
    /// detection only — it changes nothing and keeps nothing alive.
    func health(for cert: UnionImportedCert, soonDays: Int = 7) -> UnionCertHealth {
        guard FileManager.default.fileExists(atPath: p12URL(cert.id).path),
              FileManager.default.fileExists(atPath: provisionURL(cert.id).path) else { return .missingFiles }
        guard let material = material(for: cert.id),
              let wrapper = try? LCCertWrapper.certificate(withPKCS12Data: material.p12, password: material.password) else {
            // Can't open the key → can't sign with it. If we already knew it was
            // past its date, say so; otherwise it's unreadable.
            if let exp = cert.expiresAt, exp < Date() { return .expired }
            return .unreadable
        }
        let expiry = wrapper.notValidAfter      // the certificate's own date, not the cached one
        if expiry < Date() { return .expired }
        // checkValidity verifies the certificate chain. It is NOT a live OCSP
        // revocation query — Union never blocks or spoofs Apple's OCSP. A thrown
        // error here means the chain no longer validates, so the cert is unusable.
        let chainOK = (try? wrapper.checkValidity()) != nil
        if !chainOK { return .unreadable }
        let days = max(0, Int((expiry.timeIntervalSinceNow / 86400).rounded(.up)))
        return days <= soonDays ? .expiringSoon(daysLeft: days) : .valid(daysLeft: days)
    }

    /// The best currently-usable certificate you own (most days left first),
    /// optionally skipping one. Used to fall back automatically when the chosen
    /// signer has died. Returns nil if none of your imported certs are usable
    /// (the caller can then fall back to the Apple Account).
    func bestValidSigner(excluding excludedID: UUID? = nil) -> UnionImportedCert? {
        certs.filter { $0.id != excludedID && health(for: $0).isUsable }
             .max { (health(for: $0).daysLeft ?? 0) < (health(for: $1).daysLeft ?? 0) }
    }

    /// The signer to actually use for an install, given the user's chosen cert.
    /// If their choice is dead, prefer another valid cert they own; the result's
    /// `switched` says a fallback happened (and to what), so callers can log it.
    func effectiveSigner() -> (cert: UnionImportedCert?, switched: (from: String, to: String)?) {
        guard let chosen = active else { return (nil, nil) }   // Apple Account
        if health(for: chosen).isUsable { return (chosen, nil) }
        if let alt = bestValidSigner(excluding: chosen.id) {
            return (alt, (from: chosen.name, to: alt.name))
        }
        return (nil, (from: chosen.name, to: "Apple Account"))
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
