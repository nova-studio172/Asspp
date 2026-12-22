//
//  DownloadCoordinator.swift
//  Asspp
//
//  THE single download/license entry point for the whole app.
//  Home Purchased "Get", ProductView "Request Download" (search
//  and purchased detail alike), version-history download, direct
//  download, device update check and TestFlight download all go
//  through here, so progress projection into the Downloads tab,
//  duplicate guard and friendly errors behave identically
//  everywhere. Do not add another download path.
//

import ApplePackage
import Foundation
import Observation

@Observable
@MainActor
final class DownloadCoordinator {
    static let shared = DownloadCoordinator()

    /// In-flight progress by bundle ID, for row-level indicators.
    /// THE shared download state: every surface (Home purchased
    /// rows, search detail, purchased detail, Downloads tab) reads
    /// this, keyed by bundle ID, so a download started anywhere
    /// shows as downloading everywhere for the same app.
    private(set) var progressByBundleID: [String: Double] = [:]

    #if os(iOS) && !targetEnvironment(simulator)
    private var cancelTokens: [UUID: FfiCancelToken] = [:]
    #endif
    private var downloadTasks: [UUID: Task<Void, Never>] = [:]
    private var manifestBundleIDs: [UUID: String] = [:]

    /// Cancels an in-flight download (Downloads-tab delete/suspend):
    /// aborts the FFI transfer and clears shared progress so no
    /// row anywhere keeps showing a running progress bar.
    func cancelDownload(manifest: PackageManifest) {
        logger.info("download cancelled bundle=\(manifest.package.software.bundleID)")
        #if os(iOS) && !targetEnvironment(simulator)
        cancelTokens[manifest.id]?.cancel()
        cancelTokens[manifest.id] = nil
        #endif
        downloadTasks[manifest.id]?.cancel()
        downloadTasks[manifest.id] = nil
        if let bundleID = manifestBundleIDs[manifest.id] {
            progressByBundleID[bundleID] = nil
            manifestBundleIDs[manifest.id] = nil
        }
        progressByBundleID[manifest.package.software.bundleID] = nil
    }

    private func register(manifest: PackageManifest, bundleID: String) {
        manifestBundleIDs[manifest.id] = bundleID
        progressByBundleID[bundleID] = 0
    }

    private func unregister(manifest: PackageManifest) {
        downloadTasks[manifest.id] = nil
        #if os(iOS) && !targetEnvironment(simulator)
        cancelTokens[manifest.id] = nil
        #endif
        if let bundleID = manifestBundleIDs[manifest.id] {
            // Only clear if no other manifest for same app runs.
            let stillRunning = Downloads.this.manifests.contains {
                $0.id != manifest.id
                    && $0.package.software.bundleID == bundleID
                    && $0.state.status == .downloading
            }
            if !stillRunning { progressByBundleID[bundleID] = nil }
            manifestBundleIDs[manifest.id] = nil
        }
    }

    private init() {}

    func isDownloading(bundleID: String) -> Bool {
        progressByBundleID[bundleID] != nil
            || Downloads.this.manifests.contains {
                $0.package.software.bundleID == bundleID && $0.state.status == .downloading
            }
    }

    func progress(bundleID: String) -> Double? {
        progressByBundleID[bundleID]
    }

    // MARK: - Store download (purchased / product / history / direct)

    /// Requests a store download and returns its Downloads-tab
    /// manifest. If the same app is already downloading, returns
    /// the existing manifest instead of erroring or duplicating.
    /// The transfer runs in the background; observe the manifest
    /// (Downloads tab / PackageView) for progress and completion.
    @discardableResult
    func requestDownload(
        package: AppStore.AppPackage,
        account: AppStore.UserAccount
    ) async throws -> PackageManifest {
        let bundleID = package.software.bundleID
        logger.info("download requested bundle=\(bundleID)")
        if let existing = Downloads.this.manifests.first(where: {
            $0.package.software.bundleID == bundleID
                && $0.package.externalVersionID == package.externalVersionID
                && $0.state.status == .downloading
        }) {
            return existing
        }

        #if os(iOS) && !targetEnvironment(simulator)
        let manifest = Downloads.this.beginExternalDownload(account: account, package: package)
        register(manifest: manifest, bundleID: bundleID)
        let cancelToken = FfiCancelToken()
        cancelTokens[manifest.id] = cancelToken
        downloadTasks[manifest.id] = Task { @MainActor in
            do {
                let core = StoreCoreService.shared
                try await core.restoreSession(for: account)
                let download: () async throws -> URL = {
                    try await core.downloadIPA(
                        appID: package.software.id,
                        bundleID: bundleID,
                        name: package.software.name,
                        artworkURL: package.software.artworkUrl.isEmpty ? nil : package.software.artworkUrl,
                        externalVersionID: package.externalVersionID,
                        cancelToken: cancelToken
                    ) { fraction in
                        Task { @MainActor in
                            self.progressByBundleID[bundleID] = fraction
                            Downloads.this.updateExternalDownload(manifest, percent: fraction)
                        }
                    }
                }
                let fileURL: URL
                do {
                    fileURL = try await download()
                } catch StoreCoreError.notSignedIn {
                    // Session expired mid-download: rotate once
                    // (global 2FA sheet if Apple asks) and retry
                    // instead of failing the manifest outright.
                    try await core.relogin(for: account)
                    fileURL = try await download()
                } catch StoreCoreError.termsRequired {
                    UserActionCenter.shared.presentTermsRequired()
                    throw StoreCoreError.termsRequired
                }
                try Downloads.this.finishExternalDownload(manifest, ipaAt: fileURL)
            } catch {
                logger.error("download failed bundle=\(bundleID): \(StoreDiagnostics.errorSummary(error))")
                if !Task.isCancelled {
                    Downloads.this.failExternalDownload(
                        manifest, message: StoreCoreService.friendlyMessage(for: error)
                    )
                }
            }
            unregister(manifest: manifest)
        }
        return manifest
        #else
        // macOS / simulator: no Rust core and the legacy protocol
        // is dead; report unsupported instead of attempting it.
        throw StoreCoreError.unavailableOnThisPlatform
        #endif
    }

    /// Same entry, resolved by account id (history / device update).
    @discardableResult
    func requestDownload(package: AppStore.AppPackage, accountID: String) async throws -> PackageManifest {
        guard let account = AppStore.this.accounts.first(where: { $0.id == accountID }) else {
            throw StoreCoreError.notSignedIn
        }
        return try await requestDownload(package: package, account: account)
    }

    // MARK: - License

    /// Claims a free license through the modern core
    /// (FFI purchase_license). Replaces the dead upstream
    /// rotate-token + Purchase.purchase flow.
    func acquireLicense(package: AppStore.AppPackage, account: AppStore.UserAccount) async throws {
        #if os(iOS) && !targetEnvironment(simulator)
        let core = StoreCoreService.shared
        try await core.restoreSession(for: account)
        do {
            try await core.purchaseLicense(appID: package.software.id)
        } catch StoreCoreError.notSignedIn {
            try await core.relogin(for: account)
            try await core.purchaseLicense(appID: package.software.id)
        } catch StoreCoreError.termsRequired {
            // Actionable alert (Open App Store), not inert text.
            UserActionCenter.shared.presentTermsRequired()
            throw StoreCoreError.termsRequired
        }
        #else
        throw StoreCoreError.unavailableOnThisPlatform
        #endif
    }

    // MARK: - TestFlight download

    /// TestFlight build download, projected into the Downloads tab
    /// exactly like store downloads. Returns the manifest; the
    /// transfer runs in the background.
    @discardableResult
    func requestTestFlightDownload(
        app: TestFlightApp,
        account: AppStore.UserAccount,
        service: any TestFlightService = TestFlightKitService(),
        onState: @escaping @MainActor (TestFlightDownloadState) -> Void = { _ in }
    ) -> PackageManifest {
        let package = AppStore.AppPackage(software: ApplePackage.Software(
            id: Int64(app.appID) ?? 0,
            bundleID: app.bundleID,
            name: app.name,
            version: app.version,
            artistName: app.developerName,
            sellerName: app.developerName,
            description: app.appDescription ?? "",
            averageUserRating: 0,
            userRatingCount: 0,
            artworkUrl: app.artworkURL?.absoluteString ?? "",
            screenshotUrls: [],
            minimumOsVersion: app.minimumOSVersion ?? "",
            releaseDate: "",
            formattedPrice: nil,
            primaryGenreName: ""
        ))
        if let existing = Downloads.this.manifests.first(where: {
            $0.package.software.bundleID == app.bundleID && $0.state.status == .downloading
        }) {
            return existing
        }
        let manifest = Downloads.this.beginExternalDownload(account: account, package: package)
        register(manifest: manifest, bundleID: app.bundleID)
        onState(.downloading(progress: 0))
        downloadTasks[manifest.id] = Task { @MainActor in
            do {
                let fileURL = try await service.download(app, account: account) { fraction in
                    Task { @MainActor in
                        self.progressByBundleID[app.bundleID] = fraction
                        Downloads.this.updateExternalDownload(manifest, percent: fraction)
                        onState(.downloading(progress: fraction))
                    }
                }
                try Downloads.this.finishExternalDownload(manifest, ipaAt: fileURL)
                onState(.downloaded)
            } catch {
                logger.error("testflight download failed bundle=\(app.bundleID): \(StoreDiagnostics.errorSummary(error))")
                let message = StoreCoreService.friendlyMessage(for: error)
                Downloads.this.failExternalDownload(manifest, message: message)
                onState(.failed(message: message))
            }
            unregister(manifest: manifest)
        }
        return manifest
    }
}
