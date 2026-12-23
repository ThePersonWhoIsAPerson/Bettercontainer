//
//  UnionPairingView.swift
//  LiveContainerSwiftUI
//
//  Union: make the Remote Pairing file on this iPhone (StikDebug's method).
//  Union advertises itself on the local network; the user taps
//  "Pair with Union" in Settings → Privacy & Security → Developer Mode.
//  The file is then shared with SideStore and StikJIT.
//

import Foundation
import Network
import SwiftUI
import UIKit

enum UnionPairingPhase: Equatable {
    case idle
    case preparing
    case waitingForSettings
    case pairing
    case done
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .preparing, .waitingForSettings, .pairing: return true
        default: return false
        }
    }
}

@MainActor
final class UnionPairingService: ObservableObject {
    static let shared = UnionPairingService()
    static let hostname = "Union"

    @Published private(set) var phase: UnionPairingPhase = .idle

    private typealias ReadyCB = @convention(c) (Int32, UnsafePointer<CChar>, UInt16, UnsafePointer<UInt8>, Int, UnsafeMutableRawPointer?) -> Int32
    private typealias ConnectedCB = @convention(c) (Int32, UnsafeMutableRawPointer?) -> Int32
    private typealias RunFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, ReadyCB, ConnectedCB, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?

    private var netService: NetService?
    private var listenerFD: Int32 = -1
    private var attempt = UUID()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let localNetwork = UnionLocalNetworkProbe()

    static var hasRemotePairingFile: Bool {
        FileManager.default.isReadableFile(atPath: LCBuiltInJIT.sideStoreRemotePairingURL.path)
            || LCBuiltInJIT.pairingKind(at: LCBuiltInJIT.pairingFileURL) == "remote"
    }

    private static let run: RunFn? = {
        guard let frameworks = Bundle.main.privateFrameworksPath,
              let handle = dlopen((frameworks as NSString).appendingPathComponent("libUnionPairing.dylib"), RTLD_NOW | RTLD_LOCAL),
              let sym = dlsym(handle, "union_pair_run") else { return nil }
        return unsafeBitCast(sym, to: RunFn.self)
    }()

    /// Passed through the C callbacks.
    private final class Context {
        let attempt: UUID
        init(attempt: UUID) { self.attempt = attempt }
    }

    func start() {
        guard !phase.isRunning else { return }
        guard let run = Self.run else {
            phase = .failed("The pairing component is missing from this build of Union.")
            return
        }
        let attempt = UUID()
        self.attempt = attempt
        phase = .preparing

        Task {
            guard await localNetwork.request() else {
                guard self.attempt == attempt else { return }
                self.phase = .failed("Union needs Local Network access to pair. Turn it on in Settings → Privacy & Security → Local Network, then try again.")
                return
            }
            guard self.attempt == attempt else { return }
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("union-pairing-\(attempt.uuidString).plist")
            let context = Unmanaged.passRetained(Context(attempt: attempt))
            let hostname = Self.hostname

            DispatchQueue.global(qos: .userInitiated).async {
                let ready: ReadyCB = { fd, serviceID, port, txt, txtLength, ctx in
                    let attempt = Unmanaged<Context>.fromOpaque(ctx!).takeUnretainedValue().attempt
                    let id = String(cString: serviceID)
                    let record = Data(bytes: txt, count: txtLength)
                    let duplicate = Darwin.dup(fd)
                    return DispatchQueue.main.sync { () -> Int32 in
                        MainActor.assumeIsolated {
                            UnionPairingService.shared.listenerReady(attempt: attempt, fd: duplicate, serviceID: id, port: port, txt: record) ? 1 : 0
                        }
                    }
                }
                let connected: ConnectedCB = { _, ctx in
                    let attempt = Unmanaged<Context>.fromOpaque(ctx!).takeUnretainedValue().attempt
                    return DispatchQueue.main.sync { () -> Int32 in
                        MainActor.assumeIsolated {
                            UnionPairingService.shared.settingsConnected(attempt: attempt) ? 1 : 0
                        }
                    }
                }
                let error = hostname.withCString { host in
                    output.path.withCString { path in
                        run(host, path, ready, connected, context.toOpaque())
                    }
                }
                let message = error.map { String(cString: $0) }
                free(error)
                context.release()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        UnionPairingService.shared.finish(attempt: attempt, error: message, file: output)
                    }
                }
            }
        }
    }

    func cancel() {
        attempt = UUID()
        stopAdvertising()
        closeListener()
        endBackgroundTask()
        phase = .idle
    }

    /// Opens Settings as close to the Developer Mode page as iOS allows.
    func openSettings() {
        beginBackgroundTask()
        let candidates = ["App-prefs:Privacy&path=DEVELOPER_MODE", "App-prefs:Privacy", "App-prefs:"]
        Task {
            for candidate in candidates {
                if let url = URL(string: candidate), await UIApplication.shared.open(url) { return }
            }
            if let url = URL(string: UIApplication.openSettingsURLString) {
                await UIApplication.shared.open(url)
            }
        }
    }

    private func listenerReady(attempt: UUID, fd: Int32, serviceID: String, port: UInt16, txt: Data) -> Bool {
        guard self.attempt == attempt else {
            Darwin.close(fd)
            return false
        }
        listenerFD = fd
        let service = NetService(domain: "", type: "_remotepairing-pairable-host._tcp.", name: serviceID, port: Int32(port))
        service.setTXTRecord(txt)
        service.publish()
        netService = service
        phase = .waitingForSettings
        return true
    }

    private func settingsConnected(attempt: UUID) -> Bool {
        guard self.attempt == attempt else { return false }
        phase = .pairing
        return true
    }

    private func finish(attempt: UUID, error: String?, file: URL) {
        defer { try? FileManager.default.removeItem(at: file) }
        guard self.attempt == attempt else { return }
        stopAdvertising()
        closeListener()
        endBackgroundTask()
        if let error {
            phase = .failed(error)
            return
        }
        do {
            try Self.install(pairingFile: file)
            phase = .done
        } catch {
            phase = .failed("Paired, but the file could not be saved: \(error.localizedDescription)")
        }
    }

    /// One file for everyone: SideStore's remote pairing slot and StikJIT.
    static func install(pairingFile file: URL) throws {
        let data = try Data(contentsOf: file)
        let fm = FileManager.default
        try fm.createDirectory(at: LCBuiltInJIT.sideStoreDocuments, withIntermediateDirectories: true)
        try data.write(to: LCBuiltInJIT.sideStoreRemotePairingURL, options: .atomic)
        try fm.createDirectory(at: LCBuiltInJIT.stikJITDirectory, withIntermediateDirectories: true)
        try data.write(to: LCBuiltInJIT.pairingFileURL, options: .atomic)
    }

    private func stopAdvertising() {
        netService?.stop()
        netService = nil
    }

    private func closeListener() {
        guard listenerFD >= 0 else { return }
        Darwin.shutdown(listenerFD, SHUT_RDWR)
        Darwin.close(listenerFD)
        listenerFD = -1
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "UnionPairing") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

/// Triggers (and checks) the Local Network permission with a Bonjour probe.
@MainActor
private final class UnionLocalNetworkProbe {
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var continuation: CheckedContinuation<Bool, Never>?

    func request() async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let listener = try? NWListener(using: parameters)
            listener?.service = NWListener.Service(name: "UnionPairingProbe", type: "_unionpairprobe._tcp")
            listener?.newConnectionHandler = { $0.cancel() }
            listener?.stateUpdateHandler = { [weak self] state in
                if case .failed = state { MainActor.assumeIsolated { self?.finish(false) } }
            }
            self.listener = listener
            let browser = NWBrowser(for: .bonjour(type: "_unionpairprobe._tcp", domain: nil), using: parameters)
            browser.stateUpdateHandler = { [weak self] state in
                if case .failed = state { MainActor.assumeIsolated { self?.finish(false) } }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                if !results.isEmpty { MainActor.assumeIsolated { self?.finish(true) } }
            }
            self.browser = browser
            listener?.start(queue: .main)
            browser.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.finish(false)
            }
        }
    }

    private func finish(_ allowed: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        browser?.cancel(); browser = nil
        listener?.cancel(); listener = nil
        continuation.resume(returning: allowed)
    }
}

// MARK: - Sheet

struct UnionPairingView: View {
    @ObservedObject private var service = UnionPairingService.shared
    @Environment(\.dismiss) private var dismiss
    var onFinished: (() -> Void)? = nil

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 22) {
                    header
                    switch service.phase {
                    case .idle, .failed:
                        steps
                        if case .failed(let message) = service.phase {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline)
                                .foregroundColor(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                                .background(RoundedRectangle(cornerRadius: 14).fill(Color.orange.opacity(0.12)))
                        }
                        primaryButton(service.phase == .idle ? "Start Pairing" : "Try Again") {
                            service.start()
                        }
                    case .preparing:
                        ProgressView("Getting ready…").padding(.top, 20)
                    case .waitingForSettings:
                        steps
                        primaryButton("Open Settings") {
                            service.openSettings()
                        }
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Waiting for you to tap “Pair with \(UnionPairingService.hostname)”…")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    case .pairing:
                        ProgressView("Pairing…").padding(.top, 20)
                    case .done:
                        VStack(spacing: 12) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 56))
                                .foregroundColor(.green)
                            Text("Paired")
                                .font(.title2.bold())
                            Text("SideStore and StikJIT now share this pairing file. You won't need to do this again unless you reset your iPhone's trusted computers.")
                                .multilineTextAlignment(.center)
                                .foregroundColor(.secondary)
                        }
                        .padding(.top, 12)
                        primaryButton("Done") {
                            onFinished?()
                            dismiss()
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle("Pair This iPhone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(service.phase == .done ? "lc.common.close".loc : "lc.common.cancel".loc) {
                        if service.phase != .done { service.cancel() }
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var header: some View {
        VStack(spacing: 8) {
            Image(systemName: "link.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(LinearGradient(colors: [Color(red: 0.24, green: 0.48, blue: 1), Color(red: 0.70, green: 0.24, blue: 0.95)],
                                                startPoint: .topLeading, endPoint: .bottomTrailing))
            Text("One-time pairing")
                .font(.title2.bold())
            Text("Union makes a pairing file on this iPhone so SideStore can install and refresh apps and StikJIT can turn on JIT. No computer needed.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 12) {
            step(1, "Tap Start Pairing below, then Open Settings.")
            step(2, "Go to Privacy & Security → Developer Mode.")
            step(3, "Tap “Pair with \(UnionPairingService.hostname)”, then come back here.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemBackground)))
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.accentColor))
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.borderedProminent)
        .clipShape(Capsule())
    }
}
