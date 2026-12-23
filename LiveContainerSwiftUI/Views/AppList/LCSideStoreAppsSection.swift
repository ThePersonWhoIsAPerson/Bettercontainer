//
//  LCSideStoreAppsSection.swift
//  LiveContainerSwiftUI
//
//  Union: apps that the built-in SideStore installed on the Home Screen,
//  listed under the LiveContainer apps in the same Apps tab.
//

import Foundation
import SwiftUI
import SQLite3

struct SideStoreInstalledApp: Identifiable, Hashable {
    var id: String { resignedBundleIdentifier }
    let name: String
    let bundleIdentifier: String
    let resignedBundleIdentifier: String
    let version: String
    let expirationDate: Date?

    var openURL: URL? { URL(string: "sidestore-\(resignedBundleIdentifier)://") }

    var appBundleURL: URL {
        LCSharedUtils.appGroupPath()
            .appendingPathComponent("Apps")
            .appendingPathComponent(resignedBundleIdentifier)
            .appendingPathComponent("App.app")
    }

    var daysLeft: Int? {
        guard let expirationDate else { return nil }
        let seconds = expirationDate.timeIntervalSinceNow
        return max(0, Int((seconds / 86400).rounded(.up)))
    }
}

@MainActor
final class SideStoreAppsModel: ObservableObject {
    static let shared = SideStoreAppsModel()

    @Published private(set) var apps: [SideStoreInstalledApp] = []
    private var icons: [String: UIImage] = [:]

    private var databaseURL: URL {
        LCSharedUtils.appGroupPath()
            .appendingPathComponent("Database")
            .appendingPathComponent("SideStore.sqlite")
    }

    var isAvailable: Bool { LCUtils.isAppGroupAltStoreLike() }

    func reload() {
        guard isAvailable else { apps = []; return }
        let url = databaseURL
        let ownBundleId = Bundle.main.bundleIdentifier ?? ""
        Task.detached(priority: .utility) {
            let loaded = Self.readApps(from: url)
                .filter { $0.resignedBundleIdentifier != ownBundleId && $0.bundleIdentifier != ownBundleId }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            await MainActor.run {
                if loaded != self.apps { self.apps = loaded }
                UnionAutoRefreshManager.shared.refreshIfNeeded(apps: loaded)
            }
        }
    }

    func icon(for app: SideStoreInstalledApp) -> UIImage? {
        if let cached = icons[app.id] { return cached }
        guard FileManager.default.fileExists(atPath: app.appBundleURL.path) else { return nil }
        let image = UIImage.generateIcon(forBundleURL: app.appBundleURL, style: .Original, hasBorder: false)
        icons[app.id] = image
        return image
    }

    /// The Apple Account signed in to the built-in SideStore, if any.
    nonisolated static func activeAppleID() -> String? {
        let url = LCSharedUtils.appGroupPath()
            .appendingPathComponent("Database")
            .appendingPathComponent("SideStore.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT ZAPPLEID FROM ZACCOUNT WHERE ZISACTIVEACCOUNT = 1 LIMIT 1", -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else { return nil }
        let appleID = String(cString: raw)
        return appleID.isEmpty ? nil : appleID
    }

    /// Reads SideStore's Core Data store directly (read-only).
    nonisolated private static func readApps(from url: URL) -> [SideStoreInstalledApp] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        let queries = [
            "SELECT ZNAME, ZBUNDLEIDENTIFIER, ZRESIGNEDBUNDLEIDENTIFIER, ZVERSION, ZEXPIRATIONDATE FROM ZINSTALLEDAPP WHERE ZISACTIVE = 1",
            "SELECT ZNAME, ZBUNDLEIDENTIFIER, ZRESIGNEDBUNDLEIDENTIFIER, ZVERSION, ZEXPIRATIONDATE FROM ZINSTALLEDAPP",
        ]
        for query in queries {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
                sqlite3_finalize(statement)
                continue
            }
            defer { sqlite3_finalize(statement) }
            var result: [SideStoreInstalledApp] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                func text(_ index: Int32) -> String {
                    guard let raw = sqlite3_column_text(statement, index) else { return "" }
                    return String(cString: raw)
                }
                let name = text(0)
                let bundleId = text(1)
                let resigned = text(2).isEmpty ? bundleId : text(2)
                guard !bundleId.isEmpty else { continue }
                let expiration: Date? = sqlite3_column_type(statement, 4) == SQLITE_NULL
                    ? nil
                    : Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 4))
                result.append(SideStoreInstalledApp(name: name.isEmpty ? bundleId : name,
                                                    bundleIdentifier: bundleId,
                                                    resignedBundleIdentifier: resigned,
                                                    version: text(3),
                                                    expirationDate: expiration))
            }
            return result
        }
        return []
    }
}

/// The divider and list of SideStore apps shown under the LiveContainer apps.
struct LCSideStoreAppsSection: View {
    @ObservedObject var model = SideStoreAppsModel.shared
    @ObservedObject var refresher = UnionAutoRefreshManager.shared
    let query: String
    let openSideStore: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    private var filtered: [SideStoreInstalledApp] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return model.apps }
        return model.apps.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed) || $0.bundleIdentifier.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        Group {
            if model.isAvailable && !filtered.isEmpty {
                VStack(spacing: 12) {
                    separator
                    ForEach(filtered) { app in
                        LCSideStoreAppBanner(app: app, icon: model.icon(for: app))
                    }
                }
                .padding(.horizontal)
                .padding(.bottom)
                .transition(.opacity)
            }
        }
        .onAppear { model.reload() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.reload() }
        }
    }

    private var separator: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                line
                Label("On your Home Screen", systemImage: "iphone")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                    .fixedSize()
                line
            }
            HStack {
                Text("Home Screen Apps")
                    .font(.system(.title3).bold())
                Spacer()
                if refresher.isRefreshing {
                    ProgressView()
                        .padding(.trailing, 6)
                } else {
                    Button {
                        refresher.refreshAll()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .accessibilityLabel("Refresh All Apps")
                    .padding(.trailing, 6)
                }
                Button {
                    withAnimation { DataManager.shared.model.selectedTab = .browse }
                } label: {
                    Label("Get Apps", systemImage: "bag")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            if refresher.isRefreshing || refresher.lastMessage != nil {
                Text(refresher.isRefreshing ? "Refreshing apps in the background…" : (refresher.lastMessage ?? ""))
                    .font(.footnote)
                    .foregroundColor(refresher.lastMessage?.hasPrefix("Refresh failed") == true ? .orange : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.top, 8)
    }

    private var line: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.35))
            .frame(height: 1)
    }
}

private struct LCSideStoreAppBanner: View {
    let app: SideStoreInstalledApp
    let icon: UIImage?

    private var expiryText: String {
        guard let days = app.daysLeft else { return app.version }
        let expiry: String
        switch days {
        case 0: expiry = "Expired"
        case 1: expiry = "Expires in 1 day"
        default: expiry = "Expires in \(days) days"
        }
        return app.version.isEmpty ? expiry : "\(app.version) • \(expiry)"
    }

    private var expiryColor: Color {
        guard let days = app.daysLeft else { return .secondary }
        if days <= 1 { return .red }
        if days <= 2 { return .orange }
        return .secondary
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let icon {
                    Image(uiImage: icon).resizable()
                } else {
                    Image("DefaultIcon").resizable()
                }
            }
            .scaledToFill()
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                Text(app.bundleIdentifier)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Text(expiryText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(expiryColor)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                if let url = app.openURL {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("Open")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 18)
                    .frame(minWidth: 76, minHeight: 32)
                    .background(Capsule().fill(Color(.tertiarySystemFill)))
            }
            .buttonStyle(BasicButtonStyle())
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color("AppBannerBG"))
        )
        .contextMenu {
            Button {
                if let url = app.openURL { UIApplication.shared.open(url) }
            } label: {
                Label("Open", systemImage: "arrow.up.forward.app")
            }
            Button {
                UIPasteboard.general.string = app.bundleIdentifier
            } label: {
                Label("Copy Bundle ID", systemImage: "doc.on.doc")
            }
        }
    }
}
