//
//  UnionImportedCertsView.swift
//  Union
//
//  UI for the Feather-style imported certificates: a signer picker (Apple
//  Account vs. an imported certificate) and import/list/delete, shown inside
//  the Certificates screen.
//

import SwiftUI
import UniformTypeIdentifiers

/// Dropped into the Certificates Form. Lets you pick which certificate signs new
/// Home Screen installs, and import/remove certificates.
struct UnionImportedCertsSection: View {
    @ObservedObject private var store = UnionCertStore.shared
    @State private var showImport = false

    var body: some View {
        Section {
            Picker("Sign apps with", selection: Binding(
                get: { store.activeCertID },
                set: { store.activeCertID = $0 })) {
                Text("Apple Account").tag(UUID?.none)
                ForEach(store.certs) { cert in
                    Text(cert.name).tag(UUID?.some(cert.id))
                }
            }
        } header: {
            Text("Signer")
        } footer: {
            if let active = store.active {
                Text("New Home Screen installs are signed with “\(active.name)”.")
            } else {
                Text("New Home Screen installs are signed with your Apple Account.")
            }
        }

        Section {
            if store.certs.isEmpty {
                Text("No imported certificates.").foregroundColor(.secondary)
            } else {
                ForEach(store.certs) { cert in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(cert.name).font(.headline)
                        if let team = cert.teamID, !team.isEmpty {
                            Text("Team \(team)").font(.caption).foregroundColor(.secondary)
                        }
                        if let exp = cert.expiresAt {
                            Text((cert.isExpired ? "Expired " : "Expires ") + exp.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption)
                                .foregroundColor(cert.isExpired ? .red : .secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .swipeActions {
                        Button("Delete", role: .destructive) { store.remove(cert) }
                    }
                }
            }
            Button { showImport = true } label: {
                Label("Import Certificate…", systemImage: "plus.circle")
            }
        } header: {
            Text("Imported Certificates")
        } footer: {
            Text("Import a signing certificate (.p12) and its provisioning profile (.mobileprovision) — for example a paid developer certificate — to sign apps without an Apple Account. Apps keep their real bundle ID and last as long as the certificate. You can store several and switch above.")
        }
        .sheet(isPresented: $showImport) { UnionImportCertSheet() }
    }
}

/// Modal form to import a .p12 + .mobileprovision pair.
struct UnionImportCertSheet: View {
    @Environment(\.dismiss) private var dismiss

    private enum PickKind { case p12, provision }

    @State private var name = ""
    @State private var password = ""
    @State private var p12URL: URL?
    @State private var provisionURL: URL?
    @State private var picking: PickKind?
    @State private var error: String?
    @State private var working = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Name (optional)", text: $name)
                        .autocorrectionDisabled()
                }
                Section {
                    Button { picking = .p12 } label: {
                        row("Certificate (.p12)", value: p12URL?.lastPathComponent)
                    }
                    SecureField("Certificate password", text: $password)
                    Button { picking = .provision } label: {
                        row("Profile (.mobileprovision)", value: provisionURL?.lastPathComponent)
                    }
                } footer: {
                    Text("The .p12 holds the signing certificate and its private key; the .mobileprovision authorises this device. Both come from the same Apple developer account.")
                }
                if let error {
                    Section { Text(error).foregroundColor(.red).font(.callout) }
                }
            }
            .navigationTitle("Import Certificate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { importCert() }
                        .disabled(p12URL == nil || provisionURL == nil || working)
                }
            }
            .fileImporter(isPresented: Binding(get: { picking != nil }, set: { if !$0 { picking = nil } }),
                          allowedContentTypes: allowedTypes,
                          allowsMultipleSelection: false) { result in
                handlePick(result)
            }
        }
    }

    private var allowedTypes: [UTType] {
        if picking == .provision {
            return [UTType(filenameExtension: "mobileprovision") ?? .data]
        }
        return [.pkcs12, UTType(filenameExtension: "p12") ?? .data]
    }

    private func row(_ title: String, value: String?) -> some View {
        HStack {
            Text(title).foregroundColor(.primary)
            Spacer()
            Text(value ?? "Choose").foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private func handlePick(_ result: Result<[URL], Error>) {
        let kind = picking
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            if kind == .provision { provisionURL = url } else { p12URL = url }
        case .failure(let e):
            error = e.localizedDescription
        }
    }

    private func importCert() {
        guard let p12URL, let provisionURL else { return }
        working = true
        error = nil
        do {
            let p12Data = try readScoped(p12URL)
            let provData = try readScoped(provisionURL)
            try UnionCertStore.shared.add(name: name, p12: p12Data, password: password, provision: provData)
            working = false
            dismiss()
        } catch {
            self.error = error.localizedDescription
            working = false
        }
    }

    private func readScoped(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }
}
