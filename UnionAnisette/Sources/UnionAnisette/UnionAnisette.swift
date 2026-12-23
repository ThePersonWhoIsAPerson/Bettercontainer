//
//  UnionAnisette.swift
//
//  On-device anisette for Union, built on AnisetteKit, set up the way
//  SideStore uses it: AnisetteKit's own Mac identity (macOS 26.6) and its
//  uppercase device ID, unless Client Config sets another identity.
//  (Union 1.0.4-1.0.8 sent an old macOS 10.12 identity; Apple answered the
//  last provisioning step with HTTP 401.)
//

import AnisetteKit
import Foundation

private let kitClientInfo = "<MacBookPro18,3> <macOS;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
private let kitUserAgent = "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)"
nonisolated(unsafe) private var clientInfo = kitClientInfo
nonisolated(unsafe) private var userAgent = kitUserAgent

/// Settings → Anisette → Client Config. Union calls this before each request.
@_cdecl("union_anisette_set_client")
public func union_anisette_set_client(_ info: UnsafePointer<CChar>, _ agent: UnsafePointer<CChar>) {
    let i = String(cString: info).trimmingCharacters(in: .whitespacesAndNewlines)
    let a = String(cString: agent).trimmingCharacters(in: .whitespacesAndNewlines)
    // Empty means "AnisetteKit's own identity".
    clientInfo = i.isEmpty ? kitClientInfo : i
    userAgent = a.isEmpty ? kitUserAgent : a
}

private final class ResultBox: @unchecked Sendable {
    var value: [String: Any] = [:]
}

private func json(_ object: [String: Any]) -> UnsafeMutablePointer<CChar>? {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return strdup(String(decoding: data, as: UTF8.self))
}

/// Returns malloc'd JSON with the X-Apple-I-MD* headers, or {"error": ...}.
/// `identifier` is a UUID string kept by Union for this install.
@_cdecl("union_anisette_headers")
public func union_anisette_headers(_ provisioningDir: UnsafePointer<CChar>,
                                   _ libraryDir: UnsafePointer<CChar>,
                                   _ identifier: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    let provisioning = URL(fileURLWithPath: String(cString: provisioningDir), isDirectory: true)
    let libraries = URL(fileURLWithPath: String(cString: libraryDir), isDirectory: true)
    guard let uuid = UUID(uuidString: String(cString: identifier)) else {
        return json(["error": "Invalid anisette identifier"])
    }
    try? FileManager.default.createDirectory(at: provisioning, withIntermediateDirectories: true)

    let box = ResultBox()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            let client = try AnisetteClient(provisioningDir: provisioning,
                                            clientInfo: clientInfo,
                                            userAgent: userAgent,
                                            libraryDirectoryResolver: { libraries })
            var headers = AnisetteRequestHeaders()
            headers.clientInfo = clientInfo
            headers.userAgent = userAgent
            let (result, _) = try await client.getAnisetteData(identifier: uuid, storage: .disk, headers: headers)
            var out: [String: Any] = result
            out["client_info"] = clientInfo
            out["user_agent"] = userAgent
            box.value = out
        } catch {
            box.value = ["error": error.localizedDescription]
        }
        done.signal()
    }
    if done.wait(timeout: .now() + 120) == .timedOut {
        return json(["error": "On-device anisette timed out"])
    }
    return json(box.value)
}

/// Forgets this device's provisioning (adi.pb), so the next request provisions again.
@_cdecl("union_anisette_reset")
public func union_anisette_reset(_ provisioningDir: UnsafePointer<CChar>) {
    anisetteKitResetEmulator()
    try? FileManager.default.removeItem(atPath: String(cString: provisioningDir))
}
