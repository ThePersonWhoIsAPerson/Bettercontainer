//
//  UnionCapabilityScanner.swift
//  LiveContainerSwiftUI
//
//  A genuine capability scanner for the Debug section. It runs REAL probes in
//  Union's own process, using supported APIs and ordinary (sandbox-checked)
//  syscalls, and reports what the sandbox actually allows:
//
//    Supported   — the operation really worked here.
//    Restricted  — the OS/sandbox denied it (the boundary is enforced).
//    Unavailable — the interface isn't present on this OS.
//    Info        — a reading, not a yes/no capability.
//
//  It does NOT produce a jailbreak verdict. A sandboxed app cannot tell whether
//  a kernel exploit exists for the device, so any such verdict would be
//  invented. Nothing here bypasses security, escalates privilege, or runs an
//  exploit — every probe is a normal call the OS is free to deny, and it is
//  reported honestly whether it succeeds or fails.
//

import SwiftUI
import Foundation
import UIKit
import Darwin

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
    let name: String
    let status: UnionCapabilityStatus
    let detail: String
}

/// The probes. Each returns a real status + detail. Add to `all` over time; the
/// list is the scanner's (capability, not exploit) database.
enum UnionCapabilityChecks {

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

    static func rootProbe() -> (UnionCapabilityStatus, String) {
        let r = readDirProbe("/")
        return (.info, r.1)
    }

    static func deviceProbe() -> (UnionCapabilityStatus, String) {
        let model = UnionSystemInfo.machine(log: { _ in }) ?? "unknown"
        return (.info, "\(model), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
    }

    /// Can this process map executable memory? That is what JIT needs and what
    /// code-signing enforcement denies. A real mmap+mprotect, cleaned up after.
    static func execMemoryProbe() -> (UnionCapabilityStatus, String) {
        let size = Int(getpagesize())
        let page = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0)
        if page == UnsafeMutableRawPointer(bitPattern: -1) {
            return (.unavailable, "mmap failed: \(String(cString: strerror(errno)))")
        }
        let rc = mprotect(page, size, PROT_READ | PROT_EXEC)
        munmap(page, size)
        if rc == 0 {
            return (.supported, "executable memory allowed — this process is JIT-capable")
        }
        return (.restricted, "executable memory denied — code signing is enforced (\(String(cString: strerror(errno))))")
    }

    /// How many processes are visible via sysctl. The sandbox normally limits
    /// this to the caller; a real query, buffer size only.
    static func processVisibilityProbe() -> (UnionCapabilityStatus, String) {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        if sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) != 0 || size == 0 {
            return (.restricted, "process list unavailable: \(String(cString: strerror(errno)))")
        }
        let count = size / MemoryLayout<kinfo_proc>.stride
        return (.info, "\(count) process entries visible (the sandbox normally limits this to this app)")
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

    /// "Injecting into our own app": load a library into THIS process and run
    /// its code. This is what LiveContainer/Union does by design — in-process,
    /// inside the sandbox. A real dlopen + dlsym + call.
    static func inProcessExecProbe() -> (UnionCapabilityStatus, String) {
        guard let handle = dlopen("/usr/lib/libz.1.dylib", RTLD_LAZY) else {
            return (.unavailable, "couldn't load libz: \(dlerror().map { String(cString: $0) } ?? "?")")
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "zlibVersion") else {
            return (.unavailable, "symbol not found")
        }
        typealias ZlibVersion = @convention(c) () -> UnsafePointer<CChar>?
        let fn = unsafeBitCast(sym, to: ZlibVersion.self)
        let version = fn().map { String(cString: $0) } ?? "?"
        return (.supported, "loaded a library into this process and ran its code (zlib \(version)) — this is Union's own in-sandbox loading")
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

    static let all: [(name: String, run: () -> (UnionCapabilityStatus, String))] = [
        ("Device & OS", deviceProbe),
        ("Write: app Documents", { writeProbe(docPath("union_probe.tmp")) }),
        ("Write: app tmp", { writeProbe((NSTemporaryDirectory() as NSString).appendingPathComponent("union_probe.tmp")) }),
        ("Write: /private/var/mobile", { writeProbe("/private/var/mobile/union_probe.tmp") }),
        ("Write: /usr/lib", { writeProbe("/usr/lib/union_probe.tmp") }),
        ("Read: /var/mobile/Library/Preferences", { readDirProbe("/var/mobile/Library/Preferences") }),
        ("Read: / (root)", rootProbe),
        ("Executable memory (JIT)", execMemoryProbe),
        ("Process visibility", processVisibilityProbe),
        ("Load framework: Vision (public)", { publicFrameworkProbe("/System/Library/Frameworks/Vision.framework/Vision") }),
        ("Load framework: SpringBoardServices (private)", { privateFrameworkProbe("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices") }),
        ("In-process code execution (own app)", inProcessExecProbe),
        ("Cross-process access (other apps)", crossProcessProbe),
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
            results.append(UnionCapabilityResult(name: check.name, status: r.0, detail: r.1))
            log("\(check.name): \(r.0.rawValue) — \(r.1)")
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

    func report() -> String {
        var out = "Union Capability Scan\n"
        if let startedAt { out += DateFormatter.localizedString(from: startedAt, dateStyle: .medium, timeStyle: .medium) + "\n" }
        out += summaryLine() + "\n\n"
        for r in results { out += "[\(r.status.rawValue)] \(r.name)\n    \(r.detail)\n" }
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
                Text("Runs real probes in Union's own process using supported APIs only — each is an ordinary call the OS is free to deny, reported honestly either way. No jailbreak verdict: a sandboxed app cannot tell whether an exploit exists, so that would be invented.")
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

                Section("Results") {
                    ForEach(model.results) { result in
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
