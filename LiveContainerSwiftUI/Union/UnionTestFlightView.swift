//
//  UnionTestFlightView.swift
//  Union
//
//  TestFlight from Union: set up an App Store Connect API key, then manage a
//  build's testers, groups and beta-review submission. Apple has no on-device
//  way to upload the binary itself, so Union signs and exports a distribution
//  IPA that you upload once with Transporter (Mac); everything else is here.
//

import SwiftUI
import UniformTypeIdentifiers

struct UnionTestFlightView: View {
    @State private var hasKey = UnionASCStore.current != nil

    var body: some View {
        Form {
            if hasKey {
                UnionTestFlightManageView(onRemoveKey: { hasKey = false })
            } else {
                UnionASCKeySetup(onSaved: { hasKey = true })
            }

            UnionExportIPASection()

            Section {
                Text("Uploading a build to TestFlight has to be done once with Transporter or Xcode on a Mac — Apple gives no way to upload the binary from an iPhone. Use “Export Signed IPA” below, send the file to a Mac, and drop it into Transporter. After it finishes processing, manage its testers and submit it for beta review right here.")
                    .font(.footnote).foregroundColor(.secondary)
            } header: {
                Text("How uploading works")
            }
        }
        .navigationTitle("TestFlight")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - API key setup

private struct UnionASCKeySetup: View {
    var onSaved: () -> Void
    @State private var issuerID = ""
    @State private var keyID = ""
    @State private var p8: String?
    @State private var p8Name: String?
    @State private var picking = false
    @State private var error: String?
    @State private var verifying = false

    var body: some View {
        Section {
            TextField("Issuer ID", text: $issuerID)
                .autocapitalization(.none).disableAutocorrection(true)
            TextField("Key ID", text: $keyID)
                .autocapitalization(.none).disableAutocorrection(true)
            Button { picking = true } label: {
                HStack {
                    Text("API Key (.p8)")
                    Spacer()
                    Text(p8Name ?? "Choose").foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Button {
                save()
            } label: {
                HStack { Text("Save & Verify"); if verifying { Spacer(); ProgressView() } }
            }
            .disabled(issuerID.isEmpty || keyID.isEmpty || p8 == nil || verifying)
            if let error { Text(error).foregroundColor(.orange).font(.callout) }
        } header: {
            Text("App Store Connect API Key")
        } footer: {
            Text("Create a key in App Store Connect → Users and Access → Integrations → App Store Connect API (Admin or App Manager role). You need the Issuer ID, the Key ID, and the .p8 file it downloads once. Everything is kept in this iPhone's keychain.")
        }
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: [UTType(filenameExtension: "p8") ?? .data, .data],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
                    p8 = text; p8Name = url.lastPathComponent
                } else {
                    error = "That file couldn't be read as a .p8 key."
                }
            }
        }
    }

    private func save() {
        guard let p8 else { return }
        UnionASCStore.save(issuerID: issuerID, keyID: keyID, p8: p8)
        verifying = true
        error = nil
        Task {
            do {
                try await UnionASC.verify()
                verifying = false
                onSaved()
            } catch {
                verifying = false
                self.error = error.localizedDescription
                UnionASCStore.clear()
            }
        }
    }
}

// MARK: - Manage a build / testers

private struct UnionTestFlightManageView: View {
    var onRemoveKey: () -> Void

    @State private var apps: [[String: Any]] = []
    @State private var selectedApp: String?
    @State private var builds: [[String: Any]] = []
    @State private var groups: [[String: Any]] = []
    @State private var testers: [[String: Any]] = []
    @State private var loading = false
    @State private var error: String?
    @State private var info: String?
    @State private var showAddTester = false

    private func attr(_ d: [String: Any], _ k: String) -> String {
        ((d["attributes"] as? [String: Any])?[k] as? String) ?? ""
    }
    private var appName: (String) -> String {
        { id in apps.first { ($0["id"] as? String) == id }.map { attr($0, "name") } ?? "App" }
    }

    var body: some View {
        Section {
            if apps.isEmpty {
                Text(loading ? "Loading…" : "No apps on this account.").foregroundColor(.secondary)
            } else {
                Picker("App", selection: Binding(get: { selectedApp }, set: { selectedApp = $0; Task { await loadApp() } })) {
                    Text("Choose").tag(String?.none)
                    ForEach(apps.indices, id: \.self) { i in
                        Text(attr(apps[i], "name")).tag(apps[i]["id"] as? String)
                    }
                }
            }
            if let error { Text(error).foregroundColor(.orange).font(.callout) }
            if let info { Text(info).foregroundColor(.green).font(.callout) }
        } header: {
            Text("App")
        }

        if selectedApp != nil {
            Section {
                if builds.isEmpty {
                    Text(loading ? "Loading…" : "No builds yet. Upload one with Transporter.").foregroundColor(.secondary)
                } else {
                    ForEach(builds.indices, id: \.self) { i in
                        buildRow(builds[i])
                    }
                }
            } header: {
                Text("Builds")
            }

            Section {
                if testers.isEmpty {
                    Text(loading ? "Loading…" : "No testers yet.").foregroundColor(.secondary)
                } else {
                    ForEach(testers.indices, id: \.self) { i in
                        let t = testers[i]
                        VStack(alignment: .leading, spacing: 2) {
                            Text([attr(t, "firstName"), attr(t, "lastName")].joined(separator: " ").trimmingCharacters(in: .whitespaces))
                                .font(.subheadline)
                            Text(attr(t, "email")).font(.caption).foregroundColor(.secondary)
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) {
                                if let id = t["id"] as? String { run("Removed tester") { try await UnionASC.removeTester(testerID: id) } }
                            }
                        }
                    }
                }
                Button { showAddTester = true } label: { Label("Add Tester", systemImage: "person.badge.plus") }
                    .disabled(groups.isEmpty)
            } header: {
                Text("Testers")
            } footer: {
                if groups.isEmpty {
                    Text("Create a beta group in App Store Connect first, then testers can be added here.")
                }
            }
        }

        Section {
            Button(role: .destructive) { UnionASCStore.clear(); onRemoveKey() } label: {
                Text("Remove API Key")
            }
        }
        .task { await loadApps() }
        .sheet(isPresented: $showAddTester) {
            UnionAddTesterSheet(groups: groups, attr: attr) { email, first, last, groupID in
                run("Invited \(email)") { try await UnionASC.addTester(email: email, firstName: first, lastName: last, groupID: groupID) }
            }
        }
    }

    private func buildRow(_ b: [String: Any]) -> some View {
        let id = b["id"] as? String ?? ""
        let version = attr(b, "version")
        let state = attr(b, "processingState")
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Build \(version)").font(.subheadline.weight(.medium))
                Spacer()
                Text(state).font(.caption).foregroundColor(state == "VALID" ? .green : .secondary)
            }
            HStack {
                Menu("Add to Group") {
                    ForEach(groups.indices, id: \.self) { i in
                        let g = groups[i]
                        Button(attr(g, "name")) {
                            if let gid = g["id"] as? String { run("Added build \(version) to group") { try await UnionASC.assignBuild(buildID: id, toGroup: gid) } }
                        }
                    }
                }
                .disabled(groups.isEmpty)
                Spacer()
                Button("Submit for Review") {
                    run("Submitted build \(version) for beta review") { try await UnionASC.submitForBetaReview(buildID: id) }
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }

    private func loadApps() async {
        loading = true; defer { loading = false }
        do { apps = try await UnionASC.apps(); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func loadApp() async {
        guard let app = selectedApp else { return }
        loading = true; defer { loading = false }
        do {
            async let b = UnionASC.builds(appID: app)
            async let g = UnionASC.betaGroups(appID: app)
            async let t = UnionASC.testers(appID: app)
            builds = try await b; groups = try await g; testers = try await t
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func run(_ success: String, _ work: @escaping () async throws -> Void) {
        error = nil; info = nil
        Task {
            do {
                try await work()
                info = success
                await loadApp()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct UnionAddTesterSheet: View {
    let groups: [[String: Any]]
    let attr: ([String: Any], String) -> String
    let onAdd: (_ email: String, _ first: String, _ last: String, _ groupID: String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var first = ""
    @State private var last = ""
    @State private var groupID: String?

    var body: some View {
        NavigationView {
            Form {
                TextField("Email", text: $email).keyboardType(.emailAddress).autocapitalization(.none).disableAutocorrection(true)
                TextField("First name", text: $first)
                TextField("Last name", text: $last)
                Picker("Group", selection: $groupID) {
                    Text("Choose").tag(String?.none)
                    ForEach(groups.indices, id: \.self) { i in
                        Text(attr(groups[i], "name")).tag(groups[i]["id"] as? String)
                    }
                }
            }
            .navigationTitle("Add Tester")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if let gid = groupID { onAdd(email, first, last, gid); dismiss() }
                    }
                    .disabled(email.isEmpty || groupID == nil)
                }
            }
        }
    }
}

// MARK: - Export a distribution-signed IPA (for Transporter)

private struct UnionExportIPASection: View {
    @ObservedObject private var certs = UnionCertStore.shared
    @State private var picking = false
    @State private var working = false
    @State private var error: String?
    @State private var exportURL: URL?

    var body: some View {
        Section {
            Button { picking = true } label: {
                HStack { Label("Export Signed IPA", systemImage: "square.and.arrow.up"); if working { Spacer(); ProgressView() } }
            }
            .disabled(working || certs.active == nil)
            if certs.active == nil {
                Text("Choose an imported distribution certificate as the signer (Certificates screen) to export an IPA for TestFlight.")
                    .font(.caption).foregroundColor(.secondary)
            }
            if let error { Text(error).foregroundColor(.orange).font(.callout) }
        } header: {
            Text("Export for Upload")
        } footer: {
            Text("Signs a chosen .ipa with the active imported certificate and saves a new .ipa to share — send it to a Mac and upload it with Transporter. TestFlight needs an App Store distribution certificate and profile.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data, .data], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { exportIPA(url) }
        }
        .sheet(item: Binding(get: { exportURL.map(UnionShareItem.init) }, set: { exportURL = $0?.url })) { item in
            UnionShareSheet(items: [item.url])
        }
    }

    private func exportIPA(_ ipaURL: URL) {
        guard let cert = certs.active, let material = UnionCertStore.shared.material(for: cert.id) else {
            error = "No imported certificate is selected."
            return
        }
        working = true
        error = nil
        Task {
            do {
                let out = try await Self.buildSignedIPA(from: ipaURL,
                                                        p12: material.p12, pass: material.password, provision: material.provision)
                exportURL = out
                working = false
            } catch {
                self.error = error.localizedDescription
                working = false
            }
        }
    }

    // Heavy work off the main thread; returns a new signed .ipa to share.
    private static func buildSignedIPA(from ipaURL: URL, p12: Data, pass: String, provision: Data) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let scoped = ipaURL.startAccessingSecurityScopedResource()
            let data = try Data(contentsOf: ipaURL)
            if scoped { ipaURL.stopAccessingSecurityScopedResource() }
            guard let zip = UnionZip([UInt8](data)) else { throw UnionError("Couldn't read the IPA.") }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ipa-export-\(UUID().uuidString)", isDirectory: true)
            let appDir = try zip.extractAll(to: root)
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                SecuritySigner.signAppForInstall(at: appDir, p12: p12, pass: pass, provision: provision) { ok, err in
                    if ok { cont.resume() } else { cont.resume(throwing: err ?? UnionError("Signing failed.")) }
                }
            }
            guard let ipaData = LCUtils.zipData(forDirectory: root) else { throw UnionError("Couldn't repackage the IPA.") }
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(appDir.deletingPathExtension().lastPathComponent)-signed.ipa")
            try? FileManager.default.removeItem(at: out)
            try ipaData.write(to: out)
            try? FileManager.default.removeItem(at: root)
            return out
        }.value
    }
}
