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
//  - UnionAnisette.framework (AnisetteKit): optional on-device anisette.
//

import Foundation
import Network
import Security
import SwiftUI
import UIKit
import Compression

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
        return list.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return (id, item["name"] as? String ?? id, item["debuggable"] as? Bool ?? false, item["type"] as? String ?? "", item["team"] as? String ?? "")
        }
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
    /// "lib-pinned": 1.0.4 saved Apple's newer libraries in "lib"; they are not reused.
    static var libraries: URL { root.appendingPathComponent("lib-pinned", isDirectory: true) }
    static var provisioning: URL { root.appendingPathComponent("provisioning", isDirectory: true) }

    /// A stable identifier for this install (lowercase on the wire).
    static var identifier: String {
        let key = "UnionAnisetteIdentifier"
        if let value = UserDefaults.standard.string(forKey: key) { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    static let requiredLibraries = ["libCoreADI.so", "libstoreservicescore.so"]
    static var librariesReady: Bool {
        requiredLibraries.allSatisfy { FileManager.default.fileExists(atPath: libraries.appendingPathComponent($0).path) }
            && hasPinnedCoreADI
    }

    /// SideStore's pinned libCoreADI.so is 2,156,064 bytes. Apple's newer one
    /// (1,792,592 bytes, saved by 1.0.5 as a fallback) makes Apple answer 401.
    static let pinnedCoreADISize = 2_156_064
    static var hasPinnedCoreADI: Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: libraries.appendingPathComponent("libCoreADI.so").path)
        return (attributes?[.size] as? NSNumber)?.intValue == pinnedCoreADISize
    }

    /// Unpacks the two libraries from zip data held in memory.
    private static func unzipLibraries(_ zip: Data) throws -> [String: Data] {
        func u16(_ o: Int) -> Int { Int(zip[zip.startIndex + o]) | Int(zip[zip.startIndex + o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard let eocdRange = zip.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards) else {
            throw UnionError("The anisette library package is damaged.")
        }
        let e = eocdRange.lowerBound - zip.startIndex
        let count = u16(e + 10), cdOffset = u32(e + 16)
        var p = cdOffset
        var found: [String: Data] = [:]
        for _ in 0..<count {
            guard p + 46 <= zip.count, u32(p) == 0x02014b50 else { break }
            let method = u16(p + 10), compressed = u32(p + 20), size = u32(p + 24)
            let nameLength = u16(p + 28), extra = u16(p + 30), comment = u16(p + 32), offset = u32(p + 42)
            let name = String(decoding: zip[(zip.startIndex + p + 46)..<(zip.startIndex + p + 46 + nameLength)], as: UTF8.self)
            p += 46 + nameLength + extra + comment
            let file = String(name.split(separator: "/").last ?? "")
            guard !name.hasPrefix("__MACOSX"), requiredLibraries.contains(file) else { continue }
            let start = offset + 30 + u16(offset + 26) + u16(offset + 28)
            let payload = zip[(zip.startIndex + start)..<(zip.startIndex + start + compressed)]
            found[file] = try inflate(payload, method: method, size: size, name: file)
        }
        return found
    }

    private static func inflate(_ data: Data, method: Int, size: Int, name: String) throws -> Data {
        if method == 0 { return Data(data) }
        guard method == 8 else { throw UnionError("\(name) uses an unknown compression.") }
        var buffer = Data(count: size)
        let written = buffer.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                          src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else { throw UnionError("Could not unpack \(name).") }
        return buffer
    }

    /// SideStore's pinned copy of the ADI libraries (the version AnisetteKit is
    /// made for). Apple's current Android libraries make data that Apple's
    /// provisioning answers with HTTP 401.
    static let pinnedLibrariesURL = URL(string: "https://zzz.haus/oda.json")!

    private static func downloadPinnedLibraries() throws -> [String: Data] {
        final class Box: @unchecked Sendable { var data: Data?; var error: Error? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        var request = URLRequest(url: pinnedLibrariesURL)
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 120
        // The file is ~3.5 MB from one small server; retry dropped connections.
        for attempt in 1...5 where box.data == nil {
            if attempt > 1 { UnionLog.add("Pinned libraries: retry \(attempt)"); Thread.sleep(forTimeInterval: 2) }
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let data, (response as? HTTPURLResponse)?.statusCode == 200 { box.data = data } else { box.error = error }
                done.signal()
            }.resume()
            done.wait()
        }
        guard let data = box.data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = (json["l"] ?? json["payload"] ?? json["data"]) as? String,
              let zip = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else {
            throw box.error ?? UnionError("The pinned anisette libraries could not be read.")
        }
        return try unzipLibraries(zip)
    }

    /// Downloads the two ADI libraries: SideStore's pinned copy first, then
    /// Apple's own Android Apple Music package as a fallback.
    static func downloadLibraries() throws {
        if librariesReady { return }
        if FileManager.default.fileExists(atPath: libraries.path) {
            // Apple's newer libraries (saved as a fallback by 1.0.5) always get
            // HTTP 401 from Apple: replace them, and set up a new identity.
            UnionLog.add("Replacing the saved anisette libraries with the pinned ones")
            try? FileManager.default.removeItem(at: libraries)
            reset()
            UserDefaults.standard.removeObject(forKey: "UnionAnisetteIdentifier")
        }
        try FileManager.default.createDirectory(at: libraries, withIntermediateDirectories: true)
        do {
            UnionLog.add("Downloading the pinned anisette libraries from \(pinnedLibrariesURL.host ?? "")")
            let files = try downloadPinnedLibraries()
            guard requiredLibraries.allSatisfy({ files[$0] != nil }) else { throw UnionError("The pinned package is missing a library.") }
            for (name, data) in files {
                try data.write(to: libraries.appendingPathComponent(name), options: .atomic)
                UnionLog.add("Saved \(name) (\(data.count) bytes, pinned)")
            }
        } catch {
            // Apple's own newer libraries are not used: Apple rejects them (401).
            UnionLog.add("Pinned libraries failed: \(error.localizedDescription)")
            throw UnionError("Couldn't download the anisette libraries (\(error.localizedDescription)). Try again, ideally on Wi-Fi.")
        }
    }

    /// Downloads only Apple's two ADI libraries out of Apple's own Android
    /// Apple Music package (about 2.3 MB, using range requests).
    private static func downloadApkLibraries() throws {
        let apk = URL(string: "https://apps.mzstatic.com/content/android-apple-music-apk/applemusic.apk")!
        final class Box: @unchecked Sendable {
            var data: Data?
            var error: Error?
            var length = 0
        }
        func fetch(_ range: ClosedRange<Int>) throws -> Data {
            var request = URLRequest(url: apk)
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
            // Apple's CDN labels byte ranges of a gzip'd copy as gzip, which
            // iOS can't decode ("cannot decode raw data"). Ask for the plain file.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.timeoutInterval = 60
            let box = Box()
            let done = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let data, (response as? HTTPURLResponse)?.statusCode == 206 { box.data = data }
                else { box.error = error ?? UnionError("Apple's server did not return the libraries.") }
                done.signal()
            }.resume()
            done.wait()
            if let data = box.data { return data }
            throw box.error ?? UnionError("Download failed")
        }
        func u16(_ d: Data, _ o: Int) -> Int { Int(d[d.startIndex + o]) | Int(d[d.startIndex + o + 1]) << 8 }
        func u32(_ d: Data, _ o: Int) -> Int { u16(d, o) | u16(d, o + 2) << 16 }

        // Size from a 1-byte range request.
        var head = URLRequest(url: apk); head.httpMethod = "HEAD"
        head.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let sizeBox = Box()
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: head) { _, response, _ in
            sizeBox.length = Int((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
            sem.signal()
        }.resume()
        sem.wait()
        let total = sizeBox.length
        guard total > 65536 else { throw UnionError("Could not reach Apple's download server.") }

        let tail = try fetch((total - 65536)...(total - 1))
        guard let eocd = tail.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards)?.lowerBound else {
            throw UnionError("Unexpected package format.")
        }
        let e = eocd - tail.startIndex
        let cdSize = u32(tail, e + 12), cdOffset = u32(tail, e + 16)
        let directory = try fetch(cdOffset...(cdOffset + cdSize - 1))
        var p = 0
        var entries: [String: (method: Int, compressed: Int, size: Int, offset: Int)] = [:]
        while p + 46 <= directory.count, u32(directory, p) == 0x02014b50 {
            let method = u16(directory, p + 10), compressed = u32(directory, p + 20), size = u32(directory, p + 24)
            let nameLength = u16(directory, p + 28), extra = u16(directory, p + 30), comment = u16(directory, p + 32)
            let offset = u32(directory, p + 42)
            let nameData = directory.subdata(in: (directory.startIndex + p + 46)..<(directory.startIndex + p + 46 + nameLength))
            let name = String(decoding: nameData, as: UTF8.self)
            if name.hasPrefix("lib/arm64-v8a/"), let file = name.split(separator: "/").last, requiredLibraries.contains(String(file)) {
                entries[String(file)] = (method, compressed, size, offset)
            }
            p += 46 + nameLength + extra + comment
        }
        try FileManager.default.createDirectory(at: libraries, withIntermediateDirectories: true)
        for library in requiredLibraries {
            guard let entry = entries[library] else { throw UnionError("\(library) was not found in Apple's package.") }
            let local = try fetch(entry.offset...(entry.offset + 29))
            let dataStart = entry.offset + 30 + u16(local, 26) + u16(local, 28)
            let compressed = try fetch(dataStart...(dataStart + entry.compressed - 1))
            let output: Data
            if entry.method == 8 {
                var buffer = Data(count: entry.size)
                let written = buffer.withUnsafeMutableBytes { dst in
                    compressed.withUnsafeBytes { src in
                        compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, entry.size,
                                                  src.bindMemory(to: UInt8.self).baseAddress!, compressed.count,
                                                  nil, COMPRESSION_ZLIB)
                    }
                }
                guard written == entry.size else { throw UnionError("Could not unpack \(library).") }
                output = buffer
            } else {
                output = compressed
            }
            try output.write(to: libraries.appendingPathComponent(library), options: .atomic)
            UnionLog.add("Saved \(library) (\(output.count) bytes)")
        }
    }

    static func headers() -> [String: Any] {
        guard let fn = UnionLibrary.symbol(UnionLibrary.anisette, "union_anisette_headers", as: HeadersFn.self) else {
            return ["error": "On-device anisette is not included in this build."]
        }
        do { try downloadLibraries() } catch {
            UnionLog.add("Anisette library download failed: \(error)")
            return ["error": error.localizedDescription]
        }
        let result = UnionLibrary.json(provisioning.path.withCString { prov in
            libraries.path.withCString { lib in identifier.withCString { fn(prov, lib, $0) } }
        })
        if let error = result["error"] { UnionLog.add("On-device anisette error: \(error)") }
        else { UnionLog.add("On-device anisette headers ready") }
        return result
    }

    static func deleteLibraries() {
        try? FileManager.default.removeItem(at: libraries)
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
    /// On-device uses AnisetteKit's own Mac identity, like SideStore, unless
    /// Client Config was changed by hand.
    static let onDeviceDefaultClientInfo = "<MacBookPro18,3> <macOS;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    static let onDeviceDefaultUserAgent = "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)"
    static var onDeviceClientInfo: String {
        clientInfo == defaultClientInfo ? onDeviceDefaultClientInfo : clientInfo
    }
    static var onDeviceUserAgent: String {
        userAgent == defaultUserAgent ? onDeviceDefaultUserAgent : userAgent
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
        onDeviceClientInfo.withCString { i in
            onDeviceUserAgent.withCString { a in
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
    /// The identity Apple accepts with anisette from servers and AnisetteKit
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
            return ["client_info": UnionAnisetteConfig.onDeviceClientInfo, "user_agent": UnionAnisetteConfig.onDeviceUserAgent]
        case "anisette.newIdentity":
            // Apple rejected this identity (-29004): forget it and make a new one.
            UnionOnDeviceAnisette.reset()
            UserDefaults.standard.removeObject(forKey: "UnionAnisetteIdentifier")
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
