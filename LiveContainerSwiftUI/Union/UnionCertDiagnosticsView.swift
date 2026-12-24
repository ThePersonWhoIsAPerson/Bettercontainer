//
//  UnionCertDiagnosticsView.swift
//  Union
//
//  Certificate monitoring + revocation/connectivity diagnostics.
//
//  This observes and explains; it changes nothing on the network. It exists so
//  you can tell a *revoked / expired certificate* apart from a *network problem*
//  when an install or launch fails, and see which signer Union would actually
//  use. It pairs with the certificate-health + automatic-fallback logic in
//  UnionCertStore / UnionHomeScreen.
//
//  It deliberately does NOT block, redirect, filter, or alter Apple's
//  certificate-revocation (OCSP/CRL) traffic, and it installs no DNS or
//  configuration profile. The real revocation decision on iOS is made by the
//  system trust daemon (trustd) in its own process, which no app can reach, so
//  these checks are indicative only — a reachable responder here does not mean a
//  certificate is valid.
//

import SwiftUI

struct UnionCertDiagnosticsView: View {
    @ObservedObject private var store = UnionCertStore.shared

    struct Probe: Identifiable {
        let id = UUID()
        let label: String
        let url: URL
        var status: String = "Not checked"
        var ok: Bool? = nil
    }

    @State private var probes: [Probe] = [
        Probe(label: "Internet (apple.com)", url: URL(string: "https://www.apple.com")!),
        Probe(label: "Revocation responder (ocsp.apple.com)", url: URL(string: "https://ocsp.apple.com")!),
        Probe(label: "Developer API (developerservices2.apple.com)", url: URL(string: "https://developerservices2.apple.com")!),
        Probe(label: "Your source (litnis.xyz)", url: URL(string: "https://litnis.xyz")!),
    ]
    @State private var running = false

    var body: some View {
        Form {
            Section {
                if store.certs.isEmpty {
                    Text("No imported certificates.").foregroundColor(.secondary)
                } else {
                    ForEach(store.certs) { cert in
                        let h = store.health(for: cert)
                        HStack(spacing: 8) {
                            Circle().fill(color(for: h)).frame(width: 9, height: 9)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cert.name)
                                Text(h.label).font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            if store.active?.id == cert.id {
                                Text("Active").font(.caption2).foregroundColor(.accentColor)
                            }
                        }
                    }
                    if let switched = store.effectiveSigner().switched {
                        Text("“\(switched.from)” isn’t usable — Union would sign with “\(switched.to)”.")
                            .font(.caption).foregroundColor(.orange)
                    }
                }
            } header: {
                Text("Signers")
            } footer: {
                Text("Union signs with the active certificate, and if it has died, automatically with another valid one you own (or your Apple Account). It never keeps a revoked certificate alive — it uses a valid one.")
            }

            Section {
                Button {
                    Task { await runChecks() }
                } label: {
                    HStack {
                        Label("Run checks", systemImage: "stethoscope")
                        Spacer()
                        if running { ProgressView() }
                    }
                }
                .disabled(running)

                ForEach(probes) { p in
                    HStack(spacing: 10) {
                        Image(systemName: icon(for: p.ok))
                            .foregroundColor(p.ok == nil ? .secondary : (p.ok! ? .green : .red))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.label).font(.callout)
                            Text(p.status).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            } header: {
                Text("Revocation & Connectivity Checks")
            } footer: {
                Text("Read-only. These checks only observe whether this iPhone can reach each host, so you can tell a revoked or expired certificate from a network problem. Union does not block, redirect, or alter certificate-revocation traffic, and installs no DNS profile. The real revocation decision is made by an iOS system service Union can't see, so a reachable responder here doesn't by itself mean a certificate is valid.")
            }
        }
        .navigationTitle("Certificate Diagnostics")
    }

    private func color(for h: UnionCertHealth) -> Color {
        switch h {
        case .valid:        return .green
        case .expiringSoon: return .orange
        default:            return .red
        }
    }

    private func icon(for ok: Bool?) -> String {
        guard let ok else { return "circle" }
        return ok ? "checkmark.circle.fill" : "xmark.circle.fill"
    }

    private func runChecks() async {
        running = true
        defer { running = false }
        for i in probes.indices {
            probes[i].ok = nil
            probes[i].status = "Checking…"
        }
        await withTaskGroup(of: (Int, Bool, String).self) { group in
            for (i, p) in probes.enumerated() {
                let url = p.url
                group.addTask { await Self.probe(index: i, url: url) }
            }
            for await (i, ok, status) in group {
                if probes.indices.contains(i) {
                    probes[i].ok = ok
                    probes[i].status = status
                }
            }
        }
    }

    // A plain reachability probe: did the host answer at all? Any HTTP response
    // (even an error status) counts as reachable; only a transport failure is
    // "unreachable". It never inspects or changes revocation data.
    private static func probe(index: Int, url: URL) async -> (Int, Bool, String) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpMethod = "HEAD"
        let start = Date()
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            if let http = response as? HTTPURLResponse {
                return (index, true, "Reachable · HTTP \(http.statusCode) · \(ms) ms")
            }
            return (index, true, "Reachable · \(ms) ms")
        } catch {
            return (index, false, "Unreachable · \(error.localizedDescription)")
        }
    }
}
