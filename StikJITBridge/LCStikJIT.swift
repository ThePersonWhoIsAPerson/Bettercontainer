// LCStikJIT: a tiny C-callable wrapper around StikJIT.xcframework.
//
// LiveContainer loads this library with dlopen() only when Built-in StikJIT is
// used, so LiveContainer itself keeps working on iOS versions older than 17.4
// (StikJIT's minimum) and the Xcode project does not need a new target.
//
// Built by .github/build_stikjit_bridge.sh and placed in
// LiveContainer.app/Frameworks next to StikJIT.framework.
//
// The JIT target is always a *different* process (the guest's LiveProcess), so
// the main app can attach directly: StikJIT only needs a helper process when
// an app wants JIT for itself.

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
