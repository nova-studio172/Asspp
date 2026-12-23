//
//  AppStore.swift
//  Asspp
//
//  Created by 秋星桥 on 2024/7/11.
//

import ApplePackage
import Foundation

@Observable
@MainActor
class AppStore {
    @ObservationIgnored
    private var _accounts = Persist<[UserAccount]>(
        key: "Accounts",
        defaultValue: [],
        engine: KeychainStorage(service: "wiki.qaq.Asspp.Accounts"),
    )

    var accounts: [UserAccount] {
        get {
            access(keyPath: \.accounts)
            return _accounts.wrappedValue
        }
        set {
            withMutation(keyPath: \.accounts) {
                _accounts.wrappedValue = newValue
            }
        }
    }

    @ObservationIgnored
    private var _deviceIdentifier = Persist<String>(
        key: "DeviceIdentifier",
        defaultValue: "",
        engine: KeychainStorage(service: "wiki.qaq.Asspp.DeviceIdentifier"),
    )

    var deviceIdentifier: String {
        get {
            access(keyPath: \.deviceIdentifier)
            return _deviceIdentifier.wrappedValue
        }
        set {
            withMutation(keyPath: \.deviceIdentifier) {
                _deviceIdentifier.wrappedValue = newValue
            }
            ApplePackage.Configuration.deviceIdentifier = newValue
        }
    }

    @ObservationIgnored
    private var _demoMode = Persist<Bool>(key: "DemoMode", defaultValue: false)

    var demoMode: Bool {
        get {
            access(keyPath: \.demoMode)
            return _demoMode.wrappedValue
        }
        set {
            withMutation(keyPath: \.demoMode) {
                _demoMode.wrappedValue = newValue
            }
        }
    }

    static let this = AppStore()

    static func normalizedDeviceIdentifier(_ value: String) -> String? {
        let identifier = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .uppercased()
        guard identifier.utf8.count == 12,
              identifier.utf8.allSatisfy({ (48 ... 57).contains($0) || (65 ... 70).contains($0) }),
              !["020000000000", "000000000000", "FFFFFFFFFFFF"].contains(identifier)
        else { return nil }
        return identifier
    }

    private init() {
        // Preserve identifiers used by existing accounts until the user edits them.
        if deviceIdentifier.isEmpty || (accounts.isEmpty && Self.normalizedDeviceIdentifier(deviceIdentifier) == nil) {
            if let systemIdentifier = (try? ApplePackage.DeviceIdentifier.system()).flatMap(Self.normalizedDeviceIdentifier) {
                deviceIdentifier = systemIdentifier
                logger.info("obtained system device identifier")
            } else {
                logger.info("using a generated device identifier")
                var randomIdentifier = ApplePackage.DeviceIdentifier.random()
                while Self.normalizedDeviceIdentifier(randomIdentifier) == nil {
                    randomIdentifier = ApplePackage.DeviceIdentifier.random()
                }
                deviceIdentifier = randomIdentifier
            }
        }
        ApplePackage.Configuration.deviceIdentifier = deviceIdentifier
        // Accounts bridged from the Rust core may carry the full
        // store-front value ("143441-1,34"); ApplePackage expects the
        // bare id ("143441") for country/region matching.
        if accounts.contains(where: { $0.account.store != StoreFrontID.normalized($0.account.store) }) {
            accounts = accounts.map { user in
                var user = user
                user.account.store = StoreFrontID.normalized(user.account.store)
                return user
            }
        }
    }

    @discardableResult
    func save(email: String, account: ApplePackage.Account) throws -> UserAccount {
        logger.info("saving account for user")
        let account = UserAccount(account: account)
        let updatedAccounts = (accounts.filter { $0.account.email != email } + [account])
            .sorted { $0.account.email < $1.account.email }
        do {
            try withMutation(keyPath: \.accounts) {
                try _accounts.setAndSave(updatedAccounts)
            }
        } catch {
            throw AccountStorageError()
        }
        return account
    }

    private struct AccountStorageError: LocalizedError {
        var errorDescription: String? {
            String(localized: "Unable to save the account to Keychain. Check the app's code signing and Keychain access, then try again.")
        }
    }

    func delete(id: UserAccount.ID) {
        logger.info("deleting account")
        if let account = accounts.first(where: { $0.id == id }) {
            #if os(iOS) && !targetEnvironment(simulator)
            StoreCoreService.shared.removeCoreAccount(
                email: account.account.email,
                directoryServicesID: account.account.directoryServicesIdentifier
            )
            #endif
            // Clear per-account TestFlight snapshot and, if this was
            // the Home selection, the persisted selection key.
            AccountScope.remove(dsid: account.account.directoryServicesIdentifier)
            TestFlightKitService.removeCache(account: account)
            let defaults = UserDefaults.standard
            if defaults.string(forKey: "HomeSelectedAccountID")
                == HomeStore.selectionKey(for: account)
            {
                defaults.removeObject(forKey: "HomeSelectedAccountID")
            }
            LookupService.clearCache()
        }
        accounts = accounts.filter { $0.id != id }
    }

    /// Reset Application: clear everything the app added, not just
    /// Documents — UserDefaults, Application Support caches and
    /// TestFlight snapshots, Keychain accounts, core accounts.
    func resetApplicationData() {
        for account in accounts {
            #if os(iOS) && !targetEnvironment(simulator)
            StoreCoreService.shared.removeCoreAccount(
                email: account.account.email,
                directoryServicesID: account.account.directoryServicesIdentifier
            )
            #endif
            AccountScope.remove(dsid: account.account.directoryServicesIdentifier)
        }
        accounts = []
        let defaults = UserDefaults.standard
        for key in [
            "HomeSelectedAccountID", "HomeSegment",
            "AnisetteOnDevice", "AnisetteSourceURL",
            "AnisetteSelectedAddress", "AnisetteLocalFallbackAddress",
            "AnisetteProvisionedServer",
            "searchKey", "searchRegion", "searchResults",
            "DemoMode", "tf.hardware20",
        ] {
            defaults.removeObject(forKey: key)
        }
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("Asspp")
        try? FileManager.default.removeItem(at: support)
        try? FileManager.default.removeItem(at: AccountScope.directory())
        try? FileManager.default.removeItem(at: documentsDirectory)
        try? FileManager.default.removeItem(at: temporaryDirectory)
        logger.info("application data reset")
    }

    var possibleRegions: Set<String> {
        Set(accounts.compactMap {
            StorefrontCatalog.countryCode(forStoreFront: $0.account.store)
        })
    }

    func eligibleAccounts(for region: String) -> [UserAccount] {
        accounts.filter {
            StorefrontCatalog.countryCode(forStoreFront: $0.account.store) == region
        }
    }

    nonisolated func withAccount<T>(id: String, _ body: (inout UserAccount) async throws -> T) async throws -> T {
        guard var account = await accounts.first(where: { $0.id == id }) else {
            throw AuthenticationError.accountNotFound
        }
        let result = try await body(&account)
        let updatedAccount = account
        // Re-resolve by id: the accounts array may have been mutated (added,
        // removed, re-sorted) during the await, so the original index is stale.
        await MainActor.run {
            if let idx = accounts.firstIndex(where: { $0.id == id }) {
                accounts[idx] = updatedAccount
            }
        }
        return result
    }
}
