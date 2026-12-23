//
//  UnionJIT.swift
//  LiveContainerSwiftUI
//
//  Union as StikDebug for other apps: launch any app that allows debugging
//  (every app Union or another sideloader installed with a free account)
//  with JIT enabled. Works from the JIT tab, from Home Screen Apps, and from
//  StikDebug-style links other apps send:
//      stikjit://enable-jit?bundle-id=<id>      union://enable-jit?bundle-id=<id>
//

import Foundation
import SwiftUI
import UIKit

@MainActor
final class UnionJIT: ObservableObject {
    static let shared = UnionJIT()

    @Published private(set) var running: String?
    @Published private(set) var log: [String] = []
    @Published var lastResult: String?

    private func add(_ line: String) {
        UnionLog.add("JIT: \(line)")
        log.append(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    /// Handles stikjit:// and union:// enable-jit links. Returns true if handled.
    func handle(url: URL) -> Bool {
        guard url.host == "enable-jit" || url.host == "launch-app" || url.host == "enable-jit-launch" else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let bundleID = items.first(where: { ["bundle-id", "bundleid", "bundle_id"].contains($0.name.lowercased()) })?.value,
              !bundleID.isEmpty else { return false }
        DataManager.shared.model.selectedTab = .jit
        enable(bundleID: bundleID, name: nil)
        return true
    }

    func enable(bundleID: String, name: String?) {
        guard running == nil else {
            lastResult = "JIT is already being enabled for \(running ?? "another app")."
            return
        }
        let title = name ?? bundleID
        running = title
        log = []
        lastResult = nil
        let logger: (String) -> Void = { line in
            DispatchQueue.main.async { MainActor.assumeIsolated { UnionJIT.shared.add(line) } }
        }
        Task {
            var pid: Int32 = 0
            do {
                guard UnionDevice.hasPairingFile else {
                    throw UnionError("Pair this iPhone first: Settings → Pairing & JIT → Pair This iPhone.")
                }
                logger("Preparing developer services…")
                try await LCBuiltInJIT.prepare(log: logger)
                logger("Launching \(title)…")
                pid = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do { continuation.resume(returning: try UnionDevice.launchSuspended(bundleID: bundleID)) }
                        catch { continuation.resume(throwing: error) }
                    }
                }
                logger("Launched (PID \(pid)). Attaching…")
                try await LCBuiltInJIT.enable(pid: pid, scriptBase64: nil, log: logger)
                lastResult = "JIT enabled for \(title)."
            } catch {
                lastResult = "\(title): \(error.localizedDescription)"
                UnionLog.add("JIT failed for \(bundleID): \(error)")
            }
            if pid > 0 { UnionDevice.finishLaunch(pid: pid) }
            running = nil
        }
    }
}

struct UnionJITView: View {
    @ObservedObject private var jit = UnionJIT.shared
    @ObservedObject private var store = UnionHomeScreen.shared
    @State private var apps: [UnionInstalledApp] = []
    @State private var showAll = false
    @State private var search = ""
    @State private var manualID = ""

    /// Every installed app, plus Union's Home Screen apps (always debuggable),
    /// in case iOS hides some from the installed list.
    private var allApps: [UnionInstalledApp] {
        var list = apps
        for app in store.apps where !list.contains(where: { $0.bundleID == app.bundleID }) {
            list.append(UnionInstalledApp(bundleID: app.bundleID, name: app.name, debuggable: true))
        }
        return list.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var shown: [UnionInstalledApp] {
        let list = showAll ? allApps : allApps.filter { $0.debuggable }
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return list }
        return list.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.bundleID.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationView {
            List {
                if !UnionDevice.hasPairingFile {
                    Section {
                        Label("Pair this iPhone first in Settings → Pairing & JIT.", systemImage: "link.badge.plus")
                            .foregroundColor(.orange)
                    }
                }
                if jit.running != nil || jit.lastResult != nil {
                    Section {
                        if let running = jit.running {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Enabling JIT for \(running)…")
                            }
                        }
                        if let result = jit.lastResult {
                            Text(result).font(.subheadline)
                        }
                        if !jit.log.isEmpty {
                            DisclosureGroup("Log") {
                                ForEach(Array(jit.log.enumerated()), id: \.offset) { _, line in
                                    Text(line).font(.system(.caption, design: .monospaced))
                                }
                            }
                        }
                    }
                }
                Section {
                    ForEach(shown) { app in
                        Button {
                            jit.enable(bundleID: app.bundleID, name: app.name)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.name).foregroundColor(.primary)
                                    Text(app.bundleID).font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: app.debuggable ? "bolt.fill" : "bolt.slash")
                                    .foregroundColor(app.debuggable ? .accentColor : .secondary)
                            }
                        }
                        .disabled(jit.running != nil)
                    }
                    if shown.isEmpty {
                        Text(showAll ? "No apps found." : "No apps that allow debugging yet. Apps you add to the Home Screen with Union do.")
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Launch with JIT")
                } footer: {
                    Text("Tap an app to open it with JIT, like StikDebug. Only apps signed for development (any app Union or another sideloader installed with a free Apple Account) can get JIT. Keep LocalDevVPN connected.")
                }
                Section {
                    HStack {
                        TextField("Bundle ID", text: $manualID)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Button("Launch") { jit.enable(bundleID: manualID, name: nil) }
                            .disabled(manualID.isEmpty || jit.running != nil)
                    }
                    Toggle("Show All Apps", isOn: $showAll)
                } footer: {
                    Text("Other apps can ask Union for JIT with stikjit://enable-jit?bundle-id=… links, the same links StikDebug accepts.")
                }
            }
            .navigationTitle("JIT")
            .searchable(text: $search)
            .onAppear {
                if apps.isEmpty { apps = UnionWorkspace.userApps() }
                Task { apps = await UnionWorkspace.allUserApps() }
            }
            .refreshable { apps = await UnionWorkspace.allUserApps() }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
