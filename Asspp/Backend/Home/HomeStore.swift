//
//  HomeStore.swift
//  Asspp
//
//  Home overview state: selected account, Purchased/TestFlight
//  segment, search, refresh. Account data itself stays in
//  `AppStore.this`; this store only owns presentation state.
//

import ApplePackage
import CryptoKit
import Foundation
import Observation

@Observable
@MainActor
final class HomeStore {
    private enum DefaultsKey {
        static let selectedAccountID = "HomeSelectedAccountID"
        static let segment = "HomeSegment"
    }

    /// Non-sensitive persisted selection key: dsid when known,
    /// otherwise a SHA-256 hash of the email. Never plaintext email.
    static func selectionKey(for account: AppStore.UserAccount) -> String {
        let dsid = account.account.directoryServicesIdentifier
        if !dsid.isEmpty { return "dsid:" + dsid }
        let digest = SHA256.hash(data: Data(account.id.utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private let defaults: UserDefaults
    private let purchasedService: any PurchasedService
    private let testFlightService: any TestFlightService

    var segment: HomeSegment = .purchased {
        didSet { defaults.set(segment.rawValue, forKey: DefaultsKey.segment) }
    }
    var searchText = ""
    var purchased: [PurchasedApp] = []
    var testFlight: [TestFlightApp] = []
    var isLoading = false
    var errorMessage: String?

    /// Persisted selection key (see `selectionKey(for:)`); legacy
    /// plaintext-email values simply fail to match and fall back.
    var selectedAccountID: String? {
        didSet { defaults.set(selectedAccountID, forKey: DefaultsKey.selectedAccountID) }
    }

    init(
        defaults: UserDefaults = .standard,
        purchasedService: any PurchasedService = StoreCorePurchasedService(),
        testFlightService: any TestFlightService = TestFlightKitService()
    ) {
        self.defaults = defaults
        self.purchasedService = purchasedService
        self.testFlightService = testFlightService
        selectedAccountID = defaults.string(forKey: DefaultsKey.selectedAccountID)
        if let raw = defaults.string(forKey: DefaultsKey.segment),
           let restored = HomeSegment(rawValue: raw)
        {
            segment = restored
        }
    }

    /// Resolves the selected account, falling back to the first
    /// account when the stored selection was deleted or never set.
    func selectedAccount(in accounts: [AppStore.UserAccount]) -> AppStore.UserAccount? {
        if let selectedAccountID,
           let match = accounts.first(where: { Self.selectionKey(for: $0) == selectedAccountID })
        {
            return match
        }
        return accounts.first
    }

    func switchAccount(to account: AppStore.UserAccount) {
        let key = Self.selectionKey(for: account)
        guard selectedAccountID != key else { return }
        selectedAccountID = key
        purchased = []
        testFlight = []
        errorMessage = nil
        logger.info("home account switched")
        Task { await reload(account: account) }
    }

    var filteredPurchased: [PurchasedApp] {
        filter(purchased) { [$0.name, $0.developerName, $0.bundleID] }
    }

    var filteredTestFlight: [TestFlightApp] {
        filter(testFlight) { [$0.name, $0.developerName, $0.bundleID] }
    }

    private func filter<Item>(
        _ items: [Item],
        fields: (Item) -> [String]
    ) -> [Item] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        return items.filter { item in
            fields(item).contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    func reload(account: AppStore.UserAccount?) async {
        #if os(macOS)
            // No store core on macOS; Home shows an unavailable state.
            purchased = []
            testFlight = []
            errorMessage = nil
            return
        #endif
        guard let account else {
            purchased = []
            testFlight = []
            return
        }
        if selectedAccountID != Self.selectionKey(for: account),
           selectedAccount(in: [account])?.id == account.id
        {
            selectedAccountID = Self.selectionKey(for: account)
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            switch segment {
            case .purchased:
                purchased = try await purchasedService.fetchPurchased(account: account)
                logger.info("home purchased loaded count=\(purchased.count)")
            case .testFlight:
                // Stale-while-revalidate: cached list renders
                // instantly; the fresh fetch replaces it when it
                // lands. A refresh failure with cache on screen
                // keeps the cache instead of an error banner.
                let cached = testFlightService.cachedTestFlightApps(account: account)
                if testFlight.isEmpty, let cached {
                    testFlight = cached
                }
                do {
                    let fresh = try await testFlightService.fetchTestFlightApps(account: account)
                    // Preserve in-flight download state across the swap.
                    let busy = Dictionary(uniqueKeysWithValues: testFlight.compactMap {
                        $0.downloadState.isBusy ? ($0.id, $0.downloadState) : nil
                    })
                    testFlight = fresh.map { app in
                        var app = app
                        if let state = busy[app.id] { app.downloadState = state }
                        return app
                    }
                    logger.info("home testflight loaded count=\(testFlight.count)")
                } catch {
                    if testFlight.isEmpty { throw error }
                    logger.error("home testflight refresh failed, keeping cache: \(StoreDiagnostics.errorSummary(error))")
                }
            }
        } catch {
            logger.error("home reload failed segment=\(segment.rawValue): \(StoreDiagnostics.errorSummary(error))")
            errorMessage = StoreCoreService.friendlyMessage(for: error)
        }
    }

    /// Unified download entry: DownloadCoordinator owns progress
    /// projection into the Downloads tab, duplicate guard and
    /// friendly errors for every caller.
    func downloadPurchased(_ app: PurchasedApp, account: AppStore.UserAccount) async {
        // Shared coordinator state is the single source of truth;
        // a download started from Search/detail already shows here.
        guard !DownloadCoordinator.shared.isDownloading(package: app.appPackage) else { return }
        errorMessage = nil
        do {
            _ = try await DownloadCoordinator.shared.requestDownload(
                package: app.appPackage, account: account
            )
        } catch {
            errorMessage = StoreCoreService.friendlyMessage(for: error)
        }
    }

    func downloadTestFlight(_ app: TestFlightApp, account: AppStore.UserAccount) async {
        guard !app.downloadState.isBusy else { return }
        errorMessage = nil
        _ = DownloadCoordinator.shared.requestTestFlightDownload(
            app: app, account: account, service: testFlightService
        ) { [weak self] state in
            self?.updateTestFlightState(app.id, state)
            if case let .failed(message) = state {
                self?.errorMessage = message
            }
        }
    }

    private func updateTestFlightState(_ id: TestFlightApp.ID, _ state: TestFlightDownloadState) {
        guard let index = testFlight.firstIndex(where: { $0.id == id }) else { return }
        testFlight[index].downloadState = state
    }
}
