//
//  UnionDebInspector.swift
//  LiveContainerSwiftUI
//
//  Static inspector + safe userspace extractor for Debian (.deb) packages.
//
//  What it DOES (all within Union's sandbox, no privilege):
//    - Parses the `ar` container and the control/data tar members.
//    - Reads DEBIAN/control metadata (name, version, arch, deps, description).
//    - LISTS maintainer scripts (preinst/postinst/prerm/postrm) WITHOUT running
//      any of them.
//    - Detects dependencies on jailbreak injection frameworks (ElleKit,
//      Substrate, Substitute, libhooker, PreferenceLoader, Cephei, …).
//    - Lists the payload and the filesystem locations the package targets.
//    - Gives an honest verdict on what, if anything, can run inside Union.
//    - Optionally extracts the USERSPACE payload into Union-managed storage
//      (the app's own Documents) — never to system paths.
//
//  What it does NOT do (and cannot, from a sandboxed app):
//    - Execute maintainer scripts.
//    - Install tweaks system-wide or inject into other processes.
//    - Grant or forge entitlements. A tweak that needs a jailbreak still needs
//      a jailbreak; this only tells you that, truthfully.
//
//  Decompression: gzip (the usual dpkg default) is supported via Apple's
//  Compression framework. xz / zstd members are detected and reported but not
//  decompressed in this version.
//

import SwiftUI
import Foundation
import UIKit
import Compression
import UniformTypeIdentifiers

struct UnionDebInfo {
    var control: [String: String] = [:]
    var scripts: [(name: String, size: Int)] = []     // listed, never executed
    var payloadPaths: [String] = []
    var targetDirs: [String] = []
    var jailbreakDeps: [String] = []
    var controlCompression: String = "?"
    var dataCompression: String = "?"
    var dataDecoded: Bool = false
    var verdict: String = ""
    var verdictStatus: UnionCapabilityStatus = .info
    var appBundleName: String? = nil   // e.g. "Sileo.app" if the deb packages an app

    var name: String { control["Package"] ?? "(unknown)" }
    var version: String { control["Version"] ?? "?" }
    var architecture: String { control["Architecture"] ?? "?" }
}

enum UnionDebError: LocalizedError {
    case notAnArchive
    case truncated
    case noControl
    var errorDescription: String? {
        switch self {
        case .notAnArchive: return "Not a Debian package (missing \"!<arch>\" header)."
        case .truncated: return "The file ended unexpectedly while parsing."
        case .noControl: return "No readable control.tar member found."
        }
    }
}

enum UnionDebInspector {

    // Known jailbreak / injection-framework tokens (lowercased).
    static let jailbreakTokens: [String] = [
        "mobilesubstrate", "cydiasubstrate", "com.ex.substitute", "substitute",
        "ellekit", "libhooker", "org.coolstar.libhooker", "preferenceloader",
        "cephei", "rocketbootstrap", "substrate", "/library/mobilesubstrate",
        "com.opa334.libroot", "roothide", "libsubstrate",
    ]

    // MARK: ar container

    private struct ArMember { let name: String; let data: [UInt8] }

    private static func parseAr(_ bytes: [UInt8]) throws -> [ArMember] {
        let magic = Array("!<arch>\n".utf8)
        guard bytes.count > magic.count, Array(bytes[0..<magic.count]) == magic else {
            throw UnionDebError.notAnArchive
        }
        var idx = magic.count
        var members: [ArMember] = []
        while idx + 60 <= bytes.count {
            let header = bytes[idx..<idx+60]
            let hb = Array(header)
            func field(_ lo: Int, _ hi: Int) -> String {
                String(bytes: hb[lo..<hi], encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
            }
            let name = field(0, 16)
            let sizeStr = field(48, 58)
            guard let size = Int(sizeStr) else { break }
            let start = idx + 60
            guard start + size <= bytes.count else { throw UnionDebError.truncated }
            members.append(ArMember(name: name, data: Array(bytes[start..<start+size])))
            idx = start + size
            if size % 2 == 1 { idx += 1 } // 2-byte alignment
        }
        return members
    }

    // MARK: gzip / deflate

    static func decompress(_ bytes: [UInt8], _ compression: String) -> [UInt8]? {
        switch compression {
        case "gzip": return gunzip(bytes)
        case "xz":   return streamDecode(bytes, COMPRESSION_LZMA)
        // iOS's Compression framework can't do raw "LZMA alone" (.lzma) or zstd,
        // so these go through Union Engine's pure-Rust decoders (lzma-rs / ruzstd).
        case "lzma": return engineDecompress(bytes, "lzma")
        case "zstd": return engineDecompress(bytes, "zstd")
        // iOS has no bzip2 decoder either, so old-style .deb (data.tar.bz2) also
        // goes through the engine (bzip2-rs, pure Rust).
        case "bzip2": return engineDecompress(bytes, "bzip2")
        case "none": return bytes   // uncompressed data.tar
        default:     return nil
        }
    }

    /// Decompress through Union Engine (libUnionEngine's ue_decompress). Used for
    /// formats iOS can't handle natively: raw .lzma and zstd.
    private typealias UEDecompressFn = @convention(c)
        (UnsafePointer<CChar>, UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<UInt8>?
    private typealias UEFreeBufFn = @convention(c) (UnsafeMutablePointer<UInt8>?, Int) -> Void

    static func engineDecompress(_ bytes: [UInt8], _ format: String) -> [UInt8]? {
        guard let fn = UnionLibrary.symbol(UnionLibrary.engine, "ue_decompress", as: UEDecompressFn.self) else { return nil }
        var outLen = 0
        let ptr: UnsafeMutablePointer<UInt8>? = bytes.withUnsafeBufferPointer { buf in
            format.withCString { fmt in fn(fmt, buf.baseAddress, buf.count, &outLen) }
        }
        guard let ptr else { return nil }
        let result = Array(UnsafeBufferPointer(start: ptr, count: outLen))
        UnionLibrary.symbol(UnionLibrary.engine, "ue_free_buffer", as: UEFreeBufFn.self)?(ptr, outLen)
        return result
    }

    private static func gunzip(_ bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flg = bytes[3]
        var idx = 10
        if flg & 0x04 != 0 { // FEXTRA
            guard idx + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[idx]) | (Int(bytes[idx+1]) << 8)
            idx += 2 + xlen
        }
        if flg & 0x08 != 0 { while idx < bytes.count && bytes[idx] != 0 { idx += 1 }; idx += 1 } // FNAME
        if flg & 0x10 != 0 { while idx < bytes.count && bytes[idx] != 0 { idx += 1 }; idx += 1 } // FCOMMENT
        if flg & 0x02 != 0 { idx += 2 } // FHCRC
        guard idx < bytes.count - 8 else { return nil }
        return streamDecode(Array(bytes[idx..<(bytes.count - 8)]), COMPRESSION_ZLIB)
    }

    private static func streamDecode(_ input: [UInt8], _ algorithm: compression_algorithm) -> [UInt8]? {
        guard !input.isEmpty else { return nil }
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(streamPtr) }
        let bufSize = 1 << 16
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { dst.deallocate() }
        var output = [UInt8]()
        return input.withUnsafeBufferPointer { src -> [UInt8]? in
            streamPtr.pointee.src_ptr = src.baseAddress!
            streamPtr.pointee.src_size = input.count
            var status = COMPRESSION_STATUS_OK
            repeat {
                streamPtr.pointee.dst_ptr = dst
                streamPtr.pointee.dst_size = bufSize
                status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                switch status {
                case COMPRESSION_STATUS_OK, COMPRESSION_STATUS_END:
                    output.append(contentsOf: UnsafeBufferPointer(start: dst, count: bufSize - streamPtr.pointee.dst_size))
                default:
                    return nil
                }
            } while status == COMPRESSION_STATUS_OK
            return output
        }
    }

    // MARK: tar

    struct TarEntry { let name: String; let size: Int; let isFile: Bool; let offset: Int }

    private static func parseTar(_ bytes: [UInt8]) -> [TarEntry] {
        var entries: [TarEntry] = []
        var idx = 0
        var pendingLongName: String? = nil
        while idx + 512 <= bytes.count {
            let block = Array(bytes[idx..<idx+512])
            if block.allSatisfy({ $0 == 0 }) { break } // end of archive
            func str(_ lo: Int, _ len: Int) -> String {
                let slice = block[lo..<min(lo+len, 512)]
                let trimmed = slice.prefix { $0 != 0 }
                return String(bytes: trimmed, encoding: .utf8) ?? ""
            }
            let sizeOctal = str(124, 12).trimmingCharacters(in: .whitespaces)
            let size = Int(sizeOctal, radix: 8) ?? 0
            let typeflag = block[156]
            let dataStart = idx + 512
            let blocks = (size + 511) / 512

            // GNU long name (./@LongLink, typeflag 'L'): the data is the real
            // name of the NEXT entry. Needed or long nib paths get truncated.
            if typeflag == 0x4C {
                let end = min(dataStart + size, bytes.count)
                if dataStart < end {
                    let raw = bytes[dataStart..<end].prefix { $0 != 0 }
                    pendingLongName = String(bytes: raw, encoding: .utf8)
                }
                idx = dataStart + blocks * 512
                continue
            }

            // PAX extended header ('x'): "<len> path=<name>\n" records that
            // describe the NEXT entry. A global one ('g') names nothing.
            if typeflag == 0x78 || typeflag == 0x67 {
                let end = min(dataStart + size, bytes.count)
                if typeflag == 0x78, dataStart < end,
                   let records = String(bytes: bytes[dataStart..<end], encoding: .utf8) {
                    for record in records.split(separator: "\n") {
                        if let r = record.range(of: " path=") { pendingLongName = String(record[r.upperBound...]) }
                    }
                }
                idx = dataStart + blocks * 512
                continue
            }

            // POSIX ustar ("ustar\0") keeps the folder in a separate "prefix"
            // field. Perl's Archive::Tar, which many iOS .deb tools use, puts
            // EVERY folder there, so reading only the name field loses the path.
            // (GNU tar's "ustar " uses those bytes for something else.)
            var headerName = str(0, 100)
            if Array(block[257..<263]) == Array("ustar\0".utf8) {
                let prefix = str(345, 155)
                if !prefix.isEmpty { headerName = prefix + "/" + headerName }
            }
            let name = pendingLongName ?? headerName
            pendingLongName = nil
            let isFile = (typeflag == 0x30 || typeflag == 0) // '0' or NUL = regular file
            if !name.isEmpty {
                entries.append(TarEntry(name: name, size: size, isFile: isFile, offset: dataStart))
            }
            idx = dataStart + blocks * 512
        }
        return entries
    }

    private static func compressionLabel(_ memberName: String) -> String {
        let n = memberName.lowercased()
        if n.hasSuffix(".tar.gz") || n.hasSuffix(".tgz") { return "gzip" }
        if n.hasSuffix(".tar.xz") { return "xz" }
        if n.hasSuffix(".tar.zst") { return "zstd" }
        if n.hasSuffix(".tar.lzma") { return "lzma" }
        if n.hasSuffix(".tar.bz2") { return "bzip2" }
        if n.hasSuffix(".tar") { return "none" }
        return "?"
    }

    // MARK: control parsing

    private static func parseControl(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        var lastKey: String?
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.first == " " || line.first == "\t" {
                if let k = lastKey { out[k, default: ""] += "\n" + line.trimmingCharacters(in: .whitespaces) }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { out[key] = value; lastKey = key }
        }
        return out
    }

    // MARK: public entry

    static func inspect(url: URL) throws -> UnionDebInfo {
        let data = try Data(contentsOf: url)
        let bytes = [UInt8](data)
        let members = try parseAr(bytes)

        var info = UnionDebInfo()

        // control member
        guard let control = members.first(where: { $0.name.hasPrefix("control.tar") }) else {
            throw UnionDebError.noControl
        }
        info.controlCompression = compressionLabel(control.name)
        if let tar = decompress(control.data, info.controlCompression) {
            let entries = parseTar(tar)
            for e in entries {
                let base = (e.name as NSString).lastPathComponent
                if base == "control", e.isFile {
                    let slice = Array(tar[e.offset..<min(e.offset + e.size, tar.count)])
                    info.control = parseControl(String(bytes: slice, encoding: .utf8) ?? "")
                }
                if ["preinst", "postinst", "prerm", "postrm", "extrainst_"].contains(base), e.isFile {
                    info.scripts.append((name: base, size: e.size))
                }
            }
        }

        // data member
        if let dataMember = members.first(where: { $0.name.hasPrefix("data.tar") }) {
            info.dataCompression = compressionLabel(dataMember.name)
            if let tar = decompress(dataMember.data, info.dataCompression) {
                info.dataDecoded = true
                let entries = parseTar(tar)
                info.payloadPaths = entries.map { normalizePath($0.name) }.filter { !$0.isEmpty }
            }
        }

        // target dirs (first two path components of each payload path)
        var dirs = Set<String>()
        for p in info.payloadPaths {
            let comps = p.split(separator: "/").map(String.init)
            if comps.count >= 2 { dirs.insert("/" + comps[0...1].joined(separator: "/")) }
            else if comps.count == 1 { dirs.insert("/" + comps[0]) }
        }
        info.targetDirs = dirs.sorted()

        // jailbreak dependency detection
        let haystack = ((info.control["Depends"] ?? "") + " "
                        + (info.control["Pre-Depends"] ?? "") + " "
                        + info.payloadPaths.joined(separator: " ")).lowercased()
        info.jailbreakDeps = jailbreakTokens.filter { haystack.contains($0) }
            .map { $0 }.reduce(into: [String]()) { acc, t in if !acc.contains(t) { acc.append(t) } }

        // Detect a packaged app bundle (e.g. /Applications/Sileo.app) so we can
        // offer to install it in Union.
        if let appPath = info.payloadPaths.first(where: { $0.contains("/Applications/") && $0.contains(".app/") }),
           let r = appPath.range(of: ".app/") {
            let upToApp = String(appPath[..<r.lowerBound]) + ".app"   // ".../X.app"
            info.appBundleName = (upToApp as NSString).lastPathComponent  // "X.app"
        }

        computeVerdict(&info)
        return info
    }

    /// Extract the packaged .app from a .deb straight into a Payload/ directory
    /// that Union's normal installer can sign and install (no zip round-trip).
    /// Returns the Payload directory. Userspace only.
    static func extractAppPayload(fromDeb url: URL) throws -> URL {
        let data = try Data(contentsOf: url)
        let members = try parseAr([UInt8](data))
        guard let dataMember = members.first(where: { $0.name.hasPrefix("data.tar") }),
              let tar = decompress(dataMember.data, compressionLabel(dataMember.name)) else {
            throw UnionDebError.noControl
        }
        let entries = parseTar(tar)
        // find the ".../Applications/X.app/" prefix
        guard let anyAppPath = entries.map({ normalizePath($0.name) }).first(where: { $0.contains("/Applications/") && $0.contains(".app/") }),
              let r = anyAppPath.range(of: ".app/") else {
            throw NSError(domain: "Union", code: 10, userInfo: [NSLocalizedDescriptionKey: "This package contains no app bundle to install."])
        }
        let appDirPrefix = String(anyAppPath[..<r.upperBound])        // "/.../Applications/X.app/"
        let appName = (String(appDirPrefix.dropLast()) as NSString).lastPathComponent  // "X.app"

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("debinstall-\(UUID().uuidString)")
        let payload = work.appendingPathComponent("Payload", isDirectory: true)
        let appRoot = payload.appendingPathComponent(appName, isDirectory: true)
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: appRoot, withIntermediateDirectories: true)

        var written = 0
        var firstWriteError: String? = nil
        for e in entries where e.isFile {
            let p = normalizePath(e.name)
            guard let rr = p.range(of: appDirPrefix) else { continue }
            let rel = String(p[rr.upperBound...])
            // zip-slip guard WITHOUT standardizedFileURL: on iOS it rewrites
            // /private<->/var, so the old hasPrefix check failed for every file
            // and nothing was extracted. A plain rel-path check is enough.
            if rel.isEmpty || rel.hasPrefix("/") || rel.components(separatedBy: "/").contains("..") { continue }
            let dest = appRoot.appendingPathComponent(rel)
            try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let slice = Data(tar[e.offset..<min(e.offset + e.size, tar.count)])
            do { try slice.write(to: dest); written += 1 }
            catch { if firstWriteError == nil { firstWriteError = (error as NSError).localizedDescription } }
        }

        // Sanity check: the bundle must have a readable Info.plist naming an
        // executable that actually got extracted. Otherwise we'd install a broken
        // "Unknown.app" with a (null) binary.
        let infoURL = appRoot.appendingPathComponent("Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL) else {
            let detail = "wrote \(written) files" + (firstWriteError.map { "; first error: \($0)" } ?? "")
            try? fm.removeItem(at: work)
            throw NSError(domain: "Union", code: 12, userInfo: [NSLocalizedDescriptionKey: "Couldn't read Info.plist from the extracted app bundle (\(detail))."])
        }
        guard let exec = info["CFBundleExecutable"] as? String, !exec.isEmpty,
              fm.fileExists(atPath: appRoot.appendingPathComponent(exec).path) else {
            try? fm.removeItem(at: work)
            throw NSError(domain: "Union", code: 13, userInfo: [NSLocalizedDescriptionKey: "The extracted app bundle is missing its executable."])
        }

        return payload
    }

    /// Extract every regular file in a .deb's data.tar as [normalizedPath: Data].
    /// Used by the package manager to pull .dylib dependencies out of library .debs.
    static func extractDataFiles(fromDeb url: URL) throws -> [String: Data] {
        let data = try Data(contentsOf: url)
        let members = try parseAr([UInt8](data))
        guard let dataMember = members.first(where: { $0.name.hasPrefix("data.tar") }),
              let tar = decompress(dataMember.data, compressionLabel(dataMember.name)) else {
            throw NSError(domain: "Union", code: 20, userInfo: [NSLocalizedDescriptionKey: "Couldn't decompress the package data."])
        }
        var out: [String: Data] = [:]
        for e in parseTar(tar) where e.isFile {
            let p = normalizePath(e.name)
            if p.isEmpty { continue }
            out[p] = Data(tar[e.offset..<min(e.offset + e.size, tar.count)])
        }
        return out
    }

    private static func normalizePath(_ raw: String) -> String {
        var p = raw
        if p.hasPrefix("./") { p.removeFirst(2) }
        if p.hasPrefix("/") { p.removeFirst() }
        return "/" + p
    }

    private static func computeVerdict(_ info: inout UnionDebInfo) {
        if !info.jailbreakDeps.isEmpty {
            info.verdictStatus = .restricted
            info.verdict = "Depends on a jailbreak injection framework (\(info.jailbreakDeps.joined(separator: ", "))). "
                + "Its hooks need system-wide injection, which requires a jailbreak Union can't provide. "
                + "Union only injects into apps running inside it, so the tweak would not affect system apps."
            return
        }
        let paths = info.payloadPaths
        let hasDylibTweak = paths.contains { $0.lowercased().contains("/library/mobilesubstrate/dynamiclibraries") }
        let hasApp = paths.contains { $0.contains("/Applications/") && $0.contains(".app/") }
        let hasBin = paths.contains { $0.hasPrefix("/usr/bin") || $0.hasPrefix("/usr/sbin") || $0.hasPrefix("/bin") }
        let hasLib = paths.contains { ($0.hasPrefix("/usr/lib") || $0.contains(".dylib")) }

        if hasDylibTweak {
            info.verdictStatus = .restricted
            info.verdict = "Contains a MobileSubstrate tweak dylib. Without an injection framework it won't load into system apps. "
                + "It could in principle be loaded only into apps running inside Union (in-sandbox), not system-wide."
        } else if hasApp {
            info.verdictStatus = .info
            info.verdict = "Packages an .app bundle. The app itself may be importable, but any TrollStore/jailbreak entitlements it carries will not be honored by iOS."
        } else if hasBin {
            info.verdictStatus = .info
            info.verdict = "Contains command-line binaries. Union can't spawn other processes, so CLI tools can't be run directly, but the files can be extracted for inspection."
        } else if hasLib {
            info.verdictStatus = .supported
            info.verdict = "Contains userspace libraries. These can be extracted into Union storage and a compatible library may be loadable in-process (the capability your scan confirmed)."
        } else if info.dataDecoded {
            info.verdictStatus = .supported
            info.verdict = "Userspace files only. Extractable into Union-managed storage; nothing here needs a jailbreak."
        } else {
            info.verdictStatus = .info
            info.verdict = "Payload uses \(info.dataCompression) compression, not decoded in this version — metadata shown above is still accurate."
        }
    }

    // MARK: safe userspace extraction (into the app's own Documents only)

    @discardableResult
    static func extractUserspace(url: URL, info: UnionDebInfo) throws -> URL {
        let data = try Data(contentsOf: url)
        let members = try parseAr([UInt8](data))
        guard let dataMember = members.first(where: { $0.name.hasPrefix("data.tar") }),
              let tar = decompress(dataMember.data, compressionLabel(dataMember.name)) else {
            throw UnionDebError.noControl
        }
        let fm = FileManager.default
        let root = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UnionPackages", isDirectory: true)
            .appendingPathComponent(info.name, isDirectory: true)
            .appendingPathComponent("rootfs", isDirectory: true)
        try? fm.removeItem(at: root)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for e in parseTar(tar) where e.isFile {
            let rel = normalizePath(e.name)
            // Hard guarantee we never escape the sandbox root.
            let dest = root.appendingPathComponent(rel)
            guard dest.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path) else { continue }
            try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let slice = Data(tar[e.offset..<min(e.offset + e.size, tar.count)])
            try? slice.write(to: dest)
        }
        return root
    }

    // MARK: report

    static func report(_ i: UnionDebInfo) -> String {
        var s = "Union Package Inspector — .deb\n"
        s += "Name: \(i.name)\nVersion: \(i.version)\nArchitecture: \(i.architecture)\n"
        if let m = i.control["Maintainer"] { s += "Maintainer: \(m)\n" }
        if let d = i.control["Depends"] { s += "Depends: \(d)\n" }
        s += "control/data compression: \(i.controlCompression) / \(i.dataCompression)\n"
        s += "\nVerdict [\(i.verdictStatus.rawValue)]: \(i.verdict)\n"
        if !i.jailbreakDeps.isEmpty { s += "Jailbreak frameworks: \(i.jailbreakDeps.joined(separator: ", "))\n" }
        if !i.scripts.isEmpty {
            s += "\nMaintainer scripts (listed, NOT run):\n"
            s += i.scripts.map { "  \($0.name) (\($0.size) B)" }.joined(separator: "\n") + "\n"
        }
        if !i.targetDirs.isEmpty {
            s += "\nTarget locations:\n" + i.targetDirs.map { "  \($0)" }.joined(separator: "\n") + "\n"
        }
        if !i.payloadPaths.isEmpty {
            s += "\nPayload (\(i.payloadPaths.count) files):\n"
            s += i.payloadPaths.prefix(1000).map { "  \($0)" }.joined(separator: "\n") + "\n"
        }
        return s
    }
}

// MARK: - View

struct UnionDebInspectorView: View {
    var preloadURL: URL? = nil
    var onInstallIPA: ((URL) -> Void)? = nil
    @State private var installing = false
    @State private var picking = false
    @State private var info: UnionDebInfo?
    @State private var ipaInfo: UnionIPAInfo?
    @State private var error: String?
    @State private var sourceURL: URL?
    @State private var extractedPath: String?
    @State private var didPreload = false

    var body: some View {
        List {
            Section {
                Button {
                    picking = true
                } label: {
                    Label("Choose a .deb, .ipa or .tipa", systemImage: "shippingbox")
                }
            } footer: {
                Text("Static inspection only. Maintainer scripts are listed but never run, nothing is installed to the system, and no entitlements are granted. Extraction, if you choose it, goes only into Union's own Documents.")
            }

            if let error {
                Section("Error") { Text(error).foregroundStyle(.orange) }
            }

            if let ipa = ipaInfo {
                Section("Application") {
                    row("Name", ipa.bundleName)
                    row("Bundle ID", ipa.bundleId)
                    row("Version", ipa.version)
                    row("Executable", ipa.executable)
                    row("Minimum iOS", ipa.minOS)
                    if !ipa.archs.isEmpty { row("Architectures", ipa.archs.joined(separator: ", ")) }
                }
                Section("Verdict") {
                    HStack(alignment: .top) {
                        Image(systemName: ipa.verdictStatus.symbol).foregroundStyle(ipa.verdictStatus.color)
                        Text(ipa.verdict).font(.callout)
                    }
                }
                if !ipa.notableEntitlements.isEmpty {
                    Section("Privileged entitlements (not honored after re-sign)") {
                        ForEach(ipa.notableEntitlements, id: \.self) {
                            Text($0).font(.system(size: 12).monospaced()).foregroundStyle(.orange)
                        }
                    }
                }
                if !ipa.entitlements.isEmpty {
                    Section("All entitlements (\(ipa.entitlements.count))") {
                        ForEach(ipa.entitlements, id: \.self) {
                            Text($0).font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
                if !ipa.jailbreakDeps.isEmpty {
                    Section("Jailbreak dependencies") {
                        ForEach(ipa.jailbreakDeps, id: \.self) { Text($0).foregroundStyle(.orange) }
                    }
                }
                if !ipa.embedded.isEmpty {
                    Section("Embedded helpers (\(ipa.embedded.count))") {
                        ForEach(ipa.embedded.prefix(60), id: \.self) {
                            Text($0).font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
                if !ipa.dylibs.isEmpty {
                    Section("Linked libraries (\(ipa.dylibs.count))") {
                        ForEach(ipa.dylibs.prefix(120), id: \.self) {
                            Text($0).font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let info {
                Section("Package") {
                    row("Name", info.name)
                    row("Version", info.version)
                    row("Architecture", info.architecture)
                    if let m = info.control["Maintainer"] { row("Maintainer", m) }
                    if let d = info.control["Depends"] { row("Depends", d) }
                    if let c = info.control["Conflicts"] { row("Conflicts", c) }
                    if let r = info.control["Replaces"] { row("Replaces", r) }
                    if let desc = info.control["Description"] {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Description").font(.caption).foregroundStyle(.secondary)
                            Text(desc).font(.callout)
                        }
                    }
                    row("control / data", "\(info.controlCompression) / \(info.dataCompression)")
                }

                Section("Verdict") {
                    HStack(alignment: .top) {
                        Image(systemName: info.verdictStatus.symbol).foregroundStyle(info.verdictStatus.color)
                        Text(info.verdict).font(.callout)
                    }
                    if !info.jailbreakDeps.isEmpty {
                        Text("Jailbreak frameworks: " + info.jailbreakDeps.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.orange)
                    }
                }

                if let appName = info.appBundleName, let onInstall = onInstallIPA {
                    Section {
                        Button {
                            guard let src = sourceURL else { return }
                            installing = true
                            DispatchQueue.global(qos: .userInitiated).async {
                                do {
                                    let payload = try UnionDebInspector.extractAppPayload(fromDeb: src)
                                    DispatchQueue.main.async { installing = false; onInstall(payload) }
                                } catch {
                                    DispatchQueue.main.async { installing = false; self.error = (error as NSError).localizedDescription }
                                }
                            }
                        } label: {
                            Label(installing ? "Preparing \(appName)…" : "Install \(appName) in Union",
                                  systemImage: "square.and.arrow.down.on.square")
                        }
                        .disabled(installing)
                    } footer: {
                        Text("Extracts the app bundle and installs it like a sideloaded app (re-signed with your certificate). Any jailbreak/root features it has still won't work — only what runs in the normal sandbox.")
                    }
                }

                if !info.scripts.isEmpty {
                    Section("Maintainer scripts (listed, NOT run)") {
                        ForEach(info.scripts, id: \.name) { s in
                            HStack { Text(s.name); Spacer(); Text("\(s.size) B").foregroundStyle(.secondary) }
                                .font(.callout)
                        }
                    }
                }

                if !info.targetDirs.isEmpty {
                    Section("Target locations") {
                        ForEach(info.targetDirs, id: \.self) { Text($0).font(.system(size: 12).monospaced()) }
                    }
                }

                if !info.payloadPaths.isEmpty {
                    Section("Payload (\(info.payloadPaths.count) files)") {
                        ForEach(info.payloadPaths.prefix(200), id: \.self) {
                            Text($0).font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                        }
                        if info.payloadPaths.count > 200 {
                            Text("… \(info.payloadPaths.count - 200) more").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }

                if info.dataDecoded, let url = sourceURL {
                    Section {
                        Button {
                            do {
                                let dest = try UnionDebInspector.extractUserspace(url: url, info: info)
                                extractedPath = dest.path
                            } catch { self.error = (error as NSError).localizedDescription }
                        } label: {
                            Label("Extract payload into Union storage", systemImage: "arrow.down.doc")
                        }
                        if let extractedPath {
                            Text("Extracted to \(extractedPath)").font(.caption).foregroundStyle(.green)
                        }
                    } footer: {
                        Text("Writes the package's files into Union's own Documents only (never system paths), and runs no scripts.")
                    }
                }
            }
        }
        .navigationTitle("Package Inspector")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if info != nil || ipaInfo != nil {
                Button {
                    if let ipa = ipaInfo { UIPasteboard.general.string = UnionIPAInspector.report(ipa) }
                    else if let d = info { UIPasteboard.general.string = UnionDebInspector.report(d) }
                } label: {
                    Image(systemName: "doc.on.doc")
                }
            }
        }
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: [UTType(filenameExtension: "deb") ?? .data,
                                            UTType(filenameExtension: "ipa") ?? .data,
                                            UTType(filenameExtension: "tipa") ?? .data,
                                            .data],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                inspect(url)
            case .failure(let e):
                self.error = e.localizedDescription
            }
        }
        .onAppear {
            if let u = preloadURL, !didPreload {
                didPreload = true
                inspect(u)
            }
        }
    }

    private func inspect(_ url: URL) {
        error = nil; info = nil; ipaInfo = nil; extractedPath = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        do {
            sourceURL = url
            if ext == "ipa" || ext == "tipa" {
                ipaInfo = try UnionIPAInspector.inspect(url: url)
            } else {
                info = try UnionDebInspector.inspect(url: url)
            }
        } catch {
            self.error = (error as NSError).localizedDescription
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundStyle(.secondary)
            Text(v).font(.callout).textSelection(.enabled)
        }
    }
}
