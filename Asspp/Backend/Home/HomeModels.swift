//
//  HomeModels.swift
//  Asspp
//
//  Home overview models. Row identity deliberately includes the
//  account and app identifiers: `AppStore.AppPackage.id` is only the
//  bundle ID, which collides across accounts and builds.
//

import Foundation

enum HomeSegment: String, CaseIterable, Identifiable, Sendable {
    case purchased
    case testFlight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .purchased: String(localized: "Purchased")
        case .testFlight: String(localized: "TestFlight")
        }
    }
}

/// One entry in the account's purchased library.
struct PurchasedApp: Identifiable, Hashable, Sendable {
    var accountID: String
    var appID: String
    var bundleID: String
    var name: String
    var developerName: String
    var version: String?
    var artworkURL: URL?
    var purchaseDate: Date?
    var isDelisted: Bool = false

    var id: String { "\(accountID)|\(appID)|\(bundleID)" }
}

enum TestFlightDownloadState: Equatable, Hashable, Sendable {
    case idle
    case downloading(progress: Double)
    case downloaded
    case installed
    case failed(message: String)

    var isBusy: Bool {
        if case .downloading = self { return true }
        return false
    }
}

/// One beta app in the signed-in account's TestFlight testing list.
struct TestFlightApp: Identifiable, Hashable, Sendable {
    var accountID: String
    var appID: String
    var bundleID: String
    var name: String
    var subtitle: String?
    var developerName: String
    var version: String
    var buildNumber: String
    var artworkURL: URL?
    var expiryDate: Date?
    var whatToTest: String?
    var appDescription: String?
    var supportedDevices: [String] = []
    var downloadSizeBytes: Int64?
    var installedSizeBytes: Int64?
    var minimumOSVersion: String?
    var releaseDate: Date?
    var publicTestingURL: URL?
    var privacyPolicyURL: URL?
    var downloadState: TestFlightDownloadState = .idle

    var id: String { "\(accountID)|\(appID)|\(buildNumber)" }

    var versionLabel: String {
        "\(version) (\(buildNumber))"
    }

    var daysUntilExpiry: Int? {
        guard let expiryDate else { return nil }
        return Calendar.current.dateComponents(
            [.day],
            from: Calendar.current.startOfDay(for: Date()),
            to: Calendar.current.startOfDay(for: expiryDate)
        ).day
    }

    var isExpired: Bool {
        (daysUntilExpiry ?? 0) < 0
    }
}
