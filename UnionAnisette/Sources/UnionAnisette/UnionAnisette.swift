//
//  UnionAnisette.swift
//
//  On-device anisette for Union, built on AnisetteKit. Two fixes over the
//  defaults SideStore used, both applied through AnisetteKit's own options:
//  - the client info says "Mac OS X;" (Apple's servers reject "macOS;" since
//    November 2026, SideStore issue #1745);
//  - the device ID is sent in lowercase (uppercase gave Apple error -29004).
//

import AnisetteKit
import Foundation

private let clientInfo = "<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
private let userAgent = "akd/1.0 CFNetwork/3860.100.1 Darwin/25.0.0"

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
            headers.deviceID = uuid.uuidString.lowercased()
            headers.clientInfo = clientInfo
            headers.userAgent = userAgent
            let (result, _) = try await client.getAnisetteData(identifier: uuid, storage: .disk, headers: headers)
            var out: [String: Any] = result
            out["client_info"] = clientInfo
            out["user_agent"] = userAgent
            if let id = out["X-Mme-Device-Id"] as? String { out["X-Mme-Device-Id"] = id.lowercased() }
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
    try? FileManager.default.removeItem(atPath: String(cString: provisioningDir))
}
