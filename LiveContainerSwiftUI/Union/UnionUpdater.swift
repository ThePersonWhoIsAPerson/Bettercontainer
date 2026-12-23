//
//  UnionUpdater.swift
//  LiveContainerSwiftUI
//
//  Checks Union's own source for a newer Union and shows a banner at the
//  top of My Apps.
//

import Foundation
import SwiftUI

@MainActor
final class UnionUpdater: ObservableObject {
    static let shared = UnionUpdater()

    struct Update: Equatable {
        let version: String
        let notes: String
        let size: Int64?
    }

    @Published private(set) var available: Update?
    @Published private(set) var isChecking = false
    @Published private(set) var lastChecked: Date?
    @AppStorage("UnionUpdateDismissed") private var dismissedVersion = ""

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// The banner shows unless the person closed it for this exact version.
    var showsBanner: Bool {
        guard let available else { return false }
        return available.version != dismissedVersion
    }

    private init() {}

    func dismiss() {
        if let available { dismissedVersion = available.version }
        objectWillChange.send()
    }

    /// Checks at most every 10 minutes unless forced.
    func check(force: Bool = false) async {
        if isChecking { return }
        if !force, let lastChecked, Date().timeIntervalSince(lastChecked) < 600 { return }
        isChecking = true
        defer { isChecking = false; lastChecked = Date() }
        do {
            var request = URLRequest(url: UnionHomeScreen.unionSourceURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let source = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let app = (source["apps"] as? [[String: Any]])?.first,
                  let latest = (app["versions"] as? [[String: Any]])?.first,
                  let version = latest["version"] as? String else { return }
            if version.compare(Self.currentVersion, options: .numeric) == .orderedDescending {
                let size = (latest["size"] as? NSNumber)?.int64Value
                let update = Update(version: version, notes: latest["localizedDescription"] as? String ?? "", size: size)
                if available != update { UnionLog.add("Union \(version) is available (this is \(Self.currentVersion))") }
                available = update
            } else {
                available = nil
            }
        } catch {
            UnionLog.add("Update check failed: \(error.localizedDescription)")
        }
    }

    func install() {
        // Installing signs in with the saved account by itself.
        guard UnionAccount.shared.isSignedIn || UnionKeychain.load() != nil else {
            UnionHomeScreen.shared.lastError = "Sign in to your Apple Account in Settings to update Union."
            return
        }
        guard UnionDevice.hasPairingFile else {
            UnionHomeScreen.shared.lastError = "Pair this iPhone in Settings to update Union."
            return
        }
        UnionHomeScreen.shared.refreshUnion()
    }
}

struct UnionUpdateBanner: View {
    @ObservedObject private var updater = UnionUpdater.shared
    @ObservedObject private var store = UnionHomeScreen.shared
    @State private var showNotes = false

    private var updating: Bool { store.tasks.contains { $0.title == "Union" } }

    var body: some View {
        if updater.showsBanner, let update = updater.available {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "arrow.down.app.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.accentColor))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Union \(update.version) is available")
                            .font(.system(size: 16, weight: .bold))
                        Text("You have \(UnionUpdater.currentVersion)"
                             + (update.size.map { " · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button {
                        withAnimation { updater.dismiss() }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color(.tertiarySystemFill)))
                    }
                    .buttonStyle(BasicButtonStyle())
                    .accessibilityLabel("Not Now")
                }
                if !update.notes.isEmpty && showNotes {
                    Text(update.notes)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Button {
                        updater.install()
                    } label: {
                        HStack(spacing: 6) {
                            if updating { ProgressView().tint(.white) }
                            Text(updating ? "Updating…" : "Update Now")
                        }
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Capsule().fill(Color.accentColor))
                    }
                    .buttonStyle(BasicButtonStyle())
                    .disabled(updating)
                    if !update.notes.isEmpty {
                        Button(showNotes ? "Hide Notes" : "What's New") {
                            withAnimation { showNotes.toggle() }
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 38)
                        .background(Capsule().fill(Color(.tertiarySystemFill)))
                    }
                }
                Text("Union closes while iOS installs the update. Open it again afterwards.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color("AppBannerBG")))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color.accentColor.opacity(0.5), lineWidth: 1))
            .padding(.horizontal)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
