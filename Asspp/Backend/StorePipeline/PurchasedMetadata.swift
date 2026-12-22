//
//  PurchasedMetadata.swift
//  Asspp
//
//  Enriches purchased-library rows with public catalog metadata
//  (developer, compatibility, size, genre, rating, release notes)
//  via LookupService, so a purchased item opens the exact same
//  ProductView as a search result. Any failure degrades to the
//  unenriched row instead of failing the list.
//

import Foundation

enum PurchasedMetadataEnricher {
    static func enrich(_ apps: [PurchasedApp], countryCode: String) async -> [PurchasedApp] {
        guard !apps.isEmpty else { return apps }
        let (found, missing) = await LookupService.metadata(
            appIDs: apps.map(\.appID), countryCode: countryCode
        )
        return apps.map { app in
            guard let hit = found[app.appID] else {
                var app = app
                if missing.contains(app.appID) {
                    app.isDelisted = true
                }
                return app
            }
            var app = app
            if !hit.developerName.isEmpty { app.developerName = hit.developerName }
            app.artistName = hit.artistName
            app.appDescription = hit.appDescription
            app.releaseNotes = hit.releaseNotes
            app.primaryGenreName = hit.primaryGenreName
            app.fileSizeBytes = hit.fileSizeBytes
            app.averageUserRating = hit.averageUserRating
            app.userRatingCount = hit.userRatingCount
            app.minimumOsVersion = hit.minimumOsVersion
            app.price = hit.price
            app.formattedPrice = hit.formattedPrice
            app.releaseDate = hit.releaseDate
            app.screenshotURLs = hit.screenshotURLs
            if app.artworkURL == nil { app.artworkURL = hit.artworkURL.flatMap(URL.init(string:)) }
            if app.version == nil || app.version?.isEmpty == true { app.version = hit.version }
            return app
        }
    }
}
