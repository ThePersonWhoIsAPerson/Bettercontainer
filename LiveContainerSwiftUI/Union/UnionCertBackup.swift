//
//  UnionCertBackup.swift
//  Union
//
//  Resilience for imported signing certificates, built entirely from things you
//  own and control — no interference with Apple's infrastructure:
//
//   • Certificate health: read each certificate's real state (valid / expiring /
//     expired / unreadable) so Union can warn you before one dies.
//   • Automatic fallback: if the chosen signer has died, Union signs with another
//     valid certificate you own (handled in UnionCertStore/UnionHomeScreen). It
//     never keeps an invalid certificate working — it swaps in a valid one.
//   • Backup & restore: save your imported certificates (and optionally the app
//     list) to one passphrase-encrypted file you can keep and restore after
//     reinstalling Union or moving device.
//   • Local app backups: Union already keeps the original of each installed app
//     on this iPhone (Originals/), so it can re-sign and restore them without
//     re-downloading. This surfaces and drives that.
//
//  Union does NOT block, redirect or spoof Apple's OCSP / revocation checks, and
//  does not try to make a revoked certificate keep working. Resilience here comes
//  from detecting an invalid certificate and recovering with a valid one.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import Security

enum UnionCertBackup {
    static let formatVersion = 1

    struct Blob: Codable {
        var version: Int
        var createdAt: Date
        var certs: [CertEntry]
        var apps: [UnionHomeScreenApp]
    }
    struct CertEntry: Codable {
        var name: String
        var teamID: String?
        var expiresAt: Date?
        var p12: Data
        var password: String
        var provision: Data
    }

    enum BackupError: LocalizedError {
        case noCerts, badPassphrase, badFormat
        var errorDescription: String? {
            switch self {
            case .noCerts:      return "There are no imported certificates to back up."
            case .badPassphrase: return "Wrong passphrase, or the backup is corrupt."
            case .badFormat:    return "This file isn’t a Union backup."
            }
        }
    }

    // MARK: - Build the backup contents

    @MainActor
    static func makeBlob(includeApps: Bool) throws -> Blob {
        let store = UnionCertStore.shared
        var entries: [CertEntry] = []
        for cert in store.certs {
            guard let m = store.material(for: cert.id) else { continue }
            entries.append(CertEntry(name: cert.name, teamID: cert.teamID, expiresAt: cert.expiresAt,
                                     p12: m.p12, password: m.password, provision: m.provision))
        }
        guard !entries.isEmpty else { throw BackupError.noCerts }
        return Blob(version: formatVersion, createdAt: Date(), certs: entries,
                    apps: includeApps ? UnionHomeScreen.shared.apps : [])
    }

    // MARK: - Encryption
    //
    // File layout:  magic "UCB1" (4 bytes) | salt (16) | AES-GCM combined box.
    // The key is derived from the passphrase and the random salt, so the same
    // passphrase makes a different ciphertext every time and a short passphrase
    // isn't used as the raw key.

    private static let magic = Data("UCB1".utf8)
    private static let saltLength = 16

    private static func key(_ passphrase: String, salt: Data) -> SymmetricKey {
        var material = salt
        material.append(Data(passphrase.utf8))
        var digest = Data(SHA256.hash(data: material))
        for _ in 0..<10_000 {               // light stretch; this is a local file, not a server secret
            var next = salt
            next.append(digest)
            digest = Data(SHA256.hash(data: next))
        }
        return SymmetricKey(data: digest)
    }

    private static func randomSalt() -> Data {
        var salt = Data(count: saltLength)
        let ok = salt.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return SecRandomCopyBytes(kSecRandomDefault, saltLength, base) == errSecSuccess
        }
        // Extremely unlikely to fail; fall back to UUID bytes so export still works.
        if !ok { salt = Data((0..<saltLength).map { _ in UInt8.random(in: 0...255) }) }
        return salt
    }

    @MainActor
    static func export(passphrase: String, includeApps: Bool) throws -> URL {
        let blob = try makeBlob(includeApps: includeApps)
        let plain = try JSONEncoder().encode(blob)
        let salt = randomSalt()
        let sealed = try AES.GCM.seal(plain, using: key(passphrase, salt: salt))
        guard let combined = sealed.combined else { throw BackupError.badFormat }
        var out = magic
        out.append(salt)
        out.append(combined)
        let stamp = DateFormatter.unionBackupStamp.string(from: Date())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Union-\(stamp).unionbackup")
        try? FileManager.default.removeItem(at: url)
        try out.write(to: url)
        return url
    }

    @discardableResult
    @MainActor
    static func restore(from url: URL, passphrase: String) throws -> (certs: Int, apps: Int) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let raw = try Data(contentsOf: url)
        guard raw.count > magic.count + saltLength, raw.prefix(magic.count) == magic else { throw BackupError.badFormat }
        let salt = raw.subdata(in: magic.count..<(magic.count + saltLength))
        let boxData = raw.subdata(in: (magic.count + saltLength)..<raw.count)
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(combined: boxData)
            plain = try AES.GCM.open(box, using: key(passphrase, salt: salt))
        } catch {
            throw BackupError.badPassphrase
        }
        guard let blob = try? JSONDecoder().decode(Blob.self, from: plain) else { throw BackupError.badPassphrase }
        for e in blob.certs {
            UnionCertStore.shared.restore(name: e.name, teamID: e.teamID, expiresAt: e.expiresAt,
                                          p12: e.p12, password: e.password, provision: e.provision)
        }
        let appCount = blob.apps.isEmpty ? 0 : UnionHomeScreen.shared.restore(apps: blob.apps)
        return (blob.certs.count, appCount)
    }
}

private extension DateFormatter {
    static let unionBackupStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}

// MARK: - UI

/// Health list, automatic-fallback note, one-tap re-sign, and encrypted backup /
/// restore. Dropped into the Certificates Form under the imported-certs section.
struct UnionCertBackupSection: View {
    @ObservedObject private var store = UnionCertStore.shared
    @ObservedObject private var home = UnionHomeScreen.shared

    fileprivate enum Mode: Int, Identifiable { case export, restore; var id: Int { rawValue } }
    @State private var mode: Mode?
    @State private var pickingFile = false
    @State private var pendingImportURL: URL?
    @State private var includeApps = true
    @State private var message: String?
    @State private var resigning = false

    private var backupTypes: [UTType] {
        [UTType(filenameExtension: "unionbackup") ?? .data, .data, .item]
    }

    var body: some View {
        Section {
            if store.certs.isEmpty {
                Text("No imported certificates to check.").foregroundColor(.secondary)
            } else {
                ForEach(store.certs) { cert in
                    let h = store.health(for: cert)
                    HStack(spacing: 8) {
                        Circle().fill(color(for: h)).frame(width: 9, height: 9)
                        Text(cert.name)
                        Spacer()
                        Text(h.label).font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("Certificate Health")
        } footer: {
            if store.active != nil {
                Text("If the chosen signer stops working, Union automatically signs new installs with another valid certificate you own (or your Apple Account), so your apps keep installing. Union never keeps a dead or revoked certificate alive — it uses a valid one instead.")
            } else {
                Text("Union reads each certificate's real state. It never blocks or spoofs Apple's revocation checks.")
            }
        }

        Section {
            Button {
                resigning = true
                message = nil
                Task {
                    await home.refreshAll()
                    resigning = false
                    message = home.lastError ?? "Re-signed your installed apps with the active signer."
                }
            } label: {
                HStack {
                    Label("Re-sign all installed apps now", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if resigning { ProgressView() }
                }
            }
            .disabled(resigning || home.apps.isEmpty)
        } footer: {
            Text("Signs every Home Screen app again from its kept copy using the current signer. Union keeps the original of \(home.localBackupCount) of \(home.apps.count) installed app\(home.apps.count == 1 ? "" : "s") on this iPhone, so it can restore them without re-downloading.")
        }
        // Share sheet lives on its own section so it doesn't collide with the
        // passphrase sheet attached to the Backup & Restore section below.
        .sheet(item: Binding(get: { exportShareURL.map(UnionShareItem.init) }, set: { exportShareURL = $0?.url })) { item in
            UnionShareSheet(items: [item.url])
        }

        Section {
            Button {
                message = nil
                mode = .export
            } label: {
                Label("Back up certificates…", systemImage: "square.and.arrow.up")
            }
            .disabled(store.certs.isEmpty)

            Button {
                message = nil
                pickingFile = true
            } label: {
                Label("Restore from a backup…", systemImage: "square.and.arrow.down")
            }

            if let message {
                Text(message).font(.caption).foregroundColor(.secondary)
            }
        } header: {
            Text("Backup & Restore")
        } footer: {
            Text("Saves your imported certificates" + (includeApps ? " and the app list" : "") + " to one passphrase-encrypted file you can keep in Files or iCloud and restore after reinstalling Union or moving to a new device. Keep the passphrase safe — it can't be recovered. The original app downloads stay on this iPhone and aren't part of this file.")
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: backupTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { pendingImportURL = url; mode = .restore }
            case .failure(let e):
                message = e.localizedDescription
            }
        }
        .sheet(item: $mode) { mode in
            UnionBackupPassphraseSheet(mode: mode, includeApps: $includeApps) { result in
                switch result {
                case .export(let passphrase):
                    do {
                        let url = try UnionCertBackup.export(passphrase: passphrase, includeApps: includeApps)
                        exportShareURL = url
                        message = nil
                    } catch { message = error.localizedDescription }
                case .restore(let passphrase):
                    guard let url = pendingImportURL else { return }
                    do {
                        let r = try UnionCertBackup.restore(from: url, passphrase: passphrase)
                        message = "Restored \(r.certs) certificate\(r.certs == 1 ? "" : "s")" +
                            (r.apps > 0 ? " and \(r.apps) app\(r.apps == 1 ? "" : "s")." : ".")
                    } catch { message = error.localizedDescription }
                    pendingImportURL = nil
                }
            }
        }
    }

    @State private var exportShareURL: URL?

    private func color(for h: UnionCertHealth) -> Color {
        switch h {
        case .valid:        return .green
        case .expiringSoon: return .orange
        default:            return .red
        }
    }
}

/// A small modal that collects the passphrase for an export (with confirmation)
/// or a restore. Kept as a sheet rather than an alert so it works regardless of
/// iOS version.
private struct UnionBackupPassphraseSheet: View {
    enum Result { case export(String), restore(String) }

    let mode: UnionCertBackupSection.Mode   // reuse the parent's identifiable mode
    @Binding var includeApps: Bool
    let onSubmit: (Result) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirm = ""
    @State private var error: String?

    private var isExport: Bool { mode == .export }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    SecureField("Passphrase", text: $passphrase)
                    if isExport {
                        SecureField("Confirm passphrase", text: $confirm)
                    }
                } footer: {
                    Text(isExport
                         ? "Choose a passphrase to encrypt the backup. You'll need exactly this passphrase to restore it — it can't be recovered."
                         : "Enter the passphrase this backup was made with.")
                }
                if isExport {
                    Section { Toggle("Include the app list", isOn: $includeApps) }
                }
                if let error {
                    Section { Text(error).foregroundColor(.red).font(.callout) }
                }
            }
            .navigationTitle(isExport ? "Back Up" : "Restore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isExport ? "Back Up" : "Restore") { submit() }
                        .disabled(passphrase.isEmpty)
                }
            }
        }
    }

    private func submit() {
        guard !passphrase.isEmpty else { error = "Choose a passphrase."; return }
        if isExport {
            guard passphrase == confirm else { error = "The passphrases don't match."; return }
            onSubmit(.export(passphrase))
        } else {
            onSubmit(.restore(passphrase))
        }
        dismiss()
    }
}
