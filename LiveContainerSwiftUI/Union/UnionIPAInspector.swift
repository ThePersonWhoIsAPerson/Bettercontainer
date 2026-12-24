//
//  UnionIPAInspector.swift
//  LiveContainerSwiftUI
//
//  Static inspector for .ipa / .tipa packages. Reads the app bundle out of the
//  zip, parses the main Mach-O, and reports:
//    - bundle id / name / version / minimum iOS
//    - architectures
//    - linked dynamic libraries
//    - the executable's embedded entitlements (from its code signature)
//    - "notable" (privileged / TrollStore-style) entitlements, called out
//      honestly: iOS only honors those when the signature is authorized, so
//      once Union re-signs with an ordinary certificate they are stripped.
//    - embedded helpers (app extensions, frameworks, bundled dylibs)
//    - jailbreak-framework dependencies
//
//  Pure static analysis. Nothing is executed, installed, re-signed, or granted.
//  A .tipa is just an .ipa with a different extension, so both go through here.
//

import Foundation

// MARK: - Minimal zip reader (central-directory based, DEFLATE via Compression)

import Compression

struct UnionZip {
    struct Entry { let method: Int; let compSize: Int; let uncompSize: Int; let localOffset: Int }
    private let bytes: [UInt8]
    private(set) var entries: [String: Entry] = [:]
    private(set) var order: [String] = []

    init?(_ data: [UInt8]) {
        self.bytes = data
        guard let eocd = Self.findEOCD(data) else { return nil }
        let count = Self.u16(data, eocd + 10)
        var off = Self.u32(data, eocd + 16)
        for _ in 0..<count {
            guard off + 46 <= data.count, Self.u32(data, off) == 0x02014b50 else { break }
            let method = Self.u16(data, off + 10)
            let compSize = Self.u32(data, off + 20)
            let uncompSize = Self.u32(data, off + 24)
            let nameLen = Self.u16(data, off + 28)
            let extraLen = Self.u16(data, off + 30)
            let commentLen = Self.u16(data, off + 32)
            let localOffset = Self.u32(data, off + 42)
            guard off + 46 + nameLen <= data.count else { break }
            let name = String(bytes: data[(off + 46)..<(off + 46 + nameLen)], encoding: .utf8) ?? ""
            if !name.isEmpty {
                entries[name] = Entry(method: method, compSize: compSize, uncompSize: uncompSize, localOffset: localOffset)
                order.append(name)
            }
            off += 46 + nameLen + extraLen + commentLen
        }
        if entries.isEmpty { return nil }
    }

    func extract(_ name: String) -> [UInt8]? {
        guard let e = entries[name] else { return nil }
        let lo = e.localOffset
        guard lo + 30 <= bytes.count, Self.u32(bytes, lo) == 0x04034b50 else { return nil }
        let nameLen = Self.u16(bytes, lo + 26)
        let extraLen = Self.u16(bytes, lo + 28)
        let dataStart = lo + 30 + nameLen + extraLen
        guard dataStart + e.compSize <= bytes.count else { return nil }
        let comp = Array(bytes[dataStart..<(dataStart + e.compSize)])
        if e.method == 0 { return comp }                       // stored
        if e.method == 8 { return Self.inflate(comp, e.uncompSize) } // deflate
        return nil
    }

    // Extract every entry to disk under `dest`, preserving the archive's paths
    // (iOS bundles are flat, so there are no symlinks to worry about). Returns
    // the extracted "Payload/<App>.app" directory.
    func extractAll(to dest: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        var appDir: URL?
        for name in order {
            if name.contains("..") { continue }   // never escape the destination
            let out = dest.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try fm.createDirectory(at: out, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard let data = extract(name) else {
                    throw NSError(domain: "Union", code: 10, userInfo: [NSLocalizedDescriptionKey: "Couldn't extract \(name) from the IPA"])
                }
                try Data(data).write(to: out)
            }
            if appDir == nil, let r = name.range(of: ".app/"), name.hasPrefix("Payload/") {
                appDir = dest.appendingPathComponent(String(name[..<r.upperBound]))
            }
        }
        guard let appDir, fm.fileExists(atPath: appDir.path) else {
            throw NSError(domain: "Union", code: 11, userInfo: [NSLocalizedDescriptionKey: "No Payload/*.app in the IPA"])
        }
        return appDir
    }

    // find first bundle executable path given the .app dir + executable name
    func appName() -> String? {
        for n in order {
            // "Payload/Foo.app/..." -> "Foo.app"
            if let r = n.range(of: ".app/") {
                let prefix = String(n[..<r.upperBound])
                return (prefix as NSString).lastPathComponent // "Foo.app/"
            }
        }
        return nil
    }

    // MARK: helpers

    static func u16(_ b: [UInt8], _ o: Int) -> Int {
        guard o + 2 <= b.count else { return 0 }
        return Int(b[o]) | (Int(b[o+1]) << 8)
    }
    static func u32(_ b: [UInt8], _ o: Int) -> Int {
        guard o + 4 <= b.count else { return 0 }
        return Int(b[o]) | (Int(b[o+1]) << 8) | (Int(b[o+2]) << 16) | (Int(b[o+3]) << 24)
    }
    private static func findEOCD(_ b: [UInt8]) -> Int? {
        guard b.count >= 22 else { return nil }
        let minStart = max(0, b.count - 22 - 65536)
        var i = b.count - 22
        while i >= minStart {
            if u32(b, i) == 0x06054b50 { return i }
            i -= 1
        }
        return nil
    }
    static func inflate(_ input: [UInt8], _ expected: Int) -> [UInt8]? {
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(streamPtr) }
        let bufSize = max(1 << 16, min(expected, 1 << 22))
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { dst.deallocate() }
        var out = [UInt8]()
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
                    out.append(contentsOf: UnsafeBufferPointer(start: dst, count: bufSize - streamPtr.pointee.dst_size))
                default:
                    return nil
                }
            } while status == COMPRESSION_STATUS_OK
            return out
        }
    }
}

// MARK: - Mach-O parse

struct UnionMachO {
    var archs: [String] = []
    var dylibs: [String] = []
    var minOS: String = ""
    var entitlements: [String: Any] = [:]

    static func u32le(_ b: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return UInt32(b[o]) | (UInt32(b[o+1]) << 8) | (UInt32(b[o+2]) << 16) | (UInt32(b[o+3]) << 24)
    }
    static func u32be(_ b: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return (UInt32(b[o]) << 24) | (UInt32(b[o+1]) << 16) | (UInt32(b[o+2]) << 8) | UInt32(b[o+3])
    }

    static func cpuName(_ type: UInt32, _ sub: UInt32) -> String {
        switch type {
        case 0x0100000C: return (sub & 0x00ffffff) == 2 ? "arm64e" : "arm64"
        case 0x0000000C: return "armv7"
        default: return "cpu(0x\(String(type, radix: 16)))"
        }
    }

    static func parse(_ data: [UInt8]) -> UnionMachO {
        var result = UnionMachO()
        guard data.count > 8 else { return result }
        let magic = u32be(data, 0)
        if magic == 0xCAFEBABE { // fat
            let n = Int(u32be(data, 4))
            for i in 0..<n {
                let base = 8 + i * 20
                guard base + 20 <= data.count else { break }
                let type = u32be(data, base)
                let sub = u32be(data, base + 4)
                let offset = Int(u32be(data, base + 8))
                result.archs.append(cpuName(type, sub))
                // parse the arm64 slice for details
                if cpuName(type, sub).hasPrefix("arm64"), offset + 32 <= data.count {
                    parseThin(data, sliceStart: offset, into: &result)
                }
            }
            if result.dylibs.isEmpty, let first = sliceOffsetOfFirst(data, n: n) {
                parseThin(data, sliceStart: first, into: &result)
            }
        } else {
            let le = u32le(data, 0)
            if le == 0xFEEDFACF || le == 0xFEEDFACE {
                let type = u32le(data, 4), sub = u32le(data, 8)
                result.archs.append(cpuName(type, sub))
                parseThin(data, sliceStart: 0, into: &result)
            }
        }
        return result
    }

    private static func sliceOffsetOfFirst(_ data: [UInt8], n: Int) -> Int? {
        guard n > 0, 8 + 20 <= data.count else { return nil }
        return Int(u32be(data, 8 + 8))
    }

    private static func parseThin(_ data: [UInt8], sliceStart: Int, into result: inout UnionMachO) {
        guard sliceStart + 32 <= data.count else { return }
        let is64 = u32le(data, sliceStart) == 0xFEEDFACF
        let ncmds = Int(u32le(data, sliceStart + 16))
        var off = sliceStart + (is64 ? 32 : 28)
        for _ in 0..<ncmds {
            guard off + 8 <= data.count else { break }
            let cmd = u32le(data, off)
            let cmdSize = Int(u32le(data, off + 4))
            if cmdSize < 8 { break }
            switch cmd {
            case 0x0C, 0x80000018, 0x1F: // LC_LOAD_DYLIB / WEAK / REEXPORT
                let nameOff = Int(u32le(data, off + 8))
                let start = off + nameOff
                if start < off + cmdSize, start < data.count {
                    let end = min(off + cmdSize, data.count)
                    let raw = data[start..<end].prefix { $0 != 0 }
                    if let s = String(bytes: raw, encoding: .utf8), !s.isEmpty { result.dylibs.append(s) }
                }
            case 0x32: // LC_BUILD_VERSION
                if off + 16 <= data.count {
                    let minos = u32le(data, off + 12)
                    result.minOS = "\((minos >> 16) & 0xffff).\((minos >> 8) & 0xff).\(minos & 0xff)"
                }
            case 0x1D: // LC_CODE_SIGNATURE
                if off + 16 <= data.count {
                    let dataOff = sliceStart + Int(u32le(data, off + 8))
                    let dataSize = Int(u32le(data, off + 12))
                    parseCodeSig(data, start: dataOff, size: dataSize, into: &result)
                }
            default: break
            }
            off += cmdSize
        }
    }

    // SuperBlob is big-endian; entitlements blob magic = 0xFADE7171 (XML plist).
    private static func parseCodeSig(_ data: [UInt8], start: Int, size: Int, into result: inout UnionMachO) {
        guard start + 12 <= data.count, u32be(data, start) == 0xFADE0CC0 else { return }
        let count = Int(u32be(data, start + 8))
        for i in 0..<count {
            let idx = start + 12 + i * 8
            guard idx + 8 <= data.count else { break }
            let blobOff = start + Int(u32be(data, idx + 4))
            guard blobOff + 8 <= data.count else { continue }
            if u32be(data, blobOff) == 0xFADE7171 {
                let len = Int(u32be(data, blobOff + 4))
                let plistStart = blobOff + 8
                let plistEnd = min(blobOff + len, data.count)
                guard plistStart < plistEnd else { continue }
                let plist = Data(data[plistStart..<plistEnd])
                if let obj = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
                   let dict = obj as? [String: Any] {
                    result.entitlements = dict
                }
            }
        }
    }
}

// MARK: - IPA info + inspector

struct UnionIPAInfo {
    var bundleId = "?"
    var bundleName = "?"
    var executable = "?"
    var version = "?"
    var minOS = "?"
    var archs: [String] = []
    var dylibs: [String] = []
    var entitlements: [String] = []
    var notableEntitlements: [String] = []
    var embedded: [String] = []
    var jailbreakDeps: [String] = []
    var verdict = ""
    var verdictStatus: UnionCapabilityStatus = .info
}

enum UnionIPAInspector {

    // Entitlements that only mean something under an authorized (TrollStore/JB)
    // signature; an ordinary re-sign strips them.
    static let notableTokens = [
        "platform-application", "com.apple.private", "task_for_pid-allow",
        "get-task-allow", "dynamic-codesigning", "com.apple.security.exception",
        "com.apple.developer.kernel", "proc_info-allow", "system-task-ports",
        "run-unsigned-code", "com.apple.springboard", "com.apple.backboardd",
    ]
    static let jailbreakTokens = [
        "mobilesubstrate", "cydiasubstrate", "substitute", "ellekit",
        "libhooker", "substrate", "/library/mobilesubstrate",
    ]

    static func inspect(url: URL) throws -> UnionIPAInfo {
        let data = [UInt8](try Data(contentsOf: url))
        guard let zip = UnionZip(data) else {
            throw NSError(domain: "Union", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not a readable zip / IPA."])
        }
        var info = UnionIPAInfo()

        // locate Payload/<App>.app/
        var appDir: String?
        for n in zip.order {
            if let r = n.range(of: ".app/"), n.hasPrefix("Payload/") {
                appDir = String(n[..<r.upperBound]); break
            }
        }
        guard let app = appDir else {
            throw NSError(domain: "Union", code: 2, userInfo: [NSLocalizedDescriptionKey: "No Payload/*.app found."])
        }

        // Info.plist
        if let plistBytes = zip.extract(app + "Info.plist"),
           let obj = try? PropertyListSerialization.propertyList(from: Data(plistBytes), options: [], format: nil),
           let dict = obj as? [String: Any] {
            info.bundleId = (dict["CFBundleIdentifier"] as? String) ?? "?"
            info.bundleName = (dict["CFBundleName"] as? String) ?? (dict["CFBundleDisplayName"] as? String) ?? "?"
            info.executable = (dict["CFBundleExecutable"] as? String) ?? "?"
            info.version = (dict["CFBundleShortVersionString"] as? String) ?? (dict["CFBundleVersion"] as? String) ?? "?"
            info.minOS = (dict["MinimumOSVersion"] as? String) ?? "?"
        }

        // main Mach-O
        if info.executable != "?", let bin = zip.extract(app + info.executable) {
            let macho = UnionMachO.parse(bin)
            info.archs = macho.archs
            info.dylibs = macho.dylibs
            if !macho.minOS.isEmpty { info.minOS = macho.minOS }
            info.entitlements = macho.entitlements.keys.sorted()
        }

        // embedded helpers (extensions / frameworks / bundled dylibs)
        for n in zip.order {
            let low = n.lowercased()
            if low.hasSuffix(".appex/") || (low.contains(".appex/") && low.hasSuffix("info.plist")) {
                let comp = n.split(separator: "/").first(where: { $0.hasSuffix(".appex") }).map(String.init)
                if let c = comp, !info.embedded.contains("PlugIn: " + c) { info.embedded.append("PlugIn: " + c) }
            } else if low.hasSuffix(".framework/") {
                let comp = n.split(separator: "/").first(where: { $0.hasSuffix(".framework") }).map(String.init)
                if let c = comp, !info.embedded.contains("Framework: " + c) { info.embedded.append("Framework: " + c) }
            } else if low.hasSuffix(".dylib") {
                info.embedded.append("dylib: " + (n as NSString).lastPathComponent)
            }
        }

        // notable entitlements
        for key in info.entitlements {
            let lk = key.lowercased()
            if notableTokens.contains(where: { lk.contains($0) }) { info.notableEntitlements.append(key) }
        }

        // jailbreak deps from linked dylibs
        let hay = info.dylibs.joined(separator: " ").lowercased()
        info.jailbreakDeps = jailbreakTokens.filter { hay.contains($0) }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }

        computeVerdict(&info)
        return info
    }

    static func report(_ i: UnionIPAInfo) -> String {
        var s = "Union Package Inspector — .ipa/.tipa\n"
        s += "Name: \(i.bundleName)\nBundle ID: \(i.bundleId)\nVersion: \(i.version)\n"
        s += "Executable: \(i.executable)\nMinimum iOS: \(i.minOS)\n"
        if !i.archs.isEmpty { s += "Architectures: \(i.archs.joined(separator: ", "))\n" }
        s += "\nVerdict [\(i.verdictStatus.rawValue)]: \(i.verdict)\n"
        if !i.notableEntitlements.isEmpty {
            s += "\nPrivileged entitlements (stripped on an ordinary re-sign):\n"
            s += i.notableEntitlements.map { "  \($0)" }.joined(separator: "\n") + "\n"
        }
        if !i.entitlements.isEmpty {
            s += "\nAll entitlements (\(i.entitlements.count)):\n"
            s += i.entitlements.map { "  \($0)" }.joined(separator: "\n") + "\n"
        }
        if !i.jailbreakDeps.isEmpty { s += "\nJailbreak dependencies: \(i.jailbreakDeps.joined(separator: ", "))\n" }
        if !i.embedded.isEmpty {
            s += "\nEmbedded helpers (\(i.embedded.count)):\n" + i.embedded.map { "  \($0)" }.joined(separator: "\n") + "\n"
        }
        if !i.dylibs.isEmpty {
            s += "\nLinked libraries (\(i.dylibs.count)):\n" + i.dylibs.map { "  \($0)" }.joined(separator: "\n") + "\n"
        }
        return s
    }

    private static func computeVerdict(_ info: inout UnionIPAInfo) {
        if !info.jailbreakDeps.isEmpty {
            info.verdictStatus = .restricted
            info.verdict = "Links a jailbreak injection framework (\(info.jailbreakDeps.joined(separator: ", "))). Those hooks need system-wide injection Union can't provide."
        } else if !info.notableEntitlements.isEmpty {
            info.verdictStatus = .info
            info.verdict = "Requests privileged entitlements (\(info.notableEntitlements.joined(separator: ", "))). iOS only honors these under an authorized TrollStore/jailbreak signature. Union re-signs with an ordinary certificate, so those entitlements are dropped — the app may still launch, but features relying on them won't work."
        } else {
            info.verdictStatus = .supported
            info.verdict = "Ordinary app entitlements — no privileged or jailbreak dependency detected. Should run in Union like a normal sideloaded app."
        }
    }
}
