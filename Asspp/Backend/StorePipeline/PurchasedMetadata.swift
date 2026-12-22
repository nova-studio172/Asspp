//
//  PurchasedMetadata.swift
//  Asspp
//
//  Enriches purchased-library rows with public catalog metadata
//  (developer, compatibility, size, genre, rating, release notes)
//  via the iTunes Lookup API, batched by adamId, so a purchased
//  item opens the exact same ProductView as a search result.
//  Results are cached on disk per adamId+country; any failure
//  degrades to the unenriched row instead of failing the list.
//

import Foundation

enum PurchasedMetadataEnricher {
    private struct CachedMetadata: Codable {
        var developerName: String
        var artistName: String
        var appDescription: String
        var releaseNotes: String?
        var primaryGenreName: String
        var fileSizeBytes: Int64?
        var averageUserRating: Double
        var userRatingCount: Int
        var minimumOsVersion: String
        var price: Double?
        var formattedPrice: String?
        var releaseDate: String
        var screenshotURLs: [String]
        var artworkURL: String?
        var version: String?
        var fetchedAt: Date
    }

    private static var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Asspp/PurchasedMetadataCache.json")
    }

    private static func loadCache() -> [String: CachedMetadata] {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: CachedMetadata].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func saveCache(_ cache: [String: CachedMetadata]) {
        let url = cacheURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Fills catalog fields on `apps` for the account's storefront
    /// country. Cache hits younger than 7 days skip the network;
    /// delisted apps (no lookup result) keep their library data.
    static func enrich(_ apps: [PurchasedApp], countryCode: String) async -> [PurchasedApp] {
        guard !apps.isEmpty else { return apps }
        var cache = loadCache()
        let staleBefore = Date().addingTimeInterval(-7 * 24 * 3600)
        func key(_ app: PurchasedApp) -> String { "\(countryCode.uppercased())|\(app.appID)" }

        let missing = apps.filter { app in
            guard let hit = cache[key(app)] else { return true }
            return hit.fetchedAt < staleBefore
        }
        // Batch lookup, 100 adamIds per request.
        for chunkStart in stride(from: 0, to: missing.count, by: 100) {
            let chunk = Array(missing[chunkStart ..< min(chunkStart + 100, missing.count)])
            let ids = chunk.map(\.appID).joined(separator: ",")
            var components = URLComponents(string: "https://itunes.apple.com/lookup")!
            components.queryItems = [
                URLQueryItem(name: "id", value: ids),
                URLQueryItem(name: "country", value: countryCode.uppercased()),
            ]
            guard let url = components.url,
                  let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = root["results"] as? [[String: Any]]
            else { continue }
            for item in results {
                guard let trackID = (item["trackId"] as? NSNumber)?.int64Value else { continue }
                let cacheKey = "\(countryCode.uppercased())|\(trackID)"
                cache[cacheKey] = CachedMetadata(
                    developerName: item["sellerName"] as? String ?? item["artistName"] as? String ?? "",
                    artistName: item["artistName"] as? String ?? "",
                    appDescription: item["description"] as? String ?? "",
                    releaseNotes: item["releaseNotes"] as? String,
                    primaryGenreName: item["primaryGenreName"] as? String ?? "",
                    fileSizeBytes: (item["fileSizeBytes"] as? String).flatMap(Int64.init)
                        ?? (item["fileSizeBytes"] as? NSNumber)?.int64Value,
                    averageUserRating: (item["averageUserRating"] as? NSNumber)?.doubleValue ?? 0,
                    userRatingCount: (item["userRatingCount"] as? NSNumber)?.intValue ?? 0,
                    minimumOsVersion: item["minimumOsVersion"] as? String ?? "",
                    price: (item["price"] as? NSNumber)?.doubleValue,
                    formattedPrice: item["formattedPrice"] as? String,
                    releaseDate: item["currentVersionReleaseDate"] as? String
                        ?? item["releaseDate"] as? String ?? "",
                    screenshotURLs: item["screenshotUrls"] as? [String] ?? [],
                    artworkURL: item["artworkUrl512"] as? String ?? item["artworkUrl100"] as? String,
                    version: item["version"] as? String,
                    fetchedAt: Date()
                )
            }
        }
        saveCache(cache)

        return apps.map { app in
            guard let hit = cache[key(app)] else {
                // No catalog entry: delisted (or lookup failed). Keep
                // library data; only flag delisted when the lookup
                // actually ran for this app.
                var app = app
                if missing.contains(where: { $0.appID == app.appID }) {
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
