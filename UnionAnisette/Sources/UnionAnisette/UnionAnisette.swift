//
//  UnionAnisette.swift
//
//  On-device anisette for Union: Apple's Mac CoreADI (from iTunes 12.8.3) in
//  an emulator (Native/mac_adi.cpp), plus the two requests that register its
//  identity with Apple. Apple refuses Android ADI identities at Apple Account
//  sign-in (-22410), whatever headers go with them, so AnisetteKit's Android
//  libraries can't be used for this.
//

import CryptoKit
import Foundation
import MacADI

// The identity Union's server mode uses, which Apple accepts for sign-in.
private let defaultClientInfo = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
private let defaultUserAgent = "akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0"
private let clientLock = NSLock()
nonisolated(unsafe) private var client = (info: defaultClientInfo, agent: defaultUserAgent)

/// One request at a time: provisioning is start + finish on one emulator.
private let lock = NSLock()

private struct AnisetteFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Settings → Anisette → Client Config. Union calls this before each request.
@_cdecl("union_anisette_set_client")
public func union_anisette_set_client(_ info: UnsafePointer<CChar>, _ agent: UnsafePointer<CChar>) {
    let i = String(cString: info).trimmingCharacters(in: .whitespacesAndNewlines)
    let a = String(cString: agent).trimmingCharacters(in: .whitespacesAndNewlines)
    clientLock.lock()
    defer { clientLock.unlock() }
    client = (i.isEmpty ? defaultClientInfo : i, a.isEmpty ? defaultUserAgent : a)
}

private func json(_ object: [String: Any]) -> UnsafeMutablePointer<CChar>? {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return strdup(String(decoding: data, as: UTF8.self))
}

private struct MacIdentity {
    let library: String
    let store: String
    let uuid: [UInt8]
    let deviceID: String
    let localUserID: String
    let clientInfo: String
    let userAgent: String

    init(library: String, store: String, identifier: UUID) {
        self.library = library
        self.store = store
        uuid = withUnsafeBytes(of: identifier.uuid) { Array($0) }
        deviceID = identifier.uuidString.lowercased()
        localUserID = SHA256.hash(data: Data(uuid)).map { String(format: "%02x", $0) }.joined()
        clientLock.lock()
        defer { clientLock.unlock() }
        clientInfo = client.info
        userAgent = client.agent
    }

    /// Runs a mac_adi_* call and reads its JSON answer.
    private func native(_ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32) -> (code: Int32, reply: [String: Any]) {
        var text: UnsafeMutablePointer<CChar>?
        let code = call(&text)
        defer { free(text) }
        guard let text,
              let reply = try? JSONSerialization.jsonObject(with: Data(String(cString: text).utf8)) as? [String: Any] else {
            return (code == 0 ? -5 : code, [:])
        }
        return (code, reply)
    }

    private func failure(_ result: (code: Int32, reply: [String: Any])) -> AnisetteFailure {
        AnisetteFailure(result.reply["error"] as? String ?? "Mac anisette error \(result.code)")
    }

    /// The X-Apple-I-MD* headers; registers the identity with Apple first if it's new.
    func headers() throws -> [String: Any] {
        var result = native { mac_adi_headers(library, store, uuid, $0) }
        if result.code == Int32(MAC_ADI_ERR_NOT_PROVISIONED) {
            try provision()
            result = native { mac_adi_headers(library, store, uuid, $0) }
        }
        guard result.code == 0 else { throw failure(result) }
        var out = result.reply
        out["X-Mme-Device-Id"] = deviceID
        out["X-Apple-I-MD-LU"] = localUserID
        out["client_info"] = clientInfo
        out["user_agent"] = userAgent
        return out
    }

    private func provision() throws {
        let lookup = try send(URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!, body: nil, step: "lookup")
        guard let urls = lookup["urls"] as? [String: Any],
              let start = (urls["midStartProvisioning"] as? String).flatMap(URL.init(string:)),
              let finish = (urls["midFinishProvisioning"] as? String).flatMap(URL.init(string:)),
              isApple(start), isApple(finish) else {
            throw AnisetteFailure("Apple's lookup had no provisioning addresses")
        }

        let first = try exchange(start, request: [:], step: "start")
        guard let spim = data(first["spim"]) else { throw AnisetteFailure("Apple's start step had no spim") }
        let begun = native { mac_adi_provision_start(library, store, uuid, [UInt8](spim), UInt32(spim.count), $0) }
        guard begun.code == 0, let cpim = begun.reply["cpim_base64"] as? String,
              let session = (begun.reply["session"] as? NSNumber)?.uint32Value else {
            mac_adi_reset()
            throw failure(begun)
        }
        do {
            let last = try exchange(finish, request: ["cpim": cpim], step: "finish")
            guard let ptm = data(last["ptm"]), let tk = data(last["tk"]),
                  let routing = (last["X-Apple-I-MD-RINFO"] as? NSNumber)?.uint64Value
                    ?? (last["X-Apple-I-MD-RINFO"] as? String).flatMap({ UInt64($0) }) else {
                throw AnisetteFailure("Apple's finish step was incomplete")
            }
            let ended = native {
                mac_adi_provision_end(store, session, [UInt8](ptm), UInt32(ptm.count), [UInt8](tk), UInt32(tk.count), routing, $0)
            }
            guard ended.code == 0 else { throw failure(ended) }
        } catch {
            mac_adi_reset()
            throw error
        }
    }

    private func isApple(_ url: URL) -> Bool {
        url.scheme == "https" && (url.host == "apple.com" || url.host?.hasSuffix(".apple.com") == true)
    }

    private func data(_ value: Any?) -> Data? {
        if let data = value as? Data { return data }
        return (value as? String).flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
    }

    private func exchange(_ url: URL, request: [String: Any], step: String) throws -> [String: Any] {
        let body: [String: Any] = ["Header": [String: Any](), "Request": request]
        let reply = try send(url, body: try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0), step: step)
        guard let response = reply["Response"] as? [String: Any] else { throw AnisetteFailure("Apple's \(step) step sent no response") }
        if let code = appleCode(response), code != 0 { throw AnisetteFailure("Apple refused the \(step) step (\(code))") }
        return response
    }

    private func appleCode(_ response: [String: Any]) -> Int? {
        ((response["Status"] as? [String: Any])?["ec"] as? NSNumber)?.intValue
    }

    private final class Reply: @unchecked Sendable {
        var data: Data?
        var status = 0
        var error: Error?
    }

    private func send(_ url: URL, body: Data?, step: String) throws -> [String: Any] {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        for (name, value) in ["Content-Type": "text/x-xml-plist", "Accept": "text/x-xml-plist",
                              "X-Mme-Client-Info": clientInfo, "User-Agent": userAgent,
                              "X-Mme-Device-Id": deviceID, "X-Apple-I-MD-LU": localUserID] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let reply = Reply()
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            reply.data = data
            reply.status = (response as? HTTPURLResponse)?.statusCode ?? 0
            reply.error = error
            done.signal()
        }.resume()
        done.wait()
        if let error = reply.error { throw AnisetteFailure(error.localizedDescription) }
        let plist = reply.data.flatMap { try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) } as? [String: Any]
        guard reply.status == 200 else {
            let code = (plist?["Response"] as? [String: Any]).flatMap(appleCode)
            throw AnisetteFailure("HTTP error (\(reply.status)) at Apple's \(step) step" + (code.map { ", code \($0)" } ?? ""))
        }
        guard let plist else { throw AnisetteFailure("Apple's \(step) step sent something unreadable") }
        return plist
    }
}

/// Returns malloc'd JSON with the X-Apple-I-MD* headers, or {"error": ...}.
/// `library` is the Mac CoreADI file; `identifier` is a UUID string kept by
/// Union, and `provisioningDir` holds that identity's files. Blocks.
@_cdecl("union_anisette_headers")
public func union_anisette_headers(_ provisioningDir: UnsafePointer<CChar>,
                                   _ library: UnsafePointer<CChar>,
                                   _ identifier: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    guard let uuid = UUID(uuidString: String(cString: identifier)) else {
        return json(["error": "Invalid anisette identifier"])
    }
    let store = String(cString: provisioningDir)
    lock.lock()
    defer { lock.unlock() }
    do {
        try FileManager.default.createDirectory(atPath: store, withIntermediateDirectories: true)
        return json(try MacIdentity(library: String(cString: library), store: store, identifier: uuid).headers())
    } catch {
        return json(["error": (error as? AnisetteFailure)?.message ?? error.localizedDescription])
    }
}

/// Forgets this device's provisioning, so the next request provisions again.
@_cdecl("union_anisette_reset")
public func union_anisette_reset(_ provisioningDir: UnsafePointer<CChar>) {
    lock.lock()
    defer { lock.unlock() }
    mac_adi_reset()
    try? FileManager.default.removeItem(atPath: String(cString: provisioningDir))
}
