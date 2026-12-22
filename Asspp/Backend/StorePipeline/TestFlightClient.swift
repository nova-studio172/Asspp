//
//  TestFlightClient.swift
//  Asspp
//
//  Clean-room TestFlight tester client. Session material (dsid,
//  store cookies, store front, AMD proof) comes from the ipatool-rs
//  core via `StoreSessionProvider`; this file only speaks the
//  testflight.apple.com protocol. Response decoding is deliberately
//  tolerant: unknown/missing fields degrade to empty values instead
//  of failing the whole list.
//

import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#endif

enum TestFlightError: LocalizedError {
    case sessionFailed(String)
    case requestFailed(Int, String)
    case noDownloadAsset

    var errorDescription: String? {
        switch self {
        case let .sessionFailed(message):
            String(localized: "TestFlight sign-in failed: \(message)")
        case let .requestFailed(status, message):
            String(localized: "TestFlight request failed (HTTP \(status)): \(message)")
        case .noDownloadAsset:
            String(localized: "No downloadable build asset was returned for this app.")
        }
    }
}

struct TestFlightClientService: TestFlightService {
    var sessionProvider: any StoreSessionProvider = StoreCoreService.shared

    // MARK: - Session

    private struct TFSession {
        var sessionID: String
        var accountID: String
        var dsid: String
        var store: StoreSession
    }

    private func authenticate(account: AppStore.UserAccount) async throws -> TFSession {
        #if os(iOS) && !targetEnvironment(simulator)
        try StoreCoreService.shared.activateAccount(
            email: account.account.email,
            directoryServicesID: account.account.directoryServicesIdentifier
        )
        #endif
        let store = try await sessionProvider.storeSession(accountID: nil)

        var request = URLRequest(url: URL(string: "https://testflight.apple.com/v1/session/authenticate")!)
        request.httpMethod = "POST"
        applyCommonHeaders(&request, store: store)
        let cookieDict = Dictionary(
            Self.storeCookies(from: store.cookiesJSON).map { ($0["name"] ?? "", $0["value"] ?? "") },
            uniquingKeysWith: { _, last in last }
        )
        let body: [String: Any] = [
            "deviceModel": Self.deviceModel,
            "deviceName": "TestFlight",
            "dsId": Int64(store.directoryServicesID) ?? 0,
            "deviceVendorId": Self.vendorID,
            "storeFrontIdentifier": String(store.storeFront.split(separator: ",").first ?? ""),
            "storeCookies": cookieDict,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let cookieNames = cookieDict.keys.sorted().joined(separator: ",")
            let diag = "cookies=\(cookieDict.count) cookieNames=[\(cookieNames)] amdLen=\(store.amd?.count ?? 0) amdMLen=\(store.amdM?.count ?? 0) dsidLen=\(store.directoryServicesID.count) storeFront=\(StoreFrontID.normalized(store.storeFront)) tokenLen=\(store.passwordToken.count)"
            throw TestFlightError.sessionFailed("HTTP \(status) [\(diag)] \(String(data: data, encoding: .utf8) ?? "")")
        }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let json = (root["data"] as? [String: Any]) ?? root
        guard let sessionID = Self.string(json, ["sessionId", "sessionID", "id"]),
              let accountID = Self.string(json, ["accountId", "accountID", "dsId"]) ?? Optional(store.directoryServicesID)
        else {
            throw TestFlightError.sessionFailed(String(localized: "missing session identifiers"))
        }
        return TFSession(sessionID: sessionID, accountID: accountID, dsid: store.directoryServicesID, store: store)
    }

    // MARK: - List

    func fetchTestFlightApps(account: AppStore.UserAccount) async throws -> [TestFlightApp] {
        let session = try await authenticate(account: account)
        let catalog = try await getJSON(
            "https://testflight.apple.com/v4/accounts/\(session.accountID)/apps?allDetailsCount=10000",
            session: session
        )
        let catalogApps = Self.catalogEntries(catalog)
        // Enrich with batch details (build, expiry, notes, sizes).
        var details: [String: [String: Any]] = [:]
        let ids = catalogApps.compactMap { Self.string($0, ["appId", "adamId", "id"]) }
        for chunkStart in stride(from: 0, to: ids.count, by: 30) {
            let chunk = Array(ids[chunkStart ..< min(chunkStart + 30, ids.count)])
            var request = URLRequest(url: URL(string: "https://testflight.apple.com/v4/accounts/\(session.accountID)/appDetails")!)
            request.httpMethod = "POST"
            applySessionHeaders(&request, session: session)
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "apps": chunk.map { ["appId": Int64($0) ?? 0, "etag": NSNull()] as [String: Any] },
            ])
            if let json = try? await sendJSON(request) {
                for item in Self.detailEntries(json) {
                    if let id = Self.string(item, ["appAdamId", "appId", "adamId", "id"]) {
                        details[id] = item
                    }
                }
            }
        }
        return catalogApps.compactMap { entry in
            let id = Self.string(entry, ["appId", "adamId", "id"]) ?? ""
            return Self.mapApp(catalog: entry, detail: details[id], accountID: account.id)
        }
    }

    private func getJSON(_ urlString: String, session: TFSession) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: urlString)!)
        applySessionHeaders(&request, session: session)
        return try await sendJSON(request)
    }

    private func sendJSON(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw TestFlightError.requestFailed(status, String(data: data, encoding: .utf8) ?? "")
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    // MARK: - Download

    func download(
        _ app: TestFlightApp, account: AppStore.UserAccount,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        let session = try await authenticate(account: account)
        // Resolve the current build id from batch detail.
        let detailJSON = try await getJSON(
            "https://testflight.apple.com/v3/accounts/\(session.accountID)/apps/\(app.appID)?allDetailsCount=10000",
            session: session
        )
        let detail = Self.detailEntries(detailJSON).first ?? (detailJSON["data"] as? [String: Any]) ?? detailJSON
        guard let build = Self.iosBuild(detail), let buildID = Self.string(build, ["id", "buildID", "buildId"]) else {
            throw TestFlightError.noDownloadAsset
        }
        var request = URLRequest(url: URL(
            string: "https://testflight.apple.com/v2/accounts/\(session.accountID)/apps/\(app.appID)/builds/\(buildID)/install"
        )!)
        request.httpMethod = "POST"
        applySessionHeaders(&request, session: session)
        // kbSync generation lives in the store-auth core and is not yet
        // exported; send the install request without it and surface
        // Apple's error verbatim if it is required.
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "deviceName": "TestFlight",
            "isFromAutoUpdate": false,
            "storefrontId": String(session.store.storeFront.split(separator: ",").first ?? ""),
            "udid": Self.vendorID.replacingOccurrences(of: "-", with: "").lowercased(),
        ] as [String: Any])
        let json = try await sendJSON(request)
        guard let asset = Self.findDownloadAsset(json) else {
            throw TestFlightError.noDownloadAsset
        }
        let fileURL = try await Self.downloadWithProgress(from: asset.url, progress: progress)
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let destination = documents.appendingPathComponent("\(app.bundleID)-\(app.version)-\(app.buildNumber).ipa")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: fileURL, to: destination)
        if let sinf = asset.sinf {
            // Sidecar until in-archive SC_Info injection lands; the
            // paths come from the IPA's SC_Info/Manifest.plist.
            try? sinf.write(to: destination.appendingPathExtension("sinf"))
        }
        logger.info("testflight download finished: \(destination.lastPathComponent)")
        return destination
    }

    private static func downloadWithProgress(
        from url: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let progress: @Sendable (Double) -> Void
            var continuation: CheckedContinuation<URL, Error>?
            init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }
            func urlSession(
                _: URLSession, downloadTask _: URLSessionDownloadTask,
                didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
            ) {
                if totalBytesExpectedToWrite > 0 {
                    progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
                }
            }
            func urlSession(
                _: URLSession, downloadTask _: URLSessionDownloadTask,
                didFinishDownloadingTo location: URL
            ) {
                // Move out of the temp location before it is reaped.
                let kept = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + ".ipa")
                do {
                    try FileManager.default.moveItem(at: location, to: kept)
                    continuation?.resume(returning: kept)
                } catch {
                    continuation?.resume(throwing: error)
                }
                continuation = nil
            }
            func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
                if let error {
                    continuation?.resume(throwing: error)
                    continuation = nil
                }
            }
        }
        let delegate = Delegate(progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    // MARK: - Headers

    /// Protocol constant for X-Session-Digest (public TestFlight
    /// client protocol fact).
    private static let sessionDigestSalt = "LWzxL71nAUJTbK9X54DDQU5KC6oTcBFuibEJXIZglPRkhCSmh68PREebiNDZXctOKXpIcOfbnndI2FjMveKfRYOLPfYFRTgua1vg"

    private func applyCommonHeaders(_ request: inout URLRequest, store: StoreSession) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en-US", forHTTPHeaderField: "Accept-Language")
        request.setValue("TestFlight/3.2.1 (iPhone; iOS 17.0; Scale/3.00)", forHTTPHeaderField: "User-Agent")
        request.setValue(store.storeFront, forHTTPHeaderField: "X-Apple-Store-Front")
        request.setValue(Self.deviceModel, forHTTPHeaderField: "X-Apple-Device-Model")
        request.setValue(Self.deviceModel, forHTTPHeaderField: "X-Apple-TA-Device")
        if let amd = store.amd { request.setValue(amd, forHTTPHeaderField: "X-Apple-AMD") }
        if let amdM = store.amdM { request.setValue(amdM, forHTTPHeaderField: "X-Apple-AMD-M") }
        let cookies = Self.storeCookies(from: store.cookiesJSON)
        if !cookies.isEmpty {
            let header = cookies.map { "\($0["name"] ?? "")=\($0["value"] ?? "")" }.joined(separator: "; ")
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
    }

    private func applySessionHeaders(_ request: inout URLRequest, session: TFSession) {
        applyCommonHeaders(&request, store: session.store)
        let requestID = UUID().uuidString
        request.setValue(session.sessionID, forHTTPHeaderField: "X-Session-Id")
        request.setValue(requestID, forHTTPHeaderField: "X-Request-Id")
        let digestInput = session.sessionID + requestID + session.dsid + Self.sessionDigestSalt
        let digest = Insecure.SHA1.hash(data: Data(digestInput.utf8))
            .map { String(format: "%02x", $0) }.joined()
        request.setValue(digest, forHTTPHeaderField: "X-Session-Digest")
    }

    // MARK: - Device identity

    /// Hardware identifier (e.g. "iPhone16,2"); the protocol expects
    /// this form, not UIDevice.model ("iPhone").
    private static var deviceModel: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
        return machine.isEmpty ? "iPhone" : machine
    }

    private static var deviceName: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        "iPhone"
        #endif
    }

    private static var vendorID: String {
        #if os(iOS)
        UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        #else
        UUID().uuidString
        #endif
    }

    // MARK: - Parsing (tolerant)

    private static func storeCookies(from json: String) -> [[String: String]] {
        StoreSessionCookies.parse(json).map { ["name": $0.name, "value": $0.value] }
    }

    private static func string(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            if let value = dict[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    private static func date(_ dict: [String: Any], _ keys: [String]) -> Date? {
        guard let raw = string(dict, keys) else { return nil }
        if let interval = TimeInterval(raw) {
            // Seconds or milliseconds since epoch.
            return Date(timeIntervalSince1970: interval > 10_000_000_000 ? interval / 1000 : interval)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }

    private static func int64(_ dict: [String: Any], _ keys: [String]) -> Int64? {
        for key in keys {
            if let value = dict[key] as? NSNumber { return value.int64Value }
            if let value = dict[key] as? String, let parsed = Int64(value) { return parsed }
        }
        return nil
    }

    private static func catalogEntries(_ json: [String: Any]) -> [[String: Any]] {
        if let data = json["data"] as? [String: Any],
           let apps = data["apps"] as? [[String: Any]] { return apps }
        if let apps = json["apps"] as? [[String: Any]] { return apps }
        if let data = json["data"] as? [[String: Any]] { return data }
        return []
    }

    private static func detailEntries(_ json: [String: Any]) -> [[String: Any]] {
        if let data = json["data"] as? [[String: Any]] { return data }
        if let data = json["data"] as? [String: Any] { return [data] }
        return []
    }

    private static func iosBuild(_ detail: [String: Any]) -> [String: Any]? {
        if let platforms = detail["platforms"] as? [[String: Any]] {
            for platform in platforms where (platform["name"] as? String) == "ios" {
                if let build = platform["build"] as? [String: Any] { return build }
            }
            for platform in platforms {
                if let build = platform["build"] as? [String: Any] { return build }
            }
        }
        return detail["build"] as? [String: Any]
    }

    private static func localizedString(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            if let localized = dict[key] as? [String: Any] {
                if let value = localized["en-US"] as? String { return value }
                if let value = localized.values.first(where: { $0 is String }) as? String { return value }
            }
        }
        return nil
    }

    private static func iconURL(_ sources: [[String: Any]]) -> URL? {
        for source in sources {
            if let iconSet = source["iconSet"] as? [[String: Any]] {
                for icon in iconSet {
                    if let asset = icon["iconAsset"] as? [String: Any],
                       let template = asset["URLTemplate"] as? String
                    {
                        let filled = template
                            .replacingOccurrences(of: "{w}", with: "512")
                            .replacingOccurrences(of: "{h}", with: "512")
                            .replacingOccurrences(of: "{c}", with: "bb")
                            .replacingOccurrences(of: "{f}", with: "png")
                        if let url = URL(string: filled) { return url }
                    }
                }
            }
            if let raw = string(source, ["iconUrl", "iconURL", "artworkUrl512", "artworkUrl100"]),
               let url = URL(string: raw)
            {
                return url
            }
        }
        return nil
    }

    private static func mapApp(catalog: [String: Any], detail: [String: Any]?, accountID: String) -> TestFlightApp? {
        let detail = detail ?? [:]
        let build = iosBuild(detail) ?? [:]
        let framework = (build["framework"] as? [String: Any])
            ?? (detail["framework"] as? [String: Any]) ?? [:]
        guard let bundleID = string(detail, ["bundleId", "bundleID"])
            ?? string(build, ["bundleId"])
            ?? string(catalog, ["bundleId", "bundleID"]),
            let name = localizedString(detail, ["displayName", "name"])
                ?? string(catalog, ["name", "appName", "bundleName"])
        else { return nil }
        let appID = string(catalog, ["appId", "adamId", "id"])
            ?? string(detail, ["appAdamId", "appId", "adamId", "id"]) ?? bundleID
        let catalogVersion = ((catalog["versions"] as? [[String: Any]])?.first)
            .flatMap { string($0, ["version", "shortVersion", "versionString"]) }
        return TestFlightApp(
            accountID: accountID,
            appID: appID,
            bundleID: bundleID,
            name: name,
            subtitle: string(detail, ["subtitle", "tagline", "subtitleText"]) ?? string(catalog, ["subtitle"]),
            developerName: string(detail, ["developerName", "providerName"])
                ?? string(build, ["developerName", "providerName"])
                ?? string(catalog, ["developerName", "providerName"]) ?? "",
            version: string(build, ["cfBundleShortVersion", "shortVersion"])
                ?? localizedString(framework, ["shortVersion", "cfBundleShortVersion"])
                ?? catalogVersion ?? "",
            buildNumber: string(build, ["cfBundleVersion", "buildVersion", "bundleVersion"])
                ?? localizedString(framework, ["bundleVersion", "cfBundleVersion"]) ?? "",
            artworkURL: iconURL([build, detail, catalog]),
            expiryDate: date(build, ["expiration", "expirationDate", "manuallyExpiredDate"]),
            whatToTest: localizedString(framework, ["testNotes"])
                ?? localizedString(build, ["whatsNew", "whatToTest"]),
            appDescription: string(build, ["description"]) ?? string(detail, ["description"]),
            supportedDevices: {
                let named = ((build["deviceFamilyInfo"] as? [[String: Any]]) ?? [])
                    .compactMap { $0["name"] as? String }
                if !named.isEmpty { return named }
                let families = (build["deviceFamilies"] as? [Any])?
                    .compactMap { ($0 as? NSNumber)?.intValue } ?? []
                let names = families.compactMap { [1: "iPhone", 2: "iPad", 3: "Apple TV", 4: "Apple Watch", 6: "Mac", 7: "Apple Vision"][$0] }
                return names.isEmpty ? ["iPhone", "iPad"] : names
            }(),
            downloadSizeBytes: int64(build, ["fileSize", "downloadSize"]),
            installedSizeBytes: int64(build, ["fileSizeUncompressed", "installedSize"]),
            minimumOSVersion: string(build, ["minimumOsVersion", "minimumOSVersion"]),
            releaseDate: date(build, ["releaseDate", "lastModified"]),
            publicTestingURL: (string(detail, ["shareUrl", "publicUrl", "publicTestingUrl", "joinUrl"]) ?? string(catalog, ["shareUrl", "publicUrl"])).flatMap(URL.init(string:)),
            privacyPolicyURL: (string(build, ["privacyPolicyUrl", "privacyPolicyURL"])
                ?? string(detail, ["privacyPolicyUrl", "privacyPolicyURL"])
                ?? string(framework, ["privacyPolicyUrl"]))
                .flatMap(URL.init(string:))
        )
    }

    private struct DownloadAsset {
        var url: URL
        var sinf: Data?
    }

    private static func findDownloadAsset(_ json: [String: Any]) -> DownloadAsset? {
        let data = (json["data"] as? [String: Any]) ?? json
        var sinf: Data?
        if let raw = findSinfString(data) {
            sinf = Data(base64Encoded: raw) ?? raw.data(using: .utf8)
        }
        if let packages = data["packages"] as? [String: Any] {
            let ordered = ["full"] + packages.keys.filter { $0 != "full" }.sorted()
            for key in ordered {
                if let package = packages[key] as? [String: Any],
                   let raw = package["url"] as? String, raw.hasPrefix("https://"),
                   let url = URL(string: raw)
                {
                    return DownloadAsset(url: url, sinf: sinf)
                }
            }
        }
        return nil
    }

    private static func findSinfString(_ node: Any) -> String? {
        if let dict = node as? [String: Any] {
            if let value = dict["sinf"] as? String, !value.isEmpty { return value }
            for child in dict.values {
                if let found = findSinfString(child) { return found }
            }
        } else if let array = node as? [Any] {
            for child in array {
                if let found = findSinfString(child) { return found }
            }
        }
        return nil
    }
}
