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
