//
//  UnionCompatibility.swift
//  LiveContainerSwiftUI
//
//  Apps shared as .tipa are often made for special iOS permissions that a
//  normally signed app can't have. Union reads what the app asks for before
//  installing it and says which features won't work.
//

import Foundation

struct UnionCompatibility {
    /// Features the app asks for that can't work in Union.
    var unavailable: [String] = []
    /// Features Union replaces with its own, more limited version.
    var limited: [String] = []
    /// The app asks to create code while it runs (JIT), which Union can turn on.
    var wantsJIT = false
    /// The app expects access to the system, so "Stand in for system access"
    /// is turned on for it (TweakLoader/SystemStandIns.m).
    var needsStandIns = false
    /// What the app was signed with, for its own checks once Union re-signs it.
    var entitlements: [String: Any] = [:]

    var needsWarning: Bool { !unavailable.isEmpty || needsStandIns }

    var message: String {
        var text = "This app asks for special iOS permissions that Union can't give it. It may not work fully, or may close by itself."
        if !unavailable.isEmpty {
            text += "\n\nThese won't work:\n\n"
            text += unavailable.map { "• \($0)" }.joined(separator: "\n")
        }
        if !limited.isEmpty {
            text += "\n\nUnion stands in for these, without the real access:\n\n"
            text += limited.map { "• \($0)" }.joined(separator: "\n")
        }
        if needsStandIns {
            text += "\n\nThis app will also be able to see which apps are on your iPhone. You can turn this off in its settings."
            text += "\n\nApps running inside Union may be able to access data belonging to other apps inside Union."
        }
        if wantsJIT {
            text += "\n\nIt also asks for JIT. You can turn that on in the app's settings after installing."
        }
        return text
    }

    /// Reads the permissions in the app's own signature. Call this before the
    /// app is patched and signed again. An unsigned app reports nothing.
    static func check(app: URL) -> UnionCompatibility {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")),
              let name = info["CFBundleExecutable"] as? String, !name.isEmpty else {
            return UnionCompatibility()
        }
        let executable = app.appendingPathComponent(name)
        guard FileManager.default.isReadableFile(atPath: executable.path),
              let xml = getExecutableEntitlementXML(executable.path),
              let data = xml.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let entitlements = plist as? [String: Any] else {
            return UnionCompatibility()
        }
        return check(entitlements: entitlements)
    }

    static func check(entitlements: [String: Any]) -> UnionCompatibility {
        var result = UnionCompatibility()
        result.entitlements = entitlements

        // A permission set to false isn't asked for.
        let asked = Set(entitlements.filter { ($0.value as? Bool) != false }.keys)
        func asks(_ names: [String], prefixes: [String] = []) -> Bool {
            asked.contains { key in
                names.contains(key) || prefixes.contains { key.hasPrefix($0) }
            }
        }

        // For this one, false is what asks to run without a container.
        let noContainer = (entitlements["com.apple.private.security.container-required"] as? Bool) == false
        if noContainer || asks(["com.apple.private.security.no-sandbox", "com.apple.private.security.no-container"],
                               prefixes: ["com.apple.private.security.storage.", "com.apple.private.security.storage-exempt.", "com.apple.security.exception.files."]) {
            result.limited.append("Files outside the app: a private folder of its own instead")
            result.needsStandIns = true
        }
        if asks(["platform-application", "com.apple.private.persona-mgmt"]) {
            result.limited.append("Running as a system app: only gets past the app's own checks")
            result.needsStandIns = true
        }
        if asks([], prefixes: ["com.apple.private.mobileinstall", "com.apple.private.coreservices.can"]) {
            result.limited.append("Installing apps: Union signs and installs them. Removing apps won't work")
            result.needsStandIns = true
        }
        if asks(["task_for_pid-allow", "com.apple.system-task-ports"], prefixes: ["com.apple.system-task-ports."]) {
            result.unavailable.append("Reading or changing other running apps")
        }
        if asks(["proc_info-allow"]) {
            result.limited.append("Seeing other running apps: the app sees only itself and the apps in Union")
            result.needsStandIns = true
        }
        // Union has its own version of these two (TweakLoader/SystemAppSubstitutes.m).
        if asks(["com.apple.springboard.launchapplications"]) {
            result.limited.append("Opening other apps: apps in Union, and some Home Screen apps")
        }
        if asks(["com.apple.springboard.CFUserNotification"]) {
            result.limited.append("System-style pop-ups: shown inside the app")
        }
        if asks(["com.apple.security.exception.iokit-user-client-class"]) {
            result.limited.append("Talking to hardware directly: the calls fail cleanly instead of closing the app")
            result.needsStandIns = true
        }
        if asks([], prefixes: ["com.apple.private.tcc."]) {
            result.limited.append("Using private data: the app is told it has none, and iOS still asks you first")
            result.needsStandIns = true
        }
        result.wantsJIT = asks(["dynamic-codesigning"])
        return result
    }
}
