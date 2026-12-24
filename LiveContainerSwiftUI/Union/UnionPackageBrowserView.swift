//
//  UnionPackageBrowserView.swift
//  LiveContainer / Union
//
//  Browse Debian-style repos and install packages into Union. Installing an app
//  package downloads its .deb and hands it to the app list's normal install flow
//  (which, with the fake-jailbreak toggle on, auto-bundles library dependencies).
//

import SwiftUI

struct UnionPackageBrowserView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss

    @StateObject private var store = UnionRepoStore.shared
    @State private var selectedRepoID: String = ""
    @State private var packages: [UnionPackage] = []
    @State private var loading = false
    @State private var query = ""
    @State private var statusText = ""
    @State private var installingName: String? = nil

    private var selectedRepo: UnionRepo? {
        store.repos.first { $0.id == selectedRepoID } ?? store.repos.first
    }

    private var filtered: [UnionPackage] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let base = q.isEmpty ? packages : packages.filter {
            $0.name.lowercased().contains(q) || $0.summary.lowercased().contains(q)
        }
        return Array(base.sorted { $0.name < $1.name }.prefix(500))
    }

    var body: some View {
        List {
            if store.repos.count > 1 {
                Section {
                    Picker("Repository", selection: $selectedRepoID) {
                        ForEach(store.repos) { repo in
                            Text(repo.name).tag(repo.id)
                        }
                    }
                    .onChange(of: selectedRepoID) { _ in Task { await load() } }
                }
            }

            if loading {
                Section { HStack { ProgressView(); Text("Loading package list…").foregroundStyle(.secondary) } }
            } else if !statusText.isEmpty {
                Section { Text(statusText).foregroundStyle(.secondary).font(.footnote) }
            }

            Section {
                ForEach(filtered) { pkg in
                    Button {
                        Task { await install(pkg) }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(pkg.name).font(.body).foregroundStyle(.primary)
                                Spacer()
                                if installingName == pkg.name {
                                    ProgressView()
                                } else {
                                    Text(pkg.version).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if !pkg.summary.isEmpty {
                                Text(pkg.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                    .disabled(installingName != nil)
                }
            } header: {
                Text(packages.isEmpty ? "" : "\(packages.count) packages")
            } footer: {
                Text("Tap a package to download and install it. Library dependencies are added automatically when \"Fake jailbreak environment\" is on. Root-only apps (Sileo, Filza) still won't run.")
            }
        }
        .navigationTitle("Browse Packages")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                NavigationLink {
                    UnionReposEditorView()
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
        .onAppear {
            if selectedRepoID.isEmpty { selectedRepoID = store.repos.first?.id ?? "" }
            if packages.isEmpty { Task { await load() } }
        }
    }

    private func load() async {
        guard let repo = selectedRepo else { statusText = "No repositories configured."; return }
        loading = true
        statusText = ""
        let pkgs = await UnionPackageManager.loadIndex(repo)
        packages = pkgs
        loading = false
        if pkgs.isEmpty {
            statusText = "Couldn't load \(repo.name). Check the repository URL, or your connection."
        }
    }

    private func install(_ pkg: UnionPackage) async {
        installingName = pkg.name
        defer { installingName = nil }
        guard let debURL = await UnionPackageManager.downloadDeb(pkg) else {
            statusText = "Couldn't download \(pkg.name)."
            return
        }
        // Hand the .deb to the app list's install flow (routes through the
        // Package Inspector + auto library bundler).
        sharedModel.selectedTab = .apps
        sharedModel.deepLink = debURL
        dismiss()
    }
}

// MARK: - Repos editor

struct UnionReposEditorView: View {
    @StateObject private var store = UnionRepoStore.shared
    @State private var showAdd = false
    @State private var newName = ""
    @State private var newRoot = ""
    @State private var newPackagesDir = ""

    var body: some View {
        List {
            Section {
                ForEach(store.repos) { repo in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(repo.name).font(.body)
                        Text(repo.packagesDir).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .onDelete { idx in
                    for i in idx { store.remove(store.repos[i]) }
                }
            } footer: {
                Text("A repository is a Debian-style apt source. \"Root\" resolves package Filename paths; \"Packages directory\" holds the Packages index.")
            }

            Section {
                Button {
                    newName = ""; newRoot = ""; newPackagesDir = ""
                    showAdd = true
                } label: {
                    Label("Add repository", systemImage: "plus")
                }
                Button(role: .destructive) {
                    store.resetToDefault()
                } label: {
                    Label("Reset to default", systemImage: "arrow.counterclockwise")
                }
            }
        }
        .navigationTitle("Repositories")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { EditButton() } }
        .sheet(isPresented: $showAdd) {
            NavigationView {
                Form {
                    Section("Name") { TextField("My Repo", text: $newName) }
                    Section("Root URL") {
                        TextField("https://example.com", text: $newRoot)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                    Section("Packages directory URL") {
                        TextField("https://example.com/.../binary-iphoneos-arm/", text: $newPackagesDir)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                }
                .navigationTitle("Add Repository")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showAdd = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add") {
                            let root = newRoot.trimmingCharacters(in: .whitespaces)
                            var dir = newPackagesDir.trimmingCharacters(in: .whitespaces)
                            if dir.isEmpty { dir = root }
                            guard !root.isEmpty, URL(string: dir) != nil else { return }
                            store.add(UnionRepo(name: newName.isEmpty ? root : newName,
                                                rootBase: root, packagesDir: dir))
                            showAdd = false
                        }
                        .disabled(newRoot.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
    }
}
