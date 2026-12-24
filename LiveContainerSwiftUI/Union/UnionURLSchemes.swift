//
//  UnionURLSchemes.swift
//  Union
//
//  iOS only lets an app receive a URL scheme if the app declares that scheme in
//  its Info.plist — schemes can't be registered at runtime. So Union statically
//  declares the common package-manager / jailbreak-tool schemes (sileo, cydia,
//  zbra, filza, …) in its Info.plist, and this helper routes an incoming URL to
//  whichever guest app actually owns the scheme. That lets a web "Add to Sileo"
//  button, or another app's handoff, reach the package manager running *inside*
//  Union instead of iOS reporting that nothing handles the scheme.
//

import Foundation

enum UnionURLSchemes {
    // Must stay in sync with the CFBundleURLSchemes added to LiveContainer/Info.plist.
    static let handled: Set<String> = ["sileo", "cydia", "zbra", "filza", "apt-repo", "package"]

    /// The bundle id of an installed guest that declares `scheme` in its
    /// Info.plist CFBundleURLTypes, or nil if none does.
    static func guestBundleId(forScheme scheme: String, apps: [LCAppModel]) -> String? {
        let wanted = scheme.lowercased()
        for app in apps {
            guard let info = app.appInfo.info(),
                  let types = info["CFBundleURLTypes"] as? [[String: Any]] else { continue }
            for type in types {
                guard let schemes = type["CFBundleURLSchemes"] as? [String] else { continue }
                if schemes.contains(where: { $0.lowercased() == wanted }) {
                    return app.appInfo.bundleIdentifier()
                }
            }
        }
        return nil
    }

    /// If `url` is a handled package-manager scheme, builds the internal
    /// livecontainer-launch deep link that opens the owning guest with the url
    /// passed through. Returns (bundleId, deepLink) or nil when unhandled or no
    /// installed guest claims the scheme.
    static func routing(for url: URL, apps: [LCAppModel]) -> (bundleId: String, deepLink: URL)? {
        guard let scheme = url.scheme?.lowercased(), handled.contains(scheme),
              let bundleId = guestBundleId(forScheme: scheme, apps: apps) else { return nil }
        var comp = URLComponents()
        comp.scheme = "union"
        comp.host = "livecontainer-launch"
        comp.queryItems = [
            URLQueryItem(name: "bundle-name", value: bundleId),
            URLQueryItem(name: "open-url", value: Data(url.absoluteString.utf8).base64EncodedString())
        ]
        guard let deepLink = comp.url else { return nil }
        return (bundleId, deepLink)
    }
}
