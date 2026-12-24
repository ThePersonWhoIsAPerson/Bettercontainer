//
//  TabView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI

struct LCTabView: View {
    @State var errorShow = false
    @State var crashReportShow = false
    @State var errorInfo = ""
    
    @EnvironmentObject var sharedModel : SharedModel
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @State var shouldToggleMainWindowOpen = false
    @Environment(\.scenePhase) var scenePhase
    @StateObject var downloadHelper = DownloadHelper()
    @State private var pairingOfferShown = false
    @ObservedObject private var account = UnionAccount.shared

    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    
    var body: some View {
        TabView(selection: $sharedModel.selectedTab) {
            if DataManager.shared.model.multiLCStatus != 2 {
                LCBrowseView()
                    .tabItem {
                        Label("Browse", systemImage: "bag.fill")
                    }
                    .tag(LCTabIdentifier.browse)
            }
            LCAppListView()
                .tabItem {
                    Label("lc.tabView.apps".loc, systemImage: "square.stack.3d.up.fill")
                }
                .tag(LCTabIdentifier.apps)
            if DataManager.shared.model.multiLCStatus != 2 {
                UnionJITView()
                    .tabItem {
                        Label("JIT", systemImage: "bolt.fill")
                    }
                    .tag(LCTabIdentifier.jit)
            }
            
            LCSettingsView()
                .tabItem {
                    Label("lc.tabView.settings".loc, systemImage: "gearshape.fill")
                }
                .tag(LCTabIdentifier.settings)
        }
        .sheet(isPresented: $pairingOfferShown) {
            UnionPairingView()
        }
        .sheet(item: $account.question) { question in
            UnionQuestionView(question: question)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                Task { await UnionUpdater.shared.check() }
                UnionInstallRequests.shared.check()
                UnionAppList.saveIfNeeded()
            }
        }
        .onChange(of: account.isSignedIn) { signedIn in
            if signedIn { offerPairingAfterSignInIfNeeded() }
        }
        .modifier(UnionInstallRequestAlert())
        .downloadAlert(helper: downloadHelper)
        .environmentObject(downloadHelper)
        .alert("lc.common.error".loc, isPresented: $errorShow){
            Button("lc.common.ok".loc, action: {
            })
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $crashReportShow) {
            NavigationView {
                ScrollView {
                    Text(errorInfo)
                        .font(.system(size: 12).monospaced())
                        .fixedSize(horizontal: false, vertical: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if #available(iOS 16.0, *) {
                            if let log = UserDefaults.lcShared().url(forKey: "LC32BitTranslationLayerLogFile") {
                                ShareLink(item: log)
                            } else {
                                ShareLink(item: errorInfo)
                            }
                        } else {
                            Button("lc.common.copy".loc) {
                                copyError()
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.ok".loc, action: {
                            crashReportShow = false
                        })
                    }
                }
                .navigationTitle("lc.common.error".loc)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task {
            closeDuplicatedWindow()
            applyBuiltInJITLaunchDefaults()
            offerPairingAfterSignInIfNeeded()
            checkLastLaunchError()
            checkTeamId()
            checkAndSaveBundleId()
            checkGetTaskAllow()
            checkPrivateContainerBookmark()
            UnionInstallRequests.shared.check()
            UnionAppList.saveIfNeeded()
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                if shouldToggleMainWindowOpen {
                    DataManager.shared.model.mainWindowOpened = false
                }
            }
        }
        .onOpenURL { url in
            dispatchURL(url: url)
        }
    }
    
    /// Union: once you sign in to your Apple Account and this iPhone isn't
    /// paired yet, open the one-time pairing sheet (once per account).
    func offerPairingAfterSignInIfNeeded() {
        guard DataManager.shared.model.multiLCStatus != 2, !pairingOfferShown,
              !UnionDevice.hasPairingFile, let email = UnionKeychain.load()?.email else { return }
        let key = "UnionPairingOfferedFor"
        guard UserDefaults.standard.string(forKey: key) != email else { return }
        UserDefaults.standard.set(email, forKey: key)
        pairingOfferShown = true
    }

    func dispatchURL(url: URL) {
        // Union: a package-manager scheme (sileo://, cydia://, zbra://, …) that iOS
        // routed to us because we declare it. Hand it to the guest app that owns the
        // scheme, carrying the original URL through so e.g. "Add to Sileo" works.
        if let routing = UnionURLSchemes.routing(for: url, apps: sharedModel.apps + sharedModel.hiddenApps) {
            sharedModel.selectedTab = .apps
            sharedModel.deepLink = routing.deepLink
            return
        }
        if url.host?.lowercased() == "enable-jit" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if items.contains(where: { $0.name == "pid" }) {
                enableJITFromURL(url)
            } else {
                _ = UnionJIT.shared.handle(url: url)
            }
            return
        }
        if url.host?.lowercased() == "union-install" {
            UnionInstallRequests.shared.check()
            return
        }
        if url.host?.lowercased() == "launch-app", UnionJIT.shared.handle(url: url) {
            return
        }
        repeat {
            if url.isFileURL {
                sharedModel.selectedTab = .apps
                break
            }
            
            guard let host = url.host?.lowercased() else {
                return
            }
            
            switch host {
            case "livecontainer-launch", "install", "open-web-page", "open-url":
                sharedModel.selectedTab = .apps
            case "certificate":
                sharedModel.selectedTab = .settings
            case "source":
                sharedModel.selectedTab = .browse
            default:
                return
            }
            
        } while(false)

        sharedModel.deepLink = url
    }
    
    /// A guest app running as a LiveProcess asked for JIT (it opened
    /// stikdebug://enable-jit, which the guest hooks forward here).
    func enableJITFromURL(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let logName = items.first(where: { $0.name == "log" })?.value
        let pidValue = items.first(where: { $0.name == "pid" })?.value
        guard let pidStr = pidValue, let pid = Int32(pidStr), pid > 0 else {
            let jitLog = LCJITLog.continueLogNamed(logName ?? "", title: "LiveContainer")!
            showJITError(jitLog.finishWithError("The JIT request had no valid process id (\(pidValue ?? "none")).") ?? "")
            return
        }
        let script = items.first(where: { $0.name == "script-data" })?.value
        guard LCBuiltInJIT.isSelected else {
            let jitLog = LCJITLog.continueLogNamed(logName ?? "", title: "LiveContainer")!
            showJITError(jitLog.finishWithError("An app asked for JIT. Select Built-in StikJIT in Settings → JIT so LiveContainer can enable it automatically.") ?? "")
            return
        }
        // "Launch with JIT" may already have attached: nothing to do then.
        if Self.isProcessDebugged(pid) {
            let jitLog = LCJITLog.continueLogNamed(logName ?? "", title: "LiveContainer")!
            jitLog.add("pid \(pid) is already debugged (JIT already on).")
            _ = jitLog.finishWithError(nil)
            return
        }
        Task {
            do {
                try await LCBuiltInJIT.enableReachable(pid: pid, scriptBase64: script, logName: logName) { _ in }
            } catch {
                await MainActor.run { showJITError("Built-in StikJIT could not enable JIT: \(error.localizedDescription)") }
            }
        }
    }

    private func showJITError(_ message: String) {
        errorInfo = message
        errorShow = true
    }

    private typealias CsopsFn = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
    static func isProcessDebugged(_ pid: Int32) -> Bool {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") else { return false }
        let csops = unsafeBitCast(sym, to: CsopsFn.self)
        var flags: UInt32 = 0
        guard csops(pid, 0 /* CS_OPS_STATUS */, &flags, MemoryLayout<UInt32>.size) == 0 else { return false }
        return flags & 0x10000000 /* CS_DEBUGGED */ != 0
    }

    /// The previous build switched every app to multitask, full screen. JIT
    /// requests no longer need that, so put those settings back once.
    func applyBuiltInJITLaunchDefaults() {
        // A JIT launch that never reached the app must not trigger on the next one.
        for stale in ["LCBuiltInJITOnLaunch", "LCBuiltInJITOnLaunchScript", "LCBuiltInJITDataIsOff"] {
            UserDefaults.standard.removeObject(forKey: stale)
        }
        let key = "LCBuiltInJITLaunchDefaultsApplied"
        guard UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(false, forKey: "LCLaunchInMultitaskMode")
        UserDefaults.standard.set(false, forKey: "LCLaunchMultitaskMaximized")
        LCUtils.appGroupUserDefault.set(false, forKey: "LCMaxOneAppOnStage")
        LCUtils.appGroupUserDefault.set(false, forKey: "LCHideCollapsedDock")
        UserDefaults.standard.removeObject(forKey: key)
    }

    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }
    
    func checkLastLaunchError() {
        var errorStr = UserDefaults.standard.string(forKey: "error")
        
        if errorStr == nil && UserDefaults.standard.bool(forKey: "SigningInProgress") {
            errorStr = "lc.signer.crashDuringSignErr".loc
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }
        
        guard let errorStr else {
            return
        }
        UserDefaults.standard.removeObject(forKey: "error")
        errorInfo = errorStr
        crashReportShow = true
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if DataManager.shared.model.multiLCStatus != 2 {
                return
            }
            
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
            return
        }
        
        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }
        
        if DataManager.shared.model.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }
    
    func checkAndSaveBundleId() {
        if DataManager.shared.model.multiLCStatus == 2 {
            let scheme = UserDefaults.lcAppUrlScheme() ?? ""
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }
        
        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }
        
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil), let appIdentifier = value.takeRetainedValue() as? String else {
            errorInfo = "Unable to determine application-identifier"
            errorShow = true
            return
        }
        
        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }
        
        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }
        
        if(bundleId != correctBundleId) {
            errorInfo = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
            errorShow = true
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }
    
    func checkGetTaskAllow() {
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil), (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            errorInfo = "lc.settings.notDevCert".loc
            errorShow = true
            return
        }
    }
    
    func checkPrivateContainerBookmark() {
        if sharedModel.multiLCStatus == 2 {
            return
        }
        if LCUtils.appGroupUserDefault.object(forKey: "LCLaunchExtensionPrivateDocBookmark") != nil {
            return
        }
        
        guard let bookmark = LCUtils.bookmark(for: LCPath.docPath) else {
            errorInfo = "Failed to create bookmark for Documents folder?"
            errorShow = true
            return
        }
        LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionPrivateDocBookmark")
    }
}
