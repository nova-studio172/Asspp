//
//  HomeModels.swift
//  Asspp
//
//  Home overview models. Row identity deliberately includes the
//  account and app identifiers: `AppStore.AppPackage.id` is only the
//  bundle ID, which collides across accounts and builds.
//

import ApplePackage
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
    // Catalog metadata enriched via iTunes Lookup (see
    // PurchasedMetadataEnricher) so the purchased detail page is the
    // same ProductView search results open, with developer,
    // compatibility, size, genre, rating and release notes filled.
    var artistName: String = ""
    var appDescription: String = ""
    var releaseNotes: String?
    var primaryGenreName: String = ""
    var fileSizeBytes: Int64?
    var averageUserRating: Double = 0
    var userRatingCount: Int = 0
    var minimumOsVersion: String = ""
    var price: Double?
    var formattedPrice: String?
    var releaseDate: String = ""
    var screenshotURLs: [String] = []

    var id: String { "\(accountID)|\(appID)|\(bundleID)" }

    /// The same package model search results carry into ProductView.
    var appPackage: AppStore.AppPackage {
        var software = ApplePackage.Software(
            id: Int64(appID) ?? 0,
            bundleID: bundleID,
            name: name,
            version: version ?? "",
            artistName: artistName.isEmpty ? developerName : artistName,
            sellerName: developerName,
            description: appDescription,
            averageUserRating: averageUserRating,
            userRatingCount: userRatingCount,
            artworkUrl: artworkURL?.absoluteString ?? "",
            screenshotUrls: screenshotURLs,
            minimumOsVersion: minimumOsVersion,
            releaseDate: releaseDate,
            formattedPrice: formattedPrice,
            primaryGenreName: primaryGenreName
        )
        software.price = price
        software.fileSizeBytes = fileSizeBytes.map(String.init)
        software.releaseNotes = releaseNotes
        return AppStore.AppPackage(software: software)
    }
}

enum TestFlightDownloadState: Equatable, Hashable, Sendable, Codable {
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
struct TestFlightApp: Identifiable, Hashable, Sendable, Codable {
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
