//
//  UnionPackageManager.swift
//  LiveContainer / Union
//
//  A small userspace apt/dpkg-style package layer. It does NOT touch the real
//  system and grants no privileges. It can:
//    - talk to Debian-style repos (fetch + parse a Packages index),
//    - resolve a package's library dependencies,
//    - download .deb files and extract their .dylibs,
//    - bundle the runtime libraries a .deb app links (e.g. libzstd.1.dylib)
//      into that app's own Frameworks/ folder on install, so dyld can resolve
//      them and the binary actually loads inside the guest.
//
//  Everything lands inside Union's own sandbox; Union signs the bundled dylibs
//  when it signs the app. This does not make root-only apps (Sileo, Filza) work
//  and does nothing system-wide.
//

import Foundation
import SwiftUI
import CryptoKit

// MARK: - Models

struct UnionRepo: Codable, Identifiable, Hashable {
    var name: String
    /// Repo root, used to resolve a package's "Filename:" (pool/...) path.
    var rootBase: String
    /// Directory that holds the Packages index (Packages.xz / .gz / plain).
    var packagesDir: String
    var id: String { packagesDir }
}

struct UnionPackage: Identifiable, Hashable {
    var name: String
    var version: String
    var architecture: String
    var filename: String        // pool path, relative to the repo root
    var depends: [String]
    var summary: String
    var section: String
    var rootBase: String        // repo root, to resolve `filename`
    var id: String { name + "@" + version + "@" + rootBase }

    var debURL: URL? {
        var base = rootBase
        if base.hasSuffix("/") { base.removeLast() }
        var file = filename
        if file.hasPrefix("/") { file.removeFirst() }
        return URL(string: base + "/" + file)
    }
}

// MARK: - Repo store (persisted, app-group)

final class UnionRepoStore: ObservableObject {
    static let shared = UnionRepoStore()
    @Published var repos: [UnionRepo]

    private static let key = "UnionRepos"

    // Default: Procursus, arm64 rootful ("iphoneos-arm"), which matches the
    // arch of classic iphoneos-arm .debs like Sileo. This is where libzstd etc.
    // come from.
    static let defaultRepos: [UnionRepo] = [
        UnionRepo(name: "Procursus",
                  rootBase: "https://apt.procurs.us",
                  packagesDir: "https://apt.procurs.us/dists/iphoneos-arm64/1700/main/binary-iphoneos-arm/")
    ]

    init() { repos = UnionRepoStore.load() }

    static func load() -> [UnionRepo] {
        if let data = LCUtils.appGroupUserDefault.data(forKey: key),
           let r = try? JSONDecoder().decode([UnionRepo].self, from: data), !r.isEmpty {
            return r
        }
        return defaultRepos
    }

    func persist() {
        if let data = try? JSONEncoder().encode(repos) {
            LCUtils.appGroupUserDefault.set(data, forKey: UnionRepoStore.key)
        }
    }

    func add(_ r: UnionRepo) {
        repos.removeAll { $0.id == r.id }
        repos.append(r)
        persist()
    }

    func remove(_ r: UnionRepo) {
        repos.removeAll { $0.id == r.id }
        persist()
    }

    func resetToDefault() {
        repos = UnionRepoStore.defaultRepos
        persist()
    }
}

// MARK: - Engine

enum UnionPackageManager {

    /// packagesDir -> parsed packages (in-memory cache for this launch).
    private static var indexCache: [String: [UnionPackage]] = [:]

    // MARK: networking

    private static func fetchBytes(_ url: URL) async -> [UInt8]? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue("Union", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 { return nil }
            return [UInt8](data)
        } catch {
            return nil
        }
    }

    // MARK: index

    static func loadIndex(_ repo: UnionRepo, force: Bool = false) async -> [UnionPackage] {
        if !force, let cached = indexCache[repo.packagesDir] { return cached }
        var dir = repo.packagesDir
        if !dir.hasSuffix("/") { dir += "/" }
        for (suffix, comp) in [("Packages.xz", "xz"), ("Packages.gz", "gzip"), ("Packages", "")] {
            guard let url = URL(string: dir + suffix) else { continue }
            guard let bytes = await fetchBytes(url) else { continue }
            let decoded: [UInt8]?
            if comp.isEmpty { decoded = bytes }
            else { decoded = UnionDebInspector.decompress(bytes, comp) }
            guard let raw = decoded, let text = String(bytes: raw, encoding: .utf8) else { continue }
            let pkgs = parsePackages(text, repo: repo)
            if !pkgs.isEmpty {
                indexCache[repo.packagesDir] = pkgs
                return pkgs
            }
        }
        return []
    }

    static func loadAll(_ repos: [UnionRepo]) async -> [UnionPackage] {
        var all: [UnionPackage] = []
        for repo in repos {
            all.append(contentsOf: await loadIndex(repo))
        }
        return all
    }

    // MARK: parsing

    static func parsePackages(_ text: String, repo: UnionRepo) -> [UnionPackage] {
        var result: [UnionPackage] = []
        // Paragraphs separated by a blank line. Continuation lines start with a space/tab.
        for block in text.components(separatedBy: "\n\n") {
            var fields: [String: String] = [:]
            var lastKey: String? = nil
            for line in block.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.isEmpty { continue }
                if (line.first == " " || line.first == "\t"), let k = lastKey {
                    fields[k, default: ""] += "\n" + line.trimmingCharacters(in: .whitespaces)
                    continue
                }
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                fields[key] = val
                lastKey = key
            }
            guard let name = fields["Package"], !name.isEmpty,
                  let filename = fields["Filename"], !filename.isEmpty else { continue }
            let pkg = UnionPackage(
                name: name,
                version: fields["Version"] ?? "?",
                architecture: fields["Architecture"] ?? "?",
                filename: filename,
                depends: parseDepends(fields["Depends"] ?? ""),
                summary: (fields["Description"] ?? "").components(separatedBy: "\n").first ?? "",
                section: fields["Section"] ?? "",
                rootBase: repo.rootBase)
            result.append(pkg)
        }
        return result
    }

    /// Turn a Depends string into bare package names (first alternative, no
    /// version constraint, no arch qualifier).
    static func parseDepends(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        var out: [String] = []
        for term in raw.components(separatedBy: ",") {
            let firstAlt = term.components(separatedBy: "|").first ?? term
            var name = firstAlt
            if let paren = name.firstIndex(of: "(") { name = String(name[name.startIndex..<paren]) }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let colon = name.firstIndex(of: ":") { name = String(name[name.startIndex..<colon]) }
            name = name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty || name == "firmware" { continue }
            out.append(name)
        }
        return out
    }

    /// Read a .deb's control and return its dependency package names.
    static func dependsNames(fromDeb url: URL) -> [String] {
        guard let info = try? UnionDebInspector.inspect(url: url) else { return [] }
        return parseDepends(info.control["Depends"] ?? "")
    }

    // MARK: dependency resolution

    /// Walk the dependency graph from `seedNames` and return the *library*
    /// packages (name starts with "lib") found in the index. Those are the ones
    /// that ship .dylibs an app links against.
    static func resolveLibraryPackages(_ seedNames: [String], index: [UnionPackage], limit: Int = 60) -> [UnionPackage] {
        // newest-wins map by name
        var byName: [String: UnionPackage] = [:]
        for p in index {
            if let existing = byName[p.name], existing.version >= p.version { continue }
            byName[p.name] = p
        }
        var visited = Set<String>()
        var queue = seedNames
        var result: [UnionPackage] = []
        while let name = queue.first, result.count < limit {
            queue.removeFirst()
            if visited.contains(name) { continue }
            visited.insert(name)
            guard let pkg = byName[name] else { continue }
            if name.hasPrefix("lib") { result.append(pkg) }
            for dep in pkg.depends where !visited.contains(dep) { queue.append(dep) }
        }
        return result
    }

    // MARK: downloads

    static func downloadDeb(_ pkg: UnionPackage) async -> URL? {
        guard let url = pkg.debURL, let bytes = await fetchBytes(url) else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("union-pkg-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(pkg.name).deb")
        do { try Data(bytes).write(to: dest); return dest }
        catch { return nil }
    }

    // MARK: library manifest (pre-extracted plain dylibs we host)

    // iOS has no zstd, and modern Procursus .debs are zstd-compressed, so we
    // can't unpack library .debs on-device. Instead we host the plain, already-
    // extracted runtime dylibs (libzstd, liblzma, libiosexec, …) and a manifest
    // mapping each library's @rpath basename to its URL. The bundler downloads
    // those ready Mach-O files straight into a guest app's Frameworks/.

    struct LibManifest: Decodable {
        struct Entry: Decodable { let url: String; let sha256: String?; let size: Int? }
        let version: Int
        let libraries: [String: Entry]
    }

    static let defaultManifestURL = "https://litnis.xyz/union-libs/manifest.json"
    private static var manifestCache: LibManifest? = nil

    static func loadManifest() async -> LibManifest? {
        if let m = manifestCache { return m }
        let urlStr = LCUtils.appGroupUserDefault.string(forKey: "UnionLibManifestURL") ?? defaultManifestURL
        guard let url = URL(string: urlStr), let bytes = await fetchBytes(url),
              let m = try? JSONDecoder().decode(LibManifest.self, from: Data(bytes)) else { return nil }
        manifestCache = m
        return m
    }

    private static func sha256Hex(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: Data(bytes)).map { String(format: "%02x", Int($0)) }.joined()
    }

    // MARK: the bundler

    /// Find the app bundle inside a Payload/ dir.
    private static func appBundle(inPayload payload: URL) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? []
        return items.first { $0.pathExtension.lowercased() == "app" }
    }

    /// Basenames of the non-system dylibs a Mach-O links. Apple frameworks, the
    /// libSystem/objc core, and the Swift runtime all live in the on-device dyld
    /// shared cache and resolve on their own, so we skip them.
    private static func nonSystemDylibBasenames(_ machoBytes: [UInt8]) -> [String] {
        let macho = UnionMachO.parse(machoBytes)
        var out: [String] = []
        for dylib in macho.dylibs {
            if dylib.hasPrefix("/System/") { continue }
            if dylib.hasPrefix("/usr/lib/system/") { continue }
            if dylib == "/usr/lib/libSystem.B.dylib" || dylib == "/usr/lib/libobjc.A.dylib" { continue }
            if dylib.hasPrefix("/usr/lib/swift/") { continue }   // Swift runtime, in OS cache
            if dylib.hasPrefix("@rpath/libswift") { continue }   // Swift runtime, in OS cache
            out.append((dylib as NSString).lastPathComponent)
        }
        return out
    }

    /// Download the runtime libraries a guest app links (and their transitive
    /// library deps) from the hosted manifest and drop them into the app's
    /// Frameworks/ folder so dyld can resolve them. Best-effort; never throws.
    /// `payload` is a Payload/ directory containing the extracted .app.
    @discardableResult
    static func bundleLibraries(intoPayload payload: URL, log: ((String) -> Void)? = nil) async -> [String] {
        guard let app = appBundle(inPayload: payload),
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")),
              let exec = info["CFBundleExecutable"] as? String,
              let binData = try? Data(contentsOf: app.appendingPathComponent(exec)) else { return [] }
        guard let manifest = await loadManifest() else {
            log?("Library manifest unavailable (offline?). Skipping.")
            return []
        }
        let fm = FileManager.default
        let frameworks = app.appendingPathComponent("Frameworks", isDirectory: true)
        try? fm.createDirectory(at: frameworks, withIntermediateDirectories: true)

        var present = Set<String>()
        for item in (try? fm.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)) ?? [] {
            present.insert(item.lastPathComponent)
        }

        var bundled: [String] = []
        var work = nonSystemDylibBasenames([UInt8](binData))
        var processed = Set<String>()
        while let base = work.first {
            work.removeFirst()
            if processed.contains(base) { continue }
            processed.insert(base)
            if present.contains(base) { continue }
            guard let entry = manifest.libraries[base], let url = URL(string: entry.url) else { continue }
            guard let bytes = await fetchBytes(url) else { log?("Couldn't download \(base)."); continue }
            if let want = entry.sha256, sha256Hex(bytes) != want {
                log?("Checksum mismatch for \(base); skipping.")
                continue
            }
            let dest = frameworks.appendingPathComponent(base)
            do {
                try Data(bytes).write(to: dest)
                present.insert(base)
                bundled.append(base)
                log?("Bundled \(base).")
                // A bundled lib may itself need other hosted libs.
                for dep in nonSystemDylibBasenames(bytes) where !processed.contains(dep) { work.append(dep) }
            } catch {
                log?("Couldn't write \(base): \(error.localizedDescription)")
            }
        }
        return bundled
    }

    /// Like bundleLibraries(intoPayload:), but for a guest-tweak folder under
    /// LCPath.tweakPath. Reads the tweak's own Mach-O binaries, downloads the
    /// runtime libraries they link (and transitive deps) from the hosted manifest,
    /// and drops each into the SAME folder — where TweakLoader's @loader_path rpath
    /// resolves @rpath/-linked deps. Best-effort; never throws. Returns what was
    /// bundled. Deps that aren't in the manifest (or are linked by absolute path)
    /// still won't resolve — the caller keeps a note for those.
    @discardableResult
    static func bundleLibraries(intoTweakFolder folder: URL, log: ((String) -> Void)? = nil) async -> [String] {
        let fm = FileManager.default
        guard let manifest = await loadManifest() else {
            log?("Library manifest unavailable (offline?). Skipping dependency fetch.")
            return []
        }

        // Everything already in the folder counts as present (the tweak's own
        // dylibs/frameworks), and each Mach-O there seeds the dependency search.
        var present = Set<String>()
        var seeds: [String] = []
        if let en = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let u as URL in en {
                let isFile = (try? u.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                if !isFile { continue }
                present.insert(u.lastPathComponent)
                let ext = u.pathExtension.lowercased()
                let inFramework = u.deletingLastPathComponent().pathExtension.lowercased() == "framework"
                if ext == "dylib" || (ext.isEmpty && inFramework) {
                    if let data = try? Data(contentsOf: u) {
                        seeds.append(contentsOf: nonSystemDylibBasenames([UInt8](data)))
                    }
                }
            }
        }

        var bundled: [String] = []
        var work = seeds
        var processed = Set<String>()
        while let base = work.first {
            work.removeFirst()
            if processed.contains(base) { continue }
            processed.insert(base)
            if present.contains(base) { continue }
            guard let entry = manifest.libraries[base], let url = URL(string: entry.url) else { continue }
            guard let bytes = await fetchBytes(url) else { log?("Couldn't download \(base)."); continue }
            if let want = entry.sha256, sha256Hex(bytes) != want {
                log?("Checksum mismatch for \(base); skipping.")
                continue
            }
            let dest = folder.appendingPathComponent(base)
            do {
                try Data(bytes).write(to: dest)
                // Give the fetched lib the same rpath so its own @rpath deps resolve.
                LCParseMachO((dest.path as NSString).utf8String, false) { p, h, _, _, _ in LCPatchAddRPath(p, h) }
                present.insert(base)
                bundled.append(base)
                log?("Bundled \(base).")
                for dep in nonSystemDylibBasenames(bytes) where !processed.contains(dep) { work.append(dep) }
            } catch {
                log?("Couldn't write \(base): \(error.localizedDescription)")
            }
        }
        return bundled
    }
}
