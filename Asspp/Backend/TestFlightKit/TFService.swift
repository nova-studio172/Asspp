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

    private func authenticate(account: AppStore.UserAccount) async throws -> Authenticated {
        #if os(iOS) && !targetEnvironment(simulator)
        try await StoreCoreService.shared.restoreSession(for: account)
        #endif
        do {
            return try await authenticateOnce(account: account)
        } catch let error as TFError {
            // Incomplete session material right after sign-in is
            // usually a stale snapshot or a jar exported before the
            // fresh login settled. Invalidate the snapshot, rotate
            // once (2FA sheet if Apple asks), re-export, retry —
            // instead of telling a just-signed-in user to sign in.
            guard case .invariant = error else { throw error }
            Self.log("session incomplete, invalidating snapshot and rotating once")
            AccountScope.remove(dsid: account.account.directoryServicesIdentifier)
            #if os(iOS) && !targetEnvironment(simulator)
            try await StoreCoreService.shared.relogin(for: account)
            #endif
            return try await authenticateOnce(account: account)
        }
    }

    private func authenticateOnce(account: AppStore.UserAccount) async throws -> Authenticated {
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

        // Always build from the merged fresh jar; TFLogin.context
        // re-snapshots it, so the persisted jar tracks the latest
        // login instead of shadowing it.
        let context = try TFLogin.context(
            dsid: dsid, cookies: cookies, amdm: store.amdM,
            storeFront: store.storeFront.isEmpty ? nil : store.storeFront,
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
        let catalog = try await TFAPI.catalog(session: auth.session, log: Self.log)
        let details = await TFAPI.allAppDetailsV3(
            for: catalog, session: auth.session, log: Self.log)
        return catalog.map { app in
            Self.map(catalog: app, detail: details[app.id], accountID: account.id)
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
