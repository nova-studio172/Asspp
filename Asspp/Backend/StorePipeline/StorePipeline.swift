//
//  StorePipeline.swift
//  Asspp
//
//  Join points for the modern (ipatool v2.8.x-aligned) store pipeline.
//
//  IMPORTANT: SideStore Anisette V3 headers and the App Store device
//  proof are different things. Anisette provides GrandSlam headers
//  (X-Apple-I-MD / X-Apple-I-MD-M); modern store sign-in additionally
//  requires SAP-signed requests plus a Store ADI device proof
//  (X-Apple-AMD / X-Apple-AMD-M). Selecting an Anisette server in the
//  UI therefore does not by itself restore store login/download —
//  `DeviceProofProvider` is the piece that must be implemented for
//  that, and its approach (on-device emulation vs. a proof service)
//  carries licensing considerations that need a separate decision.
//

import Foundation

/// Produces the modern store device proof for an account session.
protocol DeviceProofProvider: Sendable {
    /// Headers to attach to store authentication/download requests.
    func proofHeaders(accountID: String) async throws -> [String: String]
    /// Drops cached proof state, e.g. after Reset adi.pb.
    func invalidate(accountID: String) async
}

/// Produces Anisette (GrandSlam) headers from the selected server.
protocol AnisetteHeaderProvider: Sendable {
    func headers(serverAddress: String) async throws -> [String: String]
}

/// Purchased-library sync. Reference behaviour (iPadn): merge the DMAP
/// catalog with the full commerce purchase history
/// (`/commerce/account/purchases`) so delisted and older purchases
/// appear; first sync is full, later refreshes are incremental.
protocol PurchasedService: Sendable {
    func fetchPurchased(account: AppStore.UserAccount) async throws -> [PurchasedApp]
    /// Downloads the IPA (license + SINF handled by the core) and
    /// returns the local file URL.
    func download(_ app: PurchasedApp, account: AppStore.UserAccount, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
}

/// TestFlight is not part of ipatool. This is a separate client
/// pipeline for the signed-in account's testing list.
protocol TestFlightService: Sendable {
    func fetchTestFlightApps(account: AppStore.UserAccount) async throws -> [TestFlightApp]
    func download(_ app: TestFlightApp, account: AppStore.UserAccount) async throws
}

enum StorePipelineError: LocalizedError {
    case notImplemented(String)

    var errorDescription: String? {
        switch self {
        case let .notImplemented(feature):
            String(localized: "\(feature) is not available yet in this build.")
        }
    }
}

/// Placeholder services so the UI compiles and can be exercised before
/// the protocol implementations land. They fail loudly instead of
/// returning fabricated data.
struct UnimplementedPurchasedService: PurchasedService {
    func fetchPurchased(account: AppStore.UserAccount) async throws -> [PurchasedApp] {
        throw StorePipelineError.notImplemented("Purchased sync")
    }

    func download(_ app: PurchasedApp, account: AppStore.UserAccount, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        throw StorePipelineError.notImplemented("Purchased download")
    }
}

struct UnimplementedTestFlightService: TestFlightService {
    func fetchTestFlightApps(account: AppStore.UserAccount) async throws -> [TestFlightApp] {
        throw StorePipelineError.notImplemented("TestFlight")
    }

    func download(_ app: TestFlightApp, account: AppStore.UserAccount) async throws {
        throw StorePipelineError.notImplemented("TestFlight download")
    }
}
