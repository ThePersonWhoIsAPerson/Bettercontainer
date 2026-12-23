//
//  LCSettingsView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UserNotifications
import UniformTypeIdentifiers

enum JITEnablerType : Int, CaseIterable, Identifiable {
    var id: Int { rawValue }
    case SideJITServer = 0
    case StikJIT = 1
    case JITStreamerEBLegacy = 2
    case StikJITLC = 3
    case SideStore = 4
    case StosDebug = 5
    case StosDebugLC = 6
    case BuiltInStikJIT = 7
    
    var displayName: String {
        switch self {
        case .BuiltInStikJIT: "Built-in StikJIT (no app switching)"
        case .StikJIT: "StikDebug"
        case .StikJITLC: "StikDebug (Another LiveContainer/Multitask)"
        case .StosDebug: "StosDebug"
        case .StosDebugLC: "StosDebug (Another LiveContainer/Multitask)"
        case .SideStore: "SideStore"
        case .JITStreamerEBLegacy: "JitStreamer-EB (Relaunch)"
        case .SideJITServer: "SideJITServer/JITStreamer 2.0"
        }
    }
}

struct LCSettingsView: View {
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""

    @State private var certificateDataFound = false
    
    @StateObject private var certificateImportAlert = YesNoHelper()
    @StateObject private var certificateImportFromBuiltInSideStoreAlert = YesNoHelper()
    @StateObject private var certificateRemoveAlert = YesNoHelper()
    @StateObject private var certificateImportFileAlert = AlertHelper<URL>()
    @StateObject private var certificateImportPasswordAlert = InputHelper()
    
    @AppStorage("LCFrameShortcutIcons") var frameShortIcon = false
    @AppStorage("LCSwitchAppWithoutAsking") var silentSwitchApp = false
    @AppStorage("LCOpenWebPageWithoutAsking") var silentOpenWebPage = false
    @AppStorage("LCDontSignApp", store: LCUtils.appGroupUserDefault) var dontSignApp = false
    @AppStorage("LCStrictHiding", store: LCUtils.appGroupUserDefault) var strictHiding = false
    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) var dynamicColors = true
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false
    
    @AppStorage("LCSideJITServerAddress", store: LCUtils.appGroupUserDefault) var sideJITServerAddress : String = ""
    @AppStorage("LCDeviceUDID", store: LCUtils.appGroupUserDefault) var deviceUDID: String = ""
    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) var JITEnabler: JITEnablerType = .BuiltInStikJIT
    @AppStorage("LCBuiltInStikJITForceScript", store: LCUtils.appGroupUserDefault) var builtInJITForceScript = false
    @State private var builtInJITPairingImporterShown = false
    @State private var builtInJITHasPairingFile = LCBuiltInJIT.hasPairingFile
    @State private var builtInJITStatus = ""
    @State private var builtInJITPreparing = false
    @AppStorage("LCCellularJITShortcutEnabled", store: LCUtils.appGroupUserDefault) var cellularJITShortcutEnabled = true
    @AppStorage("LCJITLogMode", store: LCUtils.appGroupUserDefault) var jitLogMode = 0
    @AppStorage("LCCellularJITOffShortcutName", store: LCUtils.appGroupUserDefault) var cellularJITOffShortcutName = LCBuiltInJIT.defaultCellularOffShortcutName
    @AppStorage("LCCellularJITOnShortcutName", store: LCUtils.appGroupUserDefault) var cellularJITOnShortcutName = LCBuiltInJIT.defaultCellularOnShortcutName
    @State private var cellularJITHelpShown = false
    @State private var pairingSheetShown = false
    @AppStorage(UnionAutoRefreshManager.enabledKey) var autoRefreshEnabled = true
    @AppStorage(UnionAutoRefreshManager.daysKey) var autoRefreshDays = 2
    
    @State var store : Store = .Unknown
    
    @AppStorage("LCLoadTweaksToSelf") var injectToLCItelf = false
    @AppStorage("LCIgnoreJITOnLaunch") var ignoreJITOnLaunch = false
    @AppStorage("LCSelected32BitEmulator", store: LCUtils.appGroupUserDefault) var selected32BitEmulator : String = ""
    @AppStorage("LCKeepSelectedWhenQuit") var keepSelectedWhenQuit = false
    @AppStorage("LCWaitForDebugger") var waitForDebugger = false
    @AppStorage("LCSharePrivateDataWithLiveProcess") var sharePrivateDataWithLiveProcess = false
    @AppStorage("BKNoWatchdogs") var disableLiveProcessWatchdog = false
    
    @EnvironmentObject private var sharedModel : SharedModel
    
    @State private var isViewAppeared = false
    
    let storeName = LCUtils.getStoreName()
    
    init() {
        _certificateDataFound = State(initialValue: LCSharedUtils.certificatePassword() != nil)
        _store = State(initialValue: LCUtils.store())
    }
    
    var body: some View {
        NavigationView {
            Form {
                Section {
                    statusCard
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                Section {
                    if sharedModel.multiLCStatus != 2 || (store != .Unknown && store != .ADP) || LCUtils.isAppGroupAltStoreLike() {
                        settingsRow("Account & Signing", icon: "person.crop.circle.fill", color: .blue,
                                    subtitle: certificateDataFound ? "Certificate ready" : "Set up signing") { accountPage }
                    }
                    settingsRow("Pairing & JIT", icon: "bolt.fill", color: .orange, subtitle: jitSubtitle) { jitPage }
                } header: {
                    Text("Setup")
                }

                Section {
                    settingsRow("Apps & Launching", icon: "square.stack.3d.up.fill", color: .purple,
                                subtitle: "Multitasking, signing, hiding") { appsPage }
                    settingsRow("Permissions", icon: "hand.raised.fill", color: .green,
                                subtitle: "What each app may use") {
                        LCAppPermissionsView()
                    }
                    settingsRow("Appearance", icon: "paintbrush.fill", color: .pink,
                                subtitle: "Colours and icons") { appearancePage }
                } header: {
                    Text("Apps")
                }

                Section {
                    settingsRow("Storage & Data", icon: "internaldrive.fill", color: .gray,
                                subtitle: "Space used, backups, clean-up") { storagePage }
                }

                Section {
                    settingsRow("About Union", icon: "info.circle.fill", color: .indigo, subtitle: nil) { aboutPage }
                    if sharedModel.developerMode {
                        settingsRow("Developer", icon: "hammer.fill", color: .red, subtitle: "Debug options") { developerPage }
                    }
                }

                VStack{
                    Text(LCUtils.getVersionInfo())
                        .foregroundStyle(.gray)
                        .onTapGesture(count: 5) {
                            sharedModel.developerMode = true
                        }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background(Color(UIColor.systemGroupedBackground))
                    .listRowInsets(EdgeInsets())
            }
            .navigationBarTitle("lc.tabView.settings".loc)
        }
        .fileImporter(isPresented: $builtInJITPairingImporterShown, allowedContentTypes: [.propertyList, .data, .item]) { result in
            switch result {
            case .success(let url):
                do {
                    try LCBuiltInJIT.importPairingFile(from: url)
                    builtInJITHasPairingFile = true
                    builtInJITStatus = ""
                    successInfo = "Pairing file imported."
                    successShow = true
                } catch {
                    errorInfo = "Could not import the pairing file: \(error.localizedDescription)"
                    errorShow = true
                }
            case .failure(let error):
                errorInfo = error.localizedDescription
                errorShow = true
            }
        }
        .sheet(isPresented: $pairingSheetShown, onDismiss: {
            builtInJITHasPairingFile = LCBuiltInJIT.hasPairingFile
        }) {
            UnionPairingView()
        }
        .alert("lc.common.error".loc, isPresented: $errorShow){
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow){
        } message: {
            Text(successInfo)
        }
        .alert("lc.settings.importCertificate".loc, isPresented: $certificateImportAlert.show) {
            Button {
                certificateImportAlert.close(result: true)
            } label: {
                Text("lc.common.ok".loc)
            }

            Button("lc.common.cancel".loc, role: .cancel) {
                certificateImportAlert.close(result: false)
            }
        } message: {
            Text("lc.settings.importCertificateDesc".loc)
        }
        .alert("lc.settings.removeCertificate".loc, isPresented: $certificateRemoveAlert.show) {
            Button(role: .destructive) {
                certificateRemoveAlert.close(result: true)
            } label: {
                Text("lc.common.ok".loc)
            }

            Button("lc.common.cancel".loc, role: .cancel) {
                certificateRemoveAlert.close(result: false)
            }
        } message: {
            Text("lc.settings.removeCertificateDesc".loc)
        }
        .alert("lc.settings.importCertFromBuiltinSideStore".loc, isPresented: $certificateImportFromBuiltInSideStoreAlert.show) {
            Button {
                certificateImportFromBuiltInSideStoreAlert.close(result: true)
            } label: {
                Text("lc.common.ok".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                certificateImportFromBuiltInSideStoreAlert.close(result: false)
            }
        } message: {
            Text("lc.settings.importCertFromBuiltinSideStoreDesc".loc)
        }
        .betterFileImporter(isPresented: $certificateImportFileAlert.show, types: [.p12], multiple: false, callback: { fileUrls in
            certificateImportFileAlert.close(result: fileUrls[0])
        }, onDismiss: {
            certificateImportFileAlert.close(result: nil)
        })
        .textFieldAlert(
            isPresented: $certificateImportPasswordAlert.show,
            title: "lc.settings.importCertificateInputPassword".loc,
            text: $certificateImportPasswordAlert.initVal,
            placeholder: "",
            action: { newText in
                certificateImportPasswordAlert.close(result: newText)
            },
            actionCancel: {_ in
                certificateImportPasswordAlert.close(result: nil)
                certificateImportPasswordAlert.show = false
            }
        )
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear() {
            if !isViewAppeared {
                guard sharedModel.selectedTab == .settings, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.deepLink) { link in
            guard sharedModel.selectedTab == .settings, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
    }
    
    // MARK: Union settings layout

    private func settingsRow<Destination: View>(_ title: String, icon: String, color: Color, subtitle: String?,
                                                @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var pairingSummary: String {
        let fm = FileManager.default
        if fm.isReadableFile(atPath: LCBuiltInJIT.sideStoreRemotePairingURL.path) { return "Remote, shared" }
        if fm.isReadableFile(atPath: LCBuiltInJIT.sideStoreLockdownPairingURL.path) { return "Lockdown, shared" }
        if builtInJITHasPairingFile { return "Imported" }
        return "Missing"
    }

    private var jitSubtitle: String {
        if JITEnabler == .BuiltInStikJIT {
            return builtInJITHasPairingFile ? "Built-in StikJIT, ready" : "Built-in StikJIT, needs pairing"
        }
        return JITEnabler.displayName
    }

    private var unionIcon: UIImage? {
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let name = files.last,
           let image = UIImage(named: name) {
            return image
        }
        return nil
    }

    private var statusCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                Group {
                    if let unionIcon {
                        Image(uiImage: unionIcon).resizable()
                    } else {
                        Image(systemName: "circle.circle.fill").resizable().foregroundColor(.accentColor)
                    }
                }
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Union")
                        .font(.system(size: 22, weight: .bold))
                    Text("LiveContainer + SideStore + StikDebug")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                statusChip("Signing", ok: certificateDataFound)
                statusChip("Pairing", ok: builtInJITHasPairingFile)
                statusChip("JIT", ok: JITEnabler != .BuiltInStikJIT || builtInJITHasPairingFile)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func statusChip(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundColor(ok ? .green : .orange)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Capsule().fill(Color(.tertiarySystemFill)))
    }

    private var accountPage: some View {
        Form {
                Section {
                    Button {
                        LCUtils.openSideStore()
                    } label: {
                        Label("Open SideStore", systemImage: "arrow.up.forward.app")
                    }
                } header: {
                    Text("Apple Account")
                } footer: {
                    Text("Sign in, install and refresh Home Screen apps in SideStore. Union reads the certificate from SideStore so both sign with the same one.")
                }
                Section {
                    Toggle(isOn: $autoRefreshEnabled) {
                        Text("Refresh Apps Automatically")
                    }
                    if autoRefreshEnabled {
                        Stepper(value: $autoRefreshDays, in: 1...6) {
                            Text(autoRefreshDays == 1 ? "When 1 day is left" : "When \(autoRefreshDays) days are left")
                        }
                    }
                } header: {
                    Text("Automatic Refresh")
                } footer: {
                    Text("When you open Union and a Home Screen app is about to expire, Union refreshes all your apps in the background. For refreshes while Union is closed, add the Refresh All Apps action to a daily automation in the Shortcuts app.")
                }
                if sharedModel.multiLCStatus != 2 {
                    Section{
                        if !certificateDataFound {
                            Button {
                                Task{ await importCertificate() }
                            } label: {
                                Text("lc.settings.importCertificate".loc)
                            }
                        } else {
                            Button {
                                Task{ await removeCertificate() }
                            } label: {
                                Text("lc.settings.removeCertificate".loc)
                            }
                        }
                        if store == .AltStore || store == .SideStore {
                            Button {
                                Task{ await importCertificateFromSideStore() }
                            } label: {
                                if certificateDataFound {
                                    Text("lc.settings.refreshCertificateFromStore %@".localizeWithFormat(storeName))
                                } else {
                                    Text("lc.settings.importCertificateFromStore %@".localizeWithFormat(storeName))
                                }
                            }
                        }
                        
                        NavigationLink {
                            LCJITLessDiagnoseView()
                        } label: {
                            Text("lc.settings.jitlessDiagnose".loc)
                        }

                    } header: {
                        Text("lc.settings.jitLess".loc)
                    } footer: {
                        Text("lc.settings.jitLessDesc".loc)
                    }
                }
                if (store != .Unknown && store != .ADP) || LCUtils.isAppGroupAltStoreLike() {
                    Section{
                        NavigationLink {
                            LCMultiLCManagementView()
                        } label: {
                            if sharedModel.multiLCStatus == 0 {
                                Text("lc.settings.multiLC".loc)
                            } else if sharedModel.multiLCStatus == 2 {
                                Text("lc.settings.multiLCIsSecond".loc)
                            }
                            
                        }
                        .disabled(sharedModel.multiLCStatus == 2)
                        
                        if(sharedModel.multiLCStatus == 2) {
                            NavigationLink {
                                LCJITLessDiagnoseView()
                            } label: {
                                Text("lc.settings.jitlessDiagnose".loc)
                            }
                        }
                    } footer: {
                        Text("lc.settings.multiLCDesc".loc)
                    }
                }
        }
        .navigationTitle("Account & Signing")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var jitPage: some View {
        Form {
                Section {
                    HStack {
                        Text("Pairing file")
                        Spacer()
                        Text(pairingSummary)
                            .foregroundColor(pairingSummary == "Missing" ? .red : .secondary)
                    }
                    Button {
                        pairingSheetShown = true
                    } label: {
                        Label(UnionPairingService.hasRemotePairingFile ? "Pair Again" : "Pair This iPhone", systemImage: "link.badge.plus")
                    }
                } header: {
                    Text("Shared pairing")
                } footer: {
                    Text("Union makes the pairing file on this iPhone, no computer needed, and uses it for both SideStore and StikJIT. You can also import one below.")
                }
                Section {
                    if JITEnabler == .SideJITServer || JITEnabler == .JITStreamerEBLegacy {
                        HStack {
                            Text("lc.settings.JitAddress".loc)
                            Spacer()
                            TextField(JITEnabler == .SideJITServer ? "http://x.x.x.x:8080" : "http://[fd00::]:9172", text: $sideJITServerAddress)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    if JITEnabler == .SideJITServer {
                        HStack {
                            Text("lc.settings.JitUDID".loc)
                            Spacer()
                            TextField("", text: $deviceUDID)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    Picker(selection: $JITEnabler) {
                        ForEach(JITEnablerType.allCases) { enablerType in
                            Text(enablerType.displayName).tag(enablerType)
                        }
                    } label: {
                        Text("lc.settings.jitEnabler".loc)
                    }
                    if JITEnabler == .BuiltInStikJIT {
                        builtInStikJITRows
                    }

                } header: {
                    Text("JIT")
                } footer: {
                    if JITEnabler == .BuiltInStikJIT {
                        Text("Built-in StikJIT enables JIT inside LiveContainer without opening StikDebug. Requires iOS 17.4+, Developer Mode, a pairing file and LocalDevVPN connected. JIT apps always open as a LiveProcess, so keep LiveContainer open (multitask window mode is recommended) while using them. JIT needs Wi-Fi (any network, internet not required): iOS blocks the debug connection on cellular. Optionally, LiveContainer can toggle Airplane Mode briefly through a Shortcut to get around this; it is off by default.")
                    } else {
                        Text("lc.settings.JitDesc".loc)
                    }
                }
        }
        .navigationTitle("Pairing & JIT")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var appsPage: some View {
        Form {
                if #available(iOS 16.1, *) {
                    Section {
                        NavigationLink {
                            LCMultitaskSettingView()
                        } label: {
                            Text("lc.appBanner.multitask".loc)
                        }
                    } footer: {
                        Text("lc.settings.multitaskDesc".loc)
                    }
                }
                Section {
                    Picker(selection: $selected32BitEmulator) {
                        ForEach(sharedModel.arm32EmuApps, id: \.self) { app in
                            Text("lc.common.none".loc).tag("")
                            Text(app.appInfo.displayName()).tag(app.appInfo.relativeBundlePath!)
                        }
                    } label: {
                        Text("lc.settings.selected32BitEmulator".loc)
                    }
                }
                Section{
                    Toggle(isOn: $frameShortIcon) {
                        Text("lc.settings.FrameIcon".loc)
                    }
                } header: {
                    Text("lc.common.miscellaneous".loc)
                } footer: {
                    Text("lc.settings.FrameIconDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $silentSwitchApp) {
                        Text("lc.settings.silentSwitchApp".loc)
                    }
                } footer: {
                    Text("lc.settings.silentSwitchAppDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $silentOpenWebPage) {
                        Text("lc.settings.silentOpenWebPage".loc)
                    }
                } footer: {
                    Text("lc.settings.silentOpenWebPageDesc".loc)
                }
                
                if sharedModel.isHiddenAppUnlocked {
                    Section {
                        Toggle(isOn: $strictHiding) {
                            Text("lc.settings.strictHiding".loc)
                        }
                    } footer: {
                        Text("lc.settings.strictHidingDesc".loc)
                    }
                }
                
                Section {
                    Toggle(isOn: $dontSignApp) {
                        Text("lc.settings.dontSign".loc)
                    }
                } footer: {
                    Text("lc.settings.dontSignDesc".loc)
                }
        }
        .navigationTitle("Apps & Launching")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var appearancePage: some View {
        Form {
                Section{
                    Toggle(isOn: $dynamicColors) {
                        Text("lc.settings.dynamicColors".loc)
                    }
                    if #available(iOS 18.0, *) {
                        Toggle(isOn: $darkModeIcon) {
                            Text("lc.settings.darkModeIcon".loc)
                        }
                    }
                    
                } header: {
                    Text("lc.settings.interface".loc)
                } footer: {
                    Text("lc.settings.dynamicColors.desc".loc)
                }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var storagePage: some View {
        Form {
                Section {
                    if sharedModel.multiLCStatus != 2 {
                        NavigationLink {
                            LCStorageManagementView()
                        } label: {
                            Text("lc.settings.storageManagement".loc)
                        }
                    }
                    NavigationLink {
                        LCDataManagementView()
                    } label: {
                        Text("lc.settings.dataManagement".loc)
                    }
                }
                Section {
                    Button {
                        clearNotifications()
                    } label: {
                        Text("lc.settings.clearNotifications".loc)
                    }
                }
        }
        .navigationTitle("Storage & Data")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var aboutPage: some View {
        Form {
                Section {
                    Text("Union combines LiveContainer, SideStore and StikDebug into one app.")
                        .font(.subheadline)
                } header: {
                    Text("Union")
                }
                Section {
                    HStack {
                        Image("GitHub")
                        Button("LiveContainer/LiveContainer") {
                            openGitHub()
                        }
                    }
                    HStack {
                        Image("Twitter")
                        Button("khanhduytran0") {
                            openTwitter()
                        }
                    }
                    HStack {
                        Image("GitHub")
                        Button("Huge_Black") {
                            openGitHub2()
                        }
                    }
                } header: {
                    Text("lc.settings.about".loc)
                } footer: {
                    Text("lc.settings.warning".loc)
                }
        }
        .navigationTitle("About Union")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var developerPage: some View {
        Form {
                if sharedModel.developerMode {
                    Section {
                        Toggle(isOn: $injectToLCItelf) {
                            Text("lc.settings.injectLCItself".loc)
                        }
                        Toggle(isOn: $ignoreJITOnLaunch) {
                            Text("Ignore JIT on Launching App")
                        }
                        Toggle(isOn: $keepSelectedWhenQuit) {
                            Text("Keep Selected App when Quit")
                        }
                        Toggle(isOn: $waitForDebugger) {
                            Text("Wait For Debugger")
                        }
                        Toggle(isOn: $sharePrivateDataWithLiveProcess) {
                            Text("Allow Private Data access from LiveProcess")
                        }
                        Toggle(isOn: $disableLiveProcessWatchdog) {
                            Text("Disable LiveProcess watchdog termination")
                        }
                        Button {
                            export()
                        } label: {
                            Text("Export Cert")
                        }
                        Button {
                            exportDyld()
                        } label: {
                            Text("Export Dyld")
                        }
                        Button {
                            Task { await nukeSideStore() }
                        } label: {
                            Text("Nuke SideStore")
                        }
                        Button {
                            exportMainBundle()
                        } label: {
                            Text("Export Main Bundle")
                        }
                        Button {
                            resetSymbolOffsets()
                        } label: {
                            Text("Reset Symbol Offsets")
                        }
                        Button {
                            presentFLEXOverlay()
                        } label: {
                            Text("Show FLEX Overlay")
                        }
                        .disabled(NSClassFromString("FLEXManager") == nil)
                    } header: {
                        Text("Developer Settings")
                    } footer: {
                        Text("lc.settings.injectLCItselfDesc".loc)
                    }
                }
        }
        .navigationTitle("Developer")
        .navigationBarTitleDisplayMode(.inline)
    }

    func openGitHub() {
        UIApplication.shared.open(URL(string: "https://github.com/LiveContainer/LiveContainer")!)
    }
    
    func openGitHub2() {
        UIApplication.shared.open(URL(string: "https://github.com/hugeBlack")!)
    }
    
    func openTwitter() {
        UIApplication.shared.open(URL(string: "https://twitter.com/khanhduytran0")!)
    }

    func clearNotifications() {
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.removeAllDeliveredNotifications()
        notificationCenter.removeAllPendingNotificationRequests()
        if #available(iOS 16.0, *) {
            notificationCenter.setBadgeCount(0)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }

    func export() {
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        
        // 1. Copy embedded.mobileprovision from the main bundle to Documents
        if let embeddedURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            let destinationURL = documentsURL.appendingPathComponent("embedded.mobileprovision")
            do {
                try fileManager.copyItem(at: embeddedURL, to: destinationURL)
                print("Successfully copied embedded.mobileprovision to Documents.")
            } catch {
                print("Error copying embedded.mobileprovision: \(error)")
            }
        } else {
            print("embedded.mobileprovision not found in the main bundle.")
        }
        
        // 2. Read "certData" from UserDefaults and save to cert.p12 in Documents
        if let certData = LCUtils.certificateData() {
            let certFileURL = documentsURL.appendingPathComponent("cert.p12")
            do {
                try certData.write(to: certFileURL)
                print("Successfully wrote certData to cert.p12 in Documents.")
            } catch {
                print("Error writing certData to cert.p12: \(error)")
            }
        } else {
            print("certData not found in UserDefaults.")
        }
        
        // 3. Read "certPassword" from UserDefaults and save to pass.txt in Documents
        if let certPassword = LCSharedUtils.certificatePassword() {
            let passwordFileURL = documentsURL.appendingPathComponent("pass.txt")
            do {
                try certPassword.write(to: passwordFileURL, atomically: true, encoding: .utf8)
                print("Successfully wrote certPassword to pass.txt in Documents.")
            } catch {
                print("Error writing certPassword to pass.txt: \(error)")
            }
        } else {
            print("certPassword not found in UserDefaults.")
        }
    }
    
    func exportMainBundle() {
        let url = Bundle.main.bundleURL
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied main bundle to Documents.")
        } catch {
            print("Error copying main bundle \(error)")
        }
    }
    
    func resetSymbolOffsets() {
        LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
    }
    
    func presentFLEXOverlay() {
        let manager = (NSClassFromString("FLEXManager") as? NSObject.Type)?.perform(NSSelectorFromString("sharedManager"))
            .takeUnretainedValue() as? NSObject
        manager?.perform(NSSelectorFromString("showExplorer"))
    }
    
    func importCertificate() async {
        guard let doImport = await certificateImportAlert.open(), doImport else {
            return
        }
        guard let certificateURL = await certificateImportFileAlert.open() else {
            return
        }
        guard let certificatePassword = await certificateImportPasswordAlert.open() else {
            return
        }
        let certificateData : Data
        do {
            certificateData = try Data(contentsOf: certificateURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
        
        guard let certTeamId = LCUtils.getCertTeamId(withKeyData: certificateData, password: certificatePassword),
              certTeamId == LCSharedUtils.teamIdentifier() else {
            errorInfo = "lc.settings.invalidCertError".loc
            errorShow = true
            return
        }

        LCUtils.appGroupUserDefault.set(certificateData, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(certificatePassword, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        certificateDataFound = true

        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
    }
    
    func importCertificateFromSideStore() async {
        if UserDefaults.sideStoreExist() {
            if let ans = await certificateImportFromBuiltInSideStoreAlert.open(), ans {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: "signingCertificate",
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecAttrService as String: "xyz.litnis.union",
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                
                guard status == errSecSuccess else {
                    if status == errSecItemNotFound {
                        errorInfo = "lc.settings.importCertFromBuiltinSideStore.certNotFounndErr".loc
                        errorShow = true
                    } else {
                        errorInfo = "Keychain read error: \(status)"
                        errorShow = true
                    }
                    return
                }
                
                guard let data = item as? Data else {
                    errorInfo = "Failed to decode certificate data"
                    errorShow = true
                    return
                }
                
                let passwordQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: "signingCertificatePassword",
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecAttrService as String: "xyz.litnis.union",
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                
                var passwordItem: CFTypeRef?
                let passwordStatus = SecItemCopyMatching(passwordQuery as CFDictionary, &passwordItem)
                var password = ""
                if passwordStatus == errSecSuccess,
                   let passwordData = passwordItem as? Data,
                   let pwd = String(data: passwordData, encoding: .utf8) {
                    password = pwd
                }
                
                onSideStoreCertificateCallback(certificateData: data, password: password)
                
                return
            }
        }
        
        let storeScheme : String
        if store == .AltStore {
            storeScheme = "altstore-classic"
        } else {
            storeScheme = "sidestore"
        }
        
        guard let url = URL(string: "\(storeScheme.lowercased())://certificate?callback_template=union%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29") else {
            errorInfo = "Failed to initialize certificate import URL."
            errorShow = true
            return
        }
        await UIApplication.shared.open(url)
    }
    func onSideStoreCertificateCallback(certificateData: Data, password: String) {
        LCUtils.appGroupUserDefault.set(certificateData, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        certificateDataFound = true
    }
    
    func removeCertificate() async {
        guard let doRemove = await certificateRemoveAlert.open(), doRemove else {
            return
        }

        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateUpdateDate")
        certificateDataFound = false

        UserDefaults.standard.set(nil, forKey: "LCAppGroupID")
    }
    
    func nukeSideStore() async {
        guard let doRemove = await certificateRemoveAlert.open(), doRemove else {
            return
        }
        do {
            let fm = FileManager.default
            let sidestoreAppGroupURL = LCPath.lcGroupDocPath.deletingLastPathComponent()
            try fm.removeItem(at: sidestoreAppGroupURL.appendingPathComponent("Database"))
            try fm.removeItem(at: sidestoreAppGroupURL.appendingPathComponent("Apps"))
        } catch {
            print("wtf \(error)")
        }
    }
    
    func exportDyld() {
        let url = URL(fileURLWithPath: "/usr/lib/dyld")
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied dyld to Documents.")
        } catch {
            print("Error copying dyld \(error)")
        }
    }
    
    func handleURL(url: URL) {
        if url.host == "certificate" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
                guard let encodedCert = queryItems["cert"]?.removingPercentEncoding,
                      let password = queryItems["password"],
                      let certData = Data(base64Encoded: encodedCert)
                else { return }
                
                onSideStoreCertificateCallback(certificateData: certData, password: password)
                
            }
        }
    }
}


// MARK: - Built-in StikJIT settings rows
extension LCSettingsView {
    @ViewBuilder
    var builtInStikJITRows: some View {
        Button {
            builtInJITPairingImporterShown = true
        } label: {
            HStack {
                Text("Import Pairing File")
                Spacer()
                Text(builtInJITHasPairingFile ? "Imported" : "Missing")
                    .foregroundColor(builtInJITHasPairingFile ? .green : .red)
            }
        }
        Button {
            builtInJITPreparing = true
            builtInJITStatus = "Starting..."
            Task {
                do {
                    try await LCBuiltInJIT.prepare { message in
                        Task { @MainActor in builtInJITStatus = message }
                    }
                    await MainActor.run { builtInJITStatus = "Ready" }
                } catch {
                    await MainActor.run { builtInJITStatus = error.localizedDescription }
                }
                await MainActor.run { builtInJITPreparing = false }
            }
        } label: {
            HStack {
                Text("Prepare JIT")
                Spacer()
                if builtInJITPreparing { ProgressView() }
            }
        }
        .disabled(builtInJITPreparing || !builtInJITHasPairingFile)
        if !builtInJITStatus.isEmpty {
            Text(builtInJITStatus)
                .font(.footnote)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
        HStack {
            Text("TXM/SPTM")
            Spacer()
            Text(LCBuiltInJIT.txmStatus).foregroundColor(.secondary)
        }
        Toggle(isOn: $builtInJITForceScript) {
            Text("Force JIT Script")
        }
        Picker(selection: $jitLogMode) {
            Text("Only when JIT fails").tag(0)
            Text("Every attempt").tag(1)
            Text("Off").tag(2)
        } label: {
            Text("Save JIT logs")
        }
        NavigationLink {
            LCJITLogsView()
        } label: {
            Text("JIT Logs")
        }
        Toggle(isOn: $cellularJITShortcutEnabled) {
            Text("Cellular: use SideStore's data shortcuts")
        }
        if cellularJITShortcutEnabled {
            HStack {
                Text("Data off shortcut")
                Spacer()
                TextField(LCBuiltInJIT.defaultCellularOffShortcutName, text: $cellularJITOffShortcutName)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            HStack {
                Text("Data on shortcut")
                Spacer()
                TextField(LCBuiltInJIT.defaultCellularOnShortcutName, text: $cellularJITOnShortcutName)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            Button {
                cellularJITHelpShown = true
            } label: {
                Text("About cellular JIT")
            }
            .alert("Cellular JIT", isPresented: $cellularJITHelpShown) {
                Button("lc.common.ok".loc, role: .cancel) { }
            } message: {
                Text("""
                Without Wi-Fi, LiveContainer runs "\(cellularJITOffShortcutName)", attaches JIT, then runs "\(cellularJITOnShortcutName)". These are the same shortcuts SideStore's Cellular Refresh uses, so if that works, this does too. Mobile data is off for a few seconds. Keep LocalDevVPN connected.
                """)
            }
        }
        Button(role: .destructive) {
            do {
                try LCBuiltInJIT.resetDDI()
                builtInJITStatus = ""
                successInfo = "Developer Disk Image cache cleared. It will download again on next use."
                successShow = true
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
        } label: {
            Text("Reset Developer Disk Image")
        }
    }
}
