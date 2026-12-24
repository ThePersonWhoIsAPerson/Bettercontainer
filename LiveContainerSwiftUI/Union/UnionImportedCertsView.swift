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

    @State private var name = ""
    @State private var password = ""
    @State private var p12URL: URL?
    @State private var provisionURL: URL?
    @State private var pickingP12 = false
    @State private var pickingProvision = false
    @State private var error: String?
    @State private var working = false

    // Allow everything in the Files picker and validate ourselves, so a .p12 or
    // .mobileprovision is never greyed out because iOS didn't match its UTType.
    private var p12Types: [UTType] { [.pkcs12, UTType(filenameExtension: "p12") ?? .data, .data, .item] }
    private var provisionTypes: [UTType] { [UTType(filenameExtension: "mobileprovision") ?? .data, .data, .item] }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Name (optional)", text: $name)
                        .autocorrectionDisabled()
                }
                Section {
                    Button { pickingP12 = true } label: {
                        row("Certificate (.p12)", value: p12URL?.lastPathComponent)
                    }
                    SecureField("Certificate password", text: $password)
                    Button { pickingProvision = true } label: {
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
                    if working {
                        ProgressView()
                    } else {
                        Button("Import") { importCert() }
                            .disabled(p12URL == nil || provisionURL == nil)
                    }
                }
            }
            // Two separate importers with their own static types — a single
            // importer with dynamic allowedContentTypes presents with the wrong
            // types and greys out the file you're trying to pick.
            .fileImporter(isPresented: $pickingP12, allowedContentTypes: p12Types, allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first { p12URL = url }
                else if case .failure(let e) = result { error = e.localizedDescription }
            }
            .fileImporter(isPresented: $pickingProvision, allowedContentTypes: provisionTypes, allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first { provisionURL = url }
                else if case .failure(let e) = result { error = e.localizedDescription }
            }
        }
    }

    private func row(_ title: String, value: String?) -> some View {
        HStack {
            Text(title).foregroundColor(.primary)
            Spacer()
            Text(value ?? "Choose").foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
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
