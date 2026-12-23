//
//  TFService.swift
//  Asspp
//
//  Asspp glue between the ported iPadn TestFlightKit
//  (https://github.com/mengangs/ipadn by mengangs) and Asspp's
//  `TestFlightService` protocol. The store session comes from
//  Asspp's Rust core (`StoreCoreService.restoreSession` +
//  `storeSession(accountID:)`); everything TestFlight-shaped is
//  the ported kit. Thank you to the iPadn author and contributors.
//
//  Copyright (C) mengangs and iPadn contributors, and the Asspp
//  contributors for the adaptations in this file.
//  This file is part of a combined work distributed under the
//  GNU General Public License, version 2. See LICENSE at the
//  repository root and NOTICE.md for third-party notices.
//

import Foundation

/// TestFlight service backed by the ported iPadn TestFlightKit.
///
/// Default TestFlight service in `HomeStore` /
/// `DownloadCoordinator`. There is no fallback client, because
/// falling back would mask the ported kit's precise invariant
/// errors (e.g. which of the ten store cookies the exported jar
/// is missing); those diagnostics go to the log, not the UI.
struct TestFlightKitService: TestFlightService {
    private struct Authenticated {
        var context: TFContext
        var session: TFSession
    }

    private static func log(_ text: String) {
        let clean = TFRedaction.clean(text)
        TFLog.append(clean)
        logger.info("testflight: \(clean)")
    }

    // MARK: - Session

    /// One Mac store exchange per authenticate flow, however the
    /// retries nest (invariant rotation included).
    private final class ExchangeGate {
        var attempted = false
    }

    /// The exported store session plus the merged cookie jar,
    /// before any TestFlight context is built from it.
    private struct Prepared {
        var store: StoreSession
        var dsid: String
        var cookies: [String: String]
    }

    private func authenticate(account: AppStore.UserAccount) async throws -> Authenticated {
        #if os(iOS) && !targetEnvironment(simulator)
        try await StoreCoreService.shared.restoreSession(for: account)
        #endif
        let gate = ExchangeGate()
        do {
            return try await authenticateFlow(account: account, gate: gate)
        } catch let error as TFError {
            // Incomplete session material right after sign-in is
            // usually a stale snapshot or a jar exported before the
            // fresh login settled. Invalidate the snapshot, rotate
            // once (2FA sheet if Apple asks), re-export, retry —
            // instead of telling a just-signed-in user to sign in.
            // A strict-whitelist invariant after the Mac exchange
            // is not this: rotating would only re-export the same
            // Configurator jar, so it surfaces as-is.
            guard case .invariant = error, !gate.attempted else { throw error }
            Self.log("session incomplete, invalidating snapshot and rotating once")
            AccountScope.remove(dsid: account.account.directoryServicesIdentifier)
            #if os(iOS) && !targetEnvironment(simulator)
            try await StoreCoreService.shared.relogin(for: account)
            #endif
            return try await authenticateFlow(account: account, gate: gate)
        }
    }

    /// TestFlight rejects a Configurator-flavor jar: it lacks the
    /// Mac cookies (`mt-tkn-`, `mz_at0-`, `mz_at_mau-`) only a Mac
    /// PET store exchange produces. So: jar already carrying them
    /// tries TestFlight directly; missing Mac cookies — or a
    /// session-rejected answer despite them (stale snapshot) —
    /// runs the Mac store exchange once, merges its jar, and
    /// retries TestFlight once under the full ten-cookie
    /// whitelist. Before the exchange nothing hard-fails on the
    /// Mac cookies' absence.
    private func authenticateFlow(account: AppStore.UserAccount,
                                  gate: ExchangeGate) async throws -> Authenticated {
        let prepared = try await prepare(account: account)
        let missingMac = StoreContextBuilder.missingMacCookies(
            prepared.cookies, dsid: prepared.dsid)
        guard missingMac.isEmpty else {
            Self.log("session: missing Mac cookies "
                + missingMac.joined(separator: ",")
                + "; running Mac store exchange")
            return try await exchangeAndRetry(
                account: account, prepared: prepared, gate: gate)
        }
        do {
            return try await attempt(prepared: prepared,
                                     cookies: prepared.cookies,
                                     amdm: prepared.store.amdM,
                                     storeFront: prepared.store.storeFront,
                                     requireMacCookies: false)
        } catch let error as TFError where Self.isSessionRejected(error) {
            Self.log("session: TestFlight rejected the jar despite Mac "
                + "cookies; running Mac store exchange once")
            return try await exchangeAndRetry(
                account: account, prepared: prepared, gate: gate)
        }
    }

    /// The session-rejected shape of a `TFAPI.authenticate`
    /// failure. Other HTTP errors (429, 5xx) are not a jar problem
    /// and must not trigger an exchange (and a possible 2FA sheet).
    private static func isSessionRejected(_ error: TFError) -> Bool {
        if case let .http(status, _, _) = error {
            return status == 401 || status == 403
        }
        return false
    }

    private func exchangeAndRetry(account: AppStore.UserAccount,
                                  prepared: Prepared,
                                  gate: ExchangeGate) async throws -> Authenticated {
        guard !gate.attempted else {
            throw TFError.staged(String(localized: "TestFlight session was rejected and the Mac store exchange has already been tried. Pull to refresh to try again."))
        }
        gate.attempted = true
        // Stage errors (Mac store exchange / two-factor) are
        // already named by StoreCoreService; let them through.
        let exchanged = try await StoreCoreService.shared.macStoreExchange(for: account)
        if !exchanged.directoryServicesID.isEmpty,
           exchanged.directoryServicesID != prepared.dsid
        {
            throw TFError.staged(String(localized: "Mac store exchange returned a different account. Sign in again in Accounts, then retry TestFlight."))
        }
        if !exchanged.email.isEmpty,
           exchanged.email.caseInsensitiveCompare(account.account.email) != .orderedSame
        {
            throw TFError.staged(String(localized: "Mac store exchange returned a different account. Sign in again in Accounts, then retry TestFlight."))
        }

        // The exchanged jar wins on conflict; the prepared jar
        // only fills names the exchange did not return.
        var merged = prepared.cookies
        for cookie in StoreSessionCookies.parse(exchanged.cookiesJSON)
        where !cookie.value.isEmpty {
            merged[cookie.name] = cookie.value
        }
        let missingMac = StoreContextBuilder.missingMacCookies(merged, dsid: prepared.dsid)
        Self.log("mac exchange: dsid …\(prepared.dsid.suffix(4)) cookies \(merged.count) "
            + "[\(merged.keys.sorted().joined(separator: ","))] "
            + "missingMac [\(missingMac.joined(separator: ","))] "
            + "amdM \(exchanged.amdM?.count ?? 0) chars front \(exchanged.storeFront)")

        // Persist the merged jar under the full ten-cookie
        // whitelist before retrying, so the next launch starts
        // from the Mac jar — and an exchange that came back
        // without the Mac cookies fails here, naming the stage,
        // instead of snapshotting a jar TestFlight will reject.
        do {
            try AccountScope.store(dsid: prepared.dsid, wireCookies: merged,
                                   requireMacCookies: true, log: Self.log)
        } catch let error as TFError {
            if case let .invariant(_, _, actual) = error {
                let detail = actual.hasPrefix("缺少 ")
                    ? String(actual.dropFirst(3)) : actual
                // Received cookie names (redacted) ride along so a
                // screenshot shows what the exchange actually got.
                let received = TFRedaction.clean(
                    merged.keys.sorted().joined(separator: ","))
                throw TFError.staged(String(
                    format: String(localized: "Mac store exchange finished but the session is still incomplete (missing %@). Pull to refresh to try again."),
                    TFRedaction.clean(detail))
                    + " [diag cookies=[\(received)]]")
            }
            throw error
        }

        do {
            return try await attempt(
                prepared: prepared, cookies: merged,
                amdm: exchanged.amdM ?? prepared.store.amdM,
                storeFront: exchanged.storeFront.isEmpty
                    ? prepared.store.storeFront : exchanged.storeFront,
                requireMacCookies: true)
        } catch let error as TFError where Self.isSessionRejected(error) {
            throw TFError.staged(String(localized: "TestFlight session was still rejected after the Mac store exchange. Pull to refresh to try again."))
        }
    }

    private func prepare(account: AppStore.UserAccount) async throws -> Prepared {
        let store = try await StoreCoreService.shared.storeSession(accountID: nil)
        let dsid = store.directoryServicesID.isEmpty
            ? account.account.directoryServicesIdentifier
            : store.directoryServicesID
        guard !dsid.isEmpty else { throw TFError.noAccount }
        if !store.email.isEmpty,
           store.email.caseInsensitiveCompare(account.account.email) != .orderedSame
        {
            throw TFError.malformed("当前商店会话与所选账号不一致，请重新登录该账号")
        }

        // Freshest first: the Rust core's live jar is the session
        // that just authenticated and wins on conflict. Bridged
        // Keychain cookies and the persisted TF snapshot only fill
        // names the fresh jar lacks (e.g. Mac-exchange cookies);
        // a stale snapshot must never shadow a fresh login.
        var cookies: [String: String] = [:]
        if let snapshot = AccountScope.cookies(for: dsid) {
            for (name, value) in snapshot where !value.isEmpty {
                cookies[name] = value
            }
        }
        for cookie in account.account.cookie where !cookie.value.isEmpty {
            cookies[cookie.name] = cookie.value
        }
        for cookie in StoreSessionCookies.parse(store.cookiesJSON) where !cookie.value.isEmpty {
            cookies[cookie.name] = cookie.value
        }
        Self.log("session: dsid …\(dsid.suffix(4)) cookies \(cookies.count) "
            + "[\(cookies.keys.sorted().joined(separator: ","))] "
            + "amdM \(store.amdM?.count ?? 0) chars front \(store.storeFront)")
        return Prepared(store: store, dsid: dsid, cookies: cookies)
    }

    /// Builds the context from `cookies` and authenticates with
    /// TestFlight once. `requireMacCookies` is true only on the
    /// post-exchange retry, where the full ten-cookie whitelist
    /// applies.
    private func attempt(prepared: Prepared, cookies: [String: String],
                         amdm: String?, storeFront: String,
                         requireMacCookies: Bool) async throws -> Authenticated {
        // Always build from the merged fresh jar; TFLogin.context
        // re-snapshots it, so the persisted jar tracks the latest
        // login instead of shadowing it.
        let context = try TFLogin.context(
            dsid: prepared.dsid, cookies: cookies, amdm: amdm,
            storeFront: storeFront.isEmpty ? nil : storeFront,
            requireMacCookies: requireMacCookies,
            log: Self.log)
        // On-Device Anisette OFF: the selected remote server is
        // the Anisette source, so its GrandSlam headers ride on
        // the TestFlight authenticate request. A fetch failure is
        // surfaced, not silently dropped — the user chose remote.
        var mergedContext = context
        if let remote = try await AnisetteService.remoteHeadersIfEnabled() {
            var headers = mergedContext.headers
            for (name, value) in remote.headers {
                headers[name] = value
            }
            mergedContext = TFContext(body: mergedContext.body,
                                hardware20: mergedContext.hardware20,
                                storefront: mergedContext.storefront,
                                headers: headers,
                                dsid: mergedContext.dsid,
                                storeCookies: mergedContext.storeCookies)
            Self.log("remote anisette headers merged: "
                + remote.headers.keys.sorted().joined(separator: ","))
        }
        let session = try await TFAPI.authenticate(context: mergedContext, log: Self.log)
        return Authenticated(context: mergedContext, session: session)
    }

    // MARK: - List / detail

    func fetchTestFlightApps(account: AppStore.UserAccount) async throws -> [TestFlightApp] {
        let auth = try await authenticate(account: account)
        // Catalog and bulk details both need only the session:
        // run them concurrently instead of two serial round-trips
        // with allDetailsCount payloads back to back.
        async let catalogFetch = TFAPI.catalog(session: auth.session, log: Self.log)
        async let detailsFetch = TFAPI.bulkAppDetailsV3(session: auth.session, log: Self.log)
        let catalog = try await catalogFetch
        let bulk = await detailsFetch
        let details = await TFAPI.mergingRetired(
            catalogApps: catalog, details: bulk, log: Self.log)
        let apps = catalog.map { app in
            Self.map(catalog: app, detail: details[app.id], accountID: account.id)
        }
        Self.storeCache(apps, account: account)
        return apps
    }

    // MARK: - List cache (stale-while-revalidate)

    /// Last fetched list per account, shown instantly on the next
    /// visit while a fresh fetch runs in the background. Keyed by a
    /// hash of the account id; contains no session material.
    private static func cacheURL(account: AppStore.UserAccount) -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let digest = account.id.utf8.reduce(UInt64(1469598103934665603)) {
            ($0 ^ UInt64($1)) &* 1099511628211
        }
        return base.appendingPathComponent("Asspp/TestFlightCache", isDirectory: true)
            .appendingPathComponent(String(digest, radix: 16) + ".json")
    }

    func cachedTestFlightApps(account: AppStore.UserAccount) -> [TestFlightApp]? {
        guard let url = Self.cacheURL(account: account),
              let data = try? Data(contentsOf: url),
              let apps = try? JSONDecoder().decode([TestFlightApp].self, from: data),
              !apps.isEmpty else { return nil }
        return apps.map { var app = $0; app.downloadState = .idle; return app }
    }

    static func removeCache(account: AppStore.UserAccount) {
        if let url = cacheURL(account: account) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func storeCache(_ apps: [TestFlightApp], account: AppStore.UserAccount) {
        guard let url = cacheURL(account: account) else { return }
        let snapshot = apps.map { var app = $0; app.downloadState = .idle; return app }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func map(catalog: TFBetaApp, detail: TFAppDetail?,
                            accountID: String) -> TestFlightApp {
        let iosBuild = detail?.platformBuilds?.first {
            $0.platform.lowercased() == "ios" && !$0.isWatchOnly
        } ?? detail?.downloadablePlatformBuilds.first
        let iconTemplate = detail?.iconAsset?.urlTemplate ?? catalog.iconTemplate
        return TestFlightApp(
            accountID: accountID,
            appID: catalog.id,
            bundleID: detail?.bundleID.isEmpty == false ? detail!.bundleID : catalog.bundleID,
            name: detail?.name.isEmpty == false ? detail!.name : catalog.name,
            subtitle: detail?.compatibilityStatement,
            developerName: detail?.developerName.isEmpty == false
                ? detail!.developerName : (catalog.developerName ?? ""),
            version: iosBuild?.shortVersion.isEmpty == false
                ? iosBuild!.shortVersion : (detail?.shortVersion ?? catalog.latestVersion ?? ""),
            buildNumber: iosBuild?.buildVersion.isEmpty == false
                ? iosBuild!.buildVersion : (detail?.buildVersion ?? ""),
            artworkURL: iconTemplate.flatMap { TFIcon.url(from: $0, side: 512) },
            expiryDate: TFAppDetail.parseISO8601(iosBuild?.expirationISO ?? detail?.expirationISO),
            whatToTest: iosBuild?.whatsNew ?? detail?.whatsNew,
            appDescription: detail?.description,
            supportedDevices: detail?.supportedDevices ?? [],
            downloadSizeBytes: iosBuild?.fileSizeBytes ?? detail?.fileSizeBytes,
            installedSizeBytes: iosBuild?.fileSizeUncompressedBytes
                ?? detail?.fileSizeUncompressedBytes,
            minimumOSVersion: nil,
            releaseDate: iosBuild?.releaseDate ?? detail?.releaseDate,
            publicTestingURL: detail?.shareURL.flatMap(URL.init(string:)),
            privacyPolicyURL: detail?.privacyPolicyURL.flatMap(URL.init(string:))
        )
    }

    // MARK: - Download

    func download(
        _ app: TestFlightApp, account: AppStore.UserAccount,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let auth = try await authenticate(account: account)
        guard !app.bundleID.isEmpty else {
            throw TFError.malformed("该应用缺少 bundle ID，无法下载")
        }
        let buildID = try await TFAPI.buildID(
            appID: app.appID, session: auth.session, log: Self.log)
        let metadata = try await TFAPI.installMetadata(
            appID: app.appID, buildID: buildID, session: auth.session,
            headers: auth.context.headers, dsid: auth.context.dsid,
            hardware20: auth.context.hardware20,
            storefront: auth.context.storefront, log: Self.log)
        let envelope = try TFDownload.envelope(
            dsid: auth.context.dsid, headers: auth.context.headers,
            storeCookies: auth.context.storeCookies,
            udid: auth.context.hardware20.map { String(format: "%02x", $0) }.joined())
        let session = auth.session
        let context = auth.context
        let report = try await TFDownload.run(
            bundle: app.bundleID, context: envelope,
            hardware20: context.hardware20, identity: context.headers,
            metadata: metadata, buildID: buildID,
            versionLabel: app.versionLabel, platform: "ios",
            progress: { written, total in
                if total > 0 {
                    progress(min(max(Double(written) / Double(total), 0), 1))
                }
            },
            refresh: {
                try? await TFAPI.installMetadata(
                    appID: app.appID, buildID: buildID, session: session,
                    headers: context.headers, dsid: context.dsid,
                    hardware20: context.hardware20,
                    storefront: context.storefront, log: Self.log)
            },
            log: Self.log)
        progress(1)
        return report.output
    }
}
