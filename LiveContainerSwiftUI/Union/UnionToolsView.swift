//
//  UnionToolsView.swift
//  LiveContainerSwiftUI
//
//  Settings pages for the Apple Account (like SideStore's): certificates,
//  App IDs and registered devices, plus Debugging with Union's logs and checks.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Shared

private func unionDate(_ value: Any?) -> String? {
    guard let secs = value as? Double ?? (value as? Int).map(Double.init) else { return nil }
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .none
    return formatter.string(from: Date(timeIntervalSince1970: secs))
}

private func unionDaysUntil(_ value: Any?) -> Int? {
    guard let secs = value as? Double ?? (value as? Int).map(Double.init) else { return nil }
    return Int(ceil((secs - Date().timeIntervalSince1970) / 86400))
}

/// Loads a list from the engine and shows loading / error / empty states.
private struct UnionLoader<Content: View>: View {
    let loading: Bool
    let error: String?
    let isEmpty: Bool
    let emptyText: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        if loading && isEmpty {
            HStack(spacing: 10) { ProgressView(); Text("Asking Apple…").foregroundColor(.secondary) }
        } else if let error {
            Text(error).font(.footnote).foregroundColor(.orange)
        } else if isEmpty {
            Text(emptyText).foregroundColor(.secondary)
        } else {
            content()
        }
    }
}

// MARK: - Certificates

struct UnionCertificatesView: View {
    @ObservedObject private var account = UnionAccount.shared
    @State private var certificates: [[String: Any]] = []
    @State private var team = ""
    @State private var loading = false
    @State private var error: String?
    @State private var revoking: [String: Any]?
    @State private var exportURL: URL?

    var body: some View {
        Form {
            UnionImportedCertsSection()

            UnionCertBackupSection()

            Section {
                NavigationLink {
                    UnionCertDiagnosticsView()
                } label: {
                    Label("Certificate Diagnostics", systemImage: "stethoscope")
                }
            }

            Section {
                UnionLoader(loading: loading, error: error, isEmpty: certificates.isEmpty,
                            emptyText: "No development certificates.") {
                    ForEach(certificates.indices, id: \.self) { index in
                        row(certificates[index])
                    }
                }
            } header: {
                Text(team.isEmpty ? "Development Certificates" : "Development Certificates · \(team)")
            } footer: {
                Text("A free Apple Account can have two iOS development certificates at a time. Revoking one stops apps signed with it (by Union or another sideloader) from opening until they are refreshed with a new one.")
            }

            Section {
                Button {
                    Task { await exportCertificate() }
                } label: {
                    Label("Export Union's Certificate", systemImage: "square.and.arrow.up")
                }
            } footer: {
                Text("Saves Union's certificate as a .p12 file (password: union) so you can use it in another signer.")
            }
        }
        .navigationTitle("Certificates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(loading)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("Revoke this certificate?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), titleVisibility: .visible) {
            Button("Revoke", role: .destructive) {
                if let serial = revoking?["serial"] as? String { Task { await revoke(serial) } }
            }
        } message: {
            Text("Apps signed with it stop opening until they are refreshed.")
        }
        .sheet(item: Binding(get: { exportURL.map(UnionShareItem.init) }, set: { exportURL = $0?.url })) { item in
            UnionShareSheet(items: [item.url])
        }
    }

    private func row(_ cert: [String: Any]) -> some View {
        let serial = cert["serial"] as? String ?? ""
        let isUnion = serial.caseInsensitiveCompare(account.currentCertificateSerial ?? "-") == .orderedSame
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(cert["machine"] as? String ?? cert["name"] as? String ?? "Certificate").font(.headline)
                if isUnion {
                    Text("This Union")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                }
            }
            Text(cert["name"] as? String ?? "").font(.caption).foregroundColor(.secondary)
            Text("Serial \(serial)").font(.caption.monospaced()).foregroundColor(.secondary)
            if let date = unionDate(cert["expires"]) {
                Text("Expires \(date)").font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
        .swipeActions {
            Button("Revoke", role: .destructive) { revoking = cert }
        }
        .contextMenu {
            Button { UIPasteboard.general.string = serial } label: { Label("Copy Serial", systemImage: "doc.on.doc") }
            Button(role: .destructive) { revoking = cert } label: { Label("Revoke", systemImage: "xmark.seal") }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let result = try await account.call("ue_list_certificates")
            certificates = result["certificates"] as? [[String: Any]] ?? []
            team = result["teamName"] as? String ?? ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func revoke(_ serial: String) async {
        do {
            _ = try await account.call("ue_revoke_certificate", serial)
            UnionLog.add("Revoked certificate \(serial)")
            if serial.caseInsensitiveCompare(account.currentCertificateSerial ?? "-") == .orderedSame {
                // Union's own certificate: sign in again so it makes a new one.
                UserDefaults.standard.removeObject(forKey: "UnionCertificateSerial")
            }
        } catch {
            self.error = error.localizedDescription
        }
        await load()
    }

    private func exportCertificate() async {
        do {
            let result = try await account.call("ue_export_certificate", "union")
            guard let base64 = result["p12"] as? String, let data = Data(base64Encoded: base64) else {
                throw UnionError("The certificate could not be exported.")
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Union Certificate.p12")
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - App IDs

struct UnionAppIDsView: View {
    @ObservedObject private var account = UnionAccount.shared
    @State private var appIDs: [[String: Any]] = []
    @State private var available: Int?
    @State private var maximum: Int?
    @State private var loading = false
    @State private var error: String?
    @State private var deleting: [String: Any]?

    var body: some View {
        Form {
            if let available, let maximum {
                Section {
                    HStack {
                        Text("Available this week")
                        Spacer()
                        Text("\(available) of \(maximum)").foregroundColor(available == 0 ? .orange : .secondary)
                    }
                } footer: {
                    Text("Free accounts can make 10 App IDs every 7 days. Each app you install uses one; refreshing reuses it. Deleting an App ID does not give it back until its week is over.")
                }
            }
            Section {
                UnionLoader(loading: loading, error: error, isEmpty: appIDs.isEmpty, emptyText: "No App IDs yet.") {
                    ForEach(appIDs.indices, id: \.self) { index in
                        row(appIDs[index])
                    }
                }
            } header: {
                Text("App IDs")
            }
        }
        .navigationTitle("App IDs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(loading)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("Delete this App ID?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let id = deleting?["id"] as? String { Task { await delete(id) } }
            }
        } message: {
            Text("The app using it can't be refreshed until it is installed again.")
        }
    }

    private func row(_ appID: [String: Any]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(appID["name"] as? String ?? "App").font(.headline)
            Text(appID["identifier"] as? String ?? "").font(.caption.monospaced()).foregroundColor(.secondary)
            if let days = unionDaysUntil(appID["expires"]) {
                Text(days <= 0 ? "Expired" : (days == 1 ? "Expires in 1 day" : "Expires in \(days) days"))
                    .font(.caption).foregroundColor(days <= 1 ? .orange : .secondary)
            }
        }
        .padding(.vertical, 2)
        .swipeActions {
            Button("Delete", role: .destructive) { deleting = appID }
        }
        .contextMenu {
            Button { UIPasteboard.general.string = appID["identifier"] as? String } label: { Label("Copy Bundle ID", systemImage: "doc.on.doc") }
            Button(role: .destructive) { deleting = appID } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let result = try await account.call("ue_list_app_ids")
            appIDs = (result["appIDs"] as? [[String: Any]] ?? []).sorted {
                ($0["name"] as? String ?? "").localizedCaseInsensitiveCompare($1["name"] as? String ?? "") == .orderedAscending
            }
            available = result["available"] as? Int
            maximum = result["max"] as? Int
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func delete(_ id: String) async {
        do {
            _ = try await account.call("ue_delete_app_id", id)
            UnionLog.add("Deleted App ID \(id)")
        } catch {
            self.error = error.localizedDescription
        }
        await load()
    }
}

// MARK: - Devices

struct UnionDevicesView: View {
    @ObservedObject private var account = UnionAccount.shared
    @State private var devices: [[String: Any]] = []
    @State private var thisUDID: String?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                UnionLoader(loading: loading, error: error, isEmpty: devices.isEmpty, emptyText: "No devices registered.") {
                    ForEach(devices.indices, id: \.self) { index in
                        let device = devices[index]
                        let udid = device["udid"] as? String ?? ""
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(device["name"] as? String ?? "Device").font(.headline)
                                if udid.caseInsensitiveCompare(thisUDID ?? "-") == .orderedSame {
                                    Text("This iPhone")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                                }
                            }
                            Text(udid).font(.caption.monospaced()).foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                        .contextMenu {
                            Button { UIPasteboard.general.string = udid } label: { Label("Copy UDID", systemImage: "doc.on.doc") }
                        }
                    }
                }
            } header: {
                Text("Registered Devices")
            } footer: {
                Text("Apps are signed for these devices. Union registers this iPhone by itself when it signs an app.")
            }
        }
        .navigationTitle("Devices")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(loading)
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let result = try await account.call("ue_list_devices")
            devices = result["devices"] as? [[String: Any]] ?? []
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        if thisUDID == nil {
            thisUDID = await Task.detached { try? UnionDevice.info().udid }.value
        }
    }
}

// MARK: - Debugging

struct UnionDebugView: View {
    @ObservedObject private var account = UnionAccount.shared
    @State private var checks: [(String, String, Bool?)] = []
    @State private var checking = false
    @State private var log = ""
    @State private var showEngineLog = false
    @State private var shareURL: URL?
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                ForEach(checks.indices, id: \.self) { index in
                    let check = checks[index]
                    HStack(alignment: .top) {
                        Image(systemName: check.2 == nil ? "minus.circle" : (check.2! ? "checkmark.circle.fill" : "xmark.octagon.fill"))
                            .foregroundColor(check.2 == nil ? .secondary : (check.2! ? .green : .red))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.0)
                            Text(check.1).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                Button {
                    Task { await runChecks() }
                } label: {
                    HStack {
                        Text("Run Checks")
                        if checking { Spacer(); ProgressView() }
                    }
                }
                .disabled(checking)
            } header: {
                Text("Checks")
            } footer: {
                Text("Tests each part Union needs: its libraries, the pairing file, the LocalDevVPN tunnel to this iPhone, anisette, and your Apple Account.")
            }

            Section {
                Button("Reset Anisette Identity") {
                    UnionOnDeviceAnisette.forgetIdentity()
                    let engine = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("Union/Engine", isDirectory: true)
                    for folder in ["anisette", "anisette-v2"] {
                        try? FileManager.default.removeItem(at: engine.appendingPathComponent(folder))
                    }
                    UnionLog.add("Anisette identity reset (server and on-device)")
                    message = "Anisette was reset. Sign in again."
                }
                Button("Download Anisette Library Again") {
                    UnionOnDeviceAnisette.deleteLibrary()
                    message = "It will be downloaded on the next on-device sign-in."
                }
                Button("Sign In Now") {
                    Task {
                        do {
                            UnionLibrary.symbol(UnionLibrary.engine, "ue_logout", as: (@convention(c) () -> Void).self)?()
                            try await account.signInSilentlyIfNeeded()
                            message = "Signed in."
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                }
                if let message {
                    Text(message).font(.footnote).foregroundColor(.secondary)
                }
            } header: {
                Text("Fixes")
            }

            Section {
                Picker("Log", selection: $showEngineLog) {
                    Text("Union").tag(false)
                    Text("Engine").tag(true)
                }
                .pickerStyle(.segmented)
                ScrollView(.horizontal) {
                    Text(log.isEmpty ? "Nothing logged yet." : log)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120, maxHeight: 360)
                Button { UIPasteboard.general.string = fullLog() } label: { Label("Copy Log", systemImage: "doc.on.doc") }
                Button { shareLog() } label: { Label("Share Log", systemImage: "square.and.arrow.up") }
                Button(role: .destructive) { UnionLog.clear(); reloadLog() } label: { Label("Clear Log", systemImage: "trash") }
            } header: {
                Text("Log")
            } footer: {
                Text("Your password and two-factor codes are never logged. The log may contain your email and device names.")
            }
        }
        .navigationTitle("Debugging")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadLog(); if checks.isEmpty { Task { await runChecks() } } }
        .onChange(of: showEngineLog) { _ in reloadLog() }
        .sheet(item: Binding(get: { shareURL.map(UnionShareItem.init) }, set: { shareURL = $0?.url })) { item in
            UnionShareSheet(items: [item.url])
        }
    }

    private func reloadLog() {
        let text = showEngineLog ? UnionLog.engine() : UnionLog.read()
        // Newest first and at most the last 300 lines, so the view stays quick.
        log = text.split(separator: "\n").suffix(300).reversed().joined(separator: "\n")
    }

    private func fullLog() -> String {
        let info = "Union \(LCUtils.getVersionInfo()) · iOS \(UIDevice.current.systemVersion) · \(UIDevice.current.model)"
        return "\(info)\n\n== Union ==\n\(UnionLog.read())\n== Engine ==\n\(UnionLog.engine())"
    }

    private func shareLog() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Union Log.txt")
        try? fullLog().write(to: url, atomically: true, encoding: .utf8)
        shareURL = url
    }

    private func runChecks() async {
        checking = true
        defer { checking = false; reloadLog() }
        var results: [(String, String, Bool?)] = []
        results.append(("Signing engine", UnionLibrary.engine != nil ? "Loaded" : "Missing from this build", UnionLibrary.engine != nil))
        results.append(("Pairing library", UnionLibrary.device != nil ? "Loaded" : "Missing from this build", UnionLibrary.device != nil))
        results.append(("On-device anisette", UnionOnDeviceAnisette.isAvailable
                        ? (UnionOnDeviceAnisette.libraryReady ? "Loaded, Apple's library downloaded" : "Loaded, library not downloaded yet")
                        : "Not in this build", UnionOnDeviceAnisette.isAvailable ? true : nil))
        results.append(("Pairing file", UnionDevice.hasPairingFile ? "Found" : "Missing: pair in Settings → Pairing & JIT", UnionDevice.hasPairingFile))
        checks = results

        let device: Result<(udid: String, name: String), Error> = await Task.detached {
            Result { try UnionDevice.info() }
        }.value
        switch device {
        case .success(let info): results.append(("Tunnel to this iPhone", "\(info.name), port \(UnionDevice.port())", true))
        case .failure(let error): results.append(("Tunnel to this iPhone", "\(error.localizedDescription) — is LocalDevVPN connected?", false))
        }
        checks = results

        if account.anisetteMode == .server {
            let server = account.anisetteURL.isEmpty ? UnionAccount.defaultAnisetteURL : account.anisetteURL
            var request = URLRequest(url: URL(string: server.trimmingCharacters(in: .whitespaces) + "/v3/client_info") ?? URL(string: UnionAccount.defaultAnisetteURL)!)
            request.timeoutInterval = 15
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                results.append(("Anisette server", "\(server) answered (\(code))", code == 200))
            } catch {
                results.append(("Anisette server", "\(server): \(error.localizedDescription)", false))
            }
        } else {
            results.append(("Anisette", "On-device (tested when you sign in)", nil))
        }
        checks = results

        if UnionKeychain.load() == nil {
            results.append(("Apple Account", "Not signed in", nil))
        } else {
            do {
                try await account.signInSilentlyIfNeeded()
                results.append(("Apple Account", "Signed in as \(account.email ?? "?")", true))
            } catch {
                results.append(("Apple Account", error.localizedDescription, false))
            }
        }
        if let days = UnionHomeScreen.unionDaysLeft {
            results.append(("Union's signature", days == 1 ? "Expires in 1 day" : "Expires in \(days) days", days > 1))
        }
        checks = results
        UnionLog.add("Checks: " + results.map { "\($0.0)=\($0.2.map { $0 ? "ok" : "FAIL" } ?? "-")" }.joined(separator: ", "))
    }
}

// MARK: - Share sheet

struct UnionShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct UnionShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Client Config (Settings → Account & Signing → Anisette)

struct UnionClientConfigView: View {
    @AppStorage(UnionAnisetteConfig.clientInfoKey) private var clientInfo = ""
    @AppStorage(UnionAnisetteConfig.userAgentKey) private var userAgent = ""
    @AppStorage(UnionAnisetteConfig.attemptsKey) private var attempts = 6
    @State private var message: String?
    @State private var importing = false
    @State private var exportURL: URL?
    @ObservedObject private var account = UnionAccount.shared

    private var server: String {
        let s = account.anisetteURL.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? UnionAccount.defaultAnisetteURL : s
    }

    private var identityFolders: [URL] {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Union/Engine/anisette-v2", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Client Info").font(.headline)
                        Spacer()
                        Text("X-Mme-Client-Info").font(.caption.monospaced()).foregroundColor(.secondary)
                    }
                    TextEditor(text: Binding(get: { clientInfo.isEmpty ? UnionAnisetteConfig.defaultClientInfo : clientInfo },
                                             set: { clientInfo = $0 }))
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 64)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("User Agent").font(.headline)
                        Spacer()
                        Text("User-Agent").font(.caption.monospaced()).foregroundColor(.secondary)
                    }
                    TextEditor(text: Binding(get: { userAgent.isEmpty ? UnionAnisetteConfig.defaultUserAgent : userAgent },
                                             set: { userAgent = $0 }))
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 44)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
            } header: {
                Text("Primary Client Headers")
            } footer: {
                Text("The Mac Union pretends to be when it talks to Apple. The default (an older Mac) is the one Apple accepts with anisette data; newer ones are usually rejected with -29004.")
            }

            Section {
                Stepper(value: Binding(get: { attempts == 0 ? 6 : attempts }, set: { attempts = $0 }), in: 1...20) {
                    HStack {
                        Text("Identities to Try")
                        Spacer()
                        Text("\(attempts == 0 ? 6 : attempts)").foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("When Apple Rejects an Identity")
            } footer: {
                Text("Apple accepts or rejects each new anisette identity (error -29004) about half the time, and keeps that answer for it. When rejected, Union makes a new identity and tries again, up to this many times.")
            }

            Section {
                HStack {
                    Text("On-device identifier")
                    Spacer()
                    Text(UserDefaults.standard.string(forKey: UnionOnDeviceAnisette.identifierKey)?.lowercased() ?? "Not made yet")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                ForEach(identityFolders, id: \.self) { folder in
                    HStack {
                        Text(folder.lastPathComponent.replacingOccurrences(of: "_", with: "/"))
                        Spacer()
                        Button("Forget", role: .destructive) {
                            try? FileManager.default.removeItem(at: folder)
                            UnionLog.add("Forgot anisette identity for \(folder.lastPathComponent)")
                            message = "Forgot the identity for \(folder.lastPathComponent)."
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Button("Forget All Identities", role: .destructive) {
                    for folder in identityFolders { try? FileManager.default.removeItem(at: folder) }
                    UnionOnDeviceAnisette.forgetIdentity()
                    UnionLog.add("Forgot all anisette identities")
                    message = "All identities forgotten. The next sign-in makes new ones."
                }
            } header: {
                Text("Device & Identity")
            } footer: {
                Text("Each anisette server, and on-device anisette, has its own saved identity (device ID and machine data).")
            }

            Section {
                Button {
                    importing = true
                } label: {
                    Label("Import Identity…", systemImage: "square.and.arrow.down")
                }
                Button {
                    let file = UnionAnisetteConfig.identityFile(for: server)
                    guard FileManager.default.fileExists(atPath: file.path) else {
                        message = "There is no saved identity for \(URL(string: server)?.host ?? server) yet."
                        return
                    }
                    let copy = FileManager.default.temporaryDirectory.appendingPathComponent("Union Anisette Identity.plist")
                    try? FileManager.default.removeItem(at: copy)
                    try? FileManager.default.copyItem(at: file, to: copy)
                    exportURL = copy
                } label: {
                    Label("Export Identity", systemImage: "square.and.arrow.up")
                }
            } header: {
                Text("Known-Good Identity")
            } footer: {
                Text("Like SideStore's account import: use an anisette identity Apple already accepted, so Union doesn't have to make new ones. It is used with the server chosen above (\(URL(string: server)?.host ?? server)).")
            }

            Section {
                Button("Reset to Defaults") {
                    UnionAnisetteConfig.resetToDefaults()
                    clientInfo = ""; userAgent = ""; attempts = 6
                    message = "Client Config reset to defaults."
                }
                if let message { Text(message).font(.footnote).foregroundColor(.secondary) }
            }
        }
        .navigationTitle("Client Config")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { UnionAnisetteConfig.apply() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try UnionAnisetteConfig.importIdentity(try Data(contentsOf: url), for: server)
                message = "Identity imported for \(URL(string: server)?.host ?? server). Now tap Sign In."
            } catch {
                message = error.localizedDescription
            }
        }
        .sheet(item: Binding(get: { exportURL.map(UnionShareItem.init) }, set: { exportURL = $0?.url })) { item in
            UnionShareSheet(items: [item.url])
        }
    }
}
