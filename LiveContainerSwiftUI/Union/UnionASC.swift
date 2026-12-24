//
//  UnionASC.swift
//  Union
//
//  A small App Store Connect API client: it mints an ES256 JWT from the stored
//  .p8 key and calls the REST API to manage TestFlight (apps, builds, testers,
//  groups, submit-for-review). Apple has no on-device endpoint for uploading the
//  binary itself — that still needs Transporter/Xcode on a Mac — so Union signs
//  and exports a distribution IPA for that step and manages everything else here.
//

import Foundation
import CryptoKit

enum UnionASCError: LocalizedError {
    case noKey
    case badKey(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .noKey: return "Add an App Store Connect API key first."
        case .badKey(let m): return "The API key (.p8) couldn't be read: \(m)"
        case .http(let code, let msg): return "App Store Connect error \(code): \(msg)"
        }
    }
}

enum UnionASC {
    private static let base = "https://api.appstoreconnect.apple.com"

    // MARK: JWT (ES256)

    static func makeJWT() throws -> String {
        guard let key = UnionASCStore.current, let pem = UnionASCStore.p8() else { throw UnionASCError.noKey }
        let privateKey: P256.Signing.PrivateKey
        do {
            privateKey = try P256.Signing.PrivateKey(pemRepresentation: pem)
        } catch {
            throw UnionASCError.badKey(error.localizedDescription)
        }
        let header: [String: Any] = ["alg": "ES256", "kid": key.keyID, "typ": "JWT"]
        let now = Int(Date().timeIntervalSince1970)
        let payload: [String: Any] = ["iss": key.issuerID, "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"]
        let signingInput = try b64(JSONSerialization.data(withJSONObject: header)) + "." + b64(JSONSerialization.data(withJSONObject: payload))
        let signature = try privateKey.signature(for: Data(signingInput.utf8))
        return signingInput + "." + b64(signature.rawRepresentation)
    }

    private static func b64(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Requests

    @discardableResult
    static func request(path: String, query: [String: String] = [:], method: String = "GET",
                        body: [String: Any]? = nil) async throws -> [String: Any] {
        let token = try makeJWT()
        var comps = URLComponents(string: base + path)!
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            let detail = (json["errors"] as? [[String: Any]])?.first
            let msg = (detail?["detail"] as? String) ?? (detail?["title"] as? String) ?? "Request failed"
            throw UnionASCError.http(code, msg)
        }
        return json
    }

    private static func list(_ path: String, query: [String: String] = [:]) async throws -> [[String: Any]] {
        (try await request(path: path, query: query))["data"] as? [[String: Any]] ?? []
    }

    // MARK: TestFlight operations

    static func apps() async throws -> [[String: Any]] {
        try await list("/v1/apps", query: ["limit": "200", "sort": "name"])
    }

    static func builds(appID: String) async throws -> [[String: Any]] {
        try await list("/v1/builds", query: [
            "filter[app]": appID, "limit": "30", "sort": "-version",
            "include": "preReleaseVersion",
            "fields[builds]": "version,processingState,expired,uploadedDate,preReleaseVersion",
        ])
    }

    static func betaGroups(appID: String) async throws -> [[String: Any]] {
        try await list("/v1/betaGroups", query: ["filter[app]": appID, "limit": "200"])
    }

    static func testers(appID: String) async throws -> [[String: Any]] {
        try await list("/v1/betaTesters", query: [
            "filter[apps]": appID, "limit": "200",
            "fields[betaTesters]": "firstName,lastName,email,inviteType,state",
        ])
    }

    static func addTester(email: String, firstName: String, lastName: String, groupID: String) async throws {
        try await request(path: "/v1/betaTesters", method: "POST", body: [
            "data": [
                "type": "betaTesters",
                "attributes": ["email": email, "firstName": firstName, "lastName": lastName],
                "relationships": ["betaGroups": ["data": [["type": "betaGroups", "id": groupID]]]],
            ],
        ])
    }

    static func removeTester(testerID: String) async throws {
        try await request(path: "/v1/betaTesters/\(testerID)", method: "DELETE")
    }

    static func assignBuild(buildID: String, toGroup groupID: String) async throws {
        try await request(path: "/v1/betaGroups/\(groupID)/relationships/builds", method: "POST",
                          body: ["data": [["type": "builds", "id": buildID]]])
    }

    static func submitForBetaReview(buildID: String) async throws {
        try await request(path: "/v1/betaAppReviewSubmissions", method: "POST", body: [
            "data": [
                "type": "betaAppReviewSubmissions",
                "relationships": ["build": ["data": ["type": "builds", "id": buildID]]],
            ],
        ])
    }

    /// Quick connectivity/credentials check — lists one app.
    static func verify() async throws {
        _ = try await request(path: "/v1/apps", query: ["limit": "1"])
    }
}
