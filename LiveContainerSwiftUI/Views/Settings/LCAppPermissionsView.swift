//
//  LCAppPermissionsView.swift
//  LiveContainerSwiftUI
//
//  Per-app permissions for apps run in LiveContainer (see TweakLoader/GuestPermissions.m).
//

import SwiftUI

struct LCGuestPermission: Identifiable {
    let key: String
    let name: String
    let icon: String
    var id: String { key }
}

struct LCAppPermissionsView: View {
    static let defaultsKey = "LCGuestPermissions"
    static let permissions: [LCGuestPermission] = [
        LCGuestPermission(key: "location", name: "Location", icon: "location.fill"),
        LCGuestPermission(key: "camera", name: "Camera", icon: "camera.fill"),
        LCGuestPermission(key: "microphone", name: "Microphone", icon: "mic.fill"),
        LCGuestPermission(key: "photos", name: "Photos", icon: "photo.fill"),
        LCGuestPermission(key: "contacts", name: "Contacts", icon: "person.crop.circle.fill"),
        LCGuestPermission(key: "calendar", name: "Calendars", icon: "calendar"),
        LCGuestPermission(key: "reminders", name: "Reminders", icon: "list.bullet"),
        LCGuestPermission(key: "tracking", name: "Tracking", icon: "hand.raised.fill"),
    ]

    @AppStorage("LCAskGuestPermissions", store: LCUtils.appGroupUserDefault) var askEnabled = true
    @State private var apps: [String: [String: Any]] = [:]
    @State private var confirmReset = false

    var body: some View {
        Form {
            Section {
                Toggle("Ask for each app", isOn: $askEnabled)
            } footer: {
                Text("iOS gives a permission to LiveContainer once, so every app inside it would share it. With this on, LiveContainer asks again for each app the first time it wants Location, Camera, Microphone, Photos, Contacts, Calendars, Reminders or Tracking. Changes apply the next time the app is opened.")
            }
            if apps.isEmpty {
                Section {
                    Text("No app has asked for a permission yet.")
                        .foregroundColor(.secondary)
                }
            }
            ForEach(apps.keys.sorted(by: { appName($0).localizedCaseInsensitiveCompare(appName($1)) == .orderedAscending }), id: \.self) { bundleId in
                Section {
                    ForEach(Self.permissions) { permission in
                        if apps[bundleId]?[permission.key] != nil {
                            Picker(selection: binding(bundleId, permission.key)) {
                                Text("Ask").tag(0)
                                Text("Allow").tag(1)
                                Text("Don't Allow").tag(2)
                            } label: {
                                Label(permission.name, systemImage: permission.icon)
                            }
                        }
                    }
                    Button("Forget this app's choices", role: .destructive) {
                        update { $0.removeValue(forKey: bundleId) }
                    }
                } header: {
                    Text(appName(bundleId))
                } footer: {
                    Text(bundleId)
                }
            }
            if !apps.isEmpty {
                Section {
                    Button("Reset all apps", role: .destructive) { confirmReset = true }
                }
            }
        }
        .navigationTitle("App Permissions")
        .alert("Reset all app permissions?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { update { $0.removeAll() } }
            Button("lc.common.cancel".loc, role: .cancel) { }
        } message: {
            Text("Every app will be asked again the next time it wants a permission.")
        }
        .onAppear(perform: reload)
    }

    private func appName(_ bundleId: String) -> String {
        (apps[bundleId]?["_name"] as? String) ?? bundleId
    }

    private func binding(_ bundleId: String, _ key: String) -> Binding<Int> {
        Binding {
            (apps[bundleId]?[key] as? NSNumber)?.intValue ?? 0
        } set: { value in
            update { all in
                var app = all[bundleId] ?? [:]
                app[key] = value
                all[bundleId] = app
            }
        }
    }

    private func update(_ change: (inout [String: [String: Any]]) -> Void) {
        var all = apps
        change(&all)
        LCUtils.appGroupUserDefault.set(all, forKey: Self.defaultsKey)
        apps = all
    }

    private func reload() {
        let raw = LCUtils.appGroupUserDefault.dictionary(forKey: Self.defaultsKey) ?? [:]
        var result: [String: [String: Any]] = [:]
        for (bundleId, value) in raw {
            if let app = value as? [String: Any] { result[bundleId] = app }
        }
        apps = result
    }
}
