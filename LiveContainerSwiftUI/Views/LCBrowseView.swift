//
//  LCBrowseView.swift
//  LiveContainerSwiftUI
//
//  A SideStore-style Browse tab: every app from every added source in one
//  feed, with a detail page per app.
//

import Foundation
import SwiftUI

struct LCBrowseEntry: Identifiable, Hashable {
    let id: String
    let app: AltStoreSourceApp
    let source: AltStoreSource
    let sourceURL: URL
}

enum LCBrowseAppState: Equatable {
    case notInstalled
    case installed
    case updateAvailable
}

// MARK: - Shared helpers

@MainActor
enum LCBrowseActions {
    static func installedApp(bundleId: String, in model: SharedModel) -> LCAppModel? {
        if let app = model.apps.first(where: { $0.appInfo.bundleIdentifier() == bundleId }) {
            return app
        }
        if model.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            return model.hiddenApps.first(where: { $0.appInfo.bundleIdentifier() == bundleId })
        }
        return nil
    }

    static func state(for app: AltStoreSourceApp, in model: SharedModel) -> LCBrowseAppState {
        guard let installed = installedApp(bundleId: app.bundleIdentifier, in: model) else {
            return .notInstalled
        }
        if let latest = app.latestVersion?.version,
           let current = installed.appInfo.version(),
           latest.compare(current, options: .numeric) == .orderedDescending {
            return .updateAvailable
        }
        return .installed
    }

    static func install(_ url: URL) {
        withAnimation {
            DataManager.shared.model.selectedTab = .apps
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(name: NSNotification.InstallAppNotification, object: ["url": url])
        }
    }

    static func open(bundleId: String, in model: SharedModel) {
        guard let installed = installedApp(bundleId: bundleId, in: model),
              let relativePath = installed.appInfo.relativeBundlePath else { return }
        var components = URLComponents()
        components.scheme = "livecontainer"
        components.host = "livecontainer-launch"
        components.queryItems = [URLQueryItem(name: "bundle-name", value: relativePath)]
        guard let url = components.url else { return }
        model.selectedTab = .apps
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            model.deepLink = url
        }
    }

    static func formattedSize(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct LCBrowseTint {
    let color: Color
    init(app: AltStoreSourceApp, source: AltStoreSource, dynamicColors: Bool) {
        if dynamicColors {
            color = app.tintColor ?? source.tintColor ?? .accentColor
        } else {
            color = .accentColor
        }
    }
}

// MARK: - Get / Open / Update button

struct LCBrowseGetButton: View {
    let entry: LCBrowseEntry
    let tint: Color
    var large = false
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var missingDownload = false

    private var state: LCBrowseAppState {
        LCBrowseActions.state(for: entry.app, in: sharedModel)
    }

    private var title: String {
        switch state {
        case .notInstalled: return "FREE"
        case .installed: return "OPEN"
        case .updateAvailable: return "UPDATE"
        }
    }

    var body: some View {
        Button {
            switch state {
            case .installed:
                LCBrowseActions.open(bundleId: entry.app.bundleIdentifier, in: sharedModel)
            case .notInstalled, .updateAvailable:
                if let url = entry.app.latestVersion?.downloadURL {
                    LCBrowseActions.install(url)
                } else {
                    missingDownload = true
                }
            }
        } label: {
            Text(title)
                .font(.system(size: large ? 15 : 13, weight: .bold))
                .foregroundColor(.white)
                .lineLimit(1)
                .padding(.horizontal, large ? 22 : 14)
                .frame(minWidth: large ? 90 : 72, minHeight: large ? 34 : 30)
                .background(Capsule().fill(tint))
        }
        .buttonStyle(BasicButtonStyle())
        .alert("lc.common.error".loc, isPresented: $missingDownload) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text("lc.sources.error.missingDownload".loc)
        }
    }
}

// MARK: - Browse tab

struct LCBrowseView: View {
    @ObservedObject private var viewModel = AltStoreSourcesViewModel.shared
    @EnvironmentObject private var sharedModel: SharedModel
    @StateObject private var searchContext = SearchContext()
    @AppStorage("LCBrowseSourceFilter") private var sourceFilter = ""
    @State private var selectedEntry: LCBrowseEntry?

    private var allEntries: [LCBrowseEntry] {
        viewModel.sources.flatMap { item -> [LCBrowseEntry] in
            guard let source = item.source else { return [] }
            if !sourceFilter.isEmpty && item.url.absoluteString != sourceFilter { return [] }
            return source.apps.map { app in
                LCBrowseEntry(id: item.url.absoluteString + "#" + app.bundleIdentifier + "#" + app.name,
                              app: app, source: source, sourceURL: item.url)
            }
        }
    }

    private var entries: [LCBrowseEntry] {
        let query = searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter { entry in
            let app = entry.app
            return app.name.lowercased().contains(query)
                || app.bundleIdentifier.lowercased().contains(query)
                || (app.developerName?.lowercased().contains(query) ?? false)
                || (app.subtitle?.lowercased().contains(query) ?? false)
        }
    }

    private var isLoading: Bool {
        viewModel.isRefreshingAll || viewModel.sources.contains { $0.isLoading && $0.source == nil }
    }

    var body: some View {
        NavigationView {
            Group {
                if viewModel.sources.isEmpty {
                    emptyState(icon: "bag.badge.plus",
                               text: "Add a source to browse apps.",
                               showButton: true)
                } else if allEntries.isEmpty && isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            ForEach(entries) { entry in
                                LCBrowseCard(entry: entry)
                                    .contentShape(Rectangle())
                                    .onTapGesture { selectedEntry = entry }
                                    .padding(.horizontal)
                            }
                            if entries.isEmpty {
                                Text("lc.sources.section.noApps".loc)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: 160)
                            }
                        }
                        .padding(.vertical)
                    }
                    .refreshable {
                        await viewModel.refreshAllSources()
                    }
                }
            }
            .background(
                NavigationLink(
                    destination: Group {
                        if let selectedEntry {
                            LCBrowseAppDetailView(entry: selectedEntry)
                        }
                    },
                    isActive: Binding(
                        get: { selectedEntry != nil },
                        set: { if !$0 { selectedEntry = nil } }
                    )
                ) { EmptyView() }
                .hidden()
            )
            .navigationTitle("Browse")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    sourceMenu
                }
            }
            .searchable(text: $searchContext.query, placement: .navigationBarDrawer(displayMode: .always))
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            if sharedModel.selectedTab == .browse {
                viewModel.loadSourcesIfNeeded()
            }
        }
        .onChange(of: sharedModel.selectedTab) { tab in
            if tab == .browse {
                viewModel.loadSourcesIfNeeded()
            }
        }
    }

    private var sourceMenu: some View {
        Menu {
            Picker("Source", selection: $sourceFilter) {
                Text("All Sources").tag("")
                ForEach(viewModel.sources) { item in
                    Text(item.displayName).tag(item.url.absoluteString)
                }
            }
        } label: {
            Image(systemName: sourceFilter.isEmpty
                  ? "line.3.horizontal.decrease.circle"
                  : "line.3.horizontal.decrease.circle.fill")
        }
    }

    private func emptyState(icon: String, text: String, showButton: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if showButton {
                Button("Go to Sources") {
                    sharedModel.selectedTab = .sources
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Feed card

private struct LCBrowseCard: View {
    let entry: LCBrowseEntry
    @AppStorage("dynamicColors") private var dynamicColors = true
    @Environment(\.colorScheme) private var colorScheme

    private var tint: Color {
        LCBrowseTint(app: entry.app, source: entry.source, dynamicColors: dynamicColors).color
    }

    private var developer: String {
        entry.app.developerName?.isEmpty == false ? entry.app.developerName! : entry.source.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                SourceIconView(url: entry.app.iconURL)
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.app.name)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        if entry.app.isBeta {
                            Text("BETA")
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundColor(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange))
                        }
                    }
                    Text(developer)
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                LCBrowseGetButton(entry: entry, tint: tint)
            }

            if let subtitle = entry.app.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundColor(.primary.opacity(0.85))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !entry.app.screenshots.isEmpty {
                HStack(spacing: 10) {
                    ForEach(Array(entry.app.screenshots.prefix(2).enumerated()), id: \.offset) { _, url in
                        LCScreenshotView(url: url)
                            .frame(maxWidth: .infinity)
                    }
                    if entry.app.screenshots.count == 1 {
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(tint.opacity(colorScheme == .dark ? 0.28 : 0.18))
        )
    }
}

struct LCScreenshotView: View {
    let url: URL

    var body: some View {
        Color(.secondarySystemFill)
            .aspectRatio(9.0 / 19.5, contentMode: .fit)
            .overlay(
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        Color.clear
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

// MARK: - App detail page

struct LCBrowseAppDetailView: View {
    let entry: LCBrowseEntry
    @AppStorage("dynamicColors") private var dynamicColors = true
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var descriptionExpanded = false
    @State private var previewScreenshot: URL?

    private var app: AltStoreSourceApp { entry.app }

    private var tint: Color {
        LCBrowseTint(app: app, source: entry.source, dynamicColors: dynamicColors).color
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                VStack(alignment: .leading, spacing: 24) {
                    if !app.screenshots.isEmpty {
                        screenshots
                    }
                    if let description = app.description, !description.isEmpty {
                        descriptionSection(description)
                    }
                    if let latest = app.latestVersion {
                        whatsNew(latest)
                    }
                    information
                }
                .padding(.vertical, 20)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(app.name)
        .sheet(item: Binding(
            get: { previewScreenshot.map { IdentifiedURL(url: $0) } },
            set: { previewScreenshot = $0?.url }
        )) { item in
            LCScreenshotPager(urls: app.screenshots, start: item.url)
        }
    }

    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { proxy in
                SourceIconView(url: app.iconURL)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .blur(radius: 40)
                    .overlay(tint.opacity(0.35))
                    .clipped()
            }
            HStack(alignment: .center, spacing: 16) {
                SourceIconView(url: app.iconURL)
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                    Text(app.developerName ?? entry.source.name)
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.85))
                        .lineLimit(1)
                    LCBrowseGetButton(entry: entry, tint: tint, large: true)
                        .padding(.top, 6)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
        }
        .frame(height: 200)
        .clipped()
    }

    private var screenshots: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(app.screenshots.enumerated()), id: \.offset) { _, url in
                    LCScreenshotView(url: url)
                        .frame(height: 380)
                        .onTapGesture { previewScreenshot = url }
                }
            }
            .padding(.horizontal)
        }
    }

    private func descriptionSection(_ description: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(description)
                .font(.system(size: 15))
                .lineLimit(descriptionExpanded ? nil : 5)
                .fixedSize(horizontal: false, vertical: true)
            if !descriptionExpanded && description.count > 250 {
                Button("more") {
                    withAnimation { descriptionExpanded = true }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(tint)
            }
        }
        .padding(.horizontal)
    }

    private func whatsNew(_ latest: AltStoreSourceAppVersion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("What's New")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                if app.versions.count > 1 {
                    NavigationLink {
                        LCBrowseVersionHistoryView(entry: entry, tint: tint)
                    } label: {
                        Text("Version History")
                            .font(.system(size: 15))
                            .foregroundColor(tint)
                    }
                }
            }
            HStack {
                Text("Version \(latest.version)")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                Spacer()
                if let date = latest.releaseDate {
                    Text(date, style: .date)
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
            }
            if let notes = latest.localizedDescription, !notes.isEmpty {
                Text(notes)
                    .font(.system(size: 15))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal)
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Information")
                .font(.system(size: 20, weight: .bold))
            infoRow("Source", entry.source.name)
            if let developer = app.developerName, !developer.isEmpty {
                infoRow("Developer", developer)
            }
            if let version = app.latestVersion {
                infoRow("Version", version.buildVersion.map { "\(version.version) (\($0))" } ?? version.version)
                if let size = LCBrowseActions.formattedSize(version.size) {
                    infoRow("Size", size)
                }
            }
            infoRow("Bundle ID", app.bundleIdentifier)
            if let installed = LCBrowseActions.installedApp(bundleId: app.bundleIdentifier, in: sharedModel),
               let version = installed.appInfo.version() {
                infoRow("Installed", version)
            }
        }
        .padding(.horizontal)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .top) {
                Text(label).foregroundColor(.secondary)
                Spacer(minLength: 16)
                Text(value)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            .font(.system(size: 15))
            Divider()
        }
    }
}

private struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

private struct LCScreenshotPager: View {
    let urls: [URL]
    let start: URL
    @Environment(\.dismiss) private var dismiss
    @State private var selection = 0

    var body: some View {
        NavigationView {
            TabView(selection: $selection) {
                ForEach(Array(urls.enumerated()), id: \.offset) { index, url in
                    AsyncImage(url: url) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFit()
                        } else {
                            ProgressView()
                        }
                    }
                    .padding()
                    .tag(index)
                }
            }
            .tabViewStyle(.page)
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.done".loc) { dismiss() }
                }
            }
        }
        .onAppear {
            selection = urls.firstIndex(of: start) ?? 0
        }
    }
}

// MARK: - Version history

private struct LCBrowseVersionHistoryView: View {
    let entry: LCBrowseEntry
    let tint: Color

    var body: some View {
        List {
            ForEach(entry.app.versions) { version in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(version.buildVersion.map { "\(version.version) (\($0))" } ?? version.version)
                                .font(.system(size: 16, weight: .semibold))
                            HStack(spacing: 6) {
                                if let date = version.releaseDate {
                                    Text(date, style: .date)
                                }
                                if let size = LCBrowseActions.formattedSize(version.size) {
                                    Text("· \(size)")
                                }
                            }
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button {
                            LCBrowseActions.install(version.downloadURL)
                        } label: {
                            Text("GET")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .frame(minHeight: 28)
                                .background(Capsule().fill(tint))
                        }
                        .buttonStyle(BasicButtonStyle())
                    }
                    if let notes = version.localizedDescription, !notes.isEmpty {
                        Text(notes)
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("Version History")
        .navigationBarTitleDisplayMode(.inline)
    }
}
