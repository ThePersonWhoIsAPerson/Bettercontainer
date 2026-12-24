//
//  UnionHomeScreen.swift
//  LiveContainerSwiftUI
//
//  Apps Union installs on the Home Screen with your Apple Account: installing,
//  keeping them refreshed, and the list under the Union apps. Union keeps the
//  original .ipa of every app so it can re-sign it before the 7 days run out.
//

import Foundation
import SwiftUI
import UIKit

struct UnionHomeScreenApp: Codable, Identifiable, Hashable {
    var id: String { bundleID }
    /// The bundle ID on the Home Screen (original + "." + team ID).
    var bundleID: String
    var originalBundleID: String
    var name: String
    var version: String
    var expiresAt: Date?
    var installedAt: Date
    var sourceURL: String?

    var daysLeft: Int? {
        guard let expiresAt else { return nil }
        return max(0, Int((expiresAt.timeIntervalSinceNow / 86400).rounded(.up)))
    }
}

struct UnionTask: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var status: String
    var progress: Double
}

struct UnionInstalledApp: Hashable, Identifiable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let debuggable: Bool
    /// Team ID of the certificate it is signed with ("" if unknown).
    var team: String = ""
}

enum UnionWorkspace {
    private static var workspace: NSObject? {
        (NSClassFromString("LSApplicationWorkspace") as? NSObject.Type)?
            .perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject
    }

    static func open(bundleID: String) {
        _ = workspace?.perform(NSSelectorFromString("openApplicationWithBundleID:"), with: bundleID)
    }

    static func isInstalled(bundleID: String) -> Bool {
        guard let workspace else { return true }
        let selector = NSSelectorFromString("applicationIsInstalled:")
        guard workspace.responds(to: selector) else { return true }
        typealias Fn = @convention(c) (NSObject, Selector, NSString) -> Bool
        let fn = unsafeBitCast(workspace.method(for: selector), to: Fn.self)
        return fn(workspace, selector, bundleID as NSString)
    }

    private static func get(_ object: NSObject, _ key: String) -> Any? {
        object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
    }

    /// Every user app: what iOS lets Union see, plus the full list from this
    /// iPhone's installer through the pairing tunnel (StikDebug's way), which
    /// includes the apps iOS hides from Union.
    static func allUserApps() async -> [UnionInstalledApp] {
        var byID: [String: UnionInstalledApp] = [:]
        for app in userApps() { byID[app.bundleID] = app }
        if UnionDevice.hasPairingFile {
            let device = await Task.detached(priority: .userInitiated) { () -> [UnionInstalledApp] in
                do {
                    return try UnionDevice.installedApps()
                        .filter { $0.type == "User" }
                        .map { UnionInstalledApp(bundleID: $0.id, name: $0.name, debuggable: $0.debuggable, team: $0.team) }
                } catch {
                    UnionLog.add("App list from this iPhone failed: \(error.localizedDescription)")
                    return []
                }
            }.value
            for app in device {
                // Keep a team ID found by either method.
                var merged = app
                if merged.team.isEmpty, let local = byID[app.bundleID] { merged.team = local.team }
                byID[app.bundleID] = merged
            }
        }
        return byID.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static var iconCache: [String: UIImage] = [:]

    /// The Home Screen icon of an installed app (private UIKit call; nil if iOS refuses).
    static func icon(bundleID: String) -> UIImage? {
        if let cached = iconCache[bundleID] { return cached }
        let selector = NSSelectorFromString("_applicationIconImageForBundleIdentifier:format:scale:")
        guard let cls = UIImage.self as AnyObject as? NSObject, cls.responds(to: selector),
              let imp = cls.method(for: selector) else { return nil }
        typealias Fn = @convention(c) (AnyClass, Selector, NSString, Int32, CGFloat) -> UIImage?
        let fn = unsafeBitCast(imp, to: Fn.self)
        let image = fn(UIImage.self, selector, bundleID as NSString, 2, UIScreen.main.scale)
        if let image { iconCache[bundleID] = image }
        return image
    }

    /// Installed user apps; `debuggable` means signed for development (JIT works).
    static func userApps() -> [UnionInstalledApp] {
        guard let workspace,
              workspace.responds(to: NSSelectorFromString("allInstalledApplications")),
              let apps = workspace.perform(NSSelectorFromString("allInstalledApplications"))?.takeUnretainedValue() as? [NSObject] else { return [] }
        return apps.compactMap { proxy in
            guard (get(proxy, "applicationType") as? String) == "User",
                  let id = get(proxy, "bundleIdentifier") as? String else { return nil }
            let name = (get(proxy, "localizedName") as? String) ?? id
            let entitlements = get(proxy, "entitlements") as? [String: Any]
            var team = entitlements?["com.apple.developer.team-identifier"] as? String ?? ""
            if team.isEmpty, let appID = entitlements?["application-identifier"] as? String, let dot = appID.firstIndex(of: ".") {
                team = String(appID[..<dot])
            }
            return UnionInstalledApp(bundleID: id, name: name, debuggable: entitlements?["get-task-allow"] as? Bool ?? false, team: team)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

@MainActor
final class UnionHomeScreen: ObservableObject {
    static let shared = UnionHomeScreen()
    static let unionSourceURL = URL(string: "https://litnis.xyz/union-9gqnov9QjnOY/apps.json")!

    @Published private(set) var apps: [UnionHomeScreenApp] = []
    @Published private(set) var tasks: [UnionTask] = []
    @Published var lastError: String? { didSet { if let lastError { UnionLog.add("Home Screen apps: \(lastError)") } } }
    private var icons: [String: UIImage] = [:]

    private static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Union", isDirectory: true)
    }
    private static var listURL: URL { root.appendingPathComponent("HomeScreenApps.json") }
    private static var originals: URL { root.appendingPathComponent("Originals", isDirectory: true) }
    private static var iconsDir: URL { root.appendingPathComponent("Icons", isDirectory: true) }

    var isBusy: Bool { !tasks.isEmpty }

    private init() { load() }

    // MARK: Storage

    func load() {
        if let data = try? Data(contentsOf: Self.listURL),
           let list = try? JSONDecoder().decode([UnionHomeScreenApp].self, from: data) {
            apps = list.filter { UnionWorkspace.isInstalled(bundleID: $0.bundleID) }
        }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(apps) { try? data.write(to: Self.listURL, options: .atomic) }
    }

    func icon(for app: UnionHomeScreenApp) -> UIImage? {
        if let icon = icons[app.bundleID] { return icon }
        let icon = UIImage(contentsOfFile: Self.iconsDir.appendingPathComponent("\(app.originalBundleID).png").path)
        icons[app.bundleID] = icon
        return icon
    }

    func app(forOriginal bundleID: String) -> UnionHomeScreenApp? {
        apps.first { $0.originalBundleID == bundleID || $0.bundleID == bundleID }
    }

    func remove(_ app: UnionHomeScreenApp) {
        apps.removeAll { $0.bundleID == app.bundleID }
        try? FileManager.default.removeItem(at: Self.originals.appendingPathComponent("\(app.originalBundleID).ipa"))
        save()
    }

    /// Merge app records from a backup into the list (doesn't reinstall; the user
    /// can Refresh All to re-sign them from their kept originals). Returns how
    /// many were newly added.
    @discardableResult
    func restore(apps restored: [UnionHomeScreenApp]) -> Int {
        var added = 0
        for app in restored where !apps.contains(where: { $0.originalBundleID == app.originalBundleID }) {
            apps.append(app); added += 1
        }
        apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        save()
        return added
    }

    /// Whether Union still holds the original IPA for an app, so it can re-sign
    /// and restore it locally without re-downloading.
    func hasLocalBackup(_ app: UnionHomeScreenApp) -> Bool {
        FileManager.default.fileExists(atPath: Self.originals.appendingPathComponent("\(app.originalBundleID).ipa").path)
    }
    var localBackupCount: Int {
        apps.filter { hasLocalBackup($0) }.count
    }

    // MARK: Install

    /// Downloads (if needed), signs and installs an app on the Home Screen.
    func install(from url: URL, name: String? = nil) {
        let task = UnionTask(title: name ?? url.deletingPathExtension().lastPathComponent, status: "Starting…", progress: 0)
        tasks.append(task)
        Task {
            do {
                let ipa = try await download(url, task: task.id)
                try await signAndInstall(ipa: ipa, task: task.id, sourceURL: url.isFileURL ? nil : url.absoluteString)
            } catch {
                lastError = "\(task.title): \(error.localizedDescription)"
            }
            tasks.removeAll { $0.id == task.id }
        }
    }

    private func update(_ id: UUID, _ status: String, _ progress: Double) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].status = status
        tasks[index].progress = progress
    }

    private func download(_ url: URL, task: UUID) async throws -> URL {
        try FileManager.default.createDirectory(at: Self.originals, withIntermediateDirectories: true)
        let target = Self.originals.appendingPathComponent("incoming-\(UUID().uuidString).ipa")
        if url.isFileURL {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            try FileManager.default.copyItem(at: url, to: target)
            return target
        }
        update(task, "Downloading…", 0)
        let (temp, response) = try await URLSession.shared.download(from: url, delegate: UnionDownloadProgress { [weak self] value in
            Task { @MainActor in self?.update(task, "Downloading…", value * 0.3) }
        })
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UnionError("Download failed (HTTP \(http.statusCode)).")
        }
        try FileManager.default.moveItem(at: temp, to: target)
        return target
    }

    /// Signs `ipa` for this iPhone and installs it; keeps the .ipa for refreshes.
    // This iPhone's UDID is stable, so cache it. Signing (register + sign) can then
    // run with mobile data ON without first reaching the device over the tunnel —
    // which on cellular needs data OFF. Only the very first run has to read it live.
    private static let cachedUDIDKey = "UnionCachedDeviceUDID"
    private static let cachedNameKey = "UnionCachedDeviceName"
    static func cachedDevice() -> (udid: String, name: String)? {
        let d = UserDefaults.standard
        guard let udid = d.string(forKey: cachedUDIDKey), !udid.isEmpty else { return nil }
        return (udid, d.string(forKey: cachedNameKey) ?? "iPhone")
    }
    static func cacheDevice(_ device: (udid: String, name: String)) {
        let d = UserDefaults.standard
        d.set(device.udid, forKey: cachedUDIDKey)
        d.set(device.name, forKey: cachedNameKey)
    }

    /// Resolve this iPhone's UDID/name. Uses the cached value when present so no
    /// tunnel is needed (lets signing keep mobile data on). Only the first time
    /// does it reach the device, briefly flipping mobile data off on cellular and
    /// restoring it before returning, so the caller is back online to sign.
    private func deviceIdentity(task: UUID, manageCellular: Bool) async throws -> (udid: String, name: String) {
        if let cached = Self.cachedDevice() { return cached }
        update(task, "Reaching this iPhone…", 0.35)
        var turnedDataOff = false
        if manageCellular {
            turnedDataOff = try await LCBuiltInJIT.ensureDeviceReachable { message in
                DispatchQueue.main.async { MainActor.assumeIsolated { UnionHomeScreen.shared.update(task, message, 0.35) } }
            }
        }
        do {
            let device: (udid: String, name: String) = try await withCheckedThrowingContinuation { continuation in
                UnionAccount.queue.async {
                    do { continuation.resume(returning: try UnionDevice.info()) }
                    catch { continuation.resume(throwing: error) }
                }
            }
            Self.cacheDevice(device)
            if turnedDataOff { await LCBuiltInJIT.restoreCellular { _ in } }
            return device
        } catch {
            if turnedDataOff { await LCBuiltInJIT.restoreCellular { _ in } }
            throw error
        }
    }

    private func signAndInstall(ipa: URL, task: UUID, sourceURL: String?, keepOriginal: Bool = true, manageCellular: Bool = true) async throws {
        // Union: on cellular, iOS blocks the LocalDevVPN tunnel to this iPhone while
        // mobile data is on, but Apple's developer API (register + sign) needs the
        // internet. They can't both be satisfied at once, so phase it:
        //   1. Sign in + register + sign   → mobile data ON  (talks to Apple).
        //   2. Install over the tunnel      → mobile data OFF (talks to the device).
        // The device UDID is cached so step 1 doesn't need the tunnel after the
        // first run. ensureDeviceReachable/restoreCellular are the same shortcuts
        // JIT uses; on Wi-Fi they're no-ops.
        let signed: URL
        var usedImportedCert = false
        // If the chosen signer has expired / can't be read, fall back to another
        // valid certificate you own (or the Apple Account) so the app still
        // installs. This never revives a dead certificate — it signs with a
        // genuinely valid one instead.
        let (effectiveCert, switched) = UnionCertStore.shared.effectiveSigner()
        if let switched {
            UnionLog.add("Signer “\(switched.from)” isn’t usable; signing with “\(switched.to)” instead.")
        }
        if let cert = effectiveCert {
            // Feather-style: sign with an imported certificate + profile, no
            // Apple Account involved. Produces the signed .app directly.
            update(task, "Signing with \(cert.name)…", 0.4)
            signed = try await Self.signWithImportedCert(ipa: ipa, cert: cert)
            usedImportedCert = true
        } else {
            update(task, "Signing in…", 0.3)
            try await UnionAccount.shared.signInSilentlyIfNeeded()
            let account = UnionAccount.shared

            // Device identity (prefer cache so signing can keep mobile data on).
            let device = try await deviceIdentity(task: task, manageCellular: manageCellular)

            // Register + sign: Apple developer API, needs the internet (data ON).
            update(task, "Signing…", 0.4)
            signed = try await withCheckedThrowingContinuation { continuation in
                UnionAccount.queue.async {
                    do {
                        try account.registerDevice(udid: device.udid, name: device.name)
                        let app = try account.sign(app: ipa, udid: device.udid) { value in
                            DispatchQueue.main.async { MainActor.assumeIsolated { UnionHomeScreen.shared.update(task, "Signing…", 0.4 + value * 0.3) } }
                        }
                        continuation.resume(returning: app)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        defer { try? FileManager.default.removeItem(at: signed.deletingLastPathComponent()) }

        let info = NSDictionary(contentsOf: signed.appendingPathComponent("Info.plist")) as? [String: Any] ?? [:]
        let bundleID = info["CFBundleIdentifier"] as? String ?? ""
        // The Apple Account signer appends the team ID to the bundle ID; the
        // imported-cert path keeps the app's real bundle ID, so don't strip it.
        let teamSuffix = bundleID.split(separator: ".").last.map(String.init) ?? ""
        let original = (!usedImportedCert && bundleID.hasSuffix(".\(teamSuffix)")) ? String(bundleID.dropLast(teamSuffix.count + 1)) : bundleID
        let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? original
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let expires = Self.profileExpiry(in: signed)
        if let icon = Self.appIcon(in: signed), let png = icon.pngData() {
            try? FileManager.default.createDirectory(at: Self.iconsDir, withIntermediateDirectories: true)
            try? png.write(to: Self.iconsDir.appendingPathComponent("\(original).png"))
            icons[bundleID] = icon
        }

        // Install over the device tunnel: needs mobile data OFF on cellular.
        update(task, "Installing…", 0.7)
        var turnedDataOff = false
        if manageCellular {
            turnedDataOff = try await LCBuiltInJIT.ensureDeviceReachable { message in
                DispatchQueue.main.async { MainActor.assumeIsolated { UnionHomeScreen.shared.update(task, message, 0.7) } }
            }
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                UnionAccount.queue.async {
                    do {
                        try UnionDevice.install(app: signed) { value in
                            DispatchQueue.main.async { MainActor.assumeIsolated { UnionHomeScreen.shared.update(task, "Installing…", 0.7 + value * 0.3) } }
                        }
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            if turnedDataOff { await LCBuiltInJIT.restoreCellular { _ in } }
            throw error
        }
        if turnedDataOff { await LCBuiltInJIT.restoreCellular { _ in } }

        if keepOriginal {
            let kept = Self.originals.appendingPathComponent("\(original).ipa")
            if ipa != kept {
                try? FileManager.default.removeItem(at: kept)
                try? FileManager.default.moveItem(at: ipa, to: kept)
            }
        }
        // Union refreshing itself isn't listed as a Home Screen app.
        guard original != "xyz.litnis.union" else { return }
        let record = UnionHomeScreenApp(bundleID: bundleID, originalBundleID: original, name: name, version: version,
                                        expiresAt: expires, installedAt: Date(),
                                        sourceURL: sourceURL ?? app(forOriginal: original)?.sourceURL)
        apps.removeAll { $0.originalBundleID == original }
        apps.append(record)
        apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        save()
    }

    // Extract the IPA and sign the .app with an imported certificate + profile.
    // Returns the signed .app; its parent dir is removed by the caller.
    private static func signWithImportedCert(ipa: URL, cert: UnionImportedCert) async throws -> URL {
        guard let material = UnionCertStore.shared.material(for: cert.id) else {
            throw NSError(domain: "Union", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "“\(cert.name)”’s files are missing. Re-import it in Settings → Certificates."])
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cert-sign-\(UUID().uuidString)", isDirectory: true)
        guard let data = try? Data(contentsOf: ipa), let zip = UnionZip([UInt8](data)) else {
            throw NSError(domain: "Union", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn't read the IPA."])
        }
        let appDir = try zip.extractAll(to: root)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            SecuritySigner.signAppForInstall(at: appDir, p12: material.p12, pass: material.password,
                                             provision: material.provision) { ok, err in
                if ok { cont.resume() }
                else { cont.resume(throwing: err ?? NSError(domain: "Union", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Signing with the certificate failed."])) }
            }
        }
        return appDir
    }

    static func appIcon(in app: URL) -> UIImage? {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")) as? [String: Any],
              let bundle = Bundle(url: app) else { return nil }
        let icons = info["CFBundleIcons"] as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        var names = primary?["CFBundleIconFiles"] as? [String] ?? []
        if let name = primary?["CFBundleIconName"] as? String { names.append(name) }
        for name in names.reversed() {
            if let image = UIImage(named: name, in: bundle, compatibleWith: nil) { return image }
        }
        return nil
    }

    static func profileExpiry(in app: URL) -> Date? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision")),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        let plist = try? PropertyListSerialization.propertyList(from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        return plist?["ExpirationDate"] as? Date
    }

    // MARK: Refresh

    func refresh(_ app: UnionHomeScreenApp, manageCellular: Bool = true) async throws {
        let ipa = Self.originals.appendingPathComponent("\(app.originalBundleID).ipa")
        guard FileManager.default.fileExists(atPath: ipa.path) else {
            throw UnionError("Union doesn't have the original of \(app.name). Install it again from Browse.")
        }
        let task = UnionTask(title: app.name, status: "Refreshing…", progress: 0)
        tasks.append(task)
        defer { tasks.removeAll { $0.id == task.id } }
        // Sign a copy; the original stays for next time.
        let copy = Self.originals.appendingPathComponent("refresh-\(UUID().uuidString).ipa")
        try FileManager.default.copyItem(at: ipa, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        try await signAndInstall(ipa: copy, task: task.id, sourceURL: app.sourceURL, keepOriginal: false, manageCellular: manageCellular)
    }

    func refreshAll() async {
        lastError = nil
        // Each app phases its own network: sign with mobile data on (Apple API),
        // install with it off (device tunnel). The device UDID is cached after the
        // first app, so from then on only the install step flips mobile data.
        for app in apps {
            do { try await refresh(app, manageCellular: true) } catch { lastError = "\(app.name): \(error.localizedDescription)" }
        }
    }

    // MARK: Union itself

    /// Days left on Union's own provisioning profile.
    static var unionDaysLeft: Int? {
        guard let expiry = profileExpiry(in: Bundle.main.bundleURL) else { return nil }
        return max(0, Int((expiry.timeIntervalSinceNow / 86400).rounded(.up)))
    }

    /// Re-signs and reinstalls Union (latest version from its source), which
    /// renews its 7 days and turns on the increased memory limit. Union closes
    /// at the end, as iOS replaces it.
    func refreshUnion() {
        let task = UnionTask(title: "Union", status: "Checking for the latest version…", progress: 0)
        tasks.append(task)
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: Self.unionSourceURL)
                let source = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let app = (source?["apps"] as? [[String: Any]])?.first
                let latest = (app?["versions"] as? [[String: Any]])?.first
                guard let link = (latest?["downloadURL"] as? String) ?? (app?["downloadURL"] as? String),
                      let url = URL(string: link) else { throw UnionError("Could not find Union's download.") }
                let ipa = try await download(url, task: task.id)
                try await signAndInstall(ipa: ipa, task: task.id, sourceURL: link, keepOriginal: false)
                try? FileManager.default.removeItem(at: ipa)
            } catch {
                lastError = "Union: \(error.localizedDescription)"
            }
            tasks.removeAll { $0.id == task.id }
        }
    }

    // MARK: Automatic refresh

    static let autoRefreshKey = "UnionAutoRefreshEnabled"

    static let refreshOnCellularKey = "UnionRefreshOnCellular"

    static let refreshIntervalKey = "UnionRefreshCheckHours"
    static let autoRefreshDaysKey = "UnionAutoRefreshDays"
    private static let lastAutoRefreshKey = "UnionAutoRefreshLast"

    /// When Union opens: refresh anything with `days` or fewer left (at most
    /// every 4 hours). Union itself goes last, since reinstalling closes it.
    func refreshIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.autoRefreshKey) as? Bool ?? true, !isBusy,
              UnionKeychain.load() != nil, UnionDevice.hasPairingFile else { return }
        let days = max(1, defaults.integer(forKey: Self.autoRefreshDaysKey) == 0 ? 2 : defaults.integer(forKey: Self.autoRefreshDaysKey))
        guard Date().timeIntervalSince1970 - defaults.double(forKey: Self.lastAutoRefreshKey) > Double(max(1, defaults.integer(forKey: Self.refreshIntervalKey) == 0 ? 4 : defaults.integer(forKey: Self.refreshIntervalKey))) * 3600 else { return }
        if UnionNetwork.isCellular && !(defaults.object(forKey: Self.refreshOnCellularKey) as? Bool ?? true) {
            UnionLog.add("Automatic refresh skipped: on mobile data")
            return
        }
        let due = apps.filter { ($0.daysLeft ?? Int.max) <= days }
        let unionDue = (Self.unionDaysLeft ?? Int.max) <= days
        guard !due.isEmpty || unionDue else { return }
        defaults.set(Date().timeIntervalSince1970, forKey: Self.lastAutoRefreshKey)
        Task {
            for app in due {
                do { try await refresh(app) } catch { lastError = "\(app.name): \(error.localizedDescription)" }
            }
            if unionDue { refreshUnion() }
        }
    }
}

final class UnionDownloadProgress: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate {
    let handler: (Double) -> Void
    init(_ handler: @escaping (Double) -> Void) { self.handler = handler }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        handler(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

// MARK: - List under the Union apps

struct UnionHomeScreenSection: View {
    @ObservedObject var store = UnionHomeScreen.shared
    let query: String
    @Environment(\.scenePhase) private var scenePhase
    @State private var otherApps: [UnionInstalledApp] = []

    /// Other apps signed with your Apple Account (by any tool), found the way
    /// SideStore does it: the app's signing team matches your account's team.
    private var filteredOthers: [UnionInstalledApp] {
        let own = Set(store.apps.map(\.bundleID))
        let me = Bundle.main.bundleIdentifier ?? ""
        let team = UnionAccount.teamID
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return otherApps.filter { app in
            let mine = team.map { app.team == $0 || app.bundleID.hasSuffix("." + $0) } ?? false
            return mine && !own.contains(app.bundleID) && app.bundleID != me
                && (trimmed.isEmpty || app.name.localizedCaseInsensitiveContains(trimmed)
                    || app.bundleID.localizedCaseInsensitiveContains(trimmed))
        }
    }

    private func reloadOthers() {
        otherApps = UnionWorkspace.userApps()
        Task { otherApps = await UnionWorkspace.allUserApps() }
    }

    private var filtered: [UnionHomeScreenApp] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return store.apps }
        return store.apps.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed) || $0.originalBundleID.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            separator
            ForEach(store.tasks) { task in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(task.title).font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Text(task.status).font(.footnote).foregroundColor(.secondary)
                    }
                    ProgressView(value: task.progress)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color("AppBannerBG")))
            }
            if let error = store.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onTapGesture { store.lastError = nil }
            }
            if store.apps.isEmpty && store.tasks.isEmpty && otherApps.isEmpty {
                emptyCard
            }
            ForEach(filtered) { app in
                UnionHomeScreenAppRow(app: app, icon: store.icon(for: app))
            }
            ForEach(filteredOthers) { app in
                UnionOtherAppRow(app: app)
            }
        }
        .padding(.horizontal)
        .padding(.bottom)
        .onAppear {
            store.load()
            reloadOthers()
            store.refreshIfNeeded()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                store.load()
                reloadOthers()
                store.refreshIfNeeded()
            }
        }
        .onChange(of: store.apps) { _ in reloadOthers() }
    }

    /// One plain header: title, how many apps, and Refresh All.
    private var separator: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("On This iPhone")
                    .font(.system(.title3).bold())
                Text(subtitle)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if store.isBusy {
                ProgressView()
            } else if !store.apps.isEmpty {
                Button {
                    Task { await store.refreshAll() }
                } label: {
                    Label("Refresh All", systemImage: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
        }
        .padding(.top, 12)
    }

    private var subtitle: String {
        let total = store.apps.count + filteredOthers.count
        let all = total == 1 ? "1 app" : "\(total) apps"
        guard UnionAccount.teamID != nil else { return "Sign in to see the apps signed with your account" }
        return store.apps.isEmpty ? "\(all) signed with your account" : "\(all) signed with your account · \(store.apps.count) refreshed by Union"
    }

    private var emptyCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "apps.iphone")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
                .frame(width: 44)
            Text("Apps signed with your Apple Account show up here, whichever app installed them. Apps you get from Browse are kept signed by Union.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
            .strokeBorder(Color.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
    }
}

private struct UnionHomeScreenAppRow: View {
    let app: UnionHomeScreenApp
    let icon: UIImage?
    @ObservedObject private var jit = UnionJIT.shared

    private var expiryText: String {
        guard let days = app.daysLeft else { return app.version }
        let expiry = days == 0 ? "Expired" : days == 1 ? "Expires in 1 day" : "Expires in \(days) days"
        return app.version.isEmpty ? expiry : "\(app.version) • \(expiry)"
    }

    private var expiryColor: Color {
        guard let days = app.daysLeft else { return .secondary }
        return days <= 1 ? .red : days <= 2 ? .orange : .secondary
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let icon { Image(uiImage: icon).resizable() } else { Image("DefaultIcon").resizable() }
            }
            .scaledToFill()
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.system(size: 16, weight: .bold)).lineLimit(1)
                Text(app.originalBundleID).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1)
                Text(expiryText).font(.system(size: 12, weight: .medium)).foregroundColor(expiryColor).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                UnionWorkspace.open(bundleID: app.bundleID)
            } label: {
                Text("Open")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 18)
                    .frame(minWidth: 76, minHeight: 32)
                    .background(Capsule().fill(Color(.tertiarySystemFill)))
            }
            .buttonStyle(BasicButtonStyle())
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color("AppBannerBG")))
        .contextMenu {
            Button { UnionWorkspace.open(bundleID: app.bundleID) } label: { Label("Open", systemImage: "arrow.up.forward.app") }
            Button { jit.enable(bundleID: app.bundleID, name: app.name) } label: { Label("Open with JIT", systemImage: "bolt.fill") }
            Button {
                Task {
                    do { try await UnionHomeScreen.shared.refresh(app) }
                    catch { UnionHomeScreen.shared.lastError = "\(app.name): \(error.localizedDescription)" }
                }
            } label: { Label("Refresh", systemImage: "arrow.clockwise") }
            Button { UIPasteboard.general.string = app.bundleID } label: { Label("Copy Bundle ID", systemImage: "doc.on.doc") }
            Button(role: .destructive) { UnionHomeScreen.shared.remove(app) } label: { Label("Stop Refreshing", systemImage: "xmark.circle") }
        }
    }
}

/// An app Union didn't sign: open it, or start it with JIT if it's a development app.
private struct UnionOtherAppRow: View {
    let app: UnionInstalledApp
    @ObservedObject private var jit = UnionJIT.shared

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let icon = UnionWorkspace.icon(bundleID: app.bundleID) { Image(uiImage: icon).resizable() }
                else { Image("DefaultIcon").resizable() }
            }
            .scaledToFill()
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.system(size: 16, weight: .bold)).lineLimit(1)
                Text(app.bundleID).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1)
                Text(app.debuggable ? "Development app · JIT available" : "Installed")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(app.debuggable ? .green : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                UnionWorkspace.open(bundleID: app.bundleID)
            } label: {
                Text("Open")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 18)
                    .frame(minWidth: 76, minHeight: 32)
                    .background(Capsule().fill(Color(.tertiarySystemFill)))
            }
            .buttonStyle(BasicButtonStyle())
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color("AppBannerBG")))
        .contextMenu {
            Button { UnionWorkspace.open(bundleID: app.bundleID) } label: { Label("Open", systemImage: "arrow.up.forward.app") }
            if app.debuggable {
                Button { jit.enable(bundleID: app.bundleID, name: app.name) } label: { Label("Open with JIT", systemImage: "bolt.fill") }
            }
            Button { UIPasteboard.general.string = app.bundleID } label: { Label("Copy Bundle ID", systemImage: "doc.on.doc") }
        }
    }
}
