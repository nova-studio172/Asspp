//
//  HomeStore.swift
//  Asspp
//
//  Home overview state: selected account, Purchased/TestFlight
//  segment, search, refresh. Account data itself stays in
//  `AppStore.this`; this store only owns presentation state.
//

import ApplePackage
import Foundation
import Observation

@Observable
@MainActor
final class HomeStore {
    private enum DefaultsKey {
        static let selectedAccountID = "HomeSelectedAccountID"
    }

    private let defaults: UserDefaults
    private let purchasedService: any PurchasedService
    private let testFlightService: any TestFlightService

    var segment: HomeSegment = .purchased
    var searchText = ""
    var purchased: [PurchasedApp] = []
    var testFlight: [TestFlightApp] = []
    var isLoading = false
    var errorMessage: String?
    /// Purchased rows currently downloading (row id -> fraction),
    /// mirrored from DownloadCoordinator for row indicators.
    var purchasedDownloadProgress: [PurchasedApp.ID: Double] = [:]

    /// Persisted selection. The value is the account email (the
    /// existing `UserAccount.id`), so it must be redacted in Demo Mode
    /// wherever it is displayed.
    var selectedAccountID: String? {
        didSet { defaults.set(selectedAccountID, forKey: DefaultsKey.selectedAccountID) }
    }

    init(
        defaults: UserDefaults = .standard,
        purchasedService: any PurchasedService = StoreCorePurchasedService(),
        testFlightService: any TestFlightService = TestFlightClientService()
    ) {
        self.defaults = defaults
        self.purchasedService = purchasedService
        self.testFlightService = testFlightService
        selectedAccountID = defaults.string(forKey: DefaultsKey.selectedAccountID)
    }

    /// Resolves the selected account, falling back to the first
    /// account when the stored selection was deleted or never set.
    func selectedAccount(in accounts: [AppStore.UserAccount]) -> AppStore.UserAccount? {
        if let selectedAccountID,
           let match = accounts.first(where: { $0.id == selectedAccountID })
        {
            return match
        }
        return accounts.first
    }

    func switchAccount(to account: AppStore.UserAccount) {
        guard selectedAccountID != account.id else { return }
        selectedAccountID = account.id
        purchased = []
        testFlight = []
        errorMessage = nil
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
        guard let account else {
            purchased = []
            testFlight = []
            return
        }
        if selectedAccountID == nil {
            selectedAccountID = account.id
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            switch segment {
            case .purchased:
                purchased = try await purchasedService.fetchPurchased(account: account)
            case .testFlight:
                testFlight = try await testFlightService.fetchTestFlightApps(account: account)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Unified download entry: DownloadCoordinator owns progress
    /// projection into the Downloads tab, duplicate guard and
    /// friendly errors for every caller.
    func downloadPurchased(_ app: PurchasedApp, account: AppStore.UserAccount) async {
        guard purchasedDownloadProgress[app.id] == nil else { return }
        errorMessage = nil
        do {
            let manifest = try await DownloadCoordinator.shared.requestDownload(
                package: app.appPackage, account: account
            )
            observeProgress(manifest: manifest, rowID: app.id)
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

    /// Mirrors coordinator/manifest progress into the purchased row
    /// until the download reaches a terminal state.
    private func observeProgress(manifest: PackageManifest, rowID: PurchasedApp.ID) {
        purchasedDownloadProgress[rowID] = manifest.state.percent
        Task { @MainActor in
            while manifest.state.status == .downloading || manifest.state.status == .pending {
                purchasedDownloadProgress[rowID] =
                    DownloadCoordinator.shared.progress(bundleID: manifest.package.software.bundleID)
                    ?? manifest.state.percent
                try? await Task.sleep(for: .milliseconds(300))
            }
            purchasedDownloadProgress[rowID] = nil
            if manifest.state.status == .failed, let message = manifest.state.error {
                errorMessage = message
            }
        }
    }

    private func updateTestFlightState(_ id: TestFlightApp.ID, _ state: TestFlightDownloadState) {
        guard let index = testFlight.firstIndex(where: { $0.id == id }) else { return }
        testFlight[index].downloadState = state
    }
}
