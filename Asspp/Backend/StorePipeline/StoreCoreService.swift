//
//  StoreCoreService.swift
//  Asspp
//
//  Wrapper around the ipatool-rs UniFFI core (MIT, Kosthi/ipatool-rs;
//  see Vendor/IpatoolFFI/LICENSE-ipatool-rs). This is the modern store
//  pipeline: SAP-signed requests + Store ADI device proof generated
//  on-device, replacing the dead legacy login that returned HTTP 204.
//
//  The FFI static libs are built in CI (Codemagic) into
//  Vendor/IpatoolFFI/lib; bindings in Backend/IpatoolFFI are
//  regenerated there from the patched ipatool-rs (session export).
//  On macOS / simulator there is no FFI lib, so every entry point
//  throws a clear error instead of failing to link.
//

import ApplePackage
import Foundation

enum StoreCoreError: LocalizedError {
    case unavailableOnThisPlatform
    case twoFactorRequired
    case notSignedIn
    case message(String)

    var errorDescription: String? {
        switch self {
        case .unavailableOnThisPlatform:
            String(localized: "Store sign-in is only available in the iOS build.")
        case .twoFactorRequired:
            String(localized: "Two-factor authentication code required.")
        case .notSignedIn:
            String(localized: "Not signed in to an Apple ID account.")
        case let .message(text):
            text
        }
    }
}

/// Session material exported from the Rust core for TestFlight and
/// legacy account bridging. Contains secrets: never log it.
struct StoreSession: Sendable {
    var email: String
    var name: String
    var directoryServicesID: String
    var storeFront: String
    var pod: String?
    var passwordToken: String
    var cookiesJSON: String
    var amd: String?
    var amdM: String?
    var guid: String
}

protocol StoreSessionProvider: Sendable {
    func storeSession(accountID: String?) async throws -> StoreSession
}

#if os(iOS) && !targetEnvironment(simulator)

final class StoreCoreService: StoreSessionProvider, @unchecked Sendable {
    static let shared = StoreCoreService()

    private let lock = NSLock()
    private var core: IpatoolCore?

    private init() {}

    private func requireCore() throws -> IpatoolCore {
        lock.lock()
        defer { lock.unlock() }
        if let core { return core }
        do {
            let created = try IpatoolCore(dataDirOverride: nil, cacheDirOverride: nil)
            core = created
            return created
        } catch {
            throw StoreCoreError.message(error.localizedDescription)
        }
    }

    /// Logs in with the modern store pipeline. Throws
    /// `StoreCoreError.twoFactorRequired` when Apple asks for a code;
    /// call again with `authCode` set (the Rust core caches the
    /// pending SAP handshake). First login downloads Apple signing
    /// components (~35 MB) into the app cache.
    func login(email: String, password: String, authCode: String?) async throws -> FfiAccountInfo {
        let core = try requireCore()
        do {
            return try await core.login(
                email: email,
                password: password,
                authCode: (authCode?.isEmpty == true) ? nil : authCode
            )
        } catch FfiError.AuthCodeRequired {
            throw StoreCoreError.twoFactorRequired
        } catch {
            throw StoreCoreError.message(error.localizedDescription)
        }
    }

    func accounts() throws -> [FfiAccountInfo] {
        try requireCore().listAccounts()
    }

    func currentAccount() throws -> FfiAccountInfo? {
        try requireCore().currentAccount()
    }

    @discardableResult
    func switchAccount(id: String) throws -> FfiAccountInfo {
        do {
            return try requireCore().switchAccount(accountId: id)
        } catch {
            throw StoreCoreError.message(error.localizedDescription)
        }
    }

    /// Switches the Rust core to the account matching `email` when it
    /// is not already active. FFI account ids are opaque; match by
    /// email / directory services id.
    func activateAccount(email: String, directoryServicesID: String) throws {
        let core = try requireCore()
        if let current = core.currentAccount(),
           current.email == email || current.directoryServicesId == directoryServicesID
        {
            return
        }
        guard let match = core.listAccounts().first(where: {
            $0.email == email || $0.directoryServicesId == directoryServicesID
        }) else {
            throw StoreCoreError.notSignedIn
        }
        _ = try core.switchAccount(accountId: match.id)
    }

    func storeSession(accountID: String?) async throws -> StoreSession {
        let core = try requireCore()
        do {
            let session = try await core.exportStoreSession(accountId: accountID)
            return StoreSession(
                email: session.email,
                name: session.name,
                directoryServicesID: session.directoryServicesId,
                storeFront: session.storeFront,
                pod: session.pod,
                passwordToken: session.passwordToken,
                cookiesJSON: session.cookiesJson,
                amd: session.amd,
                amdM: session.amdM,
                guid: session.guid
            )
        } catch {
            throw StoreCoreError.message(error.localizedDescription)
        }
    }

    func purchasedApps() async throws -> [FfiPurchasedApp] {
        do {
            return try await requireCore().listPurchasedApps()
        } catch {
            throw StoreCoreError.message(error.localizedDescription)
        }
    }

    /// Downloads an IPA through the Rust core (license purchase,
    /// SAP/AMD, SINF injection included) and returns its file URL.
    func downloadIPA(appID: Int64, bundleID: String, name: String, artworkURL: String?) async throws -> URL {
        do {
            let result = try await requireCore().downloadIpa(
                appId: appID,
                bundleId: bundleID,
                appName: name,
                artworkUrl: artworkURL,
                externalVersionId: nil,
                platform: .iphone,
                autoPurchase: true,
                progress: nil,
                cancelToken: nil
            )
            return URL(fileURLWithPath: result.filePath)
        } catch {
            throw StoreCoreError.message(error.localizedDescription)
        }
    }
}

#else

final class StoreCoreService: StoreSessionProvider, @unchecked Sendable {
    static let shared = StoreCoreService()
    private init() {}

    func login(email: String, password: String, authCode: String?) async throws -> Never {
        throw StoreCoreError.unavailableOnThisPlatform
    }

    func storeSession(accountID: String?) async throws -> StoreSession {
        throw StoreCoreError.unavailableOnThisPlatform
    }
}

#endif

// MARK: - Purchased service (real pipeline)

struct StoreCorePurchasedService: PurchasedService {
    func fetchPurchased(account: AppStore.UserAccount) async throws -> [PurchasedApp] {
        #if os(iOS) && !targetEnvironment(simulator)
        let core = StoreCoreService.shared
        try core.activateAccount(
            email: account.account.email,
            directoryServicesID: account.account.directoryServicesIdentifier
        )
        let apps = try await core.purchasedApps()
        return apps.map { app in
            PurchasedApp(
                accountID: account.id,
                appID: String(app.id),
                bundleID: app.bundleId,
                name: app.name,
                developerName: "",
                version: app.version,
                artworkURL: app.artworkUrl.flatMap(URL.init(string:)),
                purchaseDate: app.purchaseDateUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                isDelisted: false
            )
        }
        #else
        throw StoreCoreError.unavailableOnThisPlatform
        #endif
    }

    func download(_ app: PurchasedApp, account: AppStore.UserAccount) async throws -> URL {
        #if os(iOS) && !targetEnvironment(simulator)
        let core = StoreCoreService.shared
        try core.activateAccount(
            email: account.account.email,
            directoryServicesID: account.account.directoryServicesIdentifier
        )
        guard let appID = Int64(app.appID) else {
            throw StoreCoreError.message(String(localized: "Invalid app identifier."))
        }
        return try await core.downloadIPA(
            appID: appID,
            bundleID: app.bundleID,
            name: app.name,
            artworkURL: app.artworkURL?.absoluteString
        )
        #else
        throw StoreCoreError.unavailableOnThisPlatform
        #endif
    }
}

/// Tolerant parser for the Rust cookie_store JSON dump. The exact
/// schema is an implementation detail of the cookie_store crate, so
/// walk the JSON tree and collect objects carrying name/value pairs.
enum StoreSessionCookies {
    static func parse(_ json: String) -> [ApplePackage.Cookie] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data)
        else { return [] }
        var cookies: [ApplePackage.Cookie] = []
        collect(root, into: &cookies)
        return cookies
    }

    private static func collect(_ node: Any, into cookies: inout [ApplePackage.Cookie]) {
        if let dict = node as? [String: Any] {
            if let name = dict["name"] as? String,
               let value = dict["value"] as? String
            {
                cookies.append(ApplePackage.Cookie(
                    name: name,
                    value: value,
                    path: dict["path"] as? String ?? "/",
                    domain: dict["domain"] as? String,
                    expiresAt: nil,
                    httpOnly: dict["http_only"] as? Bool ?? dict["httpOnly"] as? Bool ?? false,
                    secure: dict["secure"] as? Bool ?? true
                ))
            }
            for child in dict.values { collect(child, into: &cookies) }
        } else if let array = node as? [Any] {
            for child in array { collect(child, into: &cookies) }
        }
    }
}
