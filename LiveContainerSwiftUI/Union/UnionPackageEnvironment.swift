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
        let hasDylib = info.payloadPaths.contains { $0.lowercased().hasSuffix(".dylib") }
        var a = UnionPackageAssessment(
            kind: .deb, sourceURL: url,
            identity: info.name,
            subtitle: "Version \(info.version) · \(info.architecture)",
            route: .inspectOnly, status: .info, headline: "")

        if let app = info.appBundleName {
            a.route = .sideloadApp
            a.status = .supported
            a.headline = "Contains an app (\(app)). Union can install it as a sideloaded app."
            a.supported.append("Install \(app), re-signed with your certificate")
            if !info.jailbreakDeps.isEmpty {
                a.limited.append("Links jailbreak frameworks (\(info.jailbreakDeps.joined(separator: ", "))) — those features won't work")
            }
        } else if hasDylib {
            a.route = .guestTweak
            a.status = .info
            a.headline = "Tweak package. It can only affect apps you run inside Union — not the system."
            a.supported.append("Extract its dylib into a tweak folder and inject it into a guest app you run in Union (in the Inspector)")
            a.limited.append("Affects only apps run inside Union — not SpringBoard, system apps, or other installed apps")
            a.blockers.append("Hooking the system or other apps (system-wide tweak) — needs a jailbreak")
        } else {
            a.route = .inspectOnly
            a.status = .info
            a.headline = "Library or support package — nothing to install as an app."
            a.supported.append("Inspect its contents and scripts (nothing is executed)")
            if !info.scripts.isEmpty {
                a.limited.append("Its maintainer scripts are listed but never run (running them needs root)")
            }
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

// MARK: - UI

struct UnionPackagesView: View {
    @State private var env = UnionDeviceEnvironment.detect()
    @State private var items: [UnionPackageAssessment] = []
    @State private var picking = false
    @State private var busy = false
    @State private var error: String?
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

        if item.route.canInstallHere {
            Button {
                installItem(item)
            } label: {
                Label(busy ? "Working…" : item.route.actionLabel, systemImage: "square.and.arrow.down.on.square")
            }
            .disabled(busy)
        } else if item.kind == .deb {
            NavigationLink {
                UnionDebInspectorView(preloadURL: item.sourceURL)
            } label: {
                Label("Open in Inspector", systemImage: "magnifyingglass")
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
        } catch {
            self.error = error.localizedDescription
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
