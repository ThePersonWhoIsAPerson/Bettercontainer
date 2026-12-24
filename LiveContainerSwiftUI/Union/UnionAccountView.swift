//
//  UnionAccountView.swift
//  LiveContainerSwiftUI
//
//  Settings → Account & Signing: Union's own Apple Account sign-in, anisette
//  choice, Union's own expiry, and automatic refresh. Plus the two-factor and
//  certificate prompts the engine asks for.
//

import SwiftUI

struct UnionAccountSection: View {
    @ObservedObject private var account = UnionAccount.shared
    @ObservedObject private var store = UnionHomeScreen.shared
    @State private var email = ""
    @State private var password = ""
    @State private var error: String?
    @State private var showAdd = false
    @AppStorage(UnionHomeScreen.autoRefreshKey) private var autoRefresh = true
    @AppStorage(UnionHomeScreen.autoRefreshDaysKey) private var autoRefreshDays = 2
    @AppStorage(UnionHomeScreen.refreshOnCellularKey) private var refreshOnCellular = true
    @AppStorage(UnionHomeScreen.refreshIntervalKey) private var refreshHours = 4

    var body: some View {
        Group {
            Section {
                if account.state == .signingIn {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Signing in with \(account.anisetteMode.title)…")
                    }
                } else if let saved = UnionKeychain.load() {
                    let mode = account.anisetteMode
                    let other: UnionAnisetteMode = mode == .server ? .onDevice : .server
                    VStack(alignment: .leading, spacing: 2) {
                        if case .signedIn(_, let name, let team) = account.state {
                            Text(name.isEmpty ? saved.email : name).font(.headline)
                            Text(saved.email).font(.subheadline).foregroundColor(.secondary)
                            if !team.isEmpty { Text(team).font(.caption).foregroundColor(.secondary) }
                        } else {
                            Text(saved.email).font(.headline)
                        }
                    }
                    ForEach(UnionAnisetteMode.allCases) { item in
                        HStack {
                            Text(item.title)
                            Spacer()
                            if account.isSignedIn(with: item) {
                                Label(account.sessionMode == item ? "Signed in · in use" : "Signed in", systemImage: "checkmark.circle.fill")
                                    .labelStyle(.titleAndIcon)
                                    .foregroundColor(.green)
                            } else {
                                Text("Not signed in").foregroundColor(.secondary)
                            }
                        }
                        .font(.subheadline)
                    }
                    if !account.isSignedIn(with: mode) || account.sessionMode != mode || !account.isSignedIn {
                        Button("Sign In") {
                            Task { await run { try await account.signInWithSelectedMode() } }
                        }
                        .disabled(!account.isEngineAvailable)
                        if account.isSignedIn(with: other) && !account.isSignedIn(with: mode) {
                            Text("You stay signed in with \(other.title), and Union keeps signing apps with it until \(mode.title) works.")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    Button("Sign Out", role: .destructive) { account.signOut() }
                } else {
                    TextField("Apple Account email", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                    Button("Sign In") {
                        Task { await run { try await account.signIn(email: email, password: password) } }
                    }
                    .disabled(email.isEmpty || password.isEmpty || !account.isEngineAvailable)
                }
                if let error {
                    Text(error).font(.footnote).foregroundColor(.orange)
                }
            } header: {
                Text("Apple Account")
            } footer: {
                Text("Union signs apps with a free Apple Account, by itself. Your password is kept in this iPhone's keychain and only sent to Apple. Union also uses this certificate for apps it runs without JIT.")
            }

            if UnionKeychain.load() != nil || !account.otherAccounts.isEmpty {
                Section {
                    if let active = UnionKeychain.load() {
                        HStack {
                            Text(active.email)
                            Spacer()
                            Text("Active").font(.caption.weight(.semibold)).foregroundColor(.green)
                        }
                    }
                    ForEach(account.otherAccounts, id: \.self) { em in
                        Button {
                            Task { await run { try await account.switchToAccount(em) } }
                        } label: {
                            HStack {
                                Text(em).foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "arrow.left.arrow.right").foregroundColor(.secondary)
                            }
                        }
                        .disabled(account.state == .signingIn || !account.isEngineAvailable)
                        .swipeActions {
                            Button("Remove", role: .destructive) { account.forgetAccount(em) }
                        }
                    }
                    Button { showAdd = true } label: {
                        Label("Add Another Account", systemImage: "person.badge.plus")
                    }
                    .disabled(account.state == .signingIn)
                } header: {
                    Text("Accounts")
                } footer: {
                    Text("Union can hold several Apple Accounts — tap one to switch. New apps are signed with the active account. Each free account has its own weekly limit and certificates.")
                }
            }

            Section {
                Picker("Anisette", selection: $account.anisetteMode) {
                    ForEach(UnionAnisetteMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                if account.anisetteMode == .server {
                    Picker("Server", selection: $account.anisetteURL) {
                        ForEach(UnionAccount.builtInAnisetteServers, id: \.self) { server in
                            Text(URL(string: server)?.host ?? server).tag(server)
                        }
                        if !UnionAccount.builtInAnisetteServers.contains(account.anisetteURL) {
                            Text("Custom").tag(account.anisetteURL)
                        }
                    }
                    TextField("Server address", text: $account.anisetteURL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else if !UnionOnDeviceAnisette.isAvailable {
                    Text("On-device anisette isn't included in this build.").font(.footnote).foregroundColor(.orange)
                }
                NavigationLink {
                    UnionClientConfigView()
                } label: {
                    Label("Client Config", systemImage: "slider.horizontal.3")
                }
            } header: {
                Text("Anisette")
            } footer: {
                Text(account.anisetteMode == .server
                     ? "Apple needs anisette data to sign in. Apple accepts or rejects each new anisette identity for good (-29004). Union keeps an accepted one, makes a new one when rejected, and you can import a known-good one in Client Config."
                     : "On-device anisette makes it on this iPhone with Apple's own Mac library (downloaded from Apple once, about 3.5 MB). Apple accepts or rejects each new identity; Union starts a completely fresh one each time, up to the Identities to Try in Client Config.")
            }

            Section {
                HStack {
                    Text("Union")
                    Spacer()
                    if let days = UnionHomeScreen.unionDaysLeft {
                        Text(days == 1 ? "Expires in 1 day" : "Expires in \(days) days")
                            .foregroundColor(days <= 2 ? .orange : .secondary)
                    }
                }
                Button("Refresh Union Now") { store.refreshUnion() }
                    .disabled(store.isBusy || !account.isEngineAvailable)
                Toggle("Refresh Apps Automatically", isOn: $autoRefresh)
                if autoRefresh {
                    Stepper(value: $autoRefreshDays, in: 1...6) {
                        Text(autoRefreshDays == 1 ? "When 1 day is left" : "When \(autoRefreshDays) days are left")
                    }
                    Toggle("Refresh on Mobile Data", isOn: $refreshOnCellular)
                    Stepper(value: Binding(get: { refreshHours == 0 ? 4 : refreshHours }, set: { refreshHours = $0 }), in: 1...24) {
                        Text("Check at most every \(refreshHours == 0 ? 4 : refreshHours) h")
                    }
                }
            } header: {
                Text("Refreshing")
            } footer: {
                Text("When you open Union, it re-signs anything about to expire, Union included (Union closes when it replaces itself). Refreshing Union also turns on the increased memory limit for it. Needs this iPhone paired and LocalDevVPN connected.")
            }
        }
        .sheet(isPresented: $showAdd) { UnionAddAccountSheet() }
    }

    private func run(_ body: @escaping () async throws -> Void) async {
        error = nil
        do { try await body() } catch { self.error = error.localizedDescription }
    }
}

struct UnionAddAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var account = UnionAccount.shared
    @State private var email = ""
    @State private var password = ""
    @State private var error: String?
    @State private var working = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Apple Account email", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                } footer: {
                    Text("Union keeps this account signed in alongside your current one so you can switch between them. The password stays in this iPhone's keychain and is only sent to Apple.")
                }
                if let error {
                    Section { Text(error).foregroundColor(.orange).font(.callout) }
                }
            }
            .navigationTitle("Add Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Add") { add() }
                            .disabled(email.isEmpty || password.isEmpty || !account.isEngineAvailable)
                    }
                }
            }
        }
    }

    private func add() {
        working = true
        error = nil
        Task {
            do {
                try await account.addAccount(email: email, password: password)
                working = false
                dismiss()
            } catch {
                self.error = error.localizedDescription
                working = false
            }
        }
    }
}

struct UnionQuestionView: View {
    let question: UnionQuestion
    @State private var code = ""
    @State private var selected: Set<String> = []

    var body: some View {
        NavigationView {
            Form {
                switch question.kind {
                case .twoFactor(let sms, let numbers, let lastError):
                    Section {
                        TextField("6-digit code", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.system(.title2, design: .monospaced))
                        Button("Verify") { question.answer(["action": "code", "code": code]) }
                            .disabled(code.count < 6)
                    } header: {
                        Text(sms ? "Code sent by text message" : "Code sent to your devices")
                    } footer: {
                        if let lastError { Text(lastError).foregroundColor(.orange) }
                    }
                    Section {
                        Button("Send Code Again") { question.answer(["action": "resend"]) }
                        Button("Send to My Devices") { question.answer(["action": "devices"]) }
                        ForEach(numbers, id: \.self) { number in
                            Button("Text \(number.number)") { question.answer(["action": "sms", "id": number.id]) }
                        }
                    }
                case .revokeCertificates(let certificates):
                    Section {
                        ForEach(certificates, id: \.self) { cert in
                            Button {
                                if selected.contains(cert.serial) { selected.remove(cert.serial) } else { selected.insert(cert.serial) }
                            } label: {
                                HStack {
                                    Text(cert.name).foregroundColor(.primary)
                                    Spacer()
                                    if selected.contains(cert.serial) { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } header: {
                        Text("Too many certificates")
                    } footer: {
                        Text("Free accounts can have only a few signing certificates. Pick one to revoke; apps signed with it (for example by another sideloader) will need to be refreshed there.")
                    }
                    Section {
                        Button("Revoke and Continue", role: .destructive) {
                            question.answer(["revoke": Array(selected)])
                        }
                        .disabled(selected.isEmpty)
                    }
                }
            }
            .navigationTitle("Apple Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.cancel".loc) { question.answer(nil) }
                }
            }
        }
        .interactiveDismissDisabled()
    }
}
