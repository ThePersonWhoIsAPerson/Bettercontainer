//
//  LCBrowseView.swift
//  LiveContainerSwiftUI
//
//  The Browse tab: an App Store-style front page (LCBrowseHome), a list for
//  search, categories and single sources, and a detail page per app.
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
    /// Installed on the Home Screen by Union.
    case onHomeScreen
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

    @MainActor
    static func homeScreenApp(bundleId: String) -> UnionHomeScreenApp? {
        UnionHomeScreen.shared.app(forOriginal: bundleId)
    }

    /// Home Screen installs need Union's signing engine, which a second copy
    /// of Union doesn't run.
    static func canInstallToHomeScreen(in model: SharedModel) -> Bool {
        model.multiLCStatus != 2
    }

    @MainActor
    static func state(for app: AltStoreSourceApp, in model: SharedModel) -> LCBrowseAppState {
        guard let installed = installedApp(bundleId: app.bundleIdentifier, in: model) else {
            return homeScreenApp(bundleId: app.bundleIdentifier) != nil ? .onHomeScreen : .notInstalled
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

    /// Union signs the app with your Apple Account and installs it on the
    /// Home Screen itself; progress shows under Home Screen Apps.
    @MainActor
    static func installToHomeScreen(_ url: URL, name: String) {
        withAnimation { DataManager.shared.model.selectedTab = .apps }
        UnionHomeScreen.shared.install(from: url, name: name)
    }

    @MainActor
    static func openHomeScreenApp(bundleId: String) {
        guard let app = homeScreenApp(bundleId: bundleId) else { return }
        UnionWorkspace.open(bundleID: app.bundleID)
    }

    static func open(bundleId: String, in model: SharedModel) {
        guard let installed = installedApp(bundleId: bundleId, in: model),
              let relativePath = installed.appInfo.relativeBundlePath else { return }
        var components = URLComponents()
        components.scheme = "union"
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
    @ObservedObject private var homeScreenApps = UnionHomeScreen.shared
    @State private var missingDownload = false
    @State private var choosingDestination = false

    private var state: LCBrowseAppState {
        LCBrowseActions.state(for: entry.app, in: sharedModel)
    }

    private var title: String {
        switch state {
        case .notInstalled: return "Get"
        case .installed, .onHomeScreen: return "Open"
        case .updateAvailable: return "Update"
        }
    }

    private func get() {
        guard entry.app.latestVersion?.downloadURL != nil else {
            missingDownload = true
            return
        }
        if state == .notInstalled, LCBrowseActions.canInstallToHomeScreen(in: sharedModel) {
            choosingDestination = true
        } else if let url = entry.app.latestVersion?.downloadURL {
            LCBrowseActions.install(url)
        }
    }

    var body: some View {
        Button {
            switch state {
            case .installed:
                LCBrowseActions.open(bundleId: entry.app.bundleIdentifier, in: sharedModel)
            case .onHomeScreen:
                LCBrowseActions.openHomeScreenApp(bundleId: entry.app.bundleIdentifier)
            case .notInstalled, .updateAvailable:
                get()
            }
        } label: {
            // App Store style: grey pill with tinted text in lists,
            // filled pill on the app page.
            Text(title)
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(large ? .white : tint)
                .lineLimit(1)
                .padding(.horizontal, 18)
                .frame(minWidth: 76, minHeight: 32)
                .background(Capsule().fill(large ? tint : Color(.tertiarySystemFill)))
        }
        .buttonStyle(BasicButtonStyle())
        .confirmationDialog("Get \(entry.app.name)", isPresented: $choosingDestination, titleVisibility: .visible) {
            Button("Install in Union") {
                if let url = entry.app.latestVersion?.downloadURL { LCBrowseActions.install(url) }
            }
            Button("Add to Home Screen") {
                if let url = entry.app.latestVersion?.downloadURL { LCBrowseActions.installToHomeScreen(url, name: entry.app.name) }
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: {
            Text("In Union: runs inside Union, never expires and doesn't use an app slot.\nHome Screen: signed with your Apple Account; uses one of your 3 app slots and is refreshed by Union every 7 days.")
        }
        .alert("lc.common.error".loc, isPresented: $missingDownload) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text("lc.sources.error.missingDownload".loc)
        }
    }
}

// MARK: - Liquid Glass

extension View {
    /// Liquid Glass on iOS 26 when the system uses it, frosted material otherwise.
    @ViewBuilder
    func lcGlass<S: Shape>(_ shape: S, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
            self.glassEffect(Glass.regular.tint(tint).interactive(), in: shape)
        } else {
            self
                .background(shape.fill(tint ?? Color.clear))
                .background(.ultraThinMaterial, in: shape)
        }
    }

    @ViewBuilder
    func lcGlassID(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

extension View {
    @ViewBuilder
    func lcDismissKeyboardOnScroll() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }
}

private struct LCGlassContainer<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
            GlassEffectContainer(spacing: 8) { content }
        } else {
            content
        }
    }
}

// MARK: - Categories

struct LCBrowseCategory: Identifiable, Hashable {
    let id: String
    let title: String
    let icon: String

    static let all = LCBrowseCategory(id: "all", title: "Discover", icon: "sparkles")
    static let games = LCBrowseCategory(id: "games", title: "Games", icon: "gamecontroller.fill")
    static let apps = LCBrowseCategory(id: "apps", title: "Apps", icon: "square.stack.3d.up.fill")

    /// AltStore source categories, in App Store order.
    static let known: [(String, String, String)] = [
        ("utilities", "Utilities", "wrench.and.screwdriver.fill"),
        ("entertainment", "Entertainment", "tv.fill"),
        ("social", "Social", "bubble.left.and.bubble.right.fill"),
        ("photo-video", "Photo & Video", "camera.fill"),
        ("lifestyle", "Lifestyle", "heart.fill"),
        ("developer", "Developer", "hammer.fill"),
        ("other", "Other", "ellipsis.circle.fill"),
    ]

    func matches(_ app: AltStoreSourceApp) -> Bool {
        switch id {
        case "all": return true
        case "games": return app.category == "games"
        case "apps": return app.category != "games"
        default: return app.category == id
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
    @State private var category: LCBrowseCategory = .all
    /// "See All" from a front-page shelf (Top Apps, New & Updated, ...).
    @State private var shelf: LCBrowseShelf?
    @State private var isManagingSources = false
    @State private var errorMessage: String?
    @State private var handledInitialLink = false
    @FocusState private var searchFocused: Bool
    @Namespace private var glassNamespace

    private var sourceEntries: [LCBrowseEntry] {
        viewModel.sources.flatMap { item -> [LCBrowseEntry] in
            guard let source = item.source else { return [] }
            if !sourceFilter.isEmpty && item.url.absoluteString != sourceFilter { return [] }
            return source.apps.map { app in
                LCBrowseEntry(id: item.url.absoluteString + "#" + app.bundleIdentifier + "#" + app.name,
                              app: app, source: source, sourceURL: item.url)
            }
        }
    }

    private var categories: [LCBrowseCategory] {
        let present = Set(sourceEntries.compactMap { $0.app.category })
        var list: [LCBrowseCategory] = [.all]
        if present.contains("games") { list.append(.games) }
        for (id, title, icon) in LCBrowseCategory.known where present.contains(id) {
            list.append(LCBrowseCategory(id: id, title: title, icon: icon))
        }
        return list
    }

    private var trimmedQuery: String {
        searchContext.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var entries: [LCBrowseEntry] {
        let query = searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (shelf?.entries ?? sourceEntries).filter { entry in
            let app = entry.app
            guard category.matches(app) else { return false }
            guard !query.isEmpty else { return true }
            return app.name.lowercased().contains(query)
                || app.bundleIdentifier.lowercased().contains(query)
                || (app.developerName?.lowercased().contains(query) ?? false)
                || (app.subtitle?.lowercased().contains(query) ?? false)
        }
    }

    /// The App Store-style front page shows when nothing narrows the list.
    private var showsHome: Bool {
        trimmedQuery.isEmpty && category == .all && sourceFilter.isEmpty && shelf == nil
    }

    /// Back to the front page: clears the search, category, source and shelf.
    private func goHome() {
        searchFocused = false
        withAnimation(.easeInOut(duration: 0.2)) {
            searchContext.query = ""
            category = .all
            sourceFilter = ""
            shelf = nil
        }
    }

    private var isLoading: Bool {
        viewModel.isRefreshingAll || viewModel.sources.contains { $0.isLoading && $0.source == nil }
    }

    var body: some View {
        NavigationView {
            Group {
                if viewModel.sources.isEmpty {
                    emptyState
                } else if sourceEntries.isEmpty && isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if showsHome {
                    LCBrowseHome(
                        entries: sourceEntries,
                        categories: categories,
                        sources: viewModel.sources.compactMap { item in
                            item.source.map { LCBrowseHomeSource(url: item.url, source: $0) }
                        },
                        onSelect: { entry in
                            searchFocused = false
                            selectedEntry = entry
                        },
                        onCategory: { item in
                            withAnimation(.easeInOut(duration: 0.2)) { category = item }
                        },
                        onSource: { url in
                            withAnimation { sourceFilter = url.absoluteString }
                        },
                        onSeeAll: { item in
                            withAnimation(.easeInOut(duration: 0.2)) { shelf = item }
                        }
                    )
                    .lcDismissKeyboardOnScroll()
                    .refreshable { await viewModel.refreshAllSources() }
                } else {
                    feed
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if !viewModel.sources.isEmpty {
                    topBar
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isManagingSources = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Source")
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .sheet(isPresented: $isManagingSources) {
            ManageSourcesSheet(viewModel: viewModel, isPresented: $isManagingSources) { raw in
                await addSource(raw)
            }
        }
        .alert("lc.common.error".loc, isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } })
        ) {
            Button("lc.common.ok".loc, role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .onAppear {
            if sharedModel.selectedTab == .browse {
                viewModel.loadSourcesIfNeeded()
                if !handledInitialLink, let link = sharedModel.deepLink {
                    handledInitialLink = true
                    sharedModel.deepLink = nil
                    handleURL(link)
                }
            }
        }
        .onChange(of: sharedModel.selectedTab) { tab in
            if tab == .browse {
                viewModel.loadSourcesIfNeeded()
            }
        }
        .onChange(of: sharedModel.deepLink) { link in
            guard sharedModel.selectedTab == .browse, let link, link.host == "source" else { return }
            sharedModel.deepLink = nil
            handleURL(link)
        }
        .onChange(of: categories) { list in
            if !list.contains(category) { category = .all }
        }
    }

    // MARK: Feed

    private var groupedEntries: [(url: URL, name: String, entries: [LCBrowseEntry])] {
        var order: [URL] = []
        var groups: [URL: [LCBrowseEntry]] = [:]
        for entry in entries {
            if groups[entry.sourceURL] == nil { order.append(entry.sourceURL) }
            groups[entry.sourceURL, default: []].append(entry)
        }
        return order.compactMap { url in
            guard let list = groups[url], let first = list.first else { return nil }
            return (url, first.source.name, list)
        }
    }

    private var feed: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                if let shelf {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(shelf.title)
                            .font(.system(size: 28, weight: .bold))
                            .padding(.horizontal, 20)
                            .padding(.bottom, 4)
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            LCBrowseRow(entry: entry, showsDivider: index < entries.count - 1)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    searchFocused = false
                                    selectedEntry = entry
                                }
                        }
                    }
                }
                ForEach(shelf == nil ? groupedEntries : [], id: \.url) { group in
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            withAnimation {
                                let key = group.url.absoluteString
                                sourceFilter = sourceFilter == key ? "" : key
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(group.name)
                                    .font(.system(size: 22, weight: .bold))
                                    .lineLimit(1)
                                Image(systemName: sourceFilter.isEmpty ? "chevron.right" : "xmark.circle.fill")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundColor(.secondary)
                            }
                            .foregroundColor(.primary)
                        }
                        .buttonStyle(BasicButtonStyle())
                        .padding(.horizontal, 20)
                        .padding(.bottom, 4)

                        ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                            LCBrowseRow(entry: entry, showsDivider: index < group.entries.count - 1)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    searchFocused = false
                                    selectedEntry = entry
                                }
                        }
                    }
                }
                if entries.isEmpty {
                    Text(trimmedQuery.isEmpty ? "No apps in this category." : "No results for “\(trimmedQuery)”.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 160)
                }
            }
            .padding(.vertical, 12)
        }
        .lcDismissKeyboardOnScroll()
        .refreshable {
            await viewModel.refreshAllSources()
        }
    }

    // MARK: Top bar (back + search, then categories)

    private var topBar: some View {
        VStack(spacing: 8) {
            LCGlassContainer {
                HStack(spacing: 8) {
                    if !showsHome {
                        Button(action: goHome) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.primary)
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(BasicButtonStyle())
                        .lcGlass(Circle())
                        .accessibilityLabel("Back")
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                    searchField
                }
            }
            .padding(.horizontal)
            if trimmedQuery.isEmpty && shelf == nil && categories.count > 1 {
                categoryChips
            }
        }
        .padding(.vertical, 8)
        .animation(.easeInOut(duration: 0.2), value: showsHome)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("Search apps", text: $searchContext.query)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { searchFocused = false }
            if !searchContext.query.isEmpty {
                Button {
                    searchContext.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(BasicButtonStyle())
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .frame(maxWidth: .infinity)
        .lcGlass(Capsule())
        .lcGlassID("search", in: glassNamespace)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(categories.filter { $0 != .all }) { item in
                    let selected = item == category
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { category = selected ? .all : item }
                    } label: {
                        Label(item.title, systemImage: item.icon)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(selected ? .white : .primary)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(BasicButtonStyle())
                    .lcGlass(Capsule(), tint: selected ? .accentColor : nil)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 2)
        }
    }

    // MARK: Sources

    private var sourceMenu: some View {
        Menu {
            Picker("Source", selection: $sourceFilter) {
                Text("All Sources").tag("")
                ForEach(viewModel.sources) { item in
                    Text(item.displayName).tag(item.url.absoluteString)
                }
            }
            Divider()
            Button {
                isManagingSources = true
            } label: {
                Label("Manage Sources", systemImage: "books.vertical")
            }
        } label: {
            Image(systemName: sourceFilter.isEmpty
                  ? "line.3.horizontal.decrease.circle"
                  : "line.3.horizontal.decrease.circle.fill")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bag.badge.plus")
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text("Add a source to browse apps.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Add Source") {
                isManagingSources = true
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @MainActor
    private func addSource(_ raw: String) async -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let error = await viewModel.addSource(from: trimmed) {
            errorMessage = error
            return false
        }
        return true
    }

    /// union://source?url=... adds a source.
    private func handleURL(_ url: URL) {
        guard url.host == "source",
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "url" })?.value else { return }
        viewModel.loadSourcesIfNeeded()
        Task { _ = await addSource(value) }
    }
}

// MARK: - Feed row (App Store list style)

private struct LCBrowseRow: View {
    let entry: LCBrowseEntry
    let showsDivider: Bool
    @AppStorage("dynamicColors") private var dynamicColors = true

    private var tint: Color {
        LCBrowseTint(app: entry.app, source: entry.source, dynamicColors: dynamicColors).color
    }

    private var subtitle: String {
        if let subtitle = entry.app.subtitle, !subtitle.isEmpty { return subtitle }
        if let developer = entry.app.developerName, !developer.isEmpty { return developer }
        return entry.source.name
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            SourceIconView(url: entry.app.iconURL)
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                )
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(entry.app.name)
                            .font(.system(size: 17))
                            .foregroundColor(.primary)
                            .lineLimit(2)
                        if entry.app.isBeta {
                            Text("BETA")
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundColor(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange))
                        }
                    }
                    Text(subtitle)
                        .font(.system(size: 15))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                LCBrowseGetButton(entry: entry, tint: tint)
            }
            .padding(.vertical, 14)
            .overlay(alignment: .bottom) {
                if showsDivider {
                    Divider()
                }
            }
        }
        .padding(.horizontal, 20)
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

// MARK: - App detail page (App Store layout)

struct LCBrowseAppDetailView: View {
    let entry: LCBrowseEntry
    @AppStorage("dynamicColors") private var dynamicColors = true
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var descriptionExpanded = false
    @State private var notesExpanded = false
    @State private var previewScreenshot: URL?

    private var app: AltStoreSourceApp { entry.app }

    private var tint: Color {
        LCBrowseTint(app: app, source: entry.source, dynamicColors: dynamicColors).color
    }

    private var categoryInfo: (title: String, icon: String)? {
        guard let id = app.category else { return nil }
        if id == "games" { return ("Games", "gamecontroller.fill") }
        if let match = LCBrowseCategory.known.first(where: { $0.0 == id }) {
            return (match.1, match.2)
        }
        return (id.capitalized, "square.grid.2x2.fill")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 20)
                Divider().padding(.horizontal, 20)
                infoStrip
                Divider().padding(.horizontal, 20)
                VStack(alignment: .leading, spacing: 32) {
                    if let latest = app.latestVersion {
                        whatsNew(latest)
                    }
                    if !app.screenshots.isEmpty {
                        preview
                    }
                    if let description = app.description, !description.isEmpty {
                        descriptionSection(description)
                    }
                    information
                }
                .padding(.vertical, 24)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if #available(iOS 16.0, *) {
                    ShareLink(item: app.latestVersion?.downloadURL ?? entry.sourceURL) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .sheet(item: Binding(
            get: { previewScreenshot.map { IdentifiedURL(url: $0) } },
            set: { previewScreenshot = $0?.url }
        )) { item in
            LCScreenshotPager(urls: app.screenshots, start: item.url)
        }
    }

    // Big icon, name, subtitle, GET.
    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            SourceIconView(url: app.iconURL)
                .frame(width: 118, height: 118)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
                )
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 22, weight: .bold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if app.isBeta {
                        Text("BETA")
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange))
                    }
                }
                Text(app.subtitle?.isEmpty == false ? app.subtitle! : (app.developerName ?? entry.source.name))
                    .font(.system(size: 15))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 10)
                LCBrowseGetButton(entry: entry, tint: tint)
            }
            .frame(minHeight: 118, alignment: .topLeading)
            Spacer(minLength: 0)
        }
    }

    // VERSION | SIZE | CATEGORY | DEVELOPER | SOURCE
    private var infoStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                if let latest = app.latestVersion {
                    infoColumn(title: "VERSION", value: Text(latest.version), caption: latest.buildVersion.map { "Build \($0)" } ?? "Latest")
                    if let size = latest.size, size > 0 {
                        let parts = (LCBrowseActions.formattedSize(size) ?? "").split(separator: " ", maxSplits: 1)
                        columnDivider
                        infoColumn(title: "SIZE", value: Text(String(parts.first ?? "")), caption: parts.count > 1 ? String(parts[1]) : "")
                    }
                }
                if let categoryInfo {
                    columnDivider
                    infoColumn(title: "CATEGORY", value: Text(Image(systemName: categoryInfo.icon)), caption: categoryInfo.title)
                }
                if let developer = app.developerName, !developer.isEmpty {
                    columnDivider
                    infoColumn(title: "DEVELOPER", value: Text(Image(systemName: "person.crop.square")), caption: developer)
                }
                columnDivider
                infoColumn(title: "SOURCE", value: Text(Image(systemName: "books.vertical.fill")), caption: entry.source.name)
            }
            .padding(.horizontal, 8)
        }
        .padding(.vertical, 14)
    }

    private func infoColumn(title: String, value: Text, caption: String) -> some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            value
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Text(caption)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .frame(width: 118)
        .padding(.horizontal, 4)
    }

    private var columnDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.15))
            .frame(width: 0.5, height: 44)
    }

    private func whatsNew(_ latest: AltStoreSourceAppVersion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink {
                LCBrowseVersionHistoryView(entry: entry, tint: tint)
            } label: {
                HStack(spacing: 6) {
                    Text("What’s New")
                        .font(.system(size: 22, weight: .bold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .foregroundColor(.primary)
            }
            .buttonStyle(BasicButtonStyle())
            HStack {
                Text("Version \(latest.version)")
                Spacer()
                if let date = latest.releaseDate {
                    Text(Self.relativeFormatter.localizedString(for: date, relativeTo: Date()))
                }
            }
            .font(.system(size: 15))
            .foregroundColor(.secondary)
            if let notes = latest.localizedDescription, !notes.isEmpty {
                expandableText(notes, lines: 3, expanded: $notesExpanded)
            }
        }
        .padding(.horizontal, 20)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preview")
                .font(.system(size: 22, weight: .bold))
                .padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(app.screenshots.enumerated()), id: \.offset) { _, url in
                        LCScreenshotView(url: url)
                            .frame(height: 420)
                            .onTapGesture { previewScreenshot = url }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func descriptionSection(_ description: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            expandableText(description, lines: 4, expanded: $descriptionExpanded)
            Text(app.developerName ?? entry.source.name)
                .font(.system(size: 15))
                .foregroundColor(tint)
        }
        .padding(.horizontal, 20)
    }

    private func expandableText(_ text: String, lines: Int, expanded: Binding<Bool>) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Text(text)
                .font(.system(size: 16))
                .lineLimit(expanded.wrappedValue ? nil : lines)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !expanded.wrappedValue && (text.count > lines * 45 || text.filter({ $0 == "\n" }).count >= lines) {
                Button("more") {
                    withAnimation { expanded.wrappedValue = true }
                }
                .font(.system(size: 16))
                .foregroundColor(tint)
                .padding(.leading, 28)
                .background(
                    LinearGradient(colors: [Color(.systemBackground).opacity(0), Color(.systemBackground)],
                                   startPoint: .leading, endPoint: UnitPoint(x: 0.35, y: 0.5))
                )
            }
        }
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Information")
                .font(.system(size: 22, weight: .bold))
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
            if let categoryInfo {
                infoRow("Category", categoryInfo.title)
            }
            infoRow("Bundle ID", app.bundleIdentifier)
            if let installed = LCBrowseActions.installedApp(bundleId: app.bundleIdentifier, in: sharedModel),
               let version = installed.appInfo.version() {
                infoRow("Installed", version)
            }
        }
        .padding(.horizontal, 20)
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

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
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

/// A front-page shelf opened as a full list ("See All").
struct LCBrowseShelf: Equatable {
    let title: String
    let entries: [LCBrowseEntry]
}
