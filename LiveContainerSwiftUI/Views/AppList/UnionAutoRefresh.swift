//
//  UnionAutoRefresh.swift
//  LiveContainerSwiftUI
//
//  Union: refresh SideStore's Home Screen apps automatically. When Union is
//  opened and an app is close to expiring, the built-in SideStore runs a
//  "Refresh All Apps" in the background (the same path the Shortcuts action
//  uses), without opening SideStore.
//

import Foundation
import SwiftUI

@MainActor
final class UnionAutoRefreshManager: ObservableObject {
    static let shared = UnionAutoRefreshManager()

    static let enabledKey = "UnionAutoRefreshEnabled"
    static let daysKey = "UnionAutoRefreshDays"
    private static let lastAttemptKey = "UnionAutoRefreshLastAttempt"

    @Published private(set) var isRefreshing = false
    @Published private(set) var lastMessage: String?

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    var thresholdDays: Int {
        let value = UserDefaults.standard.integer(forKey: Self.daysKey)
        return value > 0 ? value : 2
    }

    /// Refresh when any app has `thresholdDays` or fewer left, at most every 4 hours.
    func refreshIfNeeded(apps: [SideStoreInstalledApp]) {
        guard isEnabled, !isRefreshing, !apps.isEmpty else { return }
        guard apps.contains(where: { ($0.daysLeft ?? Int.max) <= thresholdDays }) else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastAttemptKey)
        guard Date().timeIntervalSince1970 - last > 4 * 3600 else { return }
        LCBuiltInJIT.syncPairingWithSideStore()
        guard FileManager.default.isReadableFile(atPath: LCBuiltInJIT.sideStoreRemotePairingURL.path)
                || FileManager.default.isReadableFile(atPath: LCBuiltInJIT.sideStoreLockdownPairingURL.path) else { return }
        refreshAll()
    }

    private typealias RefreshIMP = @convention(c) (AnyClass, Selector, @escaping @convention(block) (NSString?) -> Void) -> Void

    func refreshAll() {
        guard !isRefreshing else { return }
        guard let cls: AnyClass = NSClassFromString("UnionAutoRefresh"),
              let method = class_getClassMethod(cls, NSSelectorFromString("refreshAllWithCompletion:")) else {
            lastMessage = "Refreshing needs the built-in SideStore."
            return
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastAttemptKey)
        isRefreshing = true
        lastMessage = nil
        let refresh = unsafeBitCast(method_getImplementation(method), to: RefreshIMP.self)
        refresh(cls, NSSelectorFromString("refreshAllWithCompletion:")) { error in
            let message = error as String?
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let manager = UnionAutoRefreshManager.shared
                    manager.isRefreshing = false
                    manager.lastMessage = message.map { "Refresh failed: \($0)" } ?? "Apps refreshed."
                    SideStoreAppsModel.shared.reload()
                }
            }
        }
    }
}
