//
//  StorePipeline.swift
//  Asspp
//
//  Service protocols for the modern store pipeline. Store sign-in
//  runs on-device through the ipatool-rs core (SAP + Store ADI
//  device proof); Anisette server selection is not wired into
//  sign-in yet (see AnisetteServersView).
//

import Foundation

/// Purchased-library sync. Reference behaviour (iPadn): merge the DMAP
/// catalog with the full commerce purchase history
/// (`/commerce/account/purchases`) so delisted and older purchases
/// appear; first sync is full, later refreshes are incremental.
protocol PurchasedService: Sendable {
    func fetchPurchased(account: AppStore.UserAccount) async throws -> [PurchasedApp]
    // Downloads go through DownloadCoordinator, the single entry
    // point shared by every surface.
}

/// TestFlight is not part of ipatool. This is a separate client
/// pipeline for the signed-in account's testing list.
protocol TestFlightService: Sendable {
    func fetchTestFlightApps(account: AppStore.UserAccount) async throws -> [TestFlightApp]
    /// Last successfully fetched list for instant display while a
    /// fresh fetch runs (stale-while-revalidate); nil if none.
    func cachedTestFlightApps(account: AppStore.UserAccount) -> [TestFlightApp]?
    /// Downloads the build IPA and returns its local file URL.
    func download(
        _ app: TestFlightApp, account: AppStore.UserAccount,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL
}

extension TestFlightService {
    func cachedTestFlightApps(account: AppStore.UserAccount) -> [TestFlightApp]? { nil }
}
