// LCStikJIT: a tiny C-callable wrapper around StikJIT.xcframework.
//
// LiveContainer loads this library with dlopen() only when Built-in StikJIT is
// used, so LiveContainer itself keeps working on iOS versions older than 17.4
// (StikJIT's minimum) and the Xcode project does not need a new target.
//
// Built by .github/build_stikjit_bridge.sh and placed in
// LiveContainer.app/Frameworks next to StikJIT.framework.
//
// The JIT target must be a *different* process from the one attaching. When the
// guest is a LiveProcess, the main app attaches directly. When the guest runs
// in LiveContainer's own process, LiveContainer starts its LiveProcess
// extension with this library as a "custom payload" (lc_stikjit_helper_main),
// and that helper attaches from outside, the way StikDebug does.

import Foundation
import StikJIT

public typealias LCStikJITLogCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> Void

private func ddiPaths(_ ddiDirectory: UnsafePointer<CChar>) -> DDIPaths {
    let dir = URL(fileURLWithPath: String(cString: ddiDirectory), isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return DDIPaths.default(in: dir)
}

private func describe(_ stage: StikJIT.PreparationStage) -> String {
    switch stage {
    case .checkingReachability: return "Checking that the device is reachable through LocalDevVPN..."
    case .checkingDDI: return "Checking the Developer Disk Image..."
    case .downloadingDDI(let fraction, let status): return "Downloading Developer Disk Image (\(Int(fraction * 100))%) \(status)"
    case .mountingDDI(let fraction): return "Mounting Developer Disk Image (\(Int(fraction * 100))%)"
    case .verifyingDDI: return "Verifying Developer Disk Image..."
    case .ready: return "Device ready."
    }
}

private func dup(_ s: String) -> UnsafeMutablePointer<CChar>? { strdup(s) }

/// -1 unknown, 0 not present, 1 present.
@_cdecl("lc_stikjit_txm_present")
public func lc_stikjit_txm_present() -> Int32 {
    guard let present = StikJIT.isTXMPresent else { return -1 }
    return present ? 1 : 0
}

/// Blocks until JIT is enabled for `targetPID` (and, where TXM is present, until
/// the script has finished its breakpoint protocol with the target).
/// Returns NULL on success or a malloc'd error string the caller must free().
///
/// - scriptBase64: base64 JS script for this app, or NULL/empty to use the
///   bundled universal script.
@_cdecl("lc_stikjit_enable")
public func lc_stikjit_enable(_ targetPID: Int32,
                              _ pairingFilePath: UnsafePointer<CChar>,
                              _ ddiDirectory: UnsafePointer<CChar>,
                              _ scriptBase64: UnsafePointer<CChar>?,
                              _ forceScript: Bool,
                              _ context: UnsafeMutableRawPointer?,
                              _ log: LCStikJITLogCallback?) -> UnsafeMutablePointer<CChar>? {
    let emit: (String) -> Void = { message in
        guard let log else { return }
        message.withCString { log(context, $0) }
    }
    let pairing = URL(fileURLWithPath: String(cString: pairingFilePath))
    guard FileManager.default.isReadableFile(atPath: pairing.path) else {
        return dup("No pairing file found. Import one in Settings → JIT → Built-in StikJIT.")
    }

    var script: StikJIT.Script = .universal
    if let scriptBase64 {
        let value = String(cString: scriptBase64)
        if !value.isEmpty { script = .customBase64(value) }
    }

    do {
        try StikJIT.enableJIT(targetPID: targetPID,
                              pairingFile: pairing,
                              ddiPaths: ddiPaths(ddiDirectory),
                              script: script,
                              forceScript: forceScript,
                              preparationProgress: { emit(describe($0)) },
                              progress: emit)
        return nil
    } catch {
        return dup(error.localizedDescription)
    }
}

/// Checks reachability and mounts the DDI without attaching to anything.
/// Returns NULL when ready, otherwise a malloc'd reason string.
@_cdecl("lc_stikjit_prepare")
public func lc_stikjit_prepare(_ pairingFilePath: UnsafePointer<CChar>,
                               _ ddiDirectory: UnsafePointer<CChar>,
                               _ context: UnsafeMutableRawPointer?,
                               _ log: LCStikJITLogCallback?) -> UnsafeMutablePointer<CChar>? {
    let pairing = URL(fileURLWithPath: String(cString: pairingFilePath))
    guard FileManager.default.isReadableFile(atPath: pairing.path) else {
        return dup("No pairing file found.")
    }
    let readiness = StikJIT.prepareDevice(pairingFile: pairing, paths: ddiPaths(ddiDirectory)) { stage in
        guard let log else { return }
        describe(stage).withCString { log(context, $0) }
    }
    switch readiness {
    case .ready: return nil
    case .unreachable(let reason): return dup("Unreachable: \(reason)")
    case .preparationFailed(let reason): return dup("Not ready: \(reason)")
    }
}

@_cdecl("lc_stikjit_reset_ddi")
public func lc_stikjit_reset_ddi(_ ddiDirectory: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    do {
        try StikJIT.resetCachedDDI(at: ddiPaths(ddiDirectory))
        return nil
    } catch {
        return dup(error.localizedDescription)
    }
}


// MARK: - Helper process entry (LiveProcess custom payload)

private final class HelperLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    func add(_ line: String) {
        lock.lock(); lines.append("\(formatter.string(from: Date())) \(line)"); lock.unlock()
    }
    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(lines.suffix(50))
    }
}

private typealias AppInfoGetter = @convention(c) (AnyClass, Selector) -> Unmanaged<NSDictionary>?

/// Launch parameters LiveContainer passed to the LiveProcess extension.
private func helperLaunchInfo() -> [String: Any] {
    let sel = NSSelectorFromString("retrievedAppInfo")
    guard let cls = NSClassFromString("LiveProcessHandler"),
          let method = class_getClassMethod(cls, sel) else { return [:] }
    let getter = unsafeBitCast(method_getImplementation(method), to: AppInfoGetter.self)
    return (getter(cls, sel)?.takeUnretainedValue() as? [String: Any]) ?? [:]
}

/// Entry point when LiveProcess runs this library as its payload. Attaches to
/// `jitPID`, writes the result for LiveContainer to read, then exits.
@_cdecl("lc_stikjit_helper_main")
public func lc_stikjit_helper_main(_ argc: Int32,
                                   _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                                   _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                                   _ apple: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    let info = helperLaunchInfo()
    let log = HelperLog()
    log.add("Helper started (pid \(getpid())).")

    func resolve(_ key: String) -> URL? {
        guard let data = info[key] as? Data else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        return url
    }
    let ddiURL = resolve("ddiDirBookmark")
    let pairingURL = resolve("pairingDirBookmark")

    func finish(_ error: String?) -> Never {
        if let ddiDirectory = ddiURL, let name = info["resultFileName"] as? String, !name.contains("/") {
            var result: [String: Any] = ["ok": error == nil, "log": log.all]
            if let error { result["error"] = error }
            _ = (result as NSDictionary).write(to: ddiDirectory.appendingPathComponent(name), atomically: true)
        }
        exit(0)
    }

    guard let pid = (info["jitPID"] as? NSNumber)?.int32Value, pid > 0 else {
        finish("The JIT helper wasn't told which app to attach to.")
    }
    guard let ddiDirectory = ddiURL, let pairingDirectory = pairingURL else {
        finish("The JIT helper couldn't open LiveContainer's JIT files.")
    }
    let pairing = pairingDirectory.appendingPathComponent("pairingFile.plist")
    guard FileManager.default.isReadableFile(atPath: pairing.path) else {
        finish("The JIT helper can't read the pairing file.")
    }
    var script: StikJIT.Script = .universal
    if let value = info["scriptBase64"] as? String, !value.isEmpty { script = .customBase64(value) }
    let forceScript = (info["forceScript"] as? NSNumber)?.boolValue ?? false
    log.add("Attaching to pid \(pid) (script: \(info["scriptBase64"] == nil ? "universal" : "custom"), force script: \(forceScript)).")

    do {
        try ddiDirectory.path.withCString { ddi in
            try StikJIT.enableJIT(targetPID: pid,
                                  pairingFile: pairing,
                                  ddiPaths: ddiPaths(ddi),
                                  script: script,
                                  forceScript: forceScript,
                                  preparationProgress: { log.add(describe($0)) },
                                  progress: { log.add($0) })
        }
        log.add("Done.")
        finish(nil)
    } catch {
        log.add("Failed: \(error.localizedDescription)")
        finish(error.localizedDescription)
    }
}
