//
//  UnionStandIns.swift
//  LiveContainerSwiftUI
//
//  Union's side of TweakLoader/SystemStandIns.m: the per-app switch, the list
//  of this iPhone's apps saved for apps that have it on, and installs that apps
//  inside Union hand over.
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The switch in an app's settings. Read by the app when it starts.
struct UnionStandInsSection: View {
    @ObservedObject var model: LCAppModel

    private var isOn: Binding<Bool> {
        Binding {
            model.appInfo.info()?["UnionStandIns"] as? Bool ?? false
        } set: { value in
            model.objectWillChange.send()
            model.appInfo.info()?["UnionStandIns"] = value
            model.appInfo.save()
            if value { UnionAppList.saveIfNeeded(force: true) }
        }
    }

    @State private var choosingFolder = false

    private var folderName: String? {
        model.appInfo.info()?["UnionRealFolderName"] as? String
    }

    private func setFolder(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let bookmark = LCUtils.bookmark(for: url) else { return }
        model.objectWillChange.send()
        model.appInfo.info()?["UnionRealFolderBookmark"] = bookmark
        model.appInfo.info()?["UnionRealFolderName"] = url.lastPathComponent
        model.appInfo.save()
    }

    private func clearFolder() {
        model.objectWillChange.send()
        model.appInfo.info()?["UnionRealFolderBookmark"] = nil
        model.appInfo.info()?["UnionRealFolderName"] = nil
        model.appInfo.save()
    }

    var body: some View {
        Section {
            Toggle("Stand in for system access", isOn: isOn)
            NavigationLink("Stand-In Log") { UnionStandInLogView(folder: model.appInfo.relativeBundlePath) }

            Button {
                choosingFolder = true
            } label: {
                HStack {
                    Text("Real Folder")
                    Spacer()
                    Text(folderName ?? "None").foregroundStyle(.secondary)
                }
            }
            if folderName != nil {
                Button("Clear Real Folder", role: .destructive) { clearFolder() }
            }
        } footer: {
            Text("For apps made to run with system permissions. Files the app can't reach lead to “System Files” in its own Documents folder, installs go through Union, and it can see which apps are on this iPhone. It gets no real system access. Reopen the app after changing this.\n\nReal Folder: pick a folder in Files and the app can read and write its real files, at “System Files/Shared” and at the folder's own path.")
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            setFolder(result)
        }
    }
}

/// What the stand-ins did the last two times an app was open, written by the
/// app itself (LCStandInLog in TweakLoader/SystemAppSubstitutes.m).
struct UnionStandInLogView: View {
    let folder: String
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? "Nothing yet. Open the app, use it until it fails, then come back." : text)
                .font(.system(size: 12).monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle("Stand-In Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("lc.common.copy".loc) { UIPasteboard.general.string = text }
                .disabled(text.isEmpty)
        }
        .onAppear(perform: load)
    }

    private func load() {
        let logs = LCPath.lcGroupDocPath.appendingPathComponent("UnionStandInLogs", isDirectory: true)
        func read(_ name: String) -> String? {
            guard let data = try? Data(contentsOf: logs.appendingPathComponent(name)), !data.isEmpty else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        var parts: [String] = []
        if let last = read("\(folder).log") { parts.append("LAST TIME\n\(last)") }
        if let before = read("\(folder).old.log") { parts.append("THE TIME BEFORE\n\(before)") }
        text = parts.joined(separator: "\n")
    }
}

/// This iPhone's apps, Apple's included, from its own installer through the
/// pairing tunnel (StikDebug's way). Only saved while an app needs it.
enum UnionAppList {
    static var file: URL { LCPath.lcGroupDocPath.appendingPathComponent("UnionInstalledApps.plist") }
    @MainActor private static var isSaving = false

    @MainActor static func saveIfNeeded(force: Bool = false) {
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else { return }
        let wanted = (model.apps + model.hiddenApps).contains { $0.appInfo.info()?["UnionStandIns"] as? Bool ?? false }
        guard wanted else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard !isSaving, UnionDevice.hasPairingFile else { return }
        let saved = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        if !force, let saved, Date().timeIntervalSince(saved) < 600 { return }
        isSaving = true
        let target = file
        Task {
            await Task.detached(priority: .utility) {
                do {
                    let apps = try UnionDevice.installedAppDetails()
                    let data = try PropertyListSerialization.data(fromPropertyList: ["apps": apps], format: .binary, options: 0)
                    try data.write(to: target, options: .atomic)
                    UnionLog.add("Saved the list of \(apps.count) apps for apps that use system access")
                } catch {
                    // The last list stays.
                    UnionLog.add("App list for apps that use system access failed: \(error.localizedDescription)")
                }
            }.value
            isSaving = false
        }
    }
}

struct UnionInstallRequest: Identifiable {
    let id = UUID()
    let source: URL
    let from: String
}

/// Installs that apps inside Union asked for. Always asks first.
@MainActor
final class UnionInstallRequests: ObservableObject {
    static let shared = UnionInstallRequests()
    private static let key = "UnionInstallRequest"
    private static var inbox: URL { LCPath.lcGroupDocPath.appendingPathComponent("UnionInstallInbox", isDirectory: true) }

    @Published var request: UnionInstallRequest?
    @Published var error: String?

    func check() {
        guard DataManager.shared.model.multiLCStatus != 2 else { return }
        cleanInbox()
        guard let saved = LCUtils.appGroupUserDefault.dictionary(forKey: Self.key) else { return }
        LCUtils.appGroupUserDefault.removeObject(forKey: Self.key)
        guard let date = saved["date"] as? Date, abs(date.timeIntervalSinceNow) < 600,
              let text = saved["source"] as? String, let source = URL(string: text) else { return }
        // Files only from the inbox that apps copy into.
        if source.isFileURL, source.deletingLastPathComponent().standardizedFileURL.path != Self.inbox.standardizedFileURL.path { return }
        UnionLog.add("Install request from an app in Union: \(source.isFileURL ? "file" : source.host ?? "link")")
        request = UnionInstallRequest(source: source, from: saved["from"] as? String ?? "An app")
    }

    func install(_ request: UnionInstallRequest, onHomeScreen: Bool) {
        Task {
            do {
                let url = try await Self.resolve(request.source)
                let model = DataManager.shared.model
                model.selectedTab = .apps
                // A .deb (e.g. handed over from Sileo's "GET") is installed through
                // the Package Inspector / installer, which knows how to extract and
                // bundle it — the Home-Screen signer only understands an .ipa — so a
                // .deb always takes the in-Union path whichever button was tapped.
                let isDeb = url.isFileURL && url.pathExtension.lowercased() == "deb"
                if onHomeScreen && !isDeb {
                    UnionHomeScreen.shared.install(from: url)
                } else {
                    var link = URLComponents()
                    link.scheme = "union"
                    link.host = "install"
                    link.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
                    model.deepLink = link.url
                }
            } catch {
                UnionLog.add("Install request failed: \(error.localizedDescription)")
                self.error = error.localizedDescription
            }
        }
    }

    /// itms-services links point to a manifest that names the .ipa.
    private static func resolve(_ source: URL) async throws -> URL {
        guard source.scheme?.lowercased() == "itms-services" else { return source }
        guard let link = URLComponents(url: source, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value,
              let manifest = URL(string: link), ["https", "http"].contains(manifest.scheme?.lowercased() ?? "") else {
            throw UnionError("This install link has no manifest.")
        }
        let (data, _) = try await URLSession.shared.data(from: manifest)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        let items = plist?["items"] as? [[String: Any]] ?? []
        let assets = items.first?["assets"] as? [[String: Any]] ?? []
        guard let ipa = assets.first(where: { $0["kind"] as? String == "software-package" })?["url"] as? String,
              let url = URL(string: ipa), ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
            throw UnionError("This install link doesn't lead to an app.")
        }
        return url
    }

    /// Handed-over files are copied again when installing, so old ones can go.
    private func cleanInbox() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Self.inbox, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for file in files {
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if Date().timeIntervalSince(created) > 86400 { try? fm.removeItem(at: file) }
        }
    }
}

struct UnionInstallRequestAlert: ViewModifier {
    @ObservedObject private var requests = UnionInstallRequests.shared

    func body(content: Content) -> some View {
        content
            .alert("Install This App?", isPresented: Binding {
                requests.request != nil
            } set: { shown in
                if !shown { requests.request = nil }
            }, presenting: requests.request) { request in
                Button("On the Home Screen") { requests.install(request, onHomeScreen: true) }
                Button("Inside Union") { requests.install(request, onHomeScreen: false) }
                Button("lc.common.cancel".loc, role: .cancel) { }
            } message: { request in
                Text("“\(request.from)” asked Union to install \(request.source.isFileURL ? "an app file" : "an app from \(request.source.host ?? "a link")"). Only install apps you trust.")
            }
            .alert("Couldn't Install", isPresented: Binding {
                requests.error != nil
            } set: { shown in
                if !shown { requests.error = nil }
            }) {
                Button("lc.common.ok".loc) { }
            } message: {
                Text(requests.error ?? "")
            }
    }
}
