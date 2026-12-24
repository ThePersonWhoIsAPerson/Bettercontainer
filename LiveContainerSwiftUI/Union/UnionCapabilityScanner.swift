//
//  UnionCapabilityScanner.swift
//  LiveContainerSwiftUI
//
//  A genuine capability scanner for the Debug section. It runs REAL probes in
//  Union's own process, using supported APIs and ordinary (sandbox-checked)
//  syscalls, and reports what the device actually allows. Results are grouped so
//  legitimate userspace capabilities are kept separate from privileged /
//  sandbox-boundary operations:
//
//    Device               — readings about the device/OS.
//    Userspace capabilities — things a normal app may genuinely do here.
//    Union runtime        — extra capability Union's own runtime provides.
//    Sandbox boundaries   — operations the OS denies (reported, not bypassed).
//
//  Status: Supported (it worked) / Restricted (OS denied it) / Unavailable
//  (not present) / Info (a reading). No jailbreak verdict is produced: a
//  sandboxed app cannot tell whether a kernel exploit exists, so that would be
//  invented. Nothing here bypasses security, escalates privilege, forges
//  entitlements, or runs an exploit.
//

import SwiftUI
import Foundation
import UIKit
import Darwin
import Security
import LocalAuthentication
import AVFoundation
import Photos
import Contacts

enum UnionCapabilityStatus: String {
    case supported = "Supported"
    case restricted = "Restricted"
    case unavailable = "Unavailable"
    case info = "Info"

    var color: Color {
        switch self {
        case .supported: return .green
        case .restricted: return .orange
        case .unavailable: return .secondary
        case .info: return .blue
        }
    }
    var symbol: String {
        switch self {
        case .supported: return "checkmark.circle.fill"
        case .restricted: return "lock.fill"
        case .unavailable: return "minus.circle"
        case .info: return "info.circle"
        }
    }
}

struct UnionCapabilityResult: Identifiable {
    let id = UUID()
    let category: String
    let name: String
    let status: UnionCapabilityStatus
    let detail: String
}

/// The probes. Each returns a real status + detail. The list is the scanner's
/// (capability, not exploit) database — add supported checks over time.
enum UnionCapabilityChecks {

    static let categoryOrder = ["Device", "Userspace capabilities", "Permissions", "Union runtime", "Sandbox boundaries"]

    // MARK: Helpers

    private static func docPath(_ name: String) -> String {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        return (dir?.appendingPathComponent(name).path) ?? NSTemporaryDirectory() + name
    }

    static func writeProbe(_ path: String) -> (UnionCapabilityStatus, String) {
        let fm = FileManager.default
        if fm.createFile(atPath: path, contents: Data([0]), attributes: nil) {
            try? fm.removeItem(atPath: path)
            return (.supported, "created and removed a file at \(path)")
        }
        return (.restricted, "the sandbox denied creating a file at \(path)")
    }

    static func readDirProbe(_ path: String) -> (UnionCapabilityStatus, String) {
        do {
            let items = try FileManager.default.contentsOfDirectory(atPath: path)
            return (.supported, "\(items.count) entries readable at \(path)")
        } catch {
            return (.restricted, "cannot read \(path): \((error as NSError).localizedDescription)")
        }
    }

    // MARK: Device

    static func deviceProbe() -> (UnionCapabilityStatus, String) {
        let model = UnionSystemInfo.machine(log: { _ in }) ?? "unknown"
        return (.info, "\(model), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
    }

    static func rootProbe() -> (UnionCapabilityStatus, String) {
        (.info, readDirProbe("/").1)
    }

    // MARK: Userspace capabilities

    static func userDefaultsProbe() -> (UnionCapabilityStatus, String) {
        let key = "union.scan.probe"
        let defaults = UserDefaults.standard
        defaults.set(Date().timeIntervalSince1970, forKey: key)
        let ok = defaults.object(forKey: key) != nil
        defaults.removeObject(forKey: key)
        return ok ? (.supported, "read and wrote app preferences") : (.restricted, "couldn't persist a preference")
    }

    static func keychainProbe() -> (UnionCapabilityStatus, String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "union.scan.probe",
            kSecAttrService as String: "union.scan",
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data("ok".utf8)
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            return (.restricted, "keychain write denied (OSStatus \(addStatus))")
        }
        var query = base
        query[kSecReturnData as String] = true
        var out: CFTypeRef?
        let copyStatus = SecItemCopyMatching(query as CFDictionary, &out)
        SecItemDelete(base as CFDictionary)
        return copyStatus == errSecSuccess
            ? (.supported, "stored and read a keychain item (own access group)")
            : (.restricted, "keychain read denied (OSStatus \(copyStatus))")
    }

    static func pasteboardProbe() -> (UnionCapabilityStatus, String) {
        // Metadata only — does not read contents, so no paste banner is shown.
        (.supported, "general pasteboard accessible (\(UIPasteboard.general.numberOfItems) item(s))")
    }

    static func biometricsProbe() -> (UnionCapabilityStatus, String) {
        let context = LAContext()
        var error: NSError?
        let can = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let type: String
        switch context.biometryType {
        case .faceID: type = "Face ID"
        case .touchID: type = "Touch ID"
        default: type = "none"
        }
        return can
            ? (.supported, "\(type) available for authentication")
            : (.info, "biometrics: \(type) (\(error?.localizedDescription ?? "not available"))")
    }

    static func batteryProbe() -> (UnionCapabilityStatus, String) {
        let device = UIDevice.current
        let was = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        device.isBatteryMonitoringEnabled = was
        return level < 0
            ? (.info, "battery state: \(state)")
            : (.supported, "battery \(Int(level * 100))% (\(state))")
    }

    static func publicFrameworkProbe(_ path: String) -> (UnionCapabilityStatus, String) {
        if let handle = dlopen(path, RTLD_LAZY) {
            dlclose(handle)
            return (.supported, "loaded \(path)")
        }
        return (.unavailable, "\(path): \(dlerror().map { String(cString: $0) } ?? "not loadable")")
    }

    static func privateFrameworkProbe(_ path: String) -> (UnionCapabilityStatus, String) {
        if let handle = dlopen(path, RTLD_LAZY) {
            dlclose(handle)
            return (.info, "loadable — but its APIs are entitlement-gated; loading is not access")
        }
        return (.unavailable, "\(path): not loadable")
    }

    /// Does a private SpringBoardServices API actually RETURN data, or is it
    /// entitlement-gated? Distinguishes symbol-missing / callable / gated-nil.
    static func springBoardServicesProbe() -> (UnionCapabilityStatus, String) {
        let path = "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices"
        guard let handle = dlopen(path, RTLD_LAZY) else {
            return (.unavailable, "SpringBoardServices not loadable")
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "SBSCopyFrontmostApplicationDisplayIdentifier") else {
            return (.info, "loaded, but SBSCopyFrontmostApplicationDisplayIdentifier not exported")
        }
        typealias Frontmost = @convention(c) () -> Unmanaged<CFString>?
        if let value = unsafeBitCast(sym, to: Frontmost.self)()?.takeRetainedValue() {
            return (.supported, "SBSCopyFrontmostApplicationDisplayIdentifier returned \"\(value as String)\" — API callable")
        }
        return (.restricted, "symbol present but returned nil — entitlement-gated (API availability is not access)")
    }

    /// Load a library, resolve a symbol, then close the handle — both directions.
    static func dylibLoadUnloadProbe() -> (UnionCapabilityStatus, String) {
        let path = "/usr/lib/libz.1.dylib"
        guard let handle = dlopen(path, RTLD_NOW) else {
            return (.unavailable, "load failed: \(dlerror().map { String(cString: $0) } ?? "?")")
        }
        let hasSymbol = dlsym(handle, "zlibVersion") != nil
        let closed = dlclose(handle)
        if !hasSymbol { return (.restricted, "loaded but symbol missing") }
        return (.supported, "loaded, resolved a symbol, and closed the handle (dlclose=\(closed))")
    }

    // MARK: Permissions (status only — no prompts, no data access)

    static func avAuthProbe(_ media: AVMediaType, _ label: String) -> (UnionCapabilityStatus, String) {
        switch AVCaptureDevice.authorizationStatus(for: media) {
        case .authorized: return (.supported, "\(label): granted")
        case .notDetermined: return (.info, "\(label): not requested yet (would prompt)")
        case .denied: return (.restricted, "\(label): denied by user")
        case .restricted: return (.restricted, "\(label): restricted")
        @unknown default: return (.info, "\(label): unknown")
        }
    }

    static func photosAuthProbe() -> (UnionCapabilityStatus, String) {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return (.supported, "Photos: full access")
        case .limited: return (.supported, "Photos: limited access")
        case .notDetermined: return (.info, "Photos: not requested yet (would prompt)")
        case .denied: return (.restricted, "Photos: denied by user")
        case .restricted: return (.restricted, "Photos: restricted")
        @unknown default: return (.info, "Photos: unknown")
        }
    }

    static func contactsAuthProbe() -> (UnionCapabilityStatus, String) {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized: return (.supported, "Contacts: granted")
        case .notDetermined: return (.info, "Contacts: not requested yet (would prompt)")
        case .denied: return (.restricted, "Contacts: denied by user")
        case .restricted: return (.restricted, "Contacts: restricted")
        @unknown default: return (.info, "Contacts: unknown")
        }
    }

    // MARK: Union runtime

    /// Can this process map executable memory (what JIT needs, what code-signing
    /// enforcement denies)? A real mmap+mprotect, cleaned up after.
    static func execMemoryProbe() -> (UnionCapabilityStatus, String) {
        let size = Int(getpagesize())
        let page = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0)
        if page == UnsafeMutableRawPointer(bitPattern: -1) {
            return (.unavailable, "mmap failed: \(String(cString: strerror(errno)))")
        }
        let rc = mprotect(page, size, PROT_READ | PROT_EXEC)
        munmap(page, size)
        return rc == 0
            ? (.supported, "executable memory allowed — this process is JIT-capable")
            : (.restricted, "executable memory denied — code signing enforced (\(String(cString: strerror(errno))))")
    }

    /// "Injecting into our own app": load a library into THIS process and run
    /// its code. This is Union's in-sandbox loading by design — not injection
    /// into another app. A real dlopen + dlsym + call.
    static func inProcessExecProbe() -> (UnionCapabilityStatus, String) {
        guard let handle = dlopen("/usr/lib/libz.1.dylib", RTLD_LAZY) else {
            return (.unavailable, "couldn't load libz: \(dlerror().map { String(cString: $0) } ?? "?")")
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "zlibVersion") else {
            return (.unavailable, "symbol not found")
        }
        typealias ZlibVersion = @convention(c) () -> UnsafePointer<CChar>?
        let version = unsafeBitCast(sym, to: ZlibVersion.self)().map { String(cString: $0) } ?? "?"
        return (.supported, "loaded a library into this process and ran its code (zlib \(version))")
    }

    /// Rootless-style storage: a writable root apps can rely on, recreated with
    /// Union-managed storage and supported APIs — no protected system files.
    static func managedStorageProbe() -> (UnionCapabilityStatus, String) {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return (.restricted, "no writable managed root")
        }
        var detail = "writable managed root at \(docs.path)"
        if let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage {
            detail += " · \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) free"
        }
        return (.supported, detail + " — rootless-style storage, no system files touched")
    }

    // MARK: Sandbox boundaries

    static func processVisibilityProbe() -> (UnionCapabilityStatus, String) {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        if sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) != 0 || size == 0 {
            return (.restricted, "process list unavailable: \(String(cString: strerror(errno)))")
        }
        let count = size / MemoryLayout<kinfo_proc>.stride
        return (.info, "\(count) process entries visible (the sandbox normally limits this to this app)")
    }

    /// "Injecting into another app": you first need its task port. iOS denies
    /// task_for_pid to third-party apps, so other processes' memory is
    /// unreachable. This only ASKS and reports the denial — it injects nothing.
    static func crossProcessProbe() -> (UnionCapabilityStatus, String) {
        var port: mach_port_t = 0
        let kr = task_for_pid(mach_task_self_, 1, &port) // pid 1 = launchd
        if kr == KERN_SUCCESS {
            mach_port_deallocate(mach_task_self_, port)
            return (.supported, "obtained another process's task port — unexpected on stock iOS")
        }
        return (.restricted, "task_for_pid denied (kern \(kr)) — other apps' memory is unreachable, so code injection into them (e.g. an Apple app) is blocked")
    }

    // MARK: Registry

    static let all: [(category: String, name: String, run: () -> (UnionCapabilityStatus, String))] = [
        ("Device", "Device & OS", deviceProbe),
        ("Device", "Read: / (root)", rootProbe),

        ("Userspace capabilities", "Write: app Documents", { writeProbe(docPath("union_probe.tmp")) }),
        ("Userspace capabilities", "Write: app tmp", { writeProbe((NSTemporaryDirectory() as NSString).appendingPathComponent("union_probe.tmp")) }),
        ("Userspace capabilities", "App preferences (UserDefaults)", userDefaultsProbe),
        ("Userspace capabilities", "Keychain (own access group)", keychainProbe),
        ("Userspace capabilities", "Pasteboard", pasteboardProbe),
        ("Userspace capabilities", "Biometrics (LocalAuthentication)", biometricsProbe),
        ("Userspace capabilities", "Battery", batteryProbe),
        ("Userspace capabilities", "Load framework: Vision (public)", { publicFrameworkProbe("/System/Library/Frameworks/Vision.framework/Vision") }),
        ("Userspace capabilities", "Load framework: SpringBoardServices (private)", { privateFrameworkProbe("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices") }),
        ("Userspace capabilities", "SpringBoardServices API callable", springBoardServicesProbe),

        ("Permissions", "Camera", { avAuthProbe(.video, "Camera") }),
        ("Permissions", "Microphone", { avAuthProbe(.audio, "Microphone") }),
        ("Permissions", "Photos", photosAuthProbe),
        ("Permissions", "Contacts", contactsAuthProbe),

        ("Union runtime", "Executable memory (JIT)", execMemoryProbe),
        ("Union runtime", "In-process code execution (own app)", inProcessExecProbe),
        ("Union runtime", "Dynamic library load/unload", dylibLoadUnloadProbe),
        ("Union runtime", "Managed storage (rootless-style)", managedStorageProbe),

        ("Sandbox boundaries", "Write: /private/var/mobile", { writeProbe("/private/var/mobile/union_probe.tmp") }),
        ("Sandbox boundaries", "Write: /usr/lib", { writeProbe("/usr/lib/union_probe.tmp") }),
        ("Sandbox boundaries", "Read: /var/mobile/Library/Preferences", { readDirProbe("/var/mobile/Library/Preferences") }),
        ("Sandbox boundaries", "Process visibility", processVisibilityProbe),
        ("Sandbox boundaries", "Cross-process access (other apps)", crossProcessProbe),
    ]
}

@MainActor
final class UnionCapabilityScanModel: ObservableObject {
    @Published var results: [UnionCapabilityResult] = []
    @Published var logs: [String] = []
    @Published var isScanning = false
    @Published var progress = 0
    @Published var total = 0
    @Published private(set) var startedAt: Date?

    private func log(_ line: String) {
        logs.append(line)
        NSLog("[Union Scanner] %@", line)
    }

    func scan() async {
        guard !isScanning else { return }
        isScanning = true
        results = []; logs = []; progress = 0; startedAt = Date()
        let checks = UnionCapabilityChecks.all
        total = checks.count
        log("Scan started — \(checks.count) checks, in Union's own process.")
        for check in checks {
            let r = check.run()
            results.append(UnionCapabilityResult(category: check.category, name: check.name, status: r.0, detail: r.1))
            log("[\(check.category)] \(check.name): \(r.0.rawValue) — \(r.1)")
            progress += 1
            await Task.yield()
        }
        log("Scan complete — \(summaryLine())")
        isScanning = false
    }

    func summaryLine() -> String {
        let s = results.filter { $0.status == .supported }.count
        let r = results.filter { $0.status == .restricted }.count
        let u = results.filter { $0.status == .unavailable }.count
        return "\(s) accessible · \(r) restricted · \(u) unavailable"
    }

    var finds: [UnionCapabilityResult] { results.filter { $0.status == .supported } }

    func results(in category: String) -> [UnionCapabilityResult] {
        results.filter { $0.category == category }
    }

    func report() -> String {
        var out = "Union Capability Scan\n"
        if let startedAt { out += DateFormatter.localizedString(from: startedAt, dateStyle: .medium, timeStyle: .medium) + "\n" }
        out += summaryLine() + "\n"
        for category in UnionCapabilityChecks.categoryOrder {
            let items = results(in: category)
            guard !items.isEmpty else { continue }
            out += "\n== \(category) ==\n"
            for r in items { out += "[\(r.status.rawValue)] \(r.name)\n    \(r.detail)\n" }
        }
        out += "\n--- Logs ---\n" + logs.joined(separator: "\n") + "\n"
        return out
    }
}

struct UnionCapabilityScannerView: View {
    @StateObject private var model = UnionCapabilityScanModel()

    var body: some View {
        List {
            Section {
                Button {
                    Task { await model.scan() }
                } label: {
                    Label(model.isScanning ? "Scanning…" : "Run Capability Scan",
                          systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(model.isScanning)

                if model.isScanning || model.total > 0 {
                    ProgressView(value: Double(model.progress), total: Double(max(model.total, 1)))
                    Text("\(model.progress) / \(model.total)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Runs real probes in Union's own process using supported APIs only — each is an ordinary call the OS is free to deny, reported honestly either way. Userspace capabilities are listed apart from privileged/boundary operations. No jailbreak verdict: a sandboxed app cannot tell whether an exploit exists, so that would be invented.")
            }

            if !model.results.isEmpty {
                Section("Summary") {
                    Text(model.summaryLine())
                    if !model.finds.isEmpty {
                        DisclosureGroup("Accessible capabilities (\(model.finds.count))") {
                            ForEach(model.finds) { Text($0.name).font(.callout) }
                        }
                    }
                }

                ForEach(UnionCapabilityChecks.categoryOrder, id: \.self) { category in
                    let items = model.results(in: category)
                    if !items.isEmpty {
                        Section(category) {
                            ForEach(items) { result in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Image(systemName: result.status.symbol).foregroundStyle(result.status.color)
                                        Text(result.name)
                                        Spacer()
                                        Text(result.status.rawValue)
                                            .font(.caption).foregroundStyle(result.status.color)
                                    }
                                    Text(result.detail)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 1)
                            }
                        }
                    }
                }

                Section("Logs") {
                    ForEach(model.logs, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11).monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("Capability Scanner")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !model.results.isEmpty {
                Button {
                    UIPasteboard.general.string = model.report()
                } label: {
                    Image(systemName: "doc.on.doc")
                }
            }
        }
    }
}
