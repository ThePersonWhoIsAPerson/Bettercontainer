//
//  UnionCustomizationView.swift
//  LiveContainerSwiftUI
//
//  Native, no-jailbreak customization for the apps you run inside Union.
//
//  iOS can't let a sandboxed app re-theme the real SpringBoard or rearrange the
//  system Home Screen — that needs a jailbreak. What it DOES allow, fully
//  supported, is custom-icon launchers: a Shortcut whose "Open URL" action points
//  at Union's own URL scheme, saved to the Home Screen with any icon and name.
//
//  This screen drives the SAME real launch path the app uses for incoming
//  union://livecontainer-launch URLs (see LCTabView.dispatchURL), so "Launch" here
//  genuinely starts the guest, and the generated link genuinely works once added
//  to the Home Screen. Nothing here is simulated.
//

import SwiftUI
import UIKit

struct UnionCustomizationView: View {
    @ObservedObject private var sharedModel = DataManager.shared.model
    @State private var copiedLink: String?

    /// Union's own URL scheme (declared in Info.plist). The guest-launch host is
    /// handled by LCTabView.dispatchURL.
    private let scheme = "union"

    private var allApps: [LCAppModel] {
        sharedModel.apps + sharedModel.hiddenApps
    }

    private func launchURL(for app: LCAppModel) -> URL? {
        guard let bundleId = app.appInfo.bundleIdentifier(), !bundleId.isEmpty else { return nil }
        var comp = URLComponents()
        comp.scheme = scheme
        comp.host = "livecontainer-launch"
        comp.queryItems = [URLQueryItem(name: "bundle-name", value: bundleId)]
        return comp.url
    }

    private func launch(_ app: LCAppModel) {
        guard let url = launchURL(for: app) else { return }
        // Exactly what dispatchURL does for a livecontainer-launch deep link.
        sharedModel.selectedTab = .apps
        sharedModel.deepLink = url
    }

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    UnionLauncherView()
                } label: {
                    Label("Home Screen launcher", systemImage: "square.grid.3x3.fill")
                }
            } footer: {
                Text("Union's own editable Home Screen for your guest apps: movable icons, folders, themed wallpaper, saved layout. (This is Union's in-app screen, not the system Home Screen — that would need a jailbreak.)")
            }

            Section {
                Text("Give the apps you run inside Union their own custom Home Screen icons — the Apple-supported way, no jailbreak. Each app has a launch link below; add it to a Shortcut with any icon and it becomes a normal-looking Home Screen icon that opens that app in Union.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Section("Apps in Union") {
                if allApps.isEmpty {
                    Text("No apps installed in Union yet.").foregroundColor(.secondary)
                } else {
                    ForEach(allApps, id: \.self) { app in
                        appRow(app)
                    }
                }
            }

            Section {
                if let url = URL(string: "shortcuts://") {
                    Link(destination: url) {
                        Label("Open the Shortcuts app", systemImage: "arrow.up.forward.app")
                    }
                }
            } header: {
                Text("Make a custom icon")
            } footer: {
                Text("In Shortcuts: New Shortcut → add \"Open URL\" → paste a launch link above → name it → Share → Add to Home Screen, then choose your own icon and name. iOS can't re-theme the system Home Screen itself (that needs a jailbreak), but this gives each Union app its own custom icon and launcher.")
            }
        }
        .navigationTitle("Customization")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func appRow(_ app: LCAppModel) -> some View {
        let name = app.appInfo.displayName() ?? app.appInfo.bundleIdentifier() ?? "App"
        let url = launchURL(for: app)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(name).font(.subheadline.weight(.medium))
                Spacer()
                Button { launch(app) } label: {
                    Label("Launch", systemImage: "play.fill")
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            if let url {
                Text(url.absoluteString)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button {
                    UIPasteboard.general.string = url.absoluteString
                    copiedLink = url.absoluteString
                } label: {
                    Label(copiedLink == url.absoluteString ? "Copied launch link" : "Copy launch link",
                          systemImage: copiedLink == url.absoluteString ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .font(.caption)
            } else {
                Text("No bundle identifier — can't build a launch link.")
                    .font(.caption).foregroundColor(.orange)
            }
        }
        .padding(.vertical, 2)
    }
}
