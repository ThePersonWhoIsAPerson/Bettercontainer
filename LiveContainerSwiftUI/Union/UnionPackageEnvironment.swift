//
//  UnionPackageEnvironment.swift
//  Union
//
//  One integrated place to manage packages (.deb / .tipa / .ipa):
//
//   • Detects the real device environment (model, architecture, iOS version,
//     kernel build) and what this sandboxed app can actually do.
//   • Inspects an imported package with the existing static inspectors
//     (UnionDebInspector / UnionIPAInspector) and the entitlement-capability
//     layer (UnionCompatibility).
//   • Assesses it against the device: which operations are supported, which are
//     limited, and which are blocked — honestly, per package.
//   • Routes installs to Union's existing, proven mechanisms.
//
//  It never claims an unsupported operation works, never pretends a kernel is
//  active, and installs nothing a jailbreak would be required for. Guest apps run
//  on the device's real kernel under Union's sandbox; there is no embedded kernel,
//  so this reports the true ceiling rather than inventing capability.
//

import SwiftUI
import Foundation
import UIKit
import Darwin

// MARK: - Device environment

/// What THIS device + this sandboxed build can actually do with packages. Every
/// value is read from the device or is a documented platform fact — nothing here
/// is simulated.
struct UnionDeviceEnvironment {
    var model: String
    var architecture: String
    var iosVersion: String
    var kernelBuild: String

    // Capabilities. The "can" ones are real; the "cannot" ones are platform facts
    // for a normally-signed, sandboxed app (no jailbreak).
    var canSignAndInstallApps = true      // via Union's signer + the install tunnel
    var canInjectGuestTweaks = true       // TweakLoader, into apps run inside Union
    var canRunJIT = true                  // for guest apps, with pairing
    var canBrowseRepos = true
    var canInstallSystemPackages = false  // dpkg/apt need root — a jailbreak
    var canRunSystemTweaks = false        // SpringBoard/system injection — a jailbreak
    var hasRoot = false                   // never, without a jailbreak

    static func detect() -> UnionDeviceEnvironment {
        let log: (String) -> Void = { NSLog("[Union PkgEnv] %@", $0) }
        let p = ProcessInfo.processInfo
        let os = p.operatingSystemVersion
        return UnionDeviceEnvironment(
            model: UnionSystemInfo.machine(log: log) ?? UIDevice.current.model,
            architecture: architecture(),
            iosVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            kernelBuild: UnionSystemInfo.sysctlString("kern.osversion", log: log) ?? "unknown"
        )
    }

    static func architecture() -> String {
        var type: Int32 = 0
        var size = MemoryLayout<Int32>.stride
        if sysctlbyname("hw.cputype", &type, &size, nil, 0) == 0, type == 0x0100000C {   // CPU_TYPE_ARM64
            var sub: Int32 = 0
            var s2 = MemoryLayout<Int32>.stride
            if sysctlbyname("hw.cpusubtype", &sub, &s2, nil, 0) == 0, sub == 2 {           // CPU_SUBTYPE_ARM64E
                return "arm64e"
            }
            return "arm64"
        }
        return "arm64"
    }

    var supportedOperations: [String] {
        var ops: [String] = []
        if canSignAndInstallApps { ops.append("Sign & install apps (.ipa / .tipa / app .deb)") }
        if canInjectGuestTweaks { ops.append("Inject tweaks into apps run inside Union") }
        if canRunJIT { ops.append("JIT for guest apps (with pairing)") }
        if canBrowseRepos { ops.append("Browse package repositories") }
        return ops
    }

    var unsupportedOperations: [String] {
        var ops: [String] = []
        if !canInstallSystemPackages { ops.append("Install system packages (dpkg / apt)") }
        if !canRunSystemTweaks { ops.append("System-wide / SpringBoard tweaks") }
        if !hasRoot { ops.append("Root or kernel access") }
        return ops
    }
}

// MARK: - Package kind & assessment

enum UnionPackageKind {
    case deb, ipa, unknown
    static func of(_ url: URL) -> UnionPackageKind {
        switch url.pathExtension.lowercased() {
        case "deb":          return .deb
        case "ipa", "tipa":  return .ipa
        default:             return .unknown
        }
    }
    var label: String {
        switch self {
        case .deb: return "Debian package (.deb)"
        case .ipa: return "App package (.ipa / .tipa)"
        case .unknown: return "Unknown"
        }
    }
}

/// How a package can actually be installed on THIS device.
enum UnionInstallRoute {
    case sideloadApp    // re-sign + install as a Home Screen app (proven path)
    case guestTweak     // extract its dylib into a guest app's tweak folder (inspector)
    case inspectOnly    // nothing installable as an app here
    case unsupported    // would need a jailbreak

    var canInstallHere: Bool { if case .sideloadApp = self { return true }; return false }
    var actionLabel: String {
        switch self {
        case .sideloadApp: return "Install"
        case .guestTweak:  return "Open in Inspector"
        case .inspectOnly: return "Open in Inspector"
        case .unsupported: return "Why not?"
        }
    }
}

struct UnionPackageAssessment: Identifiable {
    let id = UUID()
    var kind: UnionPackageKind
    var sourceURL: URL
    var identity: String
    var subtitle: String
    var route: UnionInstallRoute
    var status: UnionCapabilityStatus
    var headline: String
    var supported: [String] = []
    var limited: [String] = []
    var blockers: [String] = []

    func report() -> String {
        var s = "Union — package assessment\n\n"
        s += "\(kind.label)\nName: \(identity)\n\(subtitle)\n"
        s += "\nVerdict [\(status.rawValue)]: \(headline)\n"
        if !supported.isEmpty { s += "\nSupported here:\n" + supported.map { "  • \($0)" }.joined(separator: "\n") + "\n" }
        if !limited.isEmpty   { s += "\nLimited / won't fully work:\n" + limited.map { "  • \($0)" }.joined(separator: "\n") + "\n" }
        if !blockers.isEmpty  { s += "\nNot supported on this device:\n" + blockers.map { "  • \($0)" }.joined(separator: "\n") + "\n" }
        return s
    }
}

enum UnionPackageEnvironmentEval {

    static func assess(url: URL) throws -> UnionPackageAssessment {
        switch UnionPackageKind.of(url) {
        case .deb:
            let info = try UnionDebInspector.inspect(url: url)
            return assess(deb: info, url: url)
        case .ipa:
            let info = try UnionIPAInspector.inspect(url: url)
            return assess(ipa: info, url: url)
        case .unknown:
            throw NSError(domain: "Union", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Unsupported file type. Add a .deb, .tipa or .ipa."])
        }
    }

    static func assess(deb info: UnionDebInfo, url: URL) -> UnionPackageAssessment {
        let c = UnionDebClassifier.classify(info)
        var a = UnionPackageAssessment(
            kind: .deb, sourceURL: url,
            identity: info.name,
            subtitle: "Version \(info.version) · \(info.architecture) · \(c.category.rawValue)",
            route: c.route, status: c.status, headline: c.headline)
        a.supported = c.supported
        a.limited = c.limited
        a.blockers = c.blockers
        if !info.scripts.isEmpty && c.category != .app {
            a.limited.append("Maintainer scripts are listed but never run (running them needs root)")
        }
        return a
    }

    static func assess(ipa info: UnionIPAInfo, url: URL) -> UnionPackageAssessment {
        var a = UnionPackageAssessment(
            kind: .ipa, sourceURL: url,
            identity: "\(info.bundleName) (\(info.bundleId))",
            subtitle: "Version \(info.version) · min iOS \(info.minOS)" + (info.archs.isEmpty ? "" : " · \(info.archs.joined(separator: ", "))"),
            route: .sideloadApp, status: info.verdictStatus,
            headline: "Union can install this as a sideloaded app, re-signed with your certificate.")
        a.supported.append("Install re-signed as a Home Screen app")

        // Turn the app's signed entitlements into a plain capability read.
        var entMap: [String: Any] = [:]
        for key in info.entitlements { entMap[key] = true }
        let compat = UnionCompatibility.check(entitlements: entMap)
        a.limited.append(contentsOf: compat.limited)
        for e in compat.unavailable { a.blockers.append(e) }
        if !info.notableEntitlements.isEmpty {
            a.limited.append("Privileged entitlements dropped on re-sign: \(info.notableEntitlements.joined(separator: ", "))")
        }
        if !info.jailbreakDeps.isEmpty {
            a.blockers.append("Links a jailbreak injection framework (\(info.jailbreakDeps.joined(separator: ", "))) — those hooks need a jailbreak")
            if a.status == .supported { a.status = .restricted }
        }
        if compat.wantsJIT {
            a.limited.append("Asks for JIT — you can turn that on in the app's settings after installing")
        }
        return a
    }
}

// MARK: - Install routing (reuses Union's proven installers)

enum UnionPackageInstaller {
    /// Installs a local .ipa/.tipa directly, or an app-type .deb by extracting its
    /// bundle and handing it to the same Home Screen installer. Throws for a .deb
    /// with no app bundle (tweak/library), which has no sideload install.
    /// Call on the main thread (Button actions already are).
    @MainActor
    static func install(_ url: URL) throws {
        switch UnionPackageKind.of(url) {
        case .ipa:
            UnionHomeScreen.shared.install(from: url)
        case .deb:
            let payload = try UnionDebInspector.extractAppPayload(fromDeb: url)   // throws if no app
            let root = payload.deletingLastPathComponent()                        // dir holding Payload/
            guard let ipaData = LCUtils.zipData(forDirectory: root) else {
                throw NSError(domain: "Union", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "Couldn't repackage the app from the .deb."])
            }
            let ipaURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("debapp-\(UUID().uuidString).ipa")
            try ipaData.write(to: ipaURL)
            UnionHomeScreen.shared.install(from: ipaURL)
        case .unknown:
            throw NSError(domain: "Union", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported file type."])
        }
    }
}

// MARK: - .deb classification

enum UnionDebCategory: String {
    case app = "App"
    case tweak = "Tweak (MobileSubstrate)"
    case framework = "Framework"
    case library = "Library"
    case cliTool = "Command-line tool"
    case systemService = "System service"
    case resources = "Resources / data"
}

struct UnionDebClassification {
    var category: UnionDebCategory
    var route: UnionInstallRoute
    var status: UnionCapabilityStatus
    var headline: String
    var supported: [String] = []
    var limited: [String] = []
    var blockers: [String] = []
}

enum UnionDebClassifier {
    static func classify(_ info: UnionDebInfo) -> UnionDebClassification {
        let paths = info.payloadPaths.map { $0.lowercased() }
        func anyPath(_ needles: [String]) -> Bool { paths.contains { p in needles.contains { p.contains($0) } } }
        let hasDylib = paths.contains { $0.hasSuffix(".dylib") }
        let hasFramework = paths.contains { $0.contains(".framework/") }
        let hasBin = anyPath(["/usr/bin/", "/usr/local/bin/", "/usr/sbin/", "/bin/"])
        let isSubstrate = anyPath(["/library/mobilesubstrate/", "/dynamiclibraries/", "/tweaksupport/"]) || !info.jailbreakDeps.isEmpty
        let needsSystem = anyPath(["/library/launchdaemons/", "/library/launchagents/", "/system/library/", "/sbin/"])

        if let app = info.appBundleName {
            var c = UnionDebClassification(category: .app, route: .sideloadApp, status: .supported,
                headline: "Contains an app (\(app)). Union installs it as a sideloaded app.")
            c.supported.append("Install \(app), re-signed with your certificate")
            if !info.jailbreakDeps.isEmpty {
                c.limited.append("Links jailbreak frameworks (\(info.jailbreakDeps.joined(separator: ", "))) — those features won't work")
            }
            return c
        }
        if needsSystem {
            var c = UnionDebClassification(category: .systemService, route: .unsupported, status: .restricted,
                headline: "Installs system daemons or writes system locations. That needs root — a jailbreak.")
            c.blockers.append("Runs as a system service / writes system files — unavailable without a jailbreak")
            c.supported.append("Inspect its contents (nothing is executed)")
            return c
        }
        if isSubstrate && (hasDylib || hasFramework) {
            var c = UnionDebClassification(category: .tweak, route: .guestTweak, status: .info,
                headline: "Tweak. Union can inject it into an app you run inside Union — userspace, not system-wide.")
            c.supported.append("Add it as a guest tweak, then assign the folder to an app you run in Union")
            c.limited.append("Affects only apps run inside Union — not SpringBoard, other installed apps, or the system")
            c.blockers.append("System-wide hooking (every app / SpringBoard) — needs a jailbreak")
            return c
        }
        if hasFramework {
            var c = UnionDebClassification(category: .framework, route: .guestTweak, status: .info,
                headline: "Framework package. It can be loaded into an app you run inside Union.")
            c.supported.append("Add it as a guest tweak/framework, then assign the folder to an app you run in Union")
            c.limited.append("Only apps run inside Union can load it")
            return c
        }
        if hasDylib {
            var c = UnionDebClassification(category: .library, route: .inspectOnly, status: .info,
                headline: "Library package — provides libraries other packages link against.")
            c.supported.append("Union bundles required libraries into an app automatically when installing an app that needs them")
            c.limited.append("Nothing to launch on its own")
            return c
        }
        if hasBin {
            var c = UnionDebClassification(category: .cliTool, route: .unsupported, status: .restricted,
                headline: "Command-line tool. There is no shell or root in Union's sandbox to run it.")
            c.blockers.append("Running system command-line tools needs a shell + root — a jailbreak")
            c.supported.append("Inspect its contents")
            return c
        }
        var c = UnionDebClassification(category: .resources, route: .inspectOnly, status: .info,
            headline: "Resources or data only — nothing executable to install.")
        c.supported.append("Inspect its contents")
        return c
    }
}

// MARK: - Guest-tweak install (into TweakLoader's folder)

struct UnionTweakInstallResult {
    var folderName: String
    var dylibs: [String] = []
    var frameworks: [String] = []
    var warnings: [String] = []       // arch / dependency problems that may stop it loading
    var dependencyNotes: [String] = []
    var bundledLibraries: [String] = []   // runtime libs auto-fetched into the folder
    var signerAvailable = false
}

enum UnionDebTweakInstaller {
    /// Extracts a tweak/framework .deb's injectable code into a new folder under
    /// Union's global Tweaks directory (the exact place TweakLoader reads), patches
    /// each Mach-O's rpath so CydiaSubstrate resolves, registers the folder so it
    /// can be assigned to a guest app, and validates arch/deps/signer. Returns a
    /// detailed result. It does NOT claim the tweak loaded — TweakLoader reports
    /// that at launch (an "Loaded tweak" log line, or a failure alert in the app).
    static func install(fromDeb url: URL) throws -> UnionTweakInstallResult {
        let files = try UnionDebInspector.extractDataFiles(fromDeb: url)
        let dylibFiles = files.filter { $0.key.lowercased().hasSuffix(".dylib") && !$0.key.lowercased().contains(".framework/") }
        let frameworkFiles = files.filter { $0.key.range(of: ".framework/", options: .caseInsensitive) != nil }
        guard !dylibFiles.isEmpty || !frameworkFiles.isEmpty else {
            throw NSError(domain: "Union", code: 20, userInfo: [NSLocalizedDescriptionKey:
                "This package has no dynamic library or framework to inject."])
        }

        let fm = FileManager.default
        let root = LCPath.tweakPath
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        var base = ((try? UnionDebInspector.inspect(url: url))?.name).flatMap { $0 == "(unknown)" ? nil : $0 }
            ?? url.deletingPathExtension().lastPathComponent
        base = base.replacingOccurrences(of: "/", with: "-")
        if base.isEmpty { base = "Tweak" }
        var dest = root.appendingPathComponent(base)
        var n = 2
        while fm.fileExists(atPath: dest.path) { dest = root.appendingPathComponent("\(base) \(n)"); n += 1 }
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        func patchRPath(_ fileURL: URL) {
            LCParseMachO((fileURL.path as NSString).utf8String, false) { path, header, _, _, _ in
                LCPatchAddRPath(path, header)
            }
        }

        let deviceArch = UnionDeviceEnvironment.architecture()
        var result = UnionTweakInstallResult(folderName: dest.lastPathComponent)
        var bundledBinaryNames = Set<String>()   // what this package ships, to resolve its own deps
        var linkedDeps = Set<String>()

        func validateMachO(_ data: Data, label: String) {
            let macho = UnionMachO.parse([UInt8](data))
            if !macho.archs.isEmpty,
               !macho.archs.contains("arm64"), !macho.archs.contains("arm64e") {
                result.warnings.append("\(label): built for \(macho.archs.joined(separator: ", ")) — this device is \(deviceArch), so it won't load")
            } else if deviceArch == "arm64", macho.archs == ["arm64e"] {
                result.warnings.append("\(label): arm64e-only — may not load on this arm64 device")
            }
            for dep in macho.dylibs { linkedDeps.insert(dep) }
        }

        // top-level dylibs → flat in the folder
        for (path, data) in dylibFiles {
            let name = (path as NSString).lastPathComponent
            let fileURL = dest.appendingPathComponent(name)
            try data.write(to: fileURL)
            patchRPath(fileURL)
            validateMachO(data, label: name)
            result.dylibs.append(name)
            bundledBinaryNames.insert(name.lowercased())
        }
        // frameworks → rebuild each X.framework/ subtree
        for (path, data) in frameworkFiles {
            guard let r = path.range(of: ".framework/", options: .caseInsensitive) else { continue }
            let frameworkName = (String(path[..<r.lowerBound]) + ".framework" as NSString).lastPathComponent
            let rel = String(path[r.upperBound...])
            if rel.isEmpty || rel.hasPrefix("/") || rel.components(separatedBy: "/").contains("..") { continue }
            let fwRoot = dest.appendingPathComponent(frameworkName, isDirectory: true)
            let fileURL = fwRoot.appendingPathComponent(rel)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL)
            if !result.frameworks.contains(frameworkName) { result.frameworks.append(frameworkName) }
            bundledBinaryNames.insert(frameworkName.lowercased())
            // the framework's binary is named after the framework, no extension
            let binName = (frameworkName as NSString).deletingPathExtension
            if fileURL.lastPathComponent == binName {
                patchRPath(fileURL)
                validateMachO(data, label: frameworkName)
            }
        }

        // Dependency notes: flag linked libraries that are neither system nor the
        // CydiaSubstrate shim nor shipped in this package.
        for dep in linkedDeps.sorted() {
            let low = dep.lowercased()
            if low.hasPrefix("/usr/lib/") || low.hasPrefix("/system/") || low.hasPrefix("@rpath/")
                || low.contains("substrate") || low.contains("substitute") || low.contains("libhooker")
                || low.contains("ellekit") { continue }
            let depName = (dep as NSString).lastPathComponent.lowercased()
            if bundledBinaryNames.contains(depName) { continue }
            result.dependencyNotes.append("Links \(dep) — if that isn't a system library, install its package too or it won't load")
        }

        result.signerAvailable = LCSharedUtils.certificatePassword() != nil
        if !result.signerAvailable {
            result.warnings.append("No signing certificate set — tweaks must be signed before a guest app can load them. Import a certificate in Union first.")
        }

        let finalName = result.folderName
        DispatchQueue.main.async {
            if !DataManager.shared.model.tweakFolderNames.contains(finalName) {
                DataManager.shared.model.tweakFolderNames.append(finalName)
            }
        }
        return result
    }

    /// install(fromDeb:) plus a best-effort fetch of the tweak's linked runtime
    /// libraries into its folder, so @rpath-linked deps resolve at load. The heavy
    /// extraction runs off the main actor; the library fetch is async (network).
    static func installResolvingDependencies(fromDeb url: URL) async throws -> UnionTweakInstallResult {
        var result = try await Task.detached(priority: .userInitiated) {
            try UnionDebTweakInstaller.install(fromDeb: url)
        }.value

        let folder = LCPath.tweakPath.appendingPathComponent(result.folderName)
        let bundled = await UnionPackageManager.bundleLibraries(intoTweakFolder: folder)
        guard !bundled.isEmpty else { return result }

        result.bundledLibraries = bundled
        // Drop dependency notes and arch/load warnings whose library we just bundled.
        let names = bundled.map { ($0 as NSString).deletingPathExtension.lowercased() }
        func mentionsBundled(_ s: String) -> Bool {
            let low = s.lowercased()
            return names.contains { low.contains($0) }
        }
        result.dependencyNotes.removeAll(where: mentionsBundled)
        return result
    }
}

extension UnionPackageEnvironmentEval {
    /// True when this .deb should be injected into a guest app rather than
    /// sideloaded as an app — i.e. a MobileSubstrate tweak or a framework package.
    /// Best-effort: false when it can't be read, or it carries an app, a CLI tool,
    /// or a system/SpringBoard payload (those keep their own routes). This is what
    /// lets an apt / Sileo / Zebra "install" of a tweak reach the guest-tweak flow
    /// instead of dead-ending at the app installer.
    static func isGuestTweakDeb(_ url: URL) -> Bool {
        guard let info = try? UnionDebInspector.inspect(url: url) else { return false }
        return UnionDebClassifier.classify(info).route == .guestTweak
    }
}

/// Picks which guest app should load a just-installed tweak folder. Scales to any
/// number of apps (a List, not an alert). The parent does the assigning + dismiss
/// in `onPick` so the pushed NavigationLink can be popped programmatically.
struct UnionTweakAssignView: View {
    let folderName: String
    let libraries: [String]
    let apps: [LCAppModel]
    let onPick: (LCAppModel?) -> Void

    var body: some View {
        List {
            Section {
                Label("Tweak folder “\(folderName)” is ready.", systemImage: "shippingbox.fill")
                if !libraries.isEmpty {
                    Text(libraries.joined(separator: ", "))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Pick the app in Union that should load this tweak. TweakLoader injects it when that app launches — watch for a “Loaded tweak” line, or a load-failure alert inside the app. Copying isn’t loading; the app confirms at launch.")
            }

            if apps.isEmpty {
                Section {
                    Text("No apps are installed in Union yet. Install one, then assign this folder in its settings → Tweak folder.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Load into") {
                    ForEach(apps, id: \.self) { app in
                        Button {
                            onPick(app)
                        } label: {
                            HStack {
                                Text(app.appInfo.displayName() ?? app.appInfo.bundleIdentifier() ?? "App")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if app.uiTweakFolder == folderName {
                                    Image(systemName: "checkmark").foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }
            }

            Section {
                Button("Not now — just keep the folder") { onPick(nil) }
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Assign Tweak")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - UI

struct UnionPackagesView: View {
    @State private var env = UnionDeviceEnvironment.detect()
    @State private var items: [UnionPackageAssessment] = []
    @State private var picking = false
    @State private var busy = false
    @State private var error: String?
    @State private var notice: String?
    @State private var shareURL: URL?

    private var importTypes: [UTType] {
        [UTType(filenameExtension: "deb") ?? .data,
         UTType(filenameExtension: "tipa") ?? .data,
         UTType(filenameExtension: "ipa") ?? .data,
         .data, .item]
    }

    var body: some View {
        Form {
            Section {
                row("Device", env.model)
                row("Architecture", env.architecture)
                row("iOS", env.iosVersion)
                row("Kernel build", env.kernelBuild)
            } header: {
                Text("This device")
            } footer: {
                Text("Read from the device through supported APIs. Guest apps run on this real kernel inside Union's sandbox — there is no separate or embedded kernel.")
            }

            Section("Supported here") {
                ForEach(env.supportedOperations, id: \.self) { op in
                    Label(op, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            Section("Not possible without a jailbreak") {
                ForEach(env.unsupportedOperations, id: \.self) { op in
                    Label(op, systemImage: "xmark.circle.fill").foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    error = nil
                    picking = true
                } label: {
                    HStack {
                        Label("Add a package (.deb / .tipa / .ipa)", systemImage: "plus.circle")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy)
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                if let notice {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Union inspects the package, then tells you exactly what will work on this device and installs it through the right mechanism.")
            }

            ForEach(items) { item in
                Section {
                    assessmentCard(item)
                } header: {
                    Text(item.kind.label)
                }
            }
        }
        .navigationTitle("Packages")
        .fileImporter(isPresented: $picking, allowedContentTypes: importTypes, allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { assess(url) }
            case .failure(let e):
                error = e.localizedDescription
            }
        }
        .sheet(item: Binding(get: { shareURL.map { UnionShareItem(url: $0) } }, set: { shareURL = $0?.url })) { item in
            UnionShareSheet(items: [item.url])
        }
    }

    @ViewBuilder
    private func assessmentCard(_ item: UnionPackageAssessment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.identity).font(.headline)
            Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: item.status.symbol).foregroundStyle(item.status.color)
                Text(item.headline).font(.callout)
            }
            .padding(.top, 2)
        }

        ForEach(item.supported, id: \.self) { s in
            Label(s, systemImage: "checkmark.circle").font(.callout).foregroundStyle(.green)
        }
        ForEach(item.limited, id: \.self) { s in
            Label(s, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
        }
        ForEach(item.blockers, id: \.self) { s in
            Label(s, systemImage: "xmark.circle").font(.callout).foregroundStyle(.red)
        }

        switch item.route {
        case .sideloadApp:
            Button {
                installItem(item)
            } label: {
                Label(busy ? "Working…" : "Install", systemImage: "square.and.arrow.down.on.square")
            }
            .disabled(busy)
        case .guestTweak:
            Button {
                addGuestTweak(item)
            } label: {
                Label(busy ? "Working…" : "Add as guest tweak", systemImage: "arrow.down.doc")
            }
            .disabled(busy)
            NavigationLink {
                UnionDebInspectorView(preloadURL: item.sourceURL)
            } label: {
                Label("Open in Inspector", systemImage: "magnifyingglass")
            }
        default:
            if item.kind == .deb {
                NavigationLink {
                    UnionDebInspectorView(preloadURL: item.sourceURL)
                } label: {
                    Label("Open in Inspector", systemImage: "magnifyingglass")
                }
            }
        }

        Button {
            exportReport(item)
        } label: {
            Label("Export assessment", systemImage: "square.and.arrow.up")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
    }

    private func assess(_ url: URL) {
        busy = true
        error = nil
        // Copy into our own storage so the security-scoped original can be released.
        let scoped = url.startAccessingSecurityScopedResource()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("pkg-\(UUID().uuidString).\(url.pathExtension)")
        do {
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.copyItem(at: url, to: tmp)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            self.error = "Couldn't read the package: \(error.localizedDescription)"
            busy = false
            return
        }
        if scoped { url.stopAccessingSecurityScopedResource() }

        // Inspect off the main thread (the codebase's proven pattern), then
        // update the UI back on main.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let assessment = try UnionPackageEnvironmentEval.assess(url: tmp)
                DispatchQueue.main.async {
                    items.insert(assessment, at: 0)
                    busy = false
                }
            } catch {
                DispatchQueue.main.async {
                    self.error = error.localizedDescription
                    busy = false
                }
            }
        }
    }

    private func installItem(_ item: UnionPackageAssessment) {
        do {
            try UnionPackageInstaller.install(item.sourceURL)
            // Installs run as Home Screen tasks; the user watches progress there.
            notice = "Installing “\(item.identity)” — watch progress on the Home Screen."
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func addGuestTweak(_ item: UnionPackageAssessment) {
        busy = true; error = nil; notice = nil
        let src = item.sourceURL
        Task {
            do {
                let r = try await UnionDebTweakInstaller.installResolvingDependencies(fromDeb: src)
                let libs = r.dylibs + r.frameworks
                var msg = "Added tweak folder “\(r.folderName)”"
                if !libs.isEmpty { msg += " with \(libs.joined(separator: ", "))" }
                msg += "."
                if !r.bundledLibraries.isEmpty { msg += "\n\nFetched dependencies: \(r.bundledLibraries.joined(separator: ", "))." }
                msg += "\n\nAssign it: open an app you run in Union → its settings → Tweak folder → “\(r.folderName)”. TweakLoader injects it when that app launches — watch for a “Loaded tweak” log line, or a failure alert inside the app. (Copying is not loading; the app confirms the load at launch.)"
                if !r.warnings.isEmpty { msg += "\n\n⚠︎ " + r.warnings.joined(separator: "\n⚠︎ ") }
                if !r.dependencyNotes.isEmpty { msg += "\n\n" + r.dependencyNotes.joined(separator: "\n") }
                notice = msg
                busy = false
            } catch {
                self.error = error.localizedDescription
                busy = false
            }
        }
    }

    private func exportReport(_ item: UnionPackageAssessment) {
        let text = item.report()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(item.identity.replacingOccurrences(of: "/", with: "-"))-assessment.txt")
        do {
            try text.data(using: .utf8)?.write(to: url)
            shareURL = url
        } catch {
            self.error = error.localizedDescription
        }
    }
}
