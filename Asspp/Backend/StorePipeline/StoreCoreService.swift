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
    case invalidCredentials
    case termsRequired
    case notSignedIn
    case remoteAnisetteCannotSignIn
    case message(String)

    var errorDescription: String? {
        switch self {
        case .unavailableOnThisPlatform:
            String(localized: "Store sign-in is only available in the iOS build.")
        case .remoteAnisetteCannotSignIn:
            String(localized: "On-Device Anisette is off. A remote Anisette server cannot replace the on-device proof App Store sign-in requires. Turn On-Device Anisette on in Settings > Anisette Servers, then sign in again.")
        case .twoFactorRequired:
            String(localized: "Two-factor authentication code required.")
        case .invalidCredentials:
            String(localized: "Incorrect Apple ID or password.")
        case .termsRequired:
            String(localized: "Apple requires accepting the updated App Store terms for this account. Accept them in the App Store, then try again.")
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


/// ApplePackage.Configuration.countryCode(for:) expects the bare
/// storefront id ("143441"), while the Rust core exports the full
/// X-Apple-Store-Front value ("143441-1,34"). Normalize at every
/// bridge boundary so region matching (US etc.) works.
enum StoreFrontID {
    static func normalized(_ raw: String) -> String {
        let head = raw.split(whereSeparator: { $0 == "-" || $0 == "," }).first.map(String.init) ?? raw
        return head.trimmingCharacters(in: .whitespaces)
    }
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
            // Prefer the core's live global storefront list over the
            // static fallback table.
            StorefrontCatalog.registerRuntimeStorefronts(
                created.supportedStorefronts().map {
                    (storefrontID: $0.storeFrontId, countryCode: $0.countryCode)
                }
            )
            core = created
            return created
        } catch {
            throw Self.mapError(error)
        }
    }

    /// Logs in with the modern store pipeline. Throws
    /// `StoreCoreError.twoFactorRequired` when Apple asks for a code;
    /// call again with `authCode` set (the Rust core caches the
    /// pending SAP handshake). First login downloads Apple signing
    /// components (~35 MB) into the app cache.
    func login(email: String, password: String, authCode: String?) async throws -> FfiAccountInfo {
        // Store sign-in needs the on-device Store ADI proof; a
        // remote Anisette server's GrandSlam headers cannot stand
        // in for it (that mismatch was the old HTTP 204). Refuse
        // clearly instead of failing obscurely at Apple.
        guard AnisetteStore.isOnDeviceEnabled() else {
            throw StoreCoreError.remoteAnisetteCannotSignIn
        }
        logger.info("store login started")
        let core = try requireCore()
        do {
            return try await core.login(
                email: email,
                password: password,
                authCode: (authCode?.isEmpty == true) ? nil : authCode
            )
        } catch FfiError.AuthCodeRequired {
            throw StoreCoreError.twoFactorRequired
        } catch FfiError.InvalidCredentials {
            throw StoreCoreError.invalidCredentials
        } catch {
            throw Self.mapError(error)
        }
    }

    /// Maps an FFI error to a typed StoreCoreError so callers can
    /// react (re-login on expiry, terms alert, 2FA sheet) instead
    /// of string-matching friendly text.
    static func mapError(_ error: Error) -> StoreCoreError {
        if let storeError = error as? StoreCoreError { return storeError }
        if let ffi = error as? FfiError {
            switch ffi {
            case .AuthCodeRequired:
                return .twoFactorRequired
            case .InvalidCredentials:
                return .invalidCredentials
            case .NotAuthenticated:
                return .notSignedIn
            case let .Network(message), let .Store(message), let .Io(message):
                if message.localizedCaseInsensitiveContains("terms") {
                    return .termsRequired
                }
            default:
                break
            }
        }
        return .message(friendlyMessage(for: error))
    }


    /// The redacted `[diag http=… failureType=… cookies=[…]]` suffix
    /// the Rust core appends to Mac-exchange failures, if present.
    /// Cookie names only (DSID redacted in Rust), safe to show in a
    /// screenshot so the next failure is pinpointable.
    static func diagnosticSuffix(in message: String) -> String? {
        guard let range = message.range(of: " [diag ") else { return nil }
        return String(message[range.lowerBound...])
    }

    /// Maps raw FFI errors to user-facing text; never dump
    /// FfiError.Internal(...) debug descriptions into the UI. The
    /// redacted `[diag …]` suffix is the one exception: it is kept so
    /// Mac store exchange failures name the HTTP status, Apple's
    /// failureType/message, and the cookie names received.
    static func friendlyMessage(for error: Error) -> String {
        if let ffi = error as? FfiError {
            switch ffi {
            case let .Internal(message):
                if message.contains("already being downloaded") {
                    return String(localized: "This app is already downloading. Check the Downloads tab.")
                }
                if let diag = diagnosticSuffix(in: message) {
                    let head = message[..<message.range(of: " [diag ")!.lowerBound]
                    return String(head) + diag
                }
                return String(localized: "Download failed. Please try again.")
            case .LicenseRequired:
                return String(localized: "A license is required for this app. Acquire the license first, then download.")
            case .NotAuthenticated:
                return String(localized: "Not signed in to an Apple ID account.")
            case .InvalidCredentials:
                return String(localized: "Incorrect Apple ID or password.")
            case .AuthCodeRequired:
                return String(localized: "Two-factor authentication code required.")
            case .Cancelled:
                return String(localized: "Cancelled.")
            case let .Network(message), let .Store(message), let .Io(message):
                if message.localizedCaseInsensitiveContains("terms") {
                    return String(localized: "Apple requires accepting the updated App Store terms for this account. Accept them in the App Store, then try again.")
                }
                if message.contains("already being downloaded") {
                    return String(localized: "This app is already downloading. Check the Downloads tab.")
                }
                return message
            }
        }
        let text = error.localizedDescription
        if text.contains("already being downloaded") {
            return String(localized: "This app is already downloading. Check the Downloads tab.")
        }
        if text.hasPrefix("Asspp.FfiError") || text.contains("FfiError.") {
            return String(localized: "Something went wrong. Please try again.")
        }
        return text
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
            throw Self.mapError(error)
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

    /// Restores the core session for a Keychain-bridged account.
    /// The bridged account (email + password + token) lives in the
    /// Keychain and survives uninstall/reinstall; the Rust core's
    /// own store lives in the app container and does not. So after
    /// a reinstall the account is present but the core knows
    /// nobody: silently re-login with the Keychain credential
    /// (token rotation) instead of asking the user again. Only a
    /// 2FA challenge or a rejected password surfaces to the UI.
    func restoreSession(for account: AppStore.UserAccount) async throws {
        let core = try requireCore()
        if core.listAccounts().contains(where: {
            $0.email == account.account.email
                || $0.directoryServicesId == account.account.directoryServicesIdentifier
        }) {
            try activateAccount(
                email: account.account.email,
                directoryServicesID: account.account.directoryServicesIdentifier
            )
            return
        }
        try await relogin(for: account)
    }

    /// In-flight re-logins by email, so concurrent restores
    /// (Home + TestFlight + a download) share one attempt — and
    /// one 2FA sheet — instead of racing the pending handshake.
    private var reloginTasks: [String: Task<Void, Error>] = [:]

    /// Token rotation: silent re-login with the Keychain credential,
    /// then re-bridge fresh token/cookies back into the Keychain
    /// account so nothing keeps stale session material. When Apple
    /// demands a two-factor code (typical after reinstall, when
    /// the core store was wiped), the global 2FA sheet is presented
    /// and the login retried with the entered code; a rejected
    /// code re-prompts with an explanation instead of dead-ending
    /// in a banner with nowhere to type.
    func relogin(for account: AppStore.UserAccount) async throws {
        let email = account.account.email
        lock.lock()
        if let existing = reloginTasks[email] {
            lock.unlock()
            return try await existing.value
        }
        let task = Task { try await self.performRelogin(for: account) }
        reloginTasks[email] = task
        lock.unlock()
        defer {
            lock.lock()
            reloginTasks[email] = nil
            lock.unlock()
        }
        try await task.value
    }

    private func performRelogin(for account: AppStore.UserAccount) async throws {
        guard !account.account.password.isEmpty else {
            throw StoreCoreError.notSignedIn
        }
        var authCode: String?
        var promptError: String?
        var attempts = 0
        let info: FfiAccountInfo
        while true {
            do {
                info = try await login(
                    email: account.account.email,
                    password: account.account.password,
                    authCode: authCode
                )
                break
            } catch StoreCoreError.twoFactorRequired {
                // First challenge, or the submitted code was
                // rejected/expired and Apple wants a fresh one.
                attempts += 1
                guard attempts <= 5,
                      let entered = await UserActionCenter.shared.requestTwoFactorCode(
                          email: account.account.email,
                          errorMessage: promptError
                      )
                else {
                    throw StoreCoreError.message(String(localized: "Two-factor authentication was cancelled. Pull to refresh to try again."))
                }
                authCode = entered
                promptError = String(localized: "That code was not accepted. Enter the latest 6-digit code and try again.")
            } catch StoreCoreError.invalidCredentials where authCode != nil {
                // Wrong code can surface as invalid credentials
                // rather than a fresh challenge; re-prompt instead
                // of blaming the (Keychain-verified) password.
                attempts += 1
                guard attempts <= 5,
                      let entered = await UserActionCenter.shared.requestTwoFactorCode(
                          email: account.account.email,
                          errorMessage: String(localized: "That code was not accepted. Enter the latest 6-digit code and try again.")
                      )
                else {
                    throw StoreCoreError.message(String(localized: "Two-factor authentication was cancelled. Pull to refresh to try again."))
                }
                authCode = entered
            }
        }
        if let session = try? await storeSession(accountID: info.id) {
            let bridged = ApplePackage.Account(
                email: session.email,
                password: account.account.password,
                appleId: session.email,
                store: StoreFrontID.normalized(session.storeFront),
                firstName: session.name,
                lastName: account.account.lastName,
                passwordToken: session.passwordToken,
                directoryServicesIdentifier: session.directoryServicesID,
                cookie: StoreSessionCookies.parse(session.cookiesJSON),
                pod: session.pod
            )
            await MainActor.run {
                _ = try? AppStore.this.save(email: session.email, account: bridged)
            }
        }
        // A fresh login supersedes any persisted TestFlight cookie
        // snapshot; TF rebuilds it from the new jar.
        AccountScope.remove(dsid: account.account.directoryServicesIdentifier)
        // Surfaces stuck on a stale error / empty list (e.g. Home
        // after a cancelled-then-completed 2FA from Downloads)
        // reload now that the session is back.
        await MainActor.run {
            NotificationCenter.default.post(name: .storeSessionRestored, object: nil)
        }
    }

    /// In-flight Mac store exchanges by email, shared like
    /// `reloginTasks` so concurrent TestFlight loads run one
    /// exchange — and show one 2FA sheet — not several.
    private var macExchangeTasks: [String: Task<StoreSession, Error>] = [:]

    /// Mac PET store exchange for TestFlight: re-authenticates
    /// with the Keychain credential under a Mac identity in the
    /// Rust core (`mac_store_exchange` FFI) so the returned jar
    /// carries the Mac cookies (`mt-tkn-`, `mz_at0-`,
    /// `mz_at_mau-`) a Configurator-flavor login never produces
    /// and without which TestFlight rejects the session. A 2FA
    /// challenge presents the global sheet and retries with the
    /// entered code (the core caches the pending handshake, as in
    /// `login`); a rejected code re-prompts. Errors name the
    /// stage (Mac store exchange / two-factor) so the UI banner
    /// says where it stopped.
    func macStoreExchange(for account: AppStore.UserAccount) async throws -> StoreSession {
        let email = account.account.email
        lock.lock()
        if let existing = macExchangeTasks[email] {
            lock.unlock()
            return try await existing.value
        }
        let task = Task { try await self.performMacStoreExchange(for: account) }
        macExchangeTasks[email] = task
        lock.unlock()
        defer {
            lock.lock()
            macExchangeTasks[email] = nil
            lock.unlock()
        }
        return try await task.value
    }

    private func performMacStoreExchange(for account: AppStore.UserAccount) async throws -> StoreSession {
        guard !account.account.password.isEmpty else {
            throw StoreCoreError.message(String(localized: "Mac store exchange needs the saved password for this account. Sign in again in Accounts, then retry TestFlight."))
        }
        logger.info("mac store exchange started")
        let core = try requireCore()
        var authCode: String?
        var promptError: String?
        var attempts = 0
        while true {
            do {
                // Like `exportStoreSession`, this FFI entry point
                // exists only in the CI-regenerated bindings (the
                // vendored ipatool_ffi.swift lags the patched Rust
                // core); the call follows the same pattern.
                let session = try await core.macStoreExchange(
                    email: account.account.email,
                    password: account.account.password,
                    authCode: (authCode?.isEmpty == true) ? nil : authCode
                )
                logger.info("mac store exchange completed")
                return Self.storeSession(from: session)
            } catch FfiError.AuthCodeRequired {
                attempts += 1
                authCode = try await macExchangeTwoFactorCode(
                    email: account.account.email, attempt: attempts,
                    errorMessage: promptError)
                promptError = String(localized: "That code was not accepted. Enter the latest 6-digit code and try again.")
            } catch FfiError.InvalidCredentials where authCode != nil {
                // Wrong code can surface as invalid credentials
                // rather than a fresh challenge; re-prompt instead
                // of blaming the (Keychain-verified) password.
                attempts += 1
                authCode = try await macExchangeTwoFactorCode(
                    email: account.account.email, attempt: attempts,
                    errorMessage: String(localized: "That code was not accepted. Enter the latest 6-digit code and try again."))
            } catch FfiError.InvalidCredentials {
                throw StoreCoreError.message(String(localized: "Mac store exchange failed: incorrect Apple ID or password. Sign in again in Accounts, then retry TestFlight."))
            } catch {
                let mapped = Self.mapError(error)
                if case .termsRequired = mapped { throw mapped }
                throw StoreCoreError.message(String(
                    format: String(localized: "Mac store exchange failed: %@"),
                    mapped.localizedDescription))
            }
        }
    }

    /// One two-factor prompt for the Mac store exchange: at most
    /// five codes, cancel and exhaustion worded distinctly, both
    /// naming the Mac store exchange / two-factor stage.
    private func macExchangeTwoFactorCode(email: String, attempt: Int,
                                          errorMessage: String?) async throws -> String {
        guard attempt <= 5 else {
            throw StoreCoreError.message(String(localized: "Mac store exchange failed during two-factor authentication: too many incorrect codes. Pull to refresh to try again."))
        }
        guard let entered = await UserActionCenter.shared.requestTwoFactorCode(
            email: email, errorMessage: errorMessage)
        else {
            throw StoreCoreError.message(String(localized: "Mac store exchange was cancelled during two-factor authentication. Pull to refresh to try again."))
        }
        return entered
    }

    /// Runs `body`; on an expired core session (NotAuthenticated)
    /// rotates the token once via silent re-login and retries.
    /// Only when rotation itself fails does the user see an error
    /// (and then re-login is genuinely required).
    func withSessionRetry<T>(
        account: AppStore.UserAccount,
        _ body: () async throws -> T
    ) async throws -> T {
        try await restoreSession(for: account)
        do {
            return try await body()
        } catch StoreCoreError.notSignedIn {
            // Session expired mid-flight: rotate (2FA sheet if
            // Apple asks) and retry once instead of dead-ending.
            try await relogin(for: account)
            return try await body()
        }
    }

    func removeCoreAccount(email: String, directoryServicesID: String) {
        guard let core = try? requireCore(),
              let match = core.listAccounts().first(where: {
                  $0.email == email || $0.directoryServicesId == directoryServicesID
              })
        else { return }
        _ = try? core.removeAccount(accountId: match.id)
    }

    /// Historical versions via the modern core (FFI list_versions).
    /// Replaces the legacy ApplePackage path that demanded a fresh
    /// iTunes Store sign-in even when already logged in.
    func listVersions(appID: Int64, account: AppStore.UserAccount) async throws -> [FfiVersionEntry] {
        try await withSessionRetry(account: account) {
            do {
                let list = try await requireCore().listVersions(
                    appId: appID, platform: .iphone, autoPurchase: false
                )
                return list.versions
            } catch {
                throw Self.mapError(error)
            }
        }
    }

    func versionMetadata(
        appID: Int64, externalVersionID: String, account: AppStore.UserAccount
    ) async throws -> FfiVersionMetadata {
        try await restoreSession(for: account)
        do {
            return try await requireCore().getVersionMetadata(
                appId: appID, externalVersionId: externalVersionID, platform: .iphone
            )
        } catch {
            throw Self.mapError(error)
        }
    }

    func storeSession(accountID: String?) async throws -> StoreSession {
        let core = try requireCore()
        do {
            let session = try await core.exportStoreSession(accountId: accountID)
            return Self.storeSession(from: session)
        } catch {
            throw Self.mapError(error)
        }
    }

    /// Maps the FFI session record (exported or Mac-exchanged;
    /// both return `FfiStoreSession`) to the Swift session type.
    private static func storeSession(from session: FfiStoreSession) -> StoreSession {
        StoreSession(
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
    }

    /// The Packages store is the single source of truth for finished
    /// IPAs; anything still in the core's download store is a leftover
    /// duplicate (pre-move builds copied instead of moving). Delete it
    /// so removing a download actually frees the space.
    func purgeCoreDownloadStore() {
        #if os(iOS) && !targetEnvironment(simulator)
        Task.detached(priority: .utility) { [weak self] in
            guard let self, let core = try? self.requireCore() else { return }
            for item in (try? core.listDownloads()) ?? [] {
                try? core.deleteDownload(id: item.id)
                try? FileManager.default.removeItem(atPath: item.filePath)
            }
        }
        #endif
    }

    func purchasedApps() async throws -> [FfiPurchasedApp] {
        do {
            return try await requireCore().listPurchasedApps()
        } catch {
            throw Self.mapError(error)
        }
    }

    /// Downloads an IPA through the Rust core (license purchase,
    /// SAP/AMD, SINF injection included) and returns its file URL.
    /// Claims a free license for `appID` under the active account
    /// (FFI purchase_license). The vendored bindings expose no
    /// terms-acceptance call; terms errors surface as a friendly
    /// message telling the user to accept in the App Store.
    func purchaseLicense(appID: Int64) async throws {
        logger.info("acquiring license app=\(appID)")
        do {
            try await requireCore().purchaseLicense(appId: appID, platform: .iphone)
        } catch {
            throw Self.mapError(error)
        }
    }

    func downloadIPA(
        appID: Int64, bundleID: String, name: String, artworkURL: String?,
        externalVersionID: String? = nil,
        cancelToken: FfiCancelToken? = nil,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        logger.info("store download started app=\(appID) bundle=\(bundleID)")
        do {
            let result = try await requireCore().downloadIpa(
                appId: appID,
                bundleId: bundleID,
                appName: name,
                artworkUrl: artworkURL,
                externalVersionId: externalVersionID,
                platform: .iphone,
                autoPurchase: true,
                progress: DownloadProgressRelay(progress),
                cancelToken: cancelToken
            )
            return URL(fileURLWithPath: result.filePath)
        } catch {
            throw Self.mapError(error)
        }
    }
}

#else

final class StoreCoreService: StoreSessionProvider, @unchecked Sendable {
    static let shared = StoreCoreService()
    private init() {}

    func purgeCoreDownloadStore() {}

    func login(email: String, password: String, authCode: String?) async throws -> Never {
        throw StoreCoreError.unavailableOnThisPlatform
    }

    static func friendlyMessage(for error: Error) -> String {
        error.localizedDescription
    }

    func storeSession(accountID: String?) async throws -> StoreSession {
        throw StoreCoreError.unavailableOnThisPlatform
    }

    func macStoreExchange(for account: AppStore.UserAccount) async throws -> StoreSession {
        throw StoreCoreError.unavailableOnThisPlatform
    }
}

#endif


#if os(iOS) && !targetEnvironment(simulator)
/// Bridges UniFFI download stages to a 0...1 fraction.
private final class DownloadProgressRelay: FfiDownloadProgressCallback, @unchecked Sendable {
    private let handler: @Sendable (Double) -> Void
    init(_ handler: @escaping @Sendable (Double) -> Void) { self.handler = handler }
    func onProgress(stage: FfiDownloadStage) {
        switch stage {
        case let .downloading(receivedBytes, totalBytes, _):
            if let totalBytes, totalBytes > 0 {
                handler(Double(receivedBytes) / Double(totalBytes))
            }
        case .patching, .decrypting(_, _), .completed:
            handler(0.99)
        default:
            break
        }
    }
}

#endif

// MARK: - Purchased service (real pipeline)

struct StoreCorePurchasedService: PurchasedService {
    func fetchPurchased(account: AppStore.UserAccount) async throws -> [PurchasedApp] {
        #if os(iOS) && !targetEnvironment(simulator)
        let core = StoreCoreService.shared
        let apps = try await core.withSessionRetry(account: account) {
            try await core.purchasedApps()
        }
        let mapped = apps.map { app in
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
        let country = StorefrontCatalog.countryCode(forStoreFront: account.account.store) ?? "US"
        return await PurchasedMetadataEnricher.enrich(mapped, countryCode: country)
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
            // cookie_store crate JSON: {"raw_cookie": "name=value; ...",
            // "path": [...], "domain": {...}} — no name/value keys.
            if let raw = dict["raw_cookie"] as? String,
               let pair = raw.split(separator: ";").first,
               let eq = pair.firstIndex(of: "=")
            {
                let name = pair[..<eq].trimmingCharacters(in: .whitespaces)
                let value = pair[pair.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    cookies.append(ApplePackage.Cookie(
                        name: name, value: value, path: "/", domain: nil,
                        expiresAt: nil, httpOnly: false, secure: true
                    ))
                }
            } else if let name = dict["name"] as? String,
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
