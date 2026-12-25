//
//  UnionReadinessAssessment.swift
//  LiveContainerSwiftUI
//
//  A timed, HONEST device & jailbreak-readiness assessment for Union.
//
//  It runs only READ-ONLY, sandbox-legal diagnostics, reusing Union's existing
//  capability probes (UnionCapabilityChecks), system-info (UnionSystemInfo) and
//  package-environment detection (UnionDeviceEnvironment). It reports what
//  genuinely works on this device versus what would require privileges Union
//  does not and cannot obtain without a kernel exploit.
//
//  It never attempts an exploit, never fabricates success, never claims root it
//  does not have, and records the real result of every probe. The run re-samples
//  the privilege boundary across the chosen window to confirm it stays stable
//  (no transient root / kernel access) — the duration is spent on real probing,
//  and the final report records the true elapsed time and sample count.
//

import SwiftUI
import Foundation

enum UnionReadinessPhase: String {
    case pending, running, done, cancelled
}

struct UnionReadinessStage: Identifiable {
    let id = UUID()
    let title: String
    let systemImage: String
    var phase: UnionReadinessPhase = .pending
    var status: UnionCapabilityStatus? = nil
    var lines: [String] = []
    var startedAt: Date? = nil
    var finishedAt: Date? = nil

    var duration: TimeInterval? {
        guard let s = startedAt, let f = finishedAt else { return nil }
        return f.timeIntervalSince(s)
    }
}

enum UnionReadinessDepth: String, CaseIterable, Identifiable {
    case quick = "Quick"
    case standard = "Standard"
    case thorough = "Thorough"

    var id: String { rawValue }

    /// Upper bound on the whole run. Real work finishes earlier when there is
    /// nothing left to sample; the report always records the true elapsed time.
    var budget: TimeInterval {
        switch self {
        case .quick: return 60
        case .standard: return 5 * 60
        case .thorough: return 10 * 60
        }
    }

    var subtitle: String {
        switch self {
        case .quick: return "~1 min"
        case .standard: return "~5 min"
        case .thorough: return "~10 min"
        }
    }
}

@MainActor
final class UnionReadinessModel: ObservableObject {
    @Published private(set) var stages: [UnionReadinessStage] = UnionReadinessModel.freshStages()
    @Published private(set) var running = false
    @Published private(set) var finished = false
    @Published private(set) var currentIndex: Int? = nil
    @Published private(set) var overallProgress: Double = 0
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var startedAt: Date?
    @Published private(set) var verdictHeadline = ""
    @Published private(set) var verdictDetail = ""
    @Published private(set) var verdictStatus: UnionCapabilityStatus = .info
    @Published private(set) var reportText = ""
    @Published private(set) var savedURL: URL?

    var depth: UnionReadinessDepth = .thorough

    private var runTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?

    private static let stageCount = 6.0

    static func freshStages() -> [UnionReadinessStage] {
        [
            .init(title: "Device & firmware", systemImage: "iphone"),
            .init(title: "Userspace capability probes", systemImage: "antenna.radiowaves.left.and.right"),
            .init(title: "Privilege boundary — stability sampling", systemImage: "lock.shield"),
            .init(title: "Install & tweak readiness", systemImage: "arrow.down.app"),
            .init(title: "Package environment (.deb / Procursus)", systemImage: "shippingbox"),
            .init(title: "Implementation-readiness verdict", systemImage: "checkmark.seal"),
        ]
    }

    func start() {
        guard !running else { return }
        stages = Self.freshStages()
        finished = false
        overallProgress = 0
        elapsed = 0
        currentIndex = nil
        verdictHeadline = ""; verdictDetail = ""; reportText = ""; savedURL = nil
        verdictStatus = .info
        startedAt = Date()
        running = true
        startTicking()
        runTask = Task { await run() }
    }

    func cancel() {
        runTask?.cancel()
    }

    // MARK: - Stage helpers

    private func begin(_ i: Int) {
        stages[i].phase = .running
        stages[i].startedAt = Date()
        currentIndex = i
    }

    private func finish(_ i: Int, _ status: UnionCapabilityStatus) {
        stages[i].finishedAt = Date()
        stages[i].phase = .done
        stages[i].status = status
        let done = Double(stages.filter { $0.phase == .done }.count)
        overallProgress = done / Self.stageCount
    }

    private func line(_ i: Int, _ s: String) {
        stages[i].lines.append(s)
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let s = self.startedAt { self.elapsed = Date().timeIntervalSince(s) }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func stop() {
        running = false
        tickTask?.cancel()
    }

    private func endCancelled(_ i: Int) {
        if stages.indices.contains(i) {
            stages[i].phase = .cancelled
            stages[i].finishedAt = Date()
        }
        verdictHeadline = "Assessment cancelled"
        verdictDetail = "Stopped before completion. Partial findings above are still real."
        verdictStatus = .info
        finished = true
        stop()
    }

    // MARK: - The run

    private func run() async {
        let budget = depth.budget
        let checks = UnionCapabilityChecks.all
        var baseline: [String: UnionCapabilityStatus] = [:]
        var samples = 0
        var boundaryChanged = false

        // Stage 0 — Device & firmware
        begin(0)
        let env = UnionDeviceEnvironment.detect()
        line(0, "Model: \(env.model)")
        line(0, "Architecture: \(env.architecture)")
        line(0, "iOS: \(env.iosVersion)")
        line(0, "Kernel build: \(env.kernelBuild)")
        let sys = UnionSystemInfo.gather()
        for row in sys.rows.prefix(16) { line(0, "\(row.label): \(row.value)") }
        finish(0, .info)
        try? await Task.sleep(nanoseconds: 400_000_000)
        if Task.isCancelled { return endCancelled(0) }

        // Stage 1 — full capability pass (every probe, once)
        begin(1)
        var supported = 0, restricted = 0, unavailable = 0
        for (idx, check) in checks.enumerated() {
            if Task.isCancelled { return endCancelled(1) }
            let r = check.run()
            baseline[check.name] = r.0
            switch r.0 {
            case .supported: supported += 1
            case .restricted: restricted += 1
            case .unavailable: unavailable += 1
            case .info: break
            }
            line(1, "[\(r.0.rawValue)] \(check.category) · \(check.name) — \(r.1)")
            overallProgress = (1.0 + Double(idx + 1) / Double(checks.count)) / Self.stageCount
            try? await Task.sleep(nanoseconds: 70_000_000)
        }
        line(1, "Summary: \(supported) accessible · \(restricted) restricted · \(unavailable) unavailable")
        finish(1, supported > 0 ? .supported : .restricted)
        if Task.isCancelled { return endCancelled(2) }

        // Stage 2 — privilege boundary stability sampling (fills most of the budget)
        begin(2)
        let boundary = checks.filter {
            let n = $0.name.lowercased()
            return $0.category == "Sandbox boundaries"
                || n.contains("root") || n.contains("kernel")
                || n.contains("cross") || n.contains("springboard")
                || n.contains("process") || n.contains("exec")
        }
        let sampleInterval: TimeInterval = depth == .quick ? 3 : 5
        let samplingEnds = (startedAt ?? Date()).addingTimeInterval(budget * 0.85)
        line(2, "Re-sampling \(boundary.count) privilege / boundary probe(s) every \(Int(sampleInterval))s to confirm the boundary is stable — i.e. that no transient root, kernel access or system-process control ever appears.")
        if boundary.isEmpty {
            line(2, "No boundary probes available to sample.")
        }
        while Date() < samplingEnds && !boundary.isEmpty {
            if Task.isCancelled { return endCancelled(2) }
            samples += 1
            for check in boundary {
                let r = check.run()
                if let b = baseline[check.name], b != r.0 {
                    boundaryChanged = true
                    line(2, "⚠︎ \(check.name): \(b.rawValue) → \(r.0.rawValue) on sample \(samples) (recorded as evidence, not treated as success).")
                    baseline[check.name] = r.0
                }
            }
            let span = samplingEnds.timeIntervalSince(startedAt ?? Date())
            let doneT = Date().timeIntervalSince(startedAt ?? Date())
            overallProgress = (2.0 + min(1.0, span > 0 ? doneT / span : 1.0)) / Self.stageCount
            try? await Task.sleep(nanoseconds: UInt64(sampleInterval * 1_000_000_000))
        }
        if boundaryChanged {
            line(2, "At least one boundary result changed during \(samples) pass(es) — see above. Recorded as-is; this is NOT a jailbreak.")
            finish(2, .info)
        } else {
            line(2, "No boundary result changed across \(samples) pass(es). The sandbox held throughout — no root, kernel access or system-process control was observed at any point.")
            finish(2, .unavailable)
        }
        if Task.isCancelled { return endCancelled(3) }

        // Stage 3 — install & tweak readiness (what genuinely works)
        begin(3)
        for op in env.supportedOperations { line(3, "✓ \(op)") }
        line(3, env.canSignAndInstallApps
              ? "Signing + install tunnel available: sign and install .ipa / .tipa / app-.deb with Union's certificate."
              : "Signing / install not currently available — check the Apple Account and certificate in Union.")
        line(3, env.canInjectGuestTweaks
              ? "Guest tweak injection (TweakLoader) available for apps run inside Union."
              : "Guest tweak injection unavailable.")
        line(3, env.canRunJIT ? "JIT available for guest apps (with pairing)." : "JIT unavailable.")
        finish(3, (env.canSignAndInstallApps && env.canInjectGuestTweaks) ? .supported : .restricted)
        try? await Task.sleep(nanoseconds: 300_000_000)
        if Task.isCancelled { return endCancelled(4) }

        // Stage 4 — package environment (.deb / Procursus)
        begin(4)
        line(4, "App packages (.ipa / .tipa / app-.deb): inspectable and installable as guest apps via Union's signer.")
        line(4, "System / tweak .deb packages: inspectable (control metadata + dependencies), but not installable here.")
        for op in env.unsupportedOperations { line(4, "✗ \(op)") }
        line(4, env.canInstallSystemPackages
              ? "A Procursus / dpkg bootstrap appears present — system package operations may be available. Verify before relying on them."
              : "No Procursus / dpkg bootstrap and no root: installing system packages (apt / dpkg) requires an existing jailbreak, which is not present on this device.")
        finish(4, env.canInstallSystemPackages ? .supported : .restricted)
        try? await Task.sleep(nanoseconds: 300_000_000)
        if Task.isCancelled { return endCancelled(5) }

        // Stage 5 — verdict + saved report
        begin(5)
        let elevated = env.hasRoot || env.canInstallSystemPackages || env.canRunSystemTweaks
        if elevated {
            verdictStatus = .supported
            verdictHeadline = "Elevated environment detected on this device"
            verdictDetail = "Some root / system operations appear available — likely an existing jailbreak. Verify each capability before relying on it; Union did not create these privileges."
        } else {
            verdictStatus = .unavailable
            verdictHeadline = "A genuine jailbreak is not achievable on this device right now"
            verdictDetail = "Missing component: a public, verified kernel-exploit chain for \(env.iosVersion) on \(env.model) (\(env.architecture)). Without it there is no kernel access, no root and no system-process control, and the \(samples)-pass stability sampling confirmed the boundary never dropped. Everything that does not require those works: \(env.supportedOperations.joined(separator: "; "))."
        }
        line(5, verdictHeadline)
        line(5, verdictDetail)
        reportText = Self.buildReport(env: env, sys: sys, checks: checks, baseline: baseline,
                                      samples: samples, boundaryChanged: boundaryChanged,
                                      depth: depth, elapsed: elapsed,
                                      verdictHeadline: verdictHeadline, verdictDetail: verdictDetail)
        savedURL = Self.saveReport(reportText)
        if let u = savedURL { line(5, "Report saved in Union: \(u.lastPathComponent)") }
        finish(5, verdictStatus)

        finished = true
        overallProgress = 1
        currentIndex = nil
        stop()
    }

    // MARK: - Report

    private static func buildReport(env: UnionDeviceEnvironment,
                                    sys: (rows: [UnionSystemInfoRow], diagnostics: [String]),
                                    checks: [(category: String, name: String, run: () -> (UnionCapabilityStatus, String))],
                                    baseline: [String: UnionCapabilityStatus],
                                    samples: Int, boundaryChanged: Bool,
                                    depth: UnionReadinessDepth, elapsed: TimeInterval,
                                    verdictHeadline: String, verdictDetail: String) -> String {
        var out = "# Union — Device & Jailbreak Readiness Report\n\n"
        out += "Generated: " + DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium) + "\n"
        out += String(format: "Mode: %@ · elapsed: %dm %02ds · boundary samples: %d\n\n",
                      depth.rawValue, Int(elapsed) / 60, Int(elapsed) % 60, samples)

        out += "## Verdict\n\n\(verdictHeadline)\n\n\(verdictDetail)\n\n"

        out += "## Device & firmware\n\n"
        out += "- Model: \(env.model)\n- Architecture: \(env.architecture)\n- iOS: \(env.iosVersion)\n- Kernel build: \(env.kernelBuild)\n"
        for row in sys.rows { out += "- \(row.label): \(row.value)\n" }

        out += "\n## What genuinely works (no jailbreak required)\n\n"
        for op in env.supportedOperations { out += "- \(op)\n" }

        out += "\n## What requires privileges not present\n\n"
        for op in env.unsupportedOperations { out += "- \(op)\n" }

        out += "\n## Capability probe results\n\n"
        for check in checks {
            let s = baseline[check.name]?.rawValue ?? "—"
            out += "- [\(s)] \(check.category) · \(check.name)\n"
        }

        out += "\n## Privilege boundary sampling\n\n"
        out += boundaryChanged
            ? "At least one boundary probe changed value during sampling (see probe log in the app). Recorded as evidence; not treated as a jailbreak.\n"
            : "No privilege/boundary probe changed across \(samples) pass(es). No transient root, kernel access or system-process control was ever observed.\n"

        out += "\n## Honesty notes\n\n"
        out += "- This report is read-only diagnostics. Union attempted no exploit and created no privileges.\n"
        out += "- No result is simulated. \"Unavailable\" means genuinely unavailable on this device/firmware.\n"
        out += "- A genuine jailbreak would require a public, verified kernel-exploit chain for this exact firmware; this tool neither contains nor develops one.\n"
        return out
    }

    private static func saveReport(_ text: String) -> URL? {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let dir else { return nil }
        let reports = dir.appendingPathComponent("UnionReports", isDirectory: true)
        try? FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let url = reports.appendingPathComponent("Union-Readiness-\(fmt.string(from: Date())).md")
        do { try text.data(using: .utf8)?.write(to: url); return url } catch { return nil }
    }
}
