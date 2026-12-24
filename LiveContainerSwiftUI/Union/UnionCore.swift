//
//  UnionCore.swift
//  LiveContainerSwiftUI
//
//  Union's own sideloading: the Apple Account, this iPhone, and on-device
//  anisette, all inside Union.
//
//  - Union Engine (libUnionEngine.dylib, Rust/isideload): sign-in, two-factor,
//    certificates, App IDs, device registration, signing.
//  - Union Device (libUnionPairing.dylib, StikDebug's idevice library):
//    pairing, installing over the RemotePairing tunnel, launching for JIT.
//  - UnionAnisette.framework (Apple's Mac CoreADI, emulated): on-device anisette.
//

import Foundation
import Network
import Security
import SwiftUI
import UIKit
import Compression
import CryptoKit

// MARK: - Libraries

enum UnionLibrary {
    private static func load(_ relativePath: String) -> UnsafeMutableRawPointer? {
        guard let frameworks = Bundle.main.privateFrameworksPath else { return nil }
        return dlopen((frameworks as NSString).appendingPathComponent(relativePath), RTLD_NOW | RTLD_LOCAL)
    }

    static let engine = load("libUnionEngine.dylib")
    static let device = load("libUnionPairing.dylib")
    static let anisette = load("UnionAnisette.framework/UnionAnisette")

    static func symbol<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as: T.Type) -> T? {
        guard let handle, let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    /// Reads a malloc'd C string as JSON and frees it.
    static func json(_ pointer: UnsafeMutablePointer<CChar>?, free release: (UnsafeMutablePointer<CChar>) -> Void = { Darwin.free($0) }) -> [String: Any] {
        guard let pointer else { return ["ok": false, "error": "No answer"] }
        defer { release(pointer) }
        let text = String(cString: pointer)
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? ["ok": false, "error": text]
    }
}

/// Union's debug log (Settings → Debugging). Lines also go to the engine's log view.
enum UnionLog {
    private static let lock = NSLock()
    static var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Union/Union.log")
    }

    static func add(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(message)\n"
        lock.lock(); defer { lock.unlock() }
        let url = file
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
            // Keep it small: trim to the last 200 KB when it passes 400 KB.
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 400_000,
               let data = try? Data(contentsOf: url) {
                try? data.suffix(200_000).write(to: url, options: .atomic)
            }
        } else {
            try? Data(line.utf8).write(to: url, options: .atomic)
        }
    }

    static func read() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

    /// The engine's own log (sign-in, signing, Apple's answers), newest last.
    static func engine() -> String {
        typealias LogFn = @convention(c) () -> UnsafeMutablePointer<CChar>?
        typealias FreeFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
        guard let fn = UnionLibrary.symbol(UnionLibrary.engine, "ue_log", as: LogFn.self), let pointer = fn() else { return "" }
        let text = String(cString: pointer)
        UnionLibrary.symbol(UnionLibrary.engine, "ue_free", as: FreeFn.self)?(pointer)
        return text.split(separator: "\n").map { line -> String in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let secs = Double(parts[0]) else { return String(line) }
            return "\(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: secs))) \(parts[1])"
        }.joined(separator: "\n")
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: file)
        typealias VoidFn = @convention(c) () -> Void
        UnionLibrary.symbol(UnionLibrary.engine, "ue_clear_log", as: VoidFn.self)?()
    }
}

struct UnionError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - This iPhone (RemotePairing tunnel)

enum UnionDevice {
    /// LocalDevVPN's loopback address, the same one StikJIT uses.
    static let host = "10.7.0.1"

    private typealias InfoFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UInt16) -> UnsafeMutablePointer<CChar>?
    private typealias InstallProgress = @convention(c) (Double, UnsafeMutableRawPointer?) -> Void
    private typealias InstallFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UInt16, UnsafePointer<CChar>, InstallProgress?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias LaunchFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UInt16, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias FinishFn = @convention(c) (Int32) -> Void

    static var pairingFile: URL { LCBuiltInJIT.pairingFileURL }
    static var hasPairingFile: Bool { FileManager.default.isReadableFile(atPath: pairingFile.path) }

    private static func requirePairing() throws {
        guard hasPairingFile else {
            throw UnionError("Pair this iPhone first (Settings → Pairing & JIT → Pair This iPhone).")
        }
    }

    /// RemotePairing port, found over Bonjour on the loopback interface.
    static func port() -> UInt16 { UnionRemotePairingPort.resolve() }

    /// Every app on this iPhone, through the pairing tunnel (like StikDebug).
    /// `type` is "User", "System" or "Internal".
    static func installedApps() throws -> [(id: String, name: String, debuggable: Bool, type: String, team: String)] {
        try installedAppDetails().compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return (id, item["name"] as? String ?? id, item["debuggable"] as? Bool ?? false, item["type"] as? String ?? "", item["team"] as? String ?? "")
        }
    }

    /// The same list with everything the installer says (see union_device_apps).
    static func installedAppDetails() throws -> [[String: Any]] {
        try requirePairing()
        guard let fn = UnionLibrary.symbol(UnionLibrary.device, "union_device_apps", as: InfoFn.self) else {
            throw UnionError("This build of Union is missing its device component.")
        }
        let result = UnionLibrary.json(pairingFile.path.withCString { pairing in
            host.withCString { fn(pairing, $0, port()) }
        })
        guard result["ok"] as? Bool == true, let list = result["apps"] as? [[String: Any]] else {
            throw UnionError(result["error"] as? String ?? "Could not list this iPhone's apps.")
        }
        return list
    }

    static func info() throws -> (udid: String, name: String) {
        try requirePairing()
        guard let fn = UnionLibrary.symbol(UnionLibrary.device, "union_device_info", as: InfoFn.self) else {
            throw UnionError("This build of Union is missing its device component.")
        }
        let result = UnionLibrary.json(pairingFile.path.withCString { pairing in
            host.withCString { fn(pairing, $0, port()) }
        })
        guard result["ok"] as? Bool == true, let udid = result["udid"] as? String else {
            throw UnionError(result["error"] as? String ?? "Could not reach this iPhone.")
        }
        return (udid, result["name"] as? String ?? "iPhone")
    }

    private final class ProgressBox {
        let handler: (Double) -> Void
        init(_ handler: @escaping (Double) -> Void) { self.handler = handler }
    }

    static func install(app: URL, progress: @escaping (Double) -> Void) throws {
        try requirePairing()
        guard let fn = UnionLibrary.symbol(UnionLibrary.device, "union_device_install", as: InstallFn.self) else {
            throw UnionError("This build of Union is missing its device component.")
        }
        let box = Unmanaged.passRetained(ProgressBox(progress))
        defer { box.release() }
        let error = pairingFile.path.withCString { pairing in
            host.withCString { hostPtr in
                app.path.withCString { appPtr in
                    fn(pairing, hostPtr, port(), appPtr, { value, ctx in
                        guard let ctx else { return }
                        Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue().handler(value)
                    }, box.toOpaque())
                }
            }
        }
        if let error {
            defer { free(error) }
            throw UnionError(String(cString: error))
        }
    }

    static func launchSuspended(bundleID: String) throws -> Int32 {
        try requirePairing()
        guard let fn = UnionLibrary.symbol(UnionLibrary.device, "union_device_launch_suspended", as: LaunchFn.self) else {
            throw UnionError("This build of Union is missing its device component.")
        }
        let result = UnionLibrary.json(pairingFile.path.withCString { pairing in
            host.withCString { hostPtr in bundleID.withCString { fn(pairing, hostPtr, port(), $0) } }
        })
        guard result["ok"] as? Bool == true, let pid = result["pid"] as? Int else {
            throw UnionError(result["error"] as? String ?? "Could not launch the app.")
        }
        return Int32(pid)
    }

    static func finishLaunch(pid: Int32) {
        UnionLibrary.symbol(UnionLibrary.device, "union_device_launch_finish", as: FinishFn.self)?(pid)
    }
}

/// Finds the RemotePairing port the way StikDebug does (Bonjour, preferring
/// the loopback interface), falling back to 49152.
final class UnionRemotePairingPort {
    private static var cached: UInt16?
    private let queue = DispatchQueue(label: "union.remotepairing.port")
    private let done = DispatchSemaphore(value: 0)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var found: UInt16?

    static func resolve(timeout: TimeInterval = 3) -> UInt16 {
        if let cached { return cached }
        let worker = UnionRemotePairingPort()
        worker.queue.async { worker.start() }
        _ = worker.done.wait(timeout: .now() + timeout)
        let port = worker.queue.sync { () -> UInt16? in
            worker.browser?.cancel(); worker.connection?.cancel()
            return worker.found
        }
        if let port { cached = port }
        return port ?? 49152
    }

    private func start() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.connection == nil else { return }
            let candidates = results.filter { if case .service = $0.endpoint { return true }; return false }
            guard let pick = candidates.first(where: { $0.interfaces.contains { $0.name.hasPrefix("lo") } }) ?? candidates.first else { return }
            let connection = NWConnection(to: pick.endpoint, using: parameters)
            self.connection = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection else { return }
                if case .ready = state,
                   case let .hostPort(_, port)? = connection.currentPath?.remoteEndpoint {
                    self.found = port.rawValue
                    self.done.signal()
                }
            }
            connection.start(queue: self.queue)
        }
        browser.start(queue: queue)
    }
}

// MARK: - Keychain

enum UnionKeychain {
    private static let service = "xyz.litnis.union.account"

    static func save(email: String, password: String) {
        delete()
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: email,
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func load() -> (email: String, password: String)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let item = result as? [String: Any],
              let email = item[kSecAttrAccount as String] as? String,
              let data = item[kSecValueData as String] as? Data else { return nil }
        return (email, String(decoding: data, as: UTF8.self))
    }

    static func delete() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
}

// MARK: - On-device anisette

enum UnionOnDeviceAnisette {
    private typealias HeadersFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias ResetFn = @convention(c) (UnsafePointer<CChar>) -> Void

    static var isAvailable: Bool { UnionLibrary.anisette != nil }

    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Union/Anisette", isDirectory: true)
    }
    private static var libraryFolder: URL { root.appendingPathComponent("mac-lib", isDirectory: true) }
    static var library: URL { libraryFolder.appendingPathComponent("CoreADI") }
    static var provisioning: URL { root.appendingPathComponent("mac-identity", isDirectory: true) }

    /// Up to 1.0.10 Union used Apple's Android libraries, whose identities
    /// Apple refuses at sign-in. Their files and identity are not reused.
    static let identifierKey = "UnionMacAnisetteIdentifier"
    private static func removeAndroidFiles() {
        for name in ["lib", "lib-pinned", "provisioning"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        UserDefaults.standard.removeObject(forKey: "UnionAnisetteIdentifier")
    }

    /// The UUID this iPhone's anisette identity is made from.
    static var identifier: String {
        if let value = UserDefaults.standard.string(forKey: identifierKey) { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: identifierKey)
        return value
    }

    /// Forgets the identity; the next request makes a new one.
    static func forgetIdentity() {
        reset()
        UserDefaults.standard.removeObject(forKey: identifierKey)
    }

    // Apple's Mac CoreADI, taken out of Apple's own iTunes 12.8.3 installer
    // with a range request (3.5 MB of it). Source of the offsets and hashes:
    // github.com/jbisfun/omnisette, checked against Apple's file on 2026-12-24.
    private static let installerURL = URL(string: "https://secure-appldnld.apple.com/itunes12/041-56365-20210413-79A5AC6D-6B0A-46EC-B399-5A381183E3BE/iTunes12.8.3.dmg")!
    private static let payloadOffset = 184_678_769
    private static let payloadLength = 3_471_595
    private static let payloadHash = "8a6c068c95036326eb2d2885fa60912ed0f7229d0939ae92934a70a3bb6cf025"
    private static let libraryHash = "2eafc3c79c7f41a8afbfbeaaf23ee5dab5ad5bda55ec8e54dbc0ddf1d20ce630"
    private static let libraryPath = "System/Library/PrivateFrameworks/CoreADI.framework/Versions/A/CoreADI"

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The file is only ever saved after its hash was checked.
    static var libraryReady: Bool { FileManager.default.fileExists(atPath: library.path) }

    private static func downloadPayload() throws -> Data {
        final class Box: @unchecked Sendable { var data: Data?; var error: Error? }
        var request = URLRequest(url: installerURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("bytes=\(payloadOffset)-\(payloadOffset + payloadLength - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        var lastError: Error?
        for attempt in 1...4 {
            if attempt > 1 { UnionLog.add("Apple's Mac library: retry \(attempt)"); Thread.sleep(forTimeInterval: 2) }
            let box = Box()
            let done = DispatchSemaphore(value: 0)
            // To a file, so a server that ignores the range can't fill memory.
            URLSession.shared.downloadTask(with: request) { file, response, error in
                if let file, (response as? HTTPURLResponse)?.statusCode == 206 { box.data = try? Data(contentsOf: file) }
                box.error = error
                done.signal()
            }.resume()
            done.wait()
            if let data = box.data, data.count == payloadLength, sha256(data) == payloadHash { return data }
            lastError = box.error ?? UnionError("Apple's server sent something unexpected.")
        }
        throw lastError ?? UnionError("Download failed.")
    }

    /// gzip -> cpio -> universal Mach-O -> its x86_64 part. The payload's hash
    /// was checked, so its layout is known; every read is still bounds-checked.
    private static func extractLibrary(_ payload: Data) throws -> Data {
        let damaged = UnionError("Apple's Mac library package is damaged.")
        let gz = [UInt8](payload)
        guard gz.count > 18, gz[0] == 0x1f, gz[1] == 0x8b, gz[2] == 8, gz[3] == 0 else { throw damaged }
        let size = gz.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        guard size > 0, size < 64 << 20 else { throw damaged }
        var cpio = [UInt8](repeating: 0, count: size)
        let written = gz.withUnsafeBufferPointer { src in
            cpio.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(dst.baseAddress!, size, src.baseAddress! + 10, gz.count - 18, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw damaged }

        func octal(_ range: Range<Int>) throws -> Int {
            guard range.upperBound <= cpio.count,
                  let value = Int(String(decoding: cpio[range], as: UTF8.self), radix: 8) else { throw damaged }
            return value
        }
        var offset = 0
        var fat: ArraySlice<UInt8> = []
        while fat.isEmpty {
            guard offset + 76 <= cpio.count, cpio[offset..<(offset + 6)].elementsEqual("070707".utf8) else { throw damaged }
            let nameLength = try octal((offset + 59)..<(offset + 65)), fileSize = try octal((offset + 65)..<(offset + 76))
            let start = offset + 76 + nameLength
            guard nameLength > 0, start + fileSize <= cpio.count else { throw damaged }
            var name = String(decoding: cpio[(offset + 76)..<(start - 1)], as: UTF8.self)
            if name.hasPrefix("./") { name.removeFirst(2) }
            if name == "TRAILER!!!" { throw damaged }
            if name == libraryPath { fat = cpio[start..<(start + fileSize)] }
            offset = start + fileSize
        }
        func word(_ o: Int) throws -> Int {
            let i = fat.startIndex + o
            guard i + 4 <= fat.endIndex else { throw damaged }
            return fat[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) }
        }
        guard try word(0) == 0xcafebabe else { throw damaged }
        for index in 0..<min(try word(4), 8) {
            let entry = 8 + index * 20
            guard try word(entry) == 0x01000007 else { continue }
            let start = fat.startIndex + (try word(entry + 8)), length = try word(entry + 12)
            guard start + length <= fat.endIndex else { throw damaged }
            let data = Data(fat[start..<(start + length)])
            guard sha256(data) == libraryHash else { throw damaged }
            return data
        }
        throw damaged
    }

    static func downloadLibrary() throws {
        if libraryReady { return }
        removeAndroidFiles()
        UnionLog.add("Downloading Apple's Mac anisette library from \(installerURL.host ?? "Apple")")
        do {
            let data = try extractLibrary(try downloadPayload())
            try FileManager.default.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
            try data.write(to: library, options: .atomic)
            UnionLog.add("Saved Apple's Mac anisette library (\(data.count) bytes, checked)")
        } catch {
            throw UnionError("Couldn't download Apple's anisette library (\(error.localizedDescription)). Try again, ideally on Wi-Fi.")
        }
    }

    static func headers() -> [String: Any] {
        guard let fn = UnionLibrary.symbol(UnionLibrary.anisette, "union_anisette_headers", as: HeadersFn.self) else {
            return ["error": "On-device anisette is not included in this build."]
        }
        do { try downloadLibrary() } catch {
            UnionLog.add("Anisette library download failed: \(error)")
            return ["error": error.localizedDescription]
        }
        let result = UnionLibrary.json(provisioning.path.withCString { prov in
            library.path.withCString { lib in identifier.withCString { fn(prov, lib, $0) } }
        })
        if let error = result["error"] { UnionLog.add("On-device anisette error: \(error)") }
        else { UnionLog.add("On-device anisette headers ready") }
        return result
    }

    static func deleteLibrary() {
        try? FileManager.default.removeItem(at: libraryFolder)
    }

    static func reset() {
        UnionLog.add("Resetting on-device anisette provisioning")
        guard let fn = UnionLibrary.symbol(UnionLibrary.anisette, "union_anisette_reset", as: ResetFn.self) else { return }
        provisioning.path.withCString { fn($0) }
    }
}

// MARK: - Apple Account

/// Settings → Anisette → Client Config (like SideStore's): the Mac identity
/// sent to Apple, and how hard Union retries when Apple rejects an identity.
enum UnionAnisetteConfig {
    static let clientInfoKey = "UnionClientInfo"
    static let userAgentKey = "UnionUserAgent"
    static let attemptsKey = "UnionAnisetteAttempts"
    static let defaultClientInfo = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let defaultUserAgent = "akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0"

    static var clientInfo: String {
        let v = UserDefaults.standard.string(forKey: clientInfoKey) ?? ""
        return v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultClientInfo : v
    }
    static var userAgent: String {
        let v = UserDefaults.standard.string(forKey: userAgentKey) ?? ""
        return v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultUserAgent : v
    }
    static var attempts: Int {
        let v = UserDefaults.standard.integer(forKey: attemptsKey)
        return v == 0 ? 6 : min(max(v, 1), 20)
    }

    /// Hands the settings to the engine and to on-device anisette.
    static func apply() {
        typealias SetClient = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Void
        typealias SetAttempts = @convention(c) (UInt32) -> Void
        let info = clientInfo, agent = userAgent
        info.withCString { i in
            agent.withCString { a in
                UnionLibrary.symbol(UnionLibrary.engine, "ue_set_client_info", as: SetClient.self)?(i, a)
            }
        }
        info.withCString { i in
            agent.withCString { a in
                UnionLibrary.symbol(UnionLibrary.anisette, "union_anisette_set_client", as: SetClient.self)?(i, a)
            }
        }
        UnionLibrary.symbol(UnionLibrary.engine, "ue_set_max_attempts", as: SetAttempts.self)?(UInt32(attempts))
    }

    /// Where the engine keeps the saved anisette identity for a server
    /// (matches the engine's folder naming).
    static func identityFile(for server: String) -> URL {
        let name = server.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") ? String($0) : "_" }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Union/Engine/anisette-v2/\(name)/ani_state")
    }

    /// Imports an anisette identity Apple already accepted (like SideStore's
    /// account import): a plist with keychain_identifier and adi_pb.
    static func importIdentity(_ data: Data, for server: String) throws {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = plist["keychain_identifier"] as? Data, identifier.count == 16,
              let adi = plist["adi_pb"] as? Data, !adi.isEmpty else {
            throw UnionError("This isn't an anisette identity file.")
        }
        let file = identityFile(for: server)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let clean = try PropertyListSerialization.data(fromPropertyList: ["keychain_identifier": identifier, "adi_pb": adi],
                                                       format: .xml, options: 0)
        try clean.write(to: file, options: .atomic)
        UnionLog.add("Imported an anisette identity for \(server)")
    }

    static func resetToDefaults() {
        for key in [clientInfoKey, userAgentKey, attemptsKey] { UserDefaults.standard.removeObject(forKey: key) }
    }
}

/// Whether the iPhone is on mobile data right now (for "Refresh on Mobile Data").
enum UnionNetwork {
    private static let monitor: NWPathMonitor = {
        let m = NWPathMonitor()
        m.start(queue: DispatchQueue(label: "xyz.litnis.union.network"))
        return m
    }()
    static func start() { _ = monitor }
    static var isCellular: Bool {
        let path = monitor.currentPath
        return path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
    }
}

enum UnionAnisetteMode: String, CaseIterable, Identifiable {
    case server
    case onDevice
    var id: String { rawValue }
    var title: String { self == .server ? "Anisette Server" : "On-Device" }
}

/// A question the engine is waiting on (two-factor code, certificates to revoke).
struct UnionQuestion: Identifiable {
    struct PhoneNumber: Hashable { let id: Int; let number: String }
    struct Certificate: Hashable { let serial: String; let name: String }
    enum Kind {
        case twoFactor(sms: Bool, numbers: [PhoneNumber], lastError: String?)
        case revokeCertificates([Certificate])
    }
    let id = UUID()
    let kind: Kind
    let answer: ([String: Any]?) -> Void
}

/// The engine's question callback (file scope, so it isn't tied to the main actor).
private let unionQuestionCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? = { _, request in
    let text = String(cString: request)
    let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    guard let reply = UnionAccount.answer(object),
          let data = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
    return strdup(String(decoding: data, as: UTF8.self))
}

@MainActor
final class UnionAccount: ObservableObject {
    static let shared = UnionAccount()
    /// Built-in anisette servers offered in Settings (only the chosen one is used).
    nonisolated static let builtInAnisetteServers = ["https://ani.sidestore.io", "https://litnis.xyz/ani"]
    nonisolated static let defaultAnisetteURL = builtInAnisetteServers[0]
    /// The identity Apple accepts with anisette from servers and from this iPhone
    /// (newer ones give -29004 / -20970 / -22410). Matches the engine.
    nonisolated static let legacyClientInfo = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    nonisolated static let legacyUserAgent = "akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0"

    enum State: Equatable {
        case signedOut
        case signingIn
        case signedIn(email: String, name: String, team: String)
        case failed(String)
    }

    @Published private(set) var state: State = .signedOut
    @Published var question: UnionQuestion?
    @Published var anisetteMode: UnionAnisetteMode = UnionAnisetteMode(rawValue: UserDefaults.standard.string(forKey: "UnionAnisetteMode") ?? "") ?? .server {
        didSet { UserDefaults.standard.set(anisetteMode.rawValue, forKey: "UnionAnisetteMode") }
    }
    @Published var anisetteURL: String = UnionAccount.savedAnisetteURL() {
        didSet { UserDefaults.standard.set(anisetteURL, forKey: "UnionAnisetteURL") }
    }

    /// Anisette modes this account has signed in with. Each mode has its own
    /// sign-in; switching modes never signs you out of the other one.
    @Published private(set) var signedInModes: Set<UnionAnisetteMode> = UnionAccount.savedSignedInModes() {
        didSet { UserDefaults.standard.set(signedInModes.map(\.rawValue), forKey: "UnionSignedInModes") }
    }
    /// The mode of the session Union signs apps with right now.
    @Published private(set) var sessionMode: UnionAnisetteMode? = UnionAnisetteMode(rawValue: UserDefaults.standard.string(forKey: "UnionSessionMode") ?? "") {
        didSet { UserDefaults.standard.set(sessionMode?.rawValue, forKey: "UnionSessionMode") }
    }

    /// Other Apple Accounts Union has saved (not the active one). Switching to
    /// one re-signs the engine into it. See UnionAccountStore.
    @Published private(set) var otherAccounts: [String] = UnionAccountStore.savedEmails()

    func refreshAccounts() { otherAccounts = UnionAccountStore.savedEmails() }

    nonisolated private static func savedSignedInModes() -> Set<UnionAnisetteMode> {
        if let list = UserDefaults.standard.stringArray(forKey: "UnionSignedInModes") {
            return Set(list.compactMap(UnionAnisetteMode.init(rawValue:)))
        }
        // Before 1.0.9 only one sign-in was kept; it was made with a server.
        return UnionKeychain.load() != nil ? [.server] : []
    }

    /// The team of the signed-in account (apps it signed carry this team ID).
    nonisolated static let teamIDKey = "UnionTeamID"
    nonisolated static var teamID: String? {
        let value = UserDefaults.standard.string(forKey: teamIDKey) ?? ""
        if !value.isEmpty { return value }
        // Not signed in since 1.0.10: Union itself is signed by your account.
        guard let data = try? Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let team = (plist["TeamIdentifier"] as? [String])?.first, !team.isEmpty else { return nil }
        return team
    }

    func isSignedIn(with mode: UnionAnisetteMode) -> Bool {
        signedInModes.contains(mode) && UnionKeychain.load() != nil
    }

    /// 1.0.3 defaulted to litnis.xyz, which Apple currently rejects.
    nonisolated private static func savedAnisetteURL() -> String {
        let saved = UserDefaults.standard.string(forKey: "UnionAnisetteURL") ?? ""
        if saved.isEmpty || saved.hasPrefix("https://litnis.xyz/ani") && !UserDefaults.standard.bool(forKey: "UnionAnisetteMigrated104") {
            UserDefaults.standard.set(true, forKey: "UnionAnisetteMigrated104")
            UserDefaults.standard.set(defaultAnisetteURL, forKey: "UnionAnisetteURL")
            return defaultAnisetteURL
        }
        return saved
    }

    private typealias QuestionCB = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias SetQuestionFn = @convention(c) (QuestionCB, UnsafeMutableRawPointer?) -> Void
    private typealias LoginFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private typealias Str1Fn = @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private typealias Str2Fn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias BoolFn = @convention(c) () -> Bool
    private typealias VoidFn = @convention(c) () -> Void
    private typealias FreeFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    private typealias SignProgress = @convention(c) (UnsafeMutableRawPointer?, Double) -> Void
    private typealias SignFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>?, Bool, SignProgress?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?

    /// The engine's calls block, so they run one at a time on this queue.
    nonisolated static let queue = DispatchQueue(label: "xyz.litnis.union.engine", qos: .userInitiated)

    var isEngineAvailable: Bool { UnionLibrary.engine != nil }
    var isSignedIn: Bool { if case .signedIn = state { return true }; return false }
    var email: String? { if case .signedIn(let email, _, _) = state { return email }; return UnionKeychain.load()?.email }

    private static var storageDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Union/Engine", isDirectory: true)
    }

    nonisolated private static func engineFree(_ pointer: UnsafeMutablePointer<CChar>) {
        UnionLibrary.symbol(UnionLibrary.engine, "ue_free", as: FreeFn.self)?(pointer)
    }

    nonisolated static func engineJSON(_ pointer: UnsafeMutablePointer<CChar>?) -> [String: Any] {
        UnionLibrary.json(pointer, free: engineFree)
    }

    private init() {
        UnionNetwork.start()
        guard let set = UnionLibrary.symbol(UnionLibrary.engine, "ue_set_question_callback", as: SetQuestionFn.self) else { return }
        set(unionQuestionCallback, nil)
    }

    /// Runs on the engine's thread: answers directly, or asks the user and waits.
    nonisolated static func answer(_ request: [String: Any]) -> [String: Any]? {
        switch request["kind"] as? String {
        case "anisette.headers":
            return UnionOnDeviceAnisette.headers()
        case "anisette.clientInfo":
            // Must match what UnionAnisette sends with its headers.
            return ["client_info": UnionAnisetteConfig.clientInfo, "user_agent": UnionAnisetteConfig.userAgent]
        case "anisette.newIdentity":
            // Apple rejected this identity (-29004): forget it and make a new one.
            UnionOnDeviceAnisette.forgetIdentity()
            UnionLog.add("On-device anisette: new identity after Apple rejected the old one")
            return ["ok": true]
        case "anisette.reset":
            UnionOnDeviceAnisette.reset()
            return ["ok": true]
        case "twoFactor":
            let numbers = (request["numbers"] as? [[String: Any]] ?? []).compactMap { item -> UnionQuestion.PhoneNumber? in
                guard let id = item["id"] as? Int, let number = item["number"] as? String else { return nil }
                return UnionQuestion.PhoneNumber(id: id, number: number)
            }
            return ask(.twoFactor(sms: request["sms"] as? Bool ?? false,
                                  numbers: numbers,
                                  lastError: request["lastError"] as? String))
        case "revokeCertificates":
            let certs = (request["certificates"] as? [[String: Any]] ?? []).map {
                UnionQuestion.Certificate(serial: $0["serial"] as? String ?? "",
                                          name: ($0["machine"] as? String) ?? ($0["name"] as? String) ?? "Certificate")
            }
            return ask(.revokeCertificates(certs))
        default:
            return nil
        }
    }

    nonisolated private static func ask(_ kind: UnionQuestion.Kind) -> [String: Any]? {
        final class Box: @unchecked Sendable { var value: [String: Any]? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                UnionAccount.shared.question = UnionQuestion(kind: kind) { reply in
                    box.value = reply
                    MainActor.assumeIsolated { UnionAccount.shared.question = nil }
                    done.signal()
                }
            }
        }
        done.wait()
        return box.value
    }

    /// Signs in with the saved account, without asking, if needed.
    func signInSilentlyIfNeeded() async throws {
        if isSignedIn, let isIn = UnionLibrary.symbol(UnionLibrary.engine, "ue_is_signed_in", as: BoolFn.self), isIn() { return }
        guard let saved = UnionKeychain.load() else {
            throw UnionError("Sign in to your Apple Account in Settings → Account & Signing.")
        }
        // Use the mode that last worked, not whatever is selected right now.
        let mode = sessionMode ?? signedInModes.first ?? anisetteMode
        try await signIn(email: saved.email, password: saved.password, mode: mode)
    }

    /// Signs in with the selected anisette mode (Settings → Sign In).
    func signInWithSelectedMode() async throws {
        guard let saved = UnionKeychain.load() else {
            throw UnionError("Enter your Apple Account first.")
        }
        try await signIn(email: saved.email, password: saved.password, mode: anisetteMode)
    }

    var engineHasSession: Bool {
        UnionLibrary.symbol(UnionLibrary.engine, "ue_is_signed_in", as: BoolFn.self)?() ?? false
    }

    func signIn(email: String, password: String, mode: UnionAnisetteMode? = nil) async throws {
        guard let login = UnionLibrary.symbol(UnionLibrary.engine, "ue_login", as: LoginFn.self) else {
            throw UnionError("This build of Union is missing its signing engine.")
        }
        let mode = mode ?? anisetteMode
        let previousState = state
        state = .signingIn
        UnionAnisetteConfig.apply()
        let storage = Self.storageDirectory.path
        // Servers to try: the chosen one first, then (only if it is a built-in
        // one) the other built-in servers when Apple rejects the anisette data.
        var servers: [String?]
        if mode == .onDevice {
            servers = [nil]
        } else {
            let chosen = anisetteURL.trimmingCharacters(in: .whitespaces).isEmpty ? Self.defaultAnisetteURL : anisetteURL.trimmingCharacters(in: .whitespaces)
            // Only the server the user chose (no automatic switch to another one).
            servers = [chosen]
        }
        // Fixed name, so Union finds and reuses its own certificate.
        let machine = "Union"
        try? FileManager.default.createDirectory(at: Self.storageDirectory, withIntermediateDirectories: true)
        var result: [String: Any] = [:]
        var firstError: String?
        var tried: [String] = []
        for anisette in servers {
            UnionLog.add("Signing in as \(email) with anisette: \(anisette ?? "on-device")")
            result = await withCheckedContinuation { continuation in
                Self.queue.async {
                    let value = storage.withCString { s in
                        email.withCString { e in
                            password.withCString { p in
                                machine.withCString { m in
                                    if let anisette {
                                        return anisette.withCString { login(s, e, p, $0, m) }
                                    }
                                    return login(s, e, p, nil, m)
                                }
                            }
                        }
                    }
                    continuation.resume(returning: Self.engineJSON(value))
                }
            }
            if result["ok"] as? Bool == true { break }
            let message = result["error"] as? String ?? ""
            UnionLog.add("Sign-in failed: \(message)")
            if firstError == nil { firstError = message }
            tried.append(anisette.flatMap { URL(string: $0)?.host } ?? "on-device")
            let anisetteProblem = ["-29004", "-20970", "-22410", "anisette", "Anisette"].contains { message.contains($0) }
            if !anisetteProblem { break }
        }
        guard result["ok"] as? Bool == true else {
            // The first (chosen) server's error is the useful one.
            var message = firstError ?? (result["error"] as? String ?? "Sign-in failed.")
            if tried.count > 1 { message += " (also tried: \(tried.dropFirst().joined(separator: ", ")))" }
            // A failed sign-in keeps the engine's earlier session: stay signed in with it.
            if engineHasSession, case .signedIn = previousState {
                state = previousState
            } else {
                state = .failed(message)
            }
            throw UnionError(message)
        }
        UnionLog.add("Signed in, team \(result["teamID"] as? String ?? "?")")
        UnionKeychain.save(email: email, password: password)
        if let teamID = result["teamID"] as? String, !teamID.isEmpty {
            UserDefaults.standard.set(teamID, forKey: UnionAccount.teamIDKey)
        }
        signedInModes.insert(mode)
        sessionMode = mode
        state = .signedIn(email: email, name: result["name"] as? String ?? "", team: result["teamName"] as? String ?? (result["teamID"] as? String ?? ""))
        await shareCertificateWithLiveContainer()
    }

    func signOut() {
        UnionLibrary.symbol(UnionLibrary.engine, "ue_logout", as: VoidFn.self)?()
        UnionKeychain.delete()
        signedInModes = []
        sessionMode = nil
        state = .signedOut
    }

    // MARK: Multiple accounts

    /// Sign in to a new Apple Account while keeping the current one saved, so you
    /// can switch back. The new account becomes the active (signing) one.
    func addAccount(email: String, password: String) async throws {
        let trimmed = email.trimmingCharacters(in: .whitespaces)
        if let current = UnionKeychain.load(), current.email.caseInsensitiveCompare(trimmed) != .orderedSame {
            UnionAccountStore.remember(email: current.email, password: current.password)
        }
        try await signIn(email: trimmed, password: password)   // writes the new one to UnionKeychain (active)
        UnionAccountStore.forget(email: trimmed)               // the active account isn't an "other"
        refreshAccounts()
    }

    /// Make a saved account the active one (re-signs the engine into it).
    func switchToAccount(_ email: String) async throws {
        if let current = UnionKeychain.load(), current.email.caseInsensitiveCompare(email) == .orderedSame { return }
        guard let password = UnionAccountStore.password(email: email) else {
            throw UnionError("Union no longer has the password for \(email). Add it again.")
        }
        if let current = UnionKeychain.load() {
            UnionAccountStore.remember(email: current.email, password: current.password)
        }
        try await signIn(email: email, password: password)
        UnionAccountStore.forget(email: email)
        refreshAccounts()
    }

    /// Remove a saved account. If it's the active one, sign out of it (and switch
    /// to another saved account if there is one).
    func forgetAccount(_ email: String) {
        if let current = UnionKeychain.load(), current.email.caseInsensitiveCompare(email) == .orderedSame {
            signOut()
            if let next = UnionAccountStore.savedEmails().first, let password = UnionAccountStore.password(email: next) {
                Task {
                    try? await signIn(email: next, password: password)
                    UnionAccountStore.forget(email: next)
                    refreshAccounts()
                }
            }
        } else {
            UnionAccountStore.forget(email: email)
        }
        refreshAccounts()
    }

    /// Union signs apps it runs without JIT with the same certificate it uses
    /// for Home Screen apps.
    func shareCertificateWithLiveContainer() async {
        guard let export = UnionLibrary.symbol(UnionLibrary.engine, "ue_export_certificate", as: Str1Fn.self) else { return }
        let password = "union"
        let result: [String: Any] = await withCheckedContinuation { continuation in
            Self.queue.async {
                continuation.resume(returning: Self.engineJSON(password.withCString { export($0) }))
            }
        }
        guard result["ok"] as? Bool == true, let base64 = result["p12"] as? String, let data = Data(base64Encoded: base64) else {
            UnionLog.add("Could not export the certificate: \(result["error"] ?? "?")")
            return
        }
        if let serial = result["serial"] as? String { UserDefaults.standard.set(serial, forKey: "UnionCertificateSerial") }
        LCUtils.appGroupUserDefault.set(data, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
    }

    nonisolated func registerDevice(udid: String, name: String) throws {
        guard let fn = UnionLibrary.symbol(UnionLibrary.engine, "ue_register_device", as: Str2Fn.self) else {
            throw UnionError("This build of Union is missing its signing engine.")
        }
        let result = Self.engineJSON(udid.withCString { u in name.withCString { fn(u, $0) } })
        guard result["ok"] as? Bool == true else { throw UnionError(result["error"] as? String ?? "Could not register this iPhone.") }
    }

    private final class ProgressBox {
        let handler: (Double) -> Void
        init(_ handler: @escaping (Double) -> Void) { self.handler = handler }
    }

    /// Signs an .ipa or .app for this iPhone; returns the signed .app.
    nonisolated func sign(app: URL, udid: String, progress: @escaping (Double) -> Void) throws -> URL {
        guard let fn = UnionLibrary.symbol(UnionLibrary.engine, "ue_sign", as: SignFn.self) else {
            throw UnionError("This build of Union is missing its signing engine.")
        }
        let box = Unmanaged.passRetained(ProgressBox(progress))
        defer { box.release() }
        let result = Self.engineJSON(app.path.withCString { path in
            udid.withCString { u in
                fn(path, u, true, { ctx, value in
                    guard let ctx else { return }
                    Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue().handler(value)
                }, box.toOpaque())
            }
        })
        guard result["ok"] as? Bool == true, let path = result["path"] as? String else {
            throw UnionError(result["error"] as? String ?? "Signing failed.")
        }
        return URL(fileURLWithPath: path)
    }

    // MARK: Account tools (Settings → Certificates, App IDs, Devices)

    private typealias Json0Fn = @convention(c) () -> UnsafeMutablePointer<CChar>?

    /// Calls an engine function with no or one string argument, off the main thread.
    func call(_ name: String, _ argument: String? = nil) async throws -> [String: Any] {
        try await signInSilentlyIfNeeded()
        let result: [String: Any] = await withCheckedContinuation { continuation in
            Self.queue.async {
                let value: [String: Any]
                if let argument {
                    if let fn = UnionLibrary.symbol(UnionLibrary.engine, name, as: Str1Fn.self) {
                        value = Self.engineJSON(argument.withCString { fn($0) })
                    } else { value = ["ok": false, "error": "This build of Union is missing \(name)."] }
                } else if let fn = UnionLibrary.symbol(UnionLibrary.engine, name, as: Json0Fn.self) {
                    value = Self.engineJSON(fn())
                } else { value = ["ok": false, "error": "This build of Union is missing \(name)."] }
                continuation.resume(returning: value)
            }
        }
        guard result["ok"] as? Bool == true else {
            throw UnionError(result["error"] as? String ?? "Apple did not answer.")
        }
        return result
    }

    /// The serial number of the certificate Union signs with.
    var currentCertificateSerial: String? { UserDefaults.standard.string(forKey: "UnionCertificateSerial") }
}
