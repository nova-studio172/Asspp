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
    /// Purchased rows currently downloading (row id -> fraction).
    var purchasedDownloadProgress: [PurchasedApp.ID: Double] = [:]
    /// Last finished purchased IPA, for share/install affordance.
    var lastDownloadedIPA: URL?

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

    func downloadPurchased(_ app: PurchasedApp, account: AppStore.UserAccount) async {
        guard purchasedDownloadProgress[app.id] == nil else { return }
        purchasedDownloadProgress[app.id] = 0
        errorMessage = nil
        // Project into the Downloads tab immediately so the user can
        // find the IPA (progress + install/share) there.
        let package = AppStore.AppPackage(software: ApplePackage.Software(
            id: Int64(app.appID) ?? 0,
            bundleID: app.bundleID,
            name: app.name,
            version: app.version ?? "",
            artistName: app.developerName,
            sellerName: app.developerName,
            description: "",
            averageUserRating: 0,
            userRatingCount: 0,
            artworkUrl: app.artworkURL?.absoluteString ?? "",
            screenshotUrls: [],
            minimumOsVersion: "",
            releaseDate: "",
            primaryGenreName: ""
        ))
        let manifest = Downloads.this.beginExternalDownload(account: account, package: package)
        defer { purchasedDownloadProgress[app.id] = nil }
        do {
            let fileURL = try await purchasedService.download(app, account: account) { fraction in
                Task { @MainActor in
                    self.purchasedDownloadProgress[app.id] = fraction
                    Downloads.this.updateExternalDownload(manifest, percent: fraction)
                }
            }
            try Downloads.this.finishExternalDownload(manifest, ipaAt: fileURL)
            lastDownloadedIPA = manifest.targetLocation
            logger.info("purchased download finished: \(fileURL.lastPathComponent)")
        } catch {
            Downloads.this.failExternalDownload(manifest, message: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    func downloadTestFlight(_ app: TestFlightApp, account: AppStore.UserAccount) async {
        guard !app.downloadState.isBusy else { return }
        updateTestFlightState(app.id, .downloading(progress: 0))
        let package = AppStore.AppPackage(software: ApplePackage.Software(
            id: Int64(app.appID) ?? 0,
            bundleID: app.bundleID,
            name: app.name,
            version: app.version,
            artistName: app.developerName,
            sellerName: app.developerName,
            description: "",
            averageUserRating: 0,
            userRatingCount: 0,
            artworkUrl: app.artworkURL?.absoluteString ?? "",
            screenshotUrls: [],
            minimumOsVersion: "",
            releaseDate: "",
            primaryGenreName: ""
        ))
        let manifest = Downloads.this.beginExternalDownload(account: account, package: package)
        do {
            try await testFlightService.download(app, account: account)
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let ipa = documents.appendingPathComponent("\(app.bundleID)-\(app.version)-\(app.buildNumber).ipa")
            if FileManager.default.fileExists(atPath: ipa.path) {
                try Downloads.this.finishExternalDownload(manifest, ipaAt: ipa)
                lastDownloadedIPA = manifest.targetLocation
            }
            updateTestFlightState(app.id, .downloaded)
        } catch {
            Downloads.this.failExternalDownload(manifest, message: error.localizedDescription)
            updateTestFlightState(app.id, .failed(message: error.localizedDescription))
        }
    }

    private func updateTestFlightState(_ id: TestFlightApp.ID, _ state: TestFlightDownloadState) {
        guard let index = testFlight.firstIndex(where: { $0.id == id }) else { return }
        testFlight[index].downloadState = state
    }
}
