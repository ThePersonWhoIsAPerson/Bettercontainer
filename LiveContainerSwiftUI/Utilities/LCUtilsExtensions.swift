//
//  LCUtilsExtensions.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

import LocalAuthentication
import Network
import UIKit

extension LCUtils {
    public static let appGroupUserDefault = UserDefaults.init(suiteName: LCSharedUtils.appGroupID()) ?? UserDefaults.standard
    
    public static func signTweaks(tweakFolderUrl: URL, force : Bool = false, progressHandler : ((Progress) -> Void)? = nil) async throws {
        guard LCSharedUtils.certificatePassword() != nil else {
            return
        }
        let fm = FileManager.default
        // a disabled folder is renamed to .disabled; skip it, it gets signed again once re-enabled
        if !fm.fileExists(atPath: tweakFolderUrl.path) {
            let disabledUrl = tweakFolderUrl.deletingLastPathComponent().appendingPathComponent(tweakFolderUrl.lastPathComponent + ".disabled")
            if fm.fileExists(atPath: disabledUrl.path) {
                return
            }
        }
        var isFolder :ObjCBool = false
        if(fm.fileExists(atPath: tweakFolderUrl.path, isDirectory: &isFolder) && !isFolder.boolValue) {
            return
        }
        
        // check if re-sign is needed
        // if signature is invalid, we need to re-sign. dylib and framework's main binary are supported
        let fileURLs = try fm.contentsOfDirectory(at: tweakFolderUrl, includingPropertiesForKeys: nil)

        var filesToSign: [URL] = []
        
        for fileURL in fileURLs {
            var fileURL = fileURL
            let attributes = try fm.attributesOfItem(atPath: fileURL.path)
            let fileType = attributes[.type] as? FileAttributeType
            if(fileType != FileAttributeType.typeDirectory && fileType != FileAttributeType.typeRegular) {
                continue
            }
            let name = fileURL.lastPathComponent
            let baseName = name.hasSuffix(".disabled") ? String(name.dropLast(".disabled".count)) : name
            if(fileType == FileAttributeType.typeDirectory) {
                if(!baseName.hasSuffix(".framework")) {
                    continue
                }
                guard let frameworkBundle = Bundle(url: fileURL), let executableURL = frameworkBundle.executableURL else {
                    continue
                }
                fileURL = executableURL
            } else if (fileType == FileAttributeType.typeRegular && !baseName.hasSuffix(".dylib")) {
                continue
            }

            if !force, checkCodeSignature((fileURL.path as NSString).utf8String) {
                continue;
            }
            
            filesToSign.append(fileURL)
        }
        
        if filesToSign.isEmpty {
            return
        }
        
        for fileURL in filesToSign {
            LCPatchAppBundleFixupARM64eSlice(fileURL)
        }
        
        try await withUnsafeThrowingContinuation({ c in
            let progress = signFiles(with: filesToSign) { success, error in
                if(success) {
                    c.resume()
                    return
                }
                
                guard let error else {
                    c.resume()
                    return
                }
                c.resume(throwing: error)
            }
            if let progress {
                progressHandler?(progress)
            }
        })
    }
        
    private static func authenticateUser(completion: @escaping (Bool, Error?) -> Void) {
        // Create a context for authentication
        let context = LAContext()
        var error: NSError?

        // Check if the device supports biometric authentication
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            // Determine the reason for the authentication request
            let reason = "lc.utils.requireAuthentication".loc

            // Evaluate the authentication policy
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, evaluationError in
                DispatchQueue.main.async {
                    if success {
                        // Authentication successful
                        completion(true, nil)
                    } else {
                        if let evaluationError = evaluationError as? LAError, evaluationError.code == LAError.userCancel || evaluationError.code == LAError.appCancel {
                            completion(false, nil)
                        } else {
                            // Authentication failed
                            completion(false, evaluationError)
                        }

                    }
                }
            }
        } else {
            // Biometric authentication is not available
            DispatchQueue.main.async {
                if let evaluationError = error as? LAError, evaluationError.code == LAError.passcodeNotSet {
                    // No passcode set, we also define this as successful Authentication
                    completion(true, nil)
                } else {
                    completion(false, error)
                }

            }
        }
    }
    
    public static func authenticateUser() async throws -> Bool {
        if DataManager.shared.model.isHiddenAppUnlocked {
            return true
        }
        
        var success = false
        var error : Error? = nil
        await withUnsafeContinuation { c in
            LCUtils.authenticateUser { success1, error1 in
                success = success1
                error = error1
                c.resume()
            }
        }
        if let error = error {
            throw error
        }
        if !success {
            return false
        }
        DispatchQueue.main.async {
            DataManager.shared.model.isHiddenAppUnlocked = true
        }
        return true
    }
    
    public static func getStoreName() -> String {
        switch LCUtils.store() {
        case .AltStore:
            return "AltStore"
        case .SideStore:
            return "SideStore"
        case .ADP:
            return "ADP"
        default:
            return "Unknown Store"
        }
    }
    
    public static func removeAppKeychain(dataUUID label: String) {
        [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity].forEach {
          let status = SecItemDelete([
            kSecClass as String: $0,
            "alis": label,
          ] as CFDictionary)
          if status != errSecSuccess && status != errSecItemNotFound {
              //Error while removing class $0
              NSLog("[LC] Failed to find keychain items: \(status)")
          }
        }
    }
    
    public static func forEachInstalledLC(isFree: Bool, block: (String, inout Bool) -> Void) {
        for scheme in LCSharedUtils.lcUrlSchemes() {
            if scheme == UserDefaults.lcAppUrlScheme() {
                continue
            }
            
            // Check if the app is installed
            guard let url = URL(string: "\(scheme)://"),
                  UIApplication.shared.canOpenURL(url) else {
                continue
            }
            
            // Check shared utility logic
            if isFree && LCSharedUtils.isLCScheme(inUse: scheme) {
                continue
            }
            
            var shouldBreak = false
            block(scheme, &shouldBreak)
            
            if shouldBreak {
                break
            }
        }
    }
    
    public static func askForJIT(withScript script: String? = nil, appName: String? = nil, classicMode: UInt = 0, onServerMessage: ((String) -> Void)? = nil) async -> Bool {
        // if LiveContainer is installed by TrollStore
        let tsPath = "\(Bundle.main.bundlePath)/../_TrollStore"
        if (access((tsPath as NSString).utf8String, 0) == 0) {
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            return true
        }
        
        guard let groupUserDefaults = UserDefaults(suiteName: LCSharedUtils.appGroupID()),
              let jitEnabler = JITEnablerType(rawValue: groupUserDefaults.integer(forKey: "LCJITEnablerType")) else {
            return false
        }

        if jitEnabler == .BuiltInStikJIT {
            // On iOS 17.4+ JIT apps launch as a LiveProcess and never get here.
            onServerMessage?("Built-in StikJIT requires iOS 17.4 or later. Please choose another JIT method in Settings.")
            return false
        }
        
        if(jitEnabler == .SideJITServer){
            guard
                  let sideJITServerAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress"),
                  let deviceUDID = groupUserDefaults.string(forKey: "LCDeviceUDID"),
                  !sideJITServerAddress.isEmpty && !deviceUDID.isEmpty else {
                return false
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                let launchJITUrlStr = "\(sideJITServerAddress)/\(deviceUDID)/\(Bundle.main.bundleIdentifier ?? "")"
                guard let launchJITUrl = URL(string: launchJITUrlStr) else { return false }
                let session = URLSession.shared
                
                onServerMessage?("Contacting SideJITServer at \(sideJITServerAddress)...")
                let request = URLRequest(url: launchJITUrl)
                let (data, _) = try await session.data(for: request)
                onServerMessage?(String(decoding: data, as: UTF8.self))
                
            } catch {
                onServerMessage?("Failed to contact SideJITServer: \(error)")
            }
            
            return false
        } else if (jitEnabler == .JITStreamerEBLegacy) {
            var JITStresmerEBAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress") ?? ""
            if JITStresmerEBAddress.isEmpty {
                JITStresmerEBAddress = "http://[fd00::]:9172"
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                
                onServerMessage?("Contacting JitStreamer-EB server at \(JITStresmerEBAddress)...")
                
                let session = URLSession.shared
                let decoder = JSONDecoder()
                
                let mountStatusUrlStr = "\(JITStresmerEBAddress)/mount"
                guard let mountStatusUrl = URL(string: mountStatusUrlStr) else { return false }
                let mountRequest = URLRequest(url: mountStatusUrl)
                
                // check mount status
                onServerMessage?("Checking mount status...")
                let (mountData, _) = try await session.data(for: mountRequest)
                let mountResponseObj = try decoder.decode(JITStreamerEBMountResponse.self, from: mountData)
                guard mountResponseObj.ok else {
                    onServerMessage?(mountResponseObj.error ?? "Mounting failed with unknown error.")
                    return false
                }
                if mountResponseObj.mounting {
                    onServerMessage?("Your device is currently mounting the developer disk image. Leave your device on and connected. Once this finishes, you can run JitStreamer again.")
                    onServerMessage?("Check \(JITStresmerEBAddress)/mount_status for mounting status.")
                    if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/mount_status") {
                        await UIApplication.shared.open(mountStatusUrl)
                    }
                    return false
                }
                
                // open safari to use /launch_app api
                if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/launch_app/\(Bundle.main.bundleIdentifier!)") {
                    onServerMessage?("JIT acquisition will continue in the default browser.")
                    await UIApplication.shared.open(mountStatusUrl)
                }
                return false
                
                
            } catch {
                onServerMessage?("Failed to contact JitStreamer-EB server: \(error)")
            }
        } else if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
            guard let appName else { onServerMessage?("Unable to get App Name, Please try again."); return false }
            var launchURLStr = "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)"
            
            if let script = script, !script.isEmpty {
                launchURLStr += "&script=\(script)"
            }
            
            if jitEnabler == .StosDebugLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stosdebug" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StosDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StosDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stosdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                let launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
                await UIApplication.shared.open(launchURL)
            } else {
                onServerMessage?("JIT acquisition will continue in StosDebug.")
                
                await UIApplication.shared.open(URL(string: launchURLStr)!)
            }
            
        } else if jitEnabler == .StikJIT || jitEnabler == .StikJITLC {
            var launchURLStr = "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)"

            if let script = script, !script.isEmpty {
                launchURLStr += "&script-data=\(script)"
            }
            let launchURL : URL
            if jitEnabler == .StikJITLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stikjit" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StikDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StikDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stikdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
            } else {
                launchURL = URL(string: launchURLStr)!
                onServerMessage?("JIT acquisition will continue in StikDebug.")
            }
            await UIApplication.shared.open(launchURL)
        } else if jitEnabler == .SideStore {
            onServerMessage?("JIT acquisition will continue in SideStore.")
            let launchURL = URL(string: "sidestore://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)")!
            await UIApplication.shared.open(launchURL)
        }
        return false
    }

    static func moveFilesAtomicallyAfterPreflight(_ moves: [(URL, URL)]) throws {
        let fileManager = FileManager.default

        var seenSources = Set<URL>()
        var seenDestinations = Set<URL>()

        let normalizedMoves = moves.map { source, destination in
            (
                source.standardizedFileURL,
                destination.standardizedFileURL
            )
        }

        // MARK: - Preflight

        for (source, destination) in normalizedMoves {
            guard !source.path.isEmpty else {
                throw BatchMoveError.emptySource(source)
            }

            guard source != destination else {
                throw BatchMoveError.sourceEqualsDestination(source)
            }

            guard seenSources.insert(source).inserted else {
                throw BatchMoveError.duplicateSource(source)
            }
            
            guard fileManager.isWritableFile(atPath: source.deletingLastPathComponent().path) else {
                throw BatchMoveError.sourceParentIsNotWritable(source.deletingLastPathComponent())
            }

            guard seenDestinations.insert(destination).inserted else {
                throw BatchMoveError.duplicateDestination(destination)
            }

            var isDirectory: ObjCBool = false

            guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
                throw BatchMoveError.sourceDoesNotExist(source)
            }

            do {
                _ = try source.checkResourceIsReachable()
            } catch {
                throw BatchMoveError.sourceIsNotReachable(source, underlying: error)
            }

            guard !fileManager.fileExists(atPath: destination.path) else {
                throw BatchMoveError.destinationAlreadyExists(destination)
            }

            let parent = destination.deletingLastPathComponent()

            var parentIsDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory) else {
                throw BatchMoveError.destinationParentDoesNotExist(parent)
            }

            guard parentIsDirectory.boolValue else {
                throw BatchMoveError.destinationParentIsNotDirectory(parent)
            }

            guard fileManager.isWritableFile(atPath: parent.path) else {
                throw BatchMoveError.destinationParentIsNotWritable(parent)
            }

            if isDirectory.boolValue {
                let sourcePath = source.path.hasSuffix("/") ? source.path : source.path + "/"
                let destinationPath = destination.path.hasSuffix("/") ? destination.path : destination.path + "/"

                if destinationPath.hasPrefix(sourcePath) {
                    throw BatchMoveError.moveWouldPlaceDirectoryInsideItself(
                        source: source,
                        destination: destination
                    )
                }
            }
        }

        // MARK: - Execute only after all preflight checks pass

        for (source, destination) in normalizedMoves {
            do {
                try fileManager.moveItem(at: source, to: destination)
            } catch {
                throw BatchMoveError.moveFailed(
                    source: source,
                    destination: destination,
                    underlying: error
                )
            }
        }
    }
    
    static func openSideStore(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)
        
        Task {
            try await sideStoreApp.runApp(bundleIdOverride: "builtinSideStore", urlStr: urlStr)
        }
    }
}

// MARK: - Built-in StikJIT
//
// Enables JIT for a guest's LiveProcess directly from LiveContainer, without
// switching to StikDebug. StikJIT lives in Frameworks/libLCStikJIT.dylib (see
// StikJITBridge/), loaded on demand so LiveContainer still runs below iOS 17.4.

enum LCBuiltInJIT {
    private typealias LogCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> Void
    private typealias EnableFn = @convention(c) (Int32, UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>?, Bool, UnsafeMutableRawPointer?, LogCallback?) -> UnsafeMutablePointer<CChar>?
    private typealias PrepareFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafeMutableRawPointer?, LogCallback?) -> UnsafeMutablePointer<CChar>?
    private typealias ResetFn = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias TXMFn = @convention(c) () -> Int32

    /// StikJIT's blocking calls must run in order on one serial queue.
    private static let queue = DispatchQueue(label: "xyz.litnis.union.builtin-stikjit", qos: .userInitiated)

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    private final class LogBox {
        let handler: (String) -> Void
        init(_ handler: @escaping (String) -> Void) { self.handler = handler }
    }
    private static let logTrampoline: LogCallback = { context, message in
        guard let context else { return }
        Unmanaged<LogBox>.fromOpaque(context).takeUnretainedValue().handler(String(cString: message))
    }

    static var isSelected: Bool {
        LCUtils.appGroupUserDefault.integer(forKey: "LCJITEnablerType") == JITEnablerType.BuiltInStikJIT.rawValue
    }

    static var stikJITDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("StikJIT")
    }
    static var pairingFileURL: URL { stikJITDirectory.appendingPathComponent("pairingFile.plist") }
    static var hasPairingFile: Bool {
        syncPairingWithSideStore()
        return FileManager.default.isReadableFile(atPath: pairingFileURL.path)
    }

    // MARK: Union: one pairing file for SideStore and StikJIT

    /// Built-in SideStore keeps its pairing files in its own Documents folder.
    static var sideStoreDocuments: URL {
        LCPath.docPath.appendingPathComponent("SideStore/Documents", isDirectory: true)
    }
    static var sideStoreRemotePairingURL: URL { sideStoreDocuments.appendingPathComponent("PairingFile_RemoteRP.plist") }
    static var sideStoreLockdownPairingURL: URL { sideStoreDocuments.appendingPathComponent("PairingFile_Lockdown.plist") }

    /// "remote" for RPPairing files, "lockdown" for classic ones, nil if unreadable.
    static func pairingKind(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        if plist["HostID"] != nil || plist["HostPrivateKey"] != nil { return "lockdown" }
        if plist["private_key"] != nil || plist["public_key"] != nil { return "remote" }
        return nil
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Keeps StikJIT and SideStore on the same pairing file: the newest one
    /// wins, preferring SideStore's remote (RPPairing) file, and a file that
    /// only StikJIT has is given to SideStore as well.
    static func syncPairingWithSideStore() {
        let fm = FileManager.default
        let candidates = [sideStoreRemotePairingURL, sideStoreLockdownPairingURL].filter { fm.isReadableFile(atPath: $0.path) }
        let stik = pairingFileURL
        let stikDate = modified(stik)

        if let best = candidates.max(by: { (modified($0) ?? .distantPast) < (modified($1) ?? .distantPast) }),
           pairingKind(at: best) != nil,
           stikDate == nil || (modified(best) ?? .distantPast) > stikDate! {
            try? fm.createDirectory(at: stikJITDirectory, withIntermediateDirectories: true)
            if let data = try? Data(contentsOf: best) {
                try? data.write(to: stik, options: .atomic)
            }
            return
        }

        // StikJIT has a file SideStore doesn't: share it the other way.
        guard stikDate != nil, let kind = pairingKind(at: stik) else { return }
        let target = kind == "remote" ? sideStoreRemotePairingURL : sideStoreLockdownPairingURL
        guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: sideStoreDocuments.path),
              let data = try? Data(contentsOf: stik) else { return }
        try? data.write(to: target, options: .atomic)
    }
    private static var ddiDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("StikJIT")
    }

    private static var loadError: String?
    private static let handle: UnsafeMutableRawPointer? = {
        guard #available(iOS 17.4, *) else {
            loadError = "Built-in StikJIT requires iOS 17.4 or later."
            return nil
        }
        guard let frameworks = Bundle.main.privateFrameworksPath else {
            loadError = "Could not find LiveContainer's Frameworks folder."
            return nil
        }
        let path = (frameworks as NSString).appendingPathComponent("libLCStikJIT.dylib")
        guard let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            loadError = "Could not load Built-in StikJIT: \(String(cString: dlerror()))"
            return nil
        }
        return h
    }()

    private static func symbol<T>(_ name: String, as: T.Type) throws -> T {
        guard let handle else { throw loadError ?? "Built-in StikJIT is unavailable." }
        guard let sym = dlsym(handle, name) else { throw "Built-in StikJIT is missing \(name)." }
        return unsafeBitCast(sym, to: T.self)
    }

    private static func consume(_ error: UnsafeMutablePointer<CChar>?) -> String? {
        guard let error else { return nil }
        defer { free(error) }
        return String(cString: error)
    }

    /// "Present", "Not Present" or "Unknown".
    static var txmStatus: String {
        guard let fn = try? symbol("lc_stikjit_txm_present", as: TXMFn.self) else { return "Unknown" }
        switch fn() {
        case 1: return "Present"
        case 0: return "Not Present"
        default: return "Unknown"
        }
    }

    static func importPairingFile(from url: URL) throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        // A pairing file is a property list; reject anything else early.
        _ = try PropertyListSerialization.propertyList(from: data, format: nil)
        try FileManager.default.createDirectory(at: stikJITDirectory, withIntermediateDirectories: true)
        try data.write(to: pairingFileURL, options: .atomic)
    }

    private static func run(_ body: @escaping () throws -> String?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    if let error = try body() {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Mounts the Developer Disk Image ahead of time. Optional: enable() does this too.
    static func prepare(log: @escaping (String) -> Void) async throws {
        let fn = try symbol("lc_stikjit_prepare", as: PrepareFn.self)
        let box = Unmanaged.passRetained(LogBox(log))
        defer { box.release() }
        try await run {
            pairingFileURL.path.withCString { pairing in
                ddiDirectory.path.withCString { ddi in
                    consume(fn(pairing, ddi, box.toOpaque(), logTrampoline))
                }
            }
        }
    }

    static func resetDDI() throws {
        let fn = try symbol("lc_stikjit_reset_ddi", as: ResetFn.self)
        if let error = ddiDirectory.path.withCString({ consume(fn($0)) }) {
            throw error
        }
    }

    // MARK: Cellular (no Wi-Fi) support
    //
    // On cellular the device can't reach its own debug services through
    // LocalDevVPN while mobile data is on. SideStore's Cellular Refresh works
    // around this with two shortcuts the user already has: "TurnOffData" and
    // "TurnOnData". We use the same ones: data off, attach, data back on. Each
    // shortcut returns to LiveContainer automatically via x-callback-url.

    static let defaultCellularOffShortcutName = "TurnOffData"
    static let defaultCellularOnShortcutName = "TurnOnData"
    static var cellularShortcutEnabled: Bool {
        LCUtils.appGroupUserDefault.object(forKey: "LCCellularJITShortcutEnabled") as? Bool ?? true
    }
    private static func shortcutName(_ key: String, _ fallback: String) -> String {
        let name = LCUtils.appGroupUserDefault.string(forKey: key) ?? ""
        return name.trimmingCharacters(in: .whitespaces).isEmpty ? fallback : name
    }
    static var cellularOffShortcutName: String { shortcutName("LCCellularJITOffShortcutName", defaultCellularOffShortcutName) }
    static var cellularOnShortcutName: String { shortcutName("LCCellularJITOnShortcutName", defaultCellularOnShortcutName) }

    /// True when a Wi-Fi interface is up (LocalDevVPN's utun doesn't count).
    static func isOnWiFi() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let once = OnceFlag()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                let wifi = path.availableInterfaces.contains { $0.type == .wifi || $0.type == .wiredEthernet }
                monitor.cancel()
                continuation.resume(returning: wifi)
            }
            monitor.start(queue: DispatchQueue(label: "xyz.litnis.union.wifi-check"))
        }
    }

    /// Can we open a TCP connection to the device's own lockdownd through LocalDevVPN?
    static func isDeviceReachable(timeout: TimeInterval = 2) async -> Bool {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(host: "10.7.0.1", port: 62078, using: .tcp)
            let once = OnceFlag()
            let finish: (Bool) -> Void = { ok in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: ok)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                case .waiting: finish(false)
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "xyz.litnis.union.lockdown-probe"))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    /// Runs a shortcut and waits until LiveContainer is back in front.
    @MainActor
    private static func runShortcut(named name: String) async -> Bool {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "x-callback-url"
        components.path = "/run-shortcut"
        let back = "\(UserDefaults.lcAppUrlScheme() ?? "union")://cellular-jit-done"
        components.queryItems = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "x-success", value: back),
            URLQueryItem(name: "x-error", value: back),
            URLQueryItem(name: "x-cancel", value: back),
        ]
        guard let url = components.url, await UIApplication.shared.open(url) else { return false }

        // Wait for: leave LiveContainer, then come back (or give up after 30 s).
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                if UIApplication.shared.applicationState == .active {
                    for await _ in NotificationCenter.default.notifications(named: UIApplication.didEnterBackgroundNotification) { break }
                }
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) { break }
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// Makes the device reachable through LocalDevVPN. On Wi-Fi this is a
    /// quick check. On cellular it runs the data-off shortcut and returns true,
    /// meaning the caller must call `restoreCellular` when done.
    static func ensureDeviceReachable(log: @escaping (String) -> Void) async throws -> Bool {
        if await isDeviceReachable(timeout: 1) { return false }
        if await isOnWiFi() {
            throw "Can't reach this device through LocalDevVPN. Make sure LocalDevVPN is connected, then try again."
        }
        guard cellularShortcutEnabled else {
            throw "JIT on cellular needs mobile data turned off briefly. Turn on \"Cellular: use SideStore's data shortcuts\" in Settings → JIT, or connect to Wi-Fi."
        }
        log("No Wi-Fi: running \"\(cellularOffShortcutName)\"...")
        guard await runShortcut(named: cellularOffShortcutName) else {
            throw "Couldn't run the \"\(cellularOffShortcutName)\" shortcut. It's the same one SideStore's Cellular Refresh uses; check it exists in the Shortcuts app."
        }
        // Poll quickly so we attach as soon as the route is up.
        for _ in 0..<40 {
            if await isDeviceReachable(timeout: 0.5) {
                log("Device reachable with data off.")
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        await restoreCellular(log: log)
        throw "Mobile data was turned off, but the device still isn't reachable through LocalDevVPN. Check LocalDevVPN is connected, then try again."
    }

    static func restoreCellular(log: @escaping (String) -> Void) async {
        log("Turning mobile data back on with \"\(cellularOnShortcutName)\"...")
        _ = await runShortcut(named: cellularOnShortcutName)
    }

    /// Reachability check, `enable`, then mobile data back on if it was turned off.
    static func enableReachable(pid: Int32, scriptBase64: String?, logName: String? = nil, log: @escaping (String) -> Void) async throws {
        let jitLog = LCJITLog.continueLogNamed(logName ?? "", title: "LiveContainer")!
        let logged: (String) -> Void = { message in
            jitLog.add(message)
            log(message)
        }
        logged("Request for pid \(pid) (script: \(scriptBase64?.isEmpty == false ? "custom" : "universal")).")
        var turnedDataOff = false
        do {
            turnedDataOff = try await ensureDeviceReachable(log: logged)
            try await enable(pid: pid, scriptBase64: scriptBase64, log: logged)
        } catch {
            if turnedDataOff { await restoreCellular(log: logged) }
            throw jitLog.finishWithError(error.localizedDescription) ?? error.localizedDescription
        }
        if turnedDataOff { await restoreCellular(log: logged) }
        _ = jitLog.finishWithError(nil)
    }

    /// Attaches to `pid` and enables JIT. Where TXM is present the call keeps
    /// the script attached until the guest detaches (or exits), so it can take
    /// as long as the guest runs.
    static func enable(pid: Int32, scriptBase64: String?, log: @escaping (String) -> Void) async throws {
        guard hasPairingFile else {
            throw "Import a pairing file first: Settings → JIT → Built-in StikJIT → Import Pairing File."
        }
        let fn = try symbol("lc_stikjit_enable", as: EnableFn.self)
        let forceScript = LCUtils.appGroupUserDefault.bool(forKey: "LCBuiltInStikJITForceScript")
        let box = Unmanaged.passRetained(LogBox(log))
        defer { box.release() }

        // Keep LiveContainer alive briefly if it is sent to the background
        // while the debugger is being attached.
        let bgTask = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "Built-in StikJIT")
        }
        defer {
            Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTask) }
        }

        try await run {
            pairingFileURL.path.withCString { pairing in
                ddiDirectory.path.withCString { ddi in
                    if let scriptBase64, !scriptBase64.isEmpty {
                        return scriptBase64.withCString { script in
                            consume(fn(pid, pairing, ddi, script, forceScript, box.toOpaque(), logTrampoline))
                        }
                    }
                    return consume(fn(pid, pairing, ddi, nil, forceScript, box.toOpaque(), logTrampoline))
                }
            }
        }
    }
}
