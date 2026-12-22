//
//  AppPackageArchive.swift
//  Asspp
//
//  Created by luca on 15.09.2025.
//

import ApplePackage
import Foundation
import OrderedCollections

@MainActor
@Observable
class AppPackageArchive {
    @ObservationIgnored
    let accountIdentifier: String?
    @ObservationIgnored
    let region: String

    var package: AppStore.AppPackage

    typealias VersionIdentifier = String
    @ObservationIgnored
    private var _versionIdentifiers: Persist<[VersionIdentifier]>

    var versionIdentifiers: [VersionIdentifier] {
        get {
            access(keyPath: \.versionIdentifiers)
            return _versionIdentifiers.wrappedValue
        }
        set {
            withMutation(keyPath: \.versionIdentifiers) {
                _versionIdentifiers.wrappedValue = newValue
            }
        }
    }

    @ObservationIgnored
    private var _versionItems: Persist<OrderedDictionary<VersionIdentifier, VersionMetadata>>

    var versionItems: OrderedDictionary<VersionIdentifier, VersionMetadata> {
        get {
            access(keyPath: \.versionItems)
            return _versionItems.wrappedValue
        }
        set {
            withMutation(keyPath: \.versionItems) {
                _versionItems.wrappedValue = newValue
            }
        }
    }

    var isVersionItemsFullyLoaded: Bool {
        assert(versionItems.count <= versionIdentifiers.count)
        return versionItems.count == versionIdentifiers.count
    }

    var error: String?
    var loading = false
    var shouldDismiss = false

    init(accountID: String?, region: String, package: AppStore.AppPackage) {
        accountIdentifier = accountID
        self.region = region
        self.package = package

        let packageIdentifier = [package.id, package.software.bundleID.lowercased(), region, (package.entityType ?? .iPhone).rawValue]
            .joined()
            .lowercased()
        _versionItems = Persist(key: "\(packageIdentifier).versions", defaultValue: [:])
        _versionIdentifiers = Persist(key: "\(packageIdentifier).versionNumbers", defaultValue: [])
    }

    func package(for externalVersion: String) -> AppStore.AppPackage? {
        if let metadata = versionItems[externalVersion] {
            var pkg = package
            pkg.software.version = metadata.displayVersion
            pkg.externalVersionID = externalVersion
            return pkg
        } else {
            return nil
        }
    }

    func clearVersionItems() {
        assert(!loading)
        error = nil
        versionIdentifiers = []
        versionItems = [:]
    }

    func populateVersionIdentifiers(_ completion: (() async -> Void)? = nil) {
        guard let accountIdentifier, !loading else { return }
        let requestedPackage = package
        loading = true
        error = nil

        Task {
            do {
                #if os(iOS) && !targetEnvironment(simulator)
                // Modern core: no legacy iTunes sign-in alert when
                // already logged in; session restores from Keychain.
                guard let account = AppStore.this.accounts.first(where: { $0.id == accountIdentifier }) else {
                    throw StoreCoreError.notSignedIn
                }
                let entries = try await StoreCoreService.shared.listVersions(
                    appID: requestedPackage.software.id, account: account
                )
                self.versionIdentifiers = entries.map(\.externalVersionId)
                for entry in entries {
                    if let display = entry.displayVersion, !display.isEmpty,
                       self.versionItems[entry.externalVersionId] == nil
                    {
                        self.versionItems[entry.externalVersionId] = VersionMetadata(
                            displayVersion: display, releaseDate: .distantPast
                        )
                    }
                }
                #else
                let versions = try await AppStore.this.withAccount(id: accountIdentifier) { userAccount in
                    try await StoreDownloadService.versions(account: &userAccount.account, package: requestedPackage)
                }
                self.versionIdentifiers = versions.reversed()
                #endif
            } catch {
                if case .licenseRequired = error as? ApplePackageError {
                    self.shouldDismiss = true
                }
                self.error = StoreCoreService.friendlyMessage(for: error)
            }
            self.loading = false
            await completion?()
        }
    }

    func populateNextVersionItems(count: Int = 3) {
        guard let accountIdentifier, !loading, !isVersionItemsFullyLoaded else { return }
        loading = true
        error = nil

        Task {
            do {
                for _ in 0 ..< count where !self.isVersionItemsFullyLoaded {
                    let nextIdx = self.versionItems.count
                    let version = self.versionIdentifiers[nextIdx]
                    let requestedPackage = self.package

                    let metadata = try await self.fetchVersionMetadata(versionID: version, package: requestedPackage)
                    self.versionItems[version] = metadata
                }
            } catch {
                self.error = error.localizedDescription
            }
            self.loading = false
        }
    }

    private func fetchVersionMetadata(versionID: String, package: AppStore.AppPackage) async throws -> VersionMetadata {
        #if os(iOS) && !targetEnvironment(simulator)
        guard let accountIdentifier,
              let account = AppStore.this.accounts.first(where: { $0.id == accountIdentifier })
        else { throw StoreCoreError.notSignedIn }
        let meta = try await StoreCoreService.shared.versionMetadata(
            appID: package.software.id, externalVersionID: versionID, account: account
        )
        let date = meta.releaseDate.flatMap { ISO8601DateFormatter().date(from: $0) } ?? .distantPast
        return VersionMetadata(
            displayVersion: meta.bundleShortVersion ?? meta.bundleVersion ?? versionID,
            releaseDate: date
        )
        #else
        guard let accountIdentifier else { throw StoreCoreError.notSignedIn }
        return try await AppStore.this.withAccount(id: accountIdentifier) { userAccount in
            try await StoreDownloadService.versionMetadata(account: &userAccount.account, package: package, versionID: versionID)
        }
        #endif
    }

    func populateVersionItem(for versionID: String) {
        guard let accountIdentifier, !loading, versionIdentifiers.contains(versionID), versionItems[versionID] == nil else { return }
        loading = true
        error = nil

        Task {
            do {
                let requestedPackage = self.package
                let metadata = try await fetchVersionMetadata(versionID: versionID, package: requestedPackage)
                self.versionItems[versionID] = metadata
            } catch {
                self.error = error.localizedDescription
            }
            self.loading = false
        }
    }
}

extension AppPackageArchive {
    var version: String {
        package.software.version
    }

    var releaseDate: Date? {
        package.releaseDate
    }

    var releaseNotes: String? {
        package.software.releaseNotes
    }

    var formattedPrice: String? {
        package.software.formattedPrice
    }

    var price: Double? {
        package.software.price
    }

    var downloadOutput: DownloadOutput? {
        get { package.downloadOutput }
        set { package.downloadOutput = newValue }
    }
}
