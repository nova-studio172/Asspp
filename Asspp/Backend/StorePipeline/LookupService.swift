//
//  LookupService.swift
//  Asspp
//
//  Shared iTunes Lookup batch + disk cache (7 days), keyed by
//  country|adamId. Used to enrich purchased-library rows with
//  public catalog metadata. TestFlightKit keeps its own lookup
//  through TFNet (proxy-bypass transport), so it is not routed
//  through here.
//

import Foundation

enum LookupService {
    struct Metadata: Codable {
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

    static var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Asspp/PurchasedMetadataCache.json")
    }

    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheURL)
    }

    private static func loadCache() -> [String: Metadata] {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: Metadata].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func saveCache(_ cache: [String: Metadata]) {
        let url = cacheURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Metadata for `appIDs` in `countryCode`, from cache when fresh
    /// (< 7 days), otherwise batched lookup (100 ids/request).
    /// Returns entries found plus ids that were looked up but had no
    /// catalog entry (delisted). Network failure degrades to cache.
    static func metadata(
        appIDs: [String], countryCode: String
    ) async -> (found: [String: Metadata], missing: Set<String>) {
        let country = countryCode.uppercased()
        var cache = loadCache()
        let staleBefore = Date().addingTimeInterval(-7 * 24 * 3600)
        func key(_ id: String) -> String { "\(country)|\(id)" }

        let stale = appIDs.filter { id in
            guard let hit = cache[key(id)] else { return true }
            return hit.fetchedAt < staleBefore
        }
        var lookedUp: Set<String> = []
        for chunkStart in stride(from: 0, to: stale.count, by: 100) {
            let chunk = Array(stale[chunkStart ..< min(chunkStart + 100, stale.count)])
            var components = URLComponents(string: "https://itunes.apple.com/lookup")!
            components.queryItems = [
                URLQueryItem(name: "id", value: chunk.joined(separator: ",")),
                URLQueryItem(name: "country", value: country),
            ]
            guard let url = components.url,
                  let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = root["results"] as? [[String: Any]]
            else { continue }
            lookedUp.formUnion(chunk)
            for item in results {
                guard let trackID = (item["trackId"] as? NSNumber)?.int64Value else { continue }
                cache[key(String(trackID))] = Metadata(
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

        var found: [String: Metadata] = [:]
        for id in appIDs {
            if let hit = cache[key(id)] { found[id] = hit }
        }
        return (found, lookedUp.subtracting(found.keys))
    }
}
