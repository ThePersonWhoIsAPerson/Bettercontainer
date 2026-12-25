//
//  UnionLauncherView.swift
//  LiveContainerSwiftUI
//
//  An editable, SpringBoard-style launcher for the apps you run INSIDE Union.
//
//  This is Union's own in-app Home Screen — a real, configurable grid of your
//  guest apps with movable icons, folders, custom layouts and themed wallpaper,
//  saved persistently. Tapping an icon drives the same deep-link launch path the
//  app uses for union://livecontainer-launch (see LCTabView.dispatchURL), so it
//  genuinely starts the guest.
//
//  Honest scope: this is Union's own screen, not the system Home Screen. iOS does
//  not let a sandboxed app re-theme or rearrange the real SpringBoard (that needs
//  a jailbreak). Everything here is native and sandbox-legal.
//

import SwiftUI
import UIKit

/// A guest app's icon, or a default placeholder. IconImageView needs a non-optional UIImage.
private func unionIcon(_ app: LCAppModel?, dark: Bool) -> UIImage {
    app?.appInfo.iconIsDarkIcon(dark) ?? (UIImage(named: "DefaultIcon") ?? UIImage())
}

// MARK: - Model

struct UnionLauncherFolder: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var bundleIds: [String]
}

/// A grid slot is either a single app (bundleId set) or a folder.
struct UnionLauncherSlot: Codable, Identifiable, Hashable {
    var id = UUID()
    var bundleId: String? = nil
    var folder: UnionLauncherFolder? = nil
    var isFolder: Bool { folder != nil }
}

enum UnionLauncherTheme: String, Codable, CaseIterable, Identifiable {
    case graphite, ocean, sunset, forest, grape, mono
    var id: String { rawValue }
    var label: String {
        switch self {
        case .graphite: return "Graphite"
        case .ocean: return "Ocean"
        case .sunset: return "Sunset"
        case .forest: return "Forest"
        case .grape: return "Grape"
        case .mono: return "Mono"
        }
    }
    var colors: [Color] {
        switch self {
        case .graphite: return [Color(red: 0.16, green: 0.17, blue: 0.20), Color(red: 0.07, green: 0.07, blue: 0.09)]
        case .ocean:    return [Color(red: 0.05, green: 0.25, blue: 0.45), Color(red: 0.02, green: 0.09, blue: 0.20)]
        case .sunset:   return [Color(red: 0.55, green: 0.18, blue: 0.28), Color(red: 0.20, green: 0.07, blue: 0.18)]
        case .forest:   return [Color(red: 0.07, green: 0.30, blue: 0.20), Color(red: 0.03, green: 0.12, blue: 0.09)]
        case .grape:    return [Color(red: 0.28, green: 0.14, blue: 0.42), Color(red: 0.10, green: 0.05, blue: 0.20)]
        case .mono:     return [Color(red: 0.12, green: 0.12, blue: 0.12), Color(red: 0.02, green: 0.02, blue: 0.02)]
        }
    }
}

// MARK: - Store

final class UnionLauncherStore: ObservableObject {
    @Published var slots: [UnionLauncherSlot] = []
    @Published var theme: UnionLauncherTheme = .graphite

    private let slotsKey = "union.launcher.slots.v1"
    private let themeKey = "union.launcher.theme.v1"

    init() { load() }

    func load() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: slotsKey),
           let decoded = try? JSONDecoder().decode([UnionLauncherSlot].self, from: data) {
            slots = decoded
        }
        if let raw = d.string(forKey: themeKey), let t = UnionLauncherTheme(rawValue: raw) {
            theme = t
        }
    }

    func save() {
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(slots) { d.set(data, forKey: slotsKey) }
        d.set(theme.rawValue, forKey: themeKey)
    }

    func setTheme(_ t: UnionLauncherTheme) { theme = t; save() }

    /// Every bundleId currently placed somewhere (top level or in a folder).
    private func placed() -> Set<String> {
        var set = Set<String>()
        for slot in slots {
            if let b = slot.bundleId { set.insert(b) }
            if let f = slot.folder { f.bundleIds.forEach { set.insert($0) } }
        }
        return set
    }

    /// Reconcile the saved layout with what's actually installed in Union:
    /// drop missing apps, append newly installed ones at the end.
    func sync(installed: [String]) {
        let have = Set(installed)
        slots = slots.compactMap { slot in
            if let b = slot.bundleId { return have.contains(b) ? slot : nil }
            if var f = slot.folder {
                f.bundleIds = f.bundleIds.filter { have.contains($0) }
                if f.bundleIds.isEmpty { return nil }
                var s = slot; s.folder = f; return s
            }
            return nil
        }
        let now = placed()
        for b in installed where !now.contains(b) {
            slots.append(UnionLauncherSlot(bundleId: b))
        }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        slots.move(fromOffsets: source, toOffset: destination)
        save()
    }

    func newFolder() {
        slots.append(UnionLauncherSlot(folder: UnionLauncherFolder(name: "Folder", bundleIds: [])))
        save()
    }

    func deleteSlot(_ slot: UnionLauncherSlot) {
        // If it's a folder, its apps return to the top level.
        if let f = slot.folder {
            slots.removeAll { $0.id == slot.id }
            for b in f.bundleIds { slots.append(UnionLauncherSlot(bundleId: b)) }
        } else {
            slots.removeAll { $0.id == slot.id }
        }
        save()
    }

    func rename(folderId: UUID, to name: String) {
        guard let i = slots.firstIndex(where: { $0.folder?.id == folderId }) else { return }
        slots[i].folder?.name = name
        save()
    }

    /// Move a top-level app into a folder.
    func addToFolder(bundleId: String, folderId: UUID) {
        slots.removeAll { $0.bundleId == bundleId }
        guard let i = slots.firstIndex(where: { $0.folder?.id == folderId }) else { return }
        if slots[i].folder?.bundleIds.contains(bundleId) == false {
            slots[i].folder?.bundleIds.append(bundleId)
        }
        save()
    }

    /// Take an app out of a folder, back to the top level.
    func removeFromFolder(bundleId: String, folderId: UUID) {
        guard let i = slots.firstIndex(where: { $0.folder?.id == folderId }) else { return }
        slots[i].folder?.bundleIds.removeAll { $0 == bundleId }
        slots.append(UnionLauncherSlot(bundleId: bundleId))
        save()
    }

    func folder(_ id: UUID) -> UnionLauncherFolder? {
        slots.first(where: { $0.folder?.id == id })?.folder
    }

    /// Top-level bundleIds not in any folder (candidates to add to a folder).
    func topLevelApps() -> [String] { slots.compactMap { $0.bundleId } }
}

// MARK: - View

struct UnionLauncherView: View {
    @ObservedObject private var sharedModel = DataManager.shared.model
    @StateObject private var store = UnionLauncherStore()
    @Environment(\.colorScheme) private var colorScheme

    @State private var editing = false
    @State private var openFolderId: UUID?
    @State private var showThemes = false

    private var darkIcon: Bool { colorScheme == .dark }

    private var apps: [LCAppModel] {
        sharedModel.apps + (sharedModel.isHiddenAppUnlocked ? sharedModel.hiddenApps : [])
    }

    private func model(_ bundleId: String) -> LCAppModel? {
        apps.first { $0.appInfo.bundleIdentifier() == bundleId }
    }

    private func launch(_ bundleId: String) {
        var c = URLComponents()
        c.scheme = "union"
        c.host = "livecontainer-launch"
        c.queryItems = [URLQueryItem(name: "bundle-name", value: bundleId)]
        guard let url = c.url else { return }
        sharedModel.selectedTab = .apps
        sharedModel.deepLink = url
    }

    private let columns = [GridItem(.adaptive(minimum: 78, maximum: 110), spacing: 18)]

    var body: some View {
        ZStack {
            LinearGradient(gradient: Gradient(colors: store.theme.colors),
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            if store.slots.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2").font(.largeTitle).foregroundColor(.white.opacity(0.7))
                    Text("No apps in Union yet").foregroundColor(.white.opacity(0.8))
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(store.slots) { slot in cell(slot) }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("Launcher")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showThemes = true } label: { Image(systemName: "paintpalette") }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(editing ? "Done" : "Edit") { editing.toggle() }
            }
        }
        .onAppear { store.sync(installed: apps.compactMap { $0.appInfo.bundleIdentifier() }) }
        .sheet(isPresented: $editing) { editSheet }
        .sheet(isPresented: $showThemes) { themeSheet }
        .sheet(item: Binding(get: { openFolderId.map { IDWrap(id: $0) } },
                             set: { openFolderId = $0?.id })) { wrap in
            folderSheet(wrap.id)
        }
    }

    private struct IDWrap: Identifiable { let id: UUID }

    // MARK: Grid cells

    @ViewBuilder private func cell(_ slot: UnionLauncherSlot) -> some View {
        if let folder = slot.folder {
            Button { if !editing { openFolderId = folder.id } } label: {
                VStack(spacing: 6) {
                    folderTile(folder)
                    Text(folder.name).font(.caption2).foregroundColor(.white).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
        } else if let bundleId = slot.bundleId {
            Button { if !editing { launch(bundleId) } } label: {
                VStack(spacing: 6) {
                    IconImageView(icon: unionIcon(model(bundleId), dark: darkIcon))
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text(model(bundleId)?.appInfo.displayName() ?? bundleId)
                        .font(.caption2).foregroundColor(.white).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func folderTile(_ folder: UnionLauncherFolder) -> some View {
        let first = Array(folder.bundleIds.prefix(4))
        return RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.white.opacity(0.18))
            .frame(width: 60, height: 60)
            .overlay(
                LazyVGrid(columns: [GridItem(.fixed(22), spacing: 3), GridItem(.fixed(22), spacing: 3)], spacing: 3) {
                    ForEach(first, id: \.self) { b in
                        IconImageView(icon: unionIcon(model(b), dark: darkIcon))
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                .padding(6)
            )
    }

    // MARK: Edit layout sheet

    private var editSheet: some View {
        NavigationView {
            Form {
                Section {
                    Button { store.newFolder() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                } footer: {
                    Text("Drag the handles to rearrange. Open a folder to add or remove apps. Deleting a folder returns its apps to the grid.")
                }
                Section("Layout") {
                    ForEach(store.slots) { slot in
                        HStack {
                            if let folder = slot.folder {
                                Image(systemName: "folder.fill").foregroundColor(.orange)
                                Text(folder.name)
                                Spacer()
                                Text("\(folder.bundleIds.count)").foregroundColor(.secondary)
                            } else if let b = slot.bundleId {
                                IconImageView(icon: unionIcon(model(b), dark: darkIcon))
                                    .frame(width: 32, height: 32)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                Text(model(b)?.appInfo.displayName() ?? b).lineLimit(1)
                            }
                        }
                    }
                    .onMove { store.move(from: $0, to: $1) }
                    .onDelete { idx in idx.map { store.slots[$0] }.forEach { store.deleteSlot($0) } }
                }
            }
            .navigationTitle("Edit Layout")
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.editMode, .constant(.active))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { editing = false }
                }
            }
        }
    }

    // MARK: Folder sheet

    private func folderSheet(_ folderId: UUID) -> some View {
        FolderDetailView(folderId: folderId, store: store, apps: apps, darkIcon: darkIcon, launch: launch)
    }

    // MARK: Theme sheet

    private var themeSheet: some View {
        NavigationView {
            List(UnionLauncherTheme.allCases) { t in
                Button {
                    store.setTheme(t); showThemes = false
                } label: {
                    HStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(LinearGradient(gradient: Gradient(colors: t.colors), startPoint: .top, endPoint: .bottom))
                            .frame(width: 44, height: 28)
                        Text(t.label)
                        Spacer()
                        if store.theme == t { Image(systemName: "checkmark").foregroundColor(.accentColor) }
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Wallpaper")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - Folder detail

private struct FolderDetailView: View {
    let folderId: UUID
    @ObservedObject var store: UnionLauncherStore
    let apps: [LCAppModel]
    let darkIcon: Bool
    let launch: (String) -> Void

    @State private var name: String = ""
    @State private var showAdd = false

    private func model(_ bundleId: String) -> LCAppModel? {
        apps.first { $0.appInfo.bundleIdentifier() == bundleId }
    }

    var body: some View {
        NavigationView {
            Form {
                Section("Name") {
                    TextField("Folder name", text: $name)
                        .onSubmit { store.rename(folderId: folderId, to: name) }
                }
                Section("Apps in this folder") {
                    let folder = store.folder(folderId)
                    if let folder, !folder.bundleIds.isEmpty {
                        ForEach(folder.bundleIds, id: \.self) { b in
                            HStack {
                                IconImageView(icon: unionIcon(model(b), dark: darkIcon))
                                    .frame(width: 32, height: 32)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                Text(model(b)?.appInfo.displayName() ?? b).lineLimit(1)
                                Spacer()
                                Button { launch(b) } label: { Image(systemName: "play.fill") }
                                    .buttonStyle(.borderless)
                                Button(role: .destructive) {
                                    store.removeFromFolder(bundleId: b, folderId: folderId)
                                } label: { Image(systemName: "arrow.up.left.square") }
                                    .buttonStyle(.borderless)
                            }
                        }
                    } else {
                        Text("Empty — add apps below.").foregroundColor(.secondary)
                    }
                }
                Section {
                    Button { showAdd = true } label: { Label("Add apps", systemImage: "plus") }
                }
            }
            .navigationTitle("Folder")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { name = store.folder(folderId)?.name ?? "Folder" }
            .onDisappear { store.rename(folderId: folderId, to: name) }
            .sheet(isPresented: $showAdd) {
                AddToFolderView(folderId: folderId, store: store, apps: apps, darkIcon: darkIcon)
            }
        }
    }
}

private struct AddToFolderView: View {
    let folderId: UUID
    @ObservedObject var store: UnionLauncherStore
    let apps: [LCAppModel]
    let darkIcon: Bool
    @Environment(\.presentationMode) private var presentation

    private func model(_ bundleId: String) -> LCAppModel? {
        apps.first { $0.appInfo.bundleIdentifier() == bundleId }
    }

    var body: some View {
        NavigationView {
            List(store.topLevelApps(), id: \.self) { b in
                Button {
                    store.addToFolder(bundleId: b, folderId: folderId)
                } label: {
                    HStack {
                        IconImageView(icon: unionIcon(model(b), dark: darkIcon))
                            .frame(width: 32, height: 32)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text(model(b)?.appInfo.displayName() ?? b).lineLimit(1)
                        Spacer()
                        Image(systemName: "plus.circle").foregroundColor(.accentColor)
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Add apps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { presentation.wrappedValue.dismiss() }
                }
            }
        }
    }
}
