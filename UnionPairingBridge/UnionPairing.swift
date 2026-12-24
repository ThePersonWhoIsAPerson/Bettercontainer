//
//  UnionPairing.swift
//  libUnionPairing.dylib
//
//  Makes a Remote Pairing (RPPairing) file on the iPhone itself, the way
//  StikDebug does: Union advertises itself as a pairable host on the local
//  network, the user taps "Pair with Union" in Settings → Privacy & Security
//  → Developer Mode, and idevice completes the handshake and writes the file.
//
//  Built by .github/build_union_pairing.sh against StikDebug's idevice FFI
//  library and loaded on demand by LiveContainerSwiftUI (UnionPairingService).
//

import Darwin
import Foundation
import idevice

/// Called once the listener is up: (listenerFD, serviceID, port, txtRecord, txtLength, ctx).
/// Return 0 to cancel.
public typealias UnionPairReadyCallback = @convention(c) (Int32, UnsafePointer<CChar>, UInt16, UnsafePointer<UInt8>, Int, UnsafeMutableRawPointer?) -> Int32
/// Called when Settings connects: (isThisDevice, ctx). Return 0 to cancel.
public typealias UnionPairConnectedCallback = @convention(c) (Int32, UnsafeMutableRawPointer?) -> Int32

private func dupError(_ message: String) -> UnsafeMutablePointer<CChar>? {
    strdup(message)
}

private func consume(_ error: UnsafeMutablePointer<IdeviceFfiError>, fallback: String) -> String {
    let message = error.pointee.message.flatMap { String(validatingUTF8: $0) } ?? fallback
    idevice_error_free(error)
    return message
}

private func makeListener() -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var reuse: Int32 = 1
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: INADDR_ANY)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, Darwin.listen(fd, 1) == 0 else {
        Darwin.close(fd)
        return -1
    }
    return fd
}

private func port(of fd: Int32) -> UInt16 {
    var address = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &length) }
    }
    return result == 0 ? UInt16(bigEndian: address.sin_port) : 0
}

/// True when the connecting peer is this same iPhone (Settings app).
private func isLocalPeer(_ connection: Int32) -> Bool {
    var peer = sockaddr_in()
    var local = sockaddr_in()
    var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
    var localLength = socklen_t(MemoryLayout<sockaddr_in>.size)
    let a = withUnsafeMutablePointer(to: &peer) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getpeername(connection, $0, &peerLength) }
    }
    let b = withUnsafeMutablePointer(to: &local) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(connection, $0, &localLength) }
    }
    guard a == 0, b == 0, peer.sin_family == sa_family_t(AF_INET) else { return false }
    return peer.sin_addr.s_addr == local.sin_addr.s_addr
}

/// The pairing host's Bonjour TXT record arrives as a property list.
private func txtRecord(from data: Data) -> Data? {
    guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
    var txt: [String: Data] = [:]
    for (key, value) in plist {
        if let string = value as? String { txt[key] = Data(string.utf8) }
        else if let data = value as? Data { txt[key] = data }
        else if let number = value as? NSNumber { txt[key] = Data(number.stringValue.utf8) }
    }
    return NetService.data(fromTXTRecord: txt)
}

/// Runs one pairing attempt. Blocks until Settings pairs, the listener is
/// closed (cancel) or an error happens. Returns nil on success (the file is
/// written to `outputPath`), otherwise an error message the caller frees.
@_cdecl("union_pair_run")
public func union_pair_run(_ hostname: UnsafePointer<CChar>,
                           _ outputPath: UnsafePointer<CChar>,
                           _ ready: UnionPairReadyCallback,
                           _ connected: UnionPairConnectedCallback,
                           _ ctx: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    var host: OpaquePointer?
    var serviceIDPointer: UnsafeMutablePointer<CChar>?
    var txtPointer: UnsafeMutablePointer<UInt8>?
    var txtLength: UInt = 0
    var altIRK = [UInt8](repeating: 0, count: 16)

    let prepareError = altIRK.withUnsafeMutableBufferPointer { irk in
        "Mac17,7".withCString { model in
            pairable_host_prepare(hostname, model, true, &host, &serviceIDPointer, &txtPointer, &txtLength, irk.baseAddress)
        }
    }
    if let prepareError {
        return dupError(consume(prepareError, fallback: "Could not prepare pairing."))
    }
    defer {
        pairable_host_free(host)
        idevice_string_free(serviceIDPointer)
        idevice_data_free(txtPointer, UInt(txtLength))
    }
    guard let host, let serviceIDPointer, let txtPointer else {
        return dupError("Pairing did not return its network details.")
    }
    guard let txt = txtRecord(from: Data(bytes: txtPointer, count: Int(txtLength))) else {
        return dupError("Pairing returned invalid network details.")
    }

    let listener = makeListener()
    guard listener >= 0 else { return dupError("Could not start listening for Settings (\(String(cString: strerror(errno))))") }
    defer { Darwin.close(listener) }

    let keepGoing = txt.withUnsafeBytes { raw -> Int32 in
        ready(listener, serviceIDPointer, port(of: listener), raw.bindMemory(to: UInt8.self).baseAddress!, txt.count, ctx)
    }
    guard keepGoing != 0 else { return dupError("Pairing was cancelled.") }

    let connection = Darwin.accept(listener, nil, nil)
    guard connection >= 0 else { return dupError("Pairing was cancelled.") }
    defer { Darwin.close(connection) }

    let local = isLocalPeer(connection)
    guard connected(local ? 1 : 0, ctx) != 0 else { return dupError("Pairing was cancelled.") }
    guard local else { return dupError("Another device tried to pair. Pair from this iPhone's own Settings.") }

    var peer: UnsafeMutablePointer<RpPairingPeerDeviceC>?
    var pairingFile: OpaquePointer?
    if let error = pairable_host_accept_fd(host, connection, { _, _ in }, nil, &peer, &pairingFile) {
        return dupError(consume(error, fallback: "Pairing failed."))
    }
    defer {
        rp_pairing_file_free(pairingFile)
        rppairing_peer_device_free(peer)
    }
    guard let pairingFile else { return dupError("Pairing finished without a pairing file.") }
    if let error = rp_pairing_file_write(pairingFile, outputPath) {
        return dupError(consume(error, fallback: "Could not save the pairing file."))
    }
    return nil
}

// MARK: - Installing apps on this iPhone (Union's own installer)
//
// Opens the RemotePairing tunnel to this iPhone with the pairing file (the
// same way StikDebug does), then uses AFC to upload the signed app and
// installation_proxy to install it. Needs the loopback VPN (LocalDevVPN),
// like JIT does.

private final class Tunnel {
    var adapter: OpaquePointer?
    var handshake: OpaquePointer?

    deinit {
        if let handshake { rsd_handshake_free(handshake) }
        if let adapter { adapter_free(adapter) }
    }
}

private func openTunnel(_ pairingPath: UnsafePointer<CChar>, _ host: UnsafePointer<CChar>, _ port: UInt16) throws -> Tunnel {
    var pairingFile: OpaquePointer?
    if let error = rp_pairing_file_read(pairingPath, &pairingFile) {
        throw PairingError(consume(error, fallback: "Could not read the pairing file."))
    }
    guard let pairingFile else { throw PairingError("Could not read the pairing file.") }
    defer { rp_pairing_file_free(pairingFile) }

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = (port == 0 ? 49152 : port).bigEndian
    guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
        throw PairingError("Invalid device address.")
    }
    let tunnel = Tunnel()
    let error = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            tunnel_create_rppairing($0, socklen_t(MemoryLayout<sockaddr_in>.size), "Union", pairingFile, nil, nil, &tunnel.adapter, &tunnel.handshake)
        }
    }
    if let error {
        throw PairingError("Could not reach this iPhone. Make sure LocalDevVPN is connected. (\(consume(error, fallback: "tunnel failed")))")
    }
    guard tunnel.adapter != nil, tunnel.handshake != nil else {
        throw PairingError("Could not reach this iPhone. Make sure LocalDevVPN is connected.")
    }
    return tunnel
}

private struct PairingError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private func lockdownString(_ client: OpaquePointer, _ key: String) -> String? {
    var value: plist_t?
    let error = key.withCString { lockdownd_get_value(client, $0, nil, &value) }
    if let error { idevice_error_free(error); return nil }
    guard let value else { return nil }
    defer { plist_free(value) }
    var raw: UnsafeMutablePointer<CChar>?
    plist_get_string_val(value, &raw)
    guard let raw else { return nil }
    defer { plist_mem_free(raw) }
    return String(cString: raw)
}

private func jsonString(_ object: [String: Any]) -> UnsafeMutablePointer<CChar>? {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return strdup(String(decoding: data, as: UTF8.self))
}

/// Returns malloc'd JSON: {"ok":true,"udid","name"} or {"ok":false,"error"}.
@_cdecl("union_device_info")
public func union_device_info(_ pairingPath: UnsafePointer<CChar>, _ host: UnsafePointer<CChar>, _ port: UInt16) -> UnsafeMutablePointer<CChar>? {
    do {
        let tunnel = try openTunnel(pairingPath, host, port)
        var udid: String?
        var name: String?
        var lockdown: OpaquePointer?
        if lockdownd_connect_rsd(tunnel.adapter, tunnel.handshake, &lockdown) == nil, let lockdown {
            udid = lockdownString(lockdown, "UniqueDeviceID")
            name = lockdownString(lockdown, "DeviceName")
            lockdownd_client_free(lockdown)
        }
        if udid == nil {
            var raw: UnsafeMutablePointer<CChar>?
            if let error = rsd_get_uuid(tunnel.handshake, &raw) { idevice_error_free(error) }
            if let raw { udid = String(cString: raw); idevice_string_free(raw) }
        }
        guard let udid else { return jsonString(["ok": false, "error": "Could not read this iPhone's identifier."]) }
        return jsonString(["ok": true, "udid": udid, "name": name ?? "iPhone"])
    } catch let error as PairingError {
        return jsonString(["ok": false, "error": error.message])
    } catch {
        return jsonString(["ok": false, "error": "\(error)"])
    }
}

/// Every app on this iPhone, from installation_proxy (StikDebug's way).
/// Returns malloc'd JSON {"ok":true,"apps":[{"id","name","debuggable","type","team"}]},
/// with "version", "build", "path", "container", "executable" and "schemes" when known.
@_cdecl("union_device_apps")
public func union_device_apps(_ pairingPath: UnsafePointer<CChar>, _ host: UnsafePointer<CChar>, _ port: UInt16) -> UnsafeMutablePointer<CChar>? {
    do {
        let tunnel = try openTunnel(pairingPath, host, port)
        var installer: OpaquePointer?
        if let error = installation_proxy_connect_rsd(tunnel.adapter, tunnel.handshake, &installer) {
            throw PairingError(consume(error, fallback: "Could not open the installer on this iPhone."))
        }
        guard let installer else { throw PairingError("Could not open the installer on this iPhone.") }
        defer { installation_proxy_client_free(installer) }

        var rawApps: UnsafeMutableRawPointer?
        var count = 0
        if let error = installation_proxy_get_apps(installer, nil, nil, 0, &rawApps, &count) {
            throw PairingError(consume(error, fallback: "Could not list the apps on this iPhone."))
        }
        var apps: [[String: Any]] = []
        if let rawApps, count > 0 {
            let list = rawApps.assumingMemoryBound(to: plist_t?.self)
            defer {
                for index in 0..<count { plist_free(list[index]) }
                idevice_data_free(rawApps.assumingMemoryBound(to: UInt8.self), UInt(count * MemoryLayout<plist_t?>.stride))
            }
            for index in 0..<count {
                var binary: UnsafeMutablePointer<CChar>?
                var length: UInt32 = 0
                guard plist_to_bin(list[index], &binary, &length) == PLIST_ERR_SUCCESS, let binary, length > 0 else { continue }
                let data = Data(bytes: binary, count: Int(length))
                plist_mem_free(binary)
                guard let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                      let id = info["CFBundleIdentifier"] as? String else { continue }
                let type = info["ApplicationType"] as? String ?? ""
                let name = [info["CFBundleDisplayName"], info["CFBundleName"]]
                    .compactMap { $0 as? String }.first { !$0.isEmpty } ?? id
                let entitlements = info["Entitlements"] as? [String: Any]
                // The signing team, like SideStore checks: the team-identifier
                // entitlement, or the prefix of application-identifier.
                var team = entitlements?["com.apple.developer.team-identifier"] as? String ?? ""
                if team.isEmpty, let appID = entitlements?["application-identifier"] as? String,
                   let dot = appID.firstIndex(of: ".") {
                    team = String(appID[..<dot])
                }
                var app: [String: Any] = ["id": id, "name": name, "type": type, "team": team,
                                          "debuggable": entitlements?["get-task-allow"] as? Bool ?? false]
                for (key, source) in [("version", "CFBundleShortVersionString"), ("build", "CFBundleVersion"), ("path", "Path"),
                                      ("container", "Container"), ("executable", "CFBundleExecutable")] {
                    if let value = info[source] as? String { app[key] = value }
                }
                let schemes = (info["CFBundleURLTypes"] as? [[String: Any]] ?? [])
                    .flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
                if !schemes.isEmpty { app["schemes"] = schemes }
                apps.append(app)
            }
        }
        return jsonString(["ok": true, "apps": apps])
    } catch let error as PairingError {
        return jsonString(["ok": false, "error": error.message])
    } catch {
        return jsonString(["ok": false, "error": "\(error)"])
    }
}

public typealias UnionInstallProgress = @convention(c) (Double, UnsafeMutableRawPointer?) -> Void

private final class InstallProgressBox {
    let callback: UnionInstallProgress?
    let context: UnsafeMutableRawPointer?
    init(_ callback: UnionInstallProgress?, _ context: UnsafeMutableRawPointer?) {
        self.callback = callback
        self.context = context
    }
    func report(_ value: Double) { callback?(value, context) }
}

private func upload(_ afc: OpaquePointer, local: URL, remote: String, box: InstallProgressBox, done: inout Int64, total: Int64) throws {
    if let error = remote.withCString({ afc_make_directory(afc, $0) }) {
        throw PairingError(consume(error, fallback: "Could not create \(remote)"))
    }
    let items = try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    for item in items {
        let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let target = remote + "/" + item.lastPathComponent
        if values.isDirectory == true, values.isSymbolicLink != true {
            try upload(afc, local: item, remote: target, box: box, done: &done, total: total)
            continue
        }
        let data = try Data(contentsOf: item.resolvingSymlinksInPath())
        var file: OpaquePointer?
        if let error = target.withCString({ afc_file_open(afc, $0, AfcWrOnly, &file) }) {
            throw PairingError(consume(error, fallback: "Could not upload \(item.lastPathComponent)"))
        }
        guard let file else { throw PairingError("Could not upload \(item.lastPathComponent)") }
        var failure: String?
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            let chunk = 1 << 20
            while offset < data.count {
                let length = min(chunk, data.count - offset)
                if let error = afc_file_write(file, base + offset, length) {
                    failure = consume(error, fallback: "Upload failed")
                    return
                }
                offset += length
                done += Int64(length)
                box.report(0.7 * Double(done) / Double(max(total, 1)))
            }
        }
        if let error = afc_file_close(file) { idevice_error_free(error) }
        if let failure { throw PairingError(failure) }
    }
}

private func directorySize(_ url: URL) -> Int64 {
    guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 1 }
    var total: Int64 = 0
    for case let item as URL in enumerator {
        total += Int64((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    return max(total, 1)
}

/// Installs a signed .app on this iPhone. Returns NULL on success or a malloc'd error.
@_cdecl("union_device_install")
public func union_device_install(_ pairingPath: UnsafePointer<CChar>,
                                 _ host: UnsafePointer<CChar>,
                                 _ port: UInt16,
                                 _ appPath: UnsafePointer<CChar>,
                                 _ progress: UnionInstallProgress?,
                                 _ context: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    let box = InstallProgressBox(progress, context)
    do {
        let tunnel = try openTunnel(pairingPath, host, port)
        let app = URL(fileURLWithPath: String(cString: appPath))
        let staging = "PublicStaging/Union-\(UUID().uuidString.prefix(8))/\(app.lastPathComponent)"

        var afc: OpaquePointer?
        if let error = afc_client_connect_rsd(tunnel.adapter, tunnel.handshake, &afc) {
            throw PairingError(consume(error, fallback: "Could not open the file service on this iPhone."))
        }
        guard let afc else { throw PairingError("Could not open the file service on this iPhone.") }
        defer { afc_client_free(afc) }
        if let error = "PublicStaging".withCString({ afc_make_directory(afc, $0) }) { idevice_error_free(error) }
        let parent = (staging as NSString).deletingLastPathComponent
        if let error = parent.withCString({ afc_make_directory(afc, $0) }) { idevice_error_free(error) }

        var done: Int64 = 0
        try upload(afc, local: app, remote: staging, box: box, done: &done, total: directorySize(app))

        var installer: OpaquePointer?
        if let error = installation_proxy_connect_rsd(tunnel.adapter, tunnel.handshake, &installer) {
            throw PairingError(consume(error, fallback: "Could not open the installer on this iPhone."))
        }
        guard let installer else { throw PairingError("Could not open the installer on this iPhone.") }
        defer { installation_proxy_client_free(installer) }

        let options = plist_new_dict()
        plist_dict_set_item(options, "PackageType", plist_new_string("Developer"))
        defer { plist_free(options) }
        let unmanaged = Unmanaged.passRetained(box)
        defer { unmanaged.release() }
        let error = staging.withCString { path in
            installation_proxy_install_with_callback(installer, path, options, { percent, ctx in
                guard let ctx else { return }
                Unmanaged<InstallProgressBox>.fromOpaque(ctx).takeUnretainedValue().report(0.7 + 0.3 * Double(percent) / 100)
            }, unmanaged.toOpaque())
        }
        if let error = parent.withCString({ afc_remove_path_and_contents(afc, $0) }) { idevice_error_free(error) }
        if let error {
            throw PairingError(consume(error, fallback: "Installing failed."))
        }
        box.report(1)
        return nil
    } catch let error as PairingError {
        return strdup(error.message)
    } catch {
        return strdup("\(error)")
    }
}

// MARK: - Launching other apps for JIT (Union as StikDebug)
//
// Launches an installed app suspended through process control (DDI must be
// mounted: lc_stikjit_prepare does that) and returns its PID. The connection
// stays open until union_device_launch_finish, so the app is not killed
// before StikJIT has attached to it.

private final class LaunchSession {
    let tunnel: Tunnel
    var server: OpaquePointer?
    var control: OpaquePointer?
    init(tunnel: Tunnel) { self.tunnel = tunnel }
    deinit {
        if let control { process_control_free(control) }
        if let server { remote_server_free(server) }
    }
}

private var launchSessions: [Int32: LaunchSession] = [:]
private let launchLock = NSLock()

/// Returns malloc'd JSON {"ok":true,"pid"} or {"ok":false,"error"}.
@_cdecl("union_device_launch_suspended")
public func union_device_launch_suspended(_ pairingPath: UnsafePointer<CChar>,
                                          _ host: UnsafePointer<CChar>,
                                          _ port: UInt16,
                                          _ bundleID: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    do {
        let session = LaunchSession(tunnel: try openTunnel(pairingPath, host, port))
        if let error = remote_server_connect_rsd(session.tunnel.adapter, session.tunnel.handshake, &session.server) {
            throw PairingError(consume(error, fallback: "Could not open developer services. Is the Developer Disk Image mounted?"))
        }
        if let error = process_control_new(session.server, &session.control) {
            throw PairingError(consume(error, fallback: "Could not open process control."))
        }
        var pid: UInt64 = 0
        if let error = process_control_launch_app(session.control, bundleID, nil, 0, nil, 0, true, true, &pid) {
            throw PairingError(consume(error, fallback: "Could not launch the app."))
        }
        guard let target = Int32(exactly: pid), target > 0 else {
            throw PairingError("The app did not return a process ID.")
        }
        launchLock.lock(); launchSessions[target] = session; launchLock.unlock()
        return jsonString(["ok": true, "pid": Int(target)])
    } catch let error as PairingError {
        return jsonString(["ok": false, "error": error.message])
    } catch {
        return jsonString(["ok": false, "error": "\(error)"])
    }
}

@_cdecl("union_device_launch_finish")
public func union_device_launch_finish(_ pid: Int32) {
    launchLock.lock(); launchSessions[pid] = nil; launchLock.unlock()
}
