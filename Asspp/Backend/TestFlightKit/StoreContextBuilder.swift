//
//  StoreContextBuilder.swift
//  Asspp
//
//  Ported from iPadn (https://github.com/mengangs/ipadn) by mengangs,
//  TestFlightKit/StoreContextBuilder.swift, with adaptations for Asspp (see
//  REWRITE_NOTES.md). Thank you to the iPadn author and contributors.
//
//  Copyright (C) mengangs and iPadn contributors.
//  This file is part of a combined work distributed under the
//  GNU General Public License, version 2. See LICENSE at the
//  repository root and NOTICE.md for third-party notices.
//

import Foundation

/// The only way a store context is assembled.
///
/// Everything that can silently poison a request is decided here: which cookies travel,
/// that the numeric `dsId` matches the string `dsid`, that `kbSync` / `udid` / `DsPrsId`
/// come from one identity, and that the account really produced `mz_at_ssl-<dsid>`.
public enum StoreContextBuilder {

    /// The ten cookies a working store session carries. Extras are dropped, missing ones
    /// fail: a partial set produces `401` or a `500` on install, which reads like a
    /// server problem rather than a local mistake.
    public static func allowedNames(dsid: String) -> [String] {
        [
            "X-Dsid", "hsaccnt", "itspod",
            "mt-tkn-" + dsid, "mz_at0-" + dsid, "mz_at_mau-" + dsid, "mz_at_ssl-" + dsid,
            "pldfltcid", "tv-pldfltcid", "wosid-lite",
        ]
    }

    /// `dsid` travels as a string in the context and as a number in the authenticate body;
    /// the conversion happens once, here, and an empty or non-numeric dsid fails loudly.
    public static func numericDsid(_ dsid: String) throws -> Int {
        guard let value = Int(dsid), value > 0 else {
            throw TFError.invariant("dsId", expected: "正整数", actual: dsid)
        }
        return value
    }

    /// Fails unless the account's own `mz_at_ssl-<dsid>` is present. No fallback: a context
    /// without it cannot be signed and will 401 on the first signed call.
    public static func assertSigned(_ cookies: [String: String], dsid: String) throws {
        let key = "mz_at_ssl-" + dsid
        guard let value = cookies[key], !value.isEmpty else {
            throw TFError.invariant(key, expected: "非空 cookie", actual: "缺失")
        }
    }

    /// The three cookies only a Mac PET store exchange produces.
    /// A Configurator-flavor store login (Asspp's Rust core login)
    /// never sets them, and TestFlight rejects a jar without them,
    /// so `TFService` runs the Mac store exchange
    /// (`StoreCoreService.macStoreExchange`) to obtain them.
    public static func macCookieNames(dsid: String) -> [String] {
        ["mt-tkn-" + dsid, "mz_at0-" + dsid, "mz_at_mau-" + dsid]
    }

    /// Mac-exchange cookies absent (or empty) in `cookies`, by name.
    public static func missingMacCookies(_ cookies: [String: String], dsid: String) -> [String] {
        macCookieNames(dsid: dsid).filter { cookies[$0]?.isEmpty != false }
    }

    /// Cookies a Configurator-flavor store login always produces.
    /// Before a Mac store exchange has been attempted these are the
    /// only required names: requiring the Mac cookies up front
    /// made TestFlight fail with "session data incomplete"
    /// immediately after a successful sign-in while
    /// Purchased/download worked, with no path to obtain them.
    /// `mz_at0_fr-<dsid>`, the Configurator counterpart of
    /// `mz_at0-<dsid>`, travels alongside when present.
    public static func requiredNames(dsid: String) -> [String] {
        [
            "X-Dsid", "hsaccnt", "itspod", "mz_at_ssl-" + dsid,
            "pldfltcid", "tv-pldfltcid", "wosid-lite",
        ]
    }

    /// Keeps the allowed ten (plus `mz_at0_fr-<dsid>`), failing
    /// when a required cookie is missing, naming it. With
    /// `requireMacCookies` (only after a Mac store exchange
    /// attempt) the full ten are required; before an exchange the
    /// Mac cookies are kept when present but their absence is
    /// logged, not fatal — obtaining them is the exchange's job.
    public static func whitelist(_ cookies: [String: String], dsid: String,
                                 requireMacCookies: Bool = false,
                                 log: @escaping @Sendable (String) -> Void) throws -> [String: String] {
        let allowed = allowedNames(dsid: dsid) + ["mz_at0_fr-" + dsid]
        var kept: [String: String] = [:]
        for name in allowed {
            if let value = cookies[name], !value.isEmpty { kept[name] = value }
        }
        let dropped = cookies.count - kept.count
        let required = requireMacCookies ? allowedNames(dsid: dsid) : requiredNames(dsid: dsid)
        let missingRequired = required.filter { kept[$0] == nil }
        let missingMac = missingMacCookies(kept, dsid: dsid)
        if dropped > 0 {
            log("cookies: 丢弃 " + String(dropped) + " 个白名单外的项")
        }
        if !missingMac.isEmpty {
            log("cookies: 缺少 Mac cookie " + missingMac.joined(separator: ",")
                + (requireMacCookies ? "（Mac 商店交换后仍缺失）"
                                     : "（尚未进行 Mac 商店交换，继续）"))
        }
        guard missingRequired.isEmpty else {
            throw TFError.invariant("cookie 白名单", expected: required.joined(separator: ","),
                                    actual: "缺少 " + missingRequired.joined(separator: ","))
        }
        return kept
    }

    /// The single context entry: gather this account's cookies, keep exactly the allowed
    /// ten, assert the signed cookie, and encode the six-field body with a numeric `dsId`.
    public static func contextFromCookies(dsid: String,
                                          macHeaders: [String: String],
                                          requireMacCookies: Bool = false,
                                          log: @escaping @Sendable (String) -> Void) throws -> TFContext {
        TFLogin.purgeForeignCookies(dsid: dsid, log: log)

        var raw: [String: String] = [:]
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.domain.contains("apple.com") {
            let isOurs = cookie.name == "X-Dsid"
                ? cookie.value == dsid
                : TFLogin.cookieBelongs(cookie.name, dsid: dsid)
            if isOurs, !cookie.value.isEmpty { raw[cookie.name] = cookie.value }
        }
        for (name, value) in TFStoreCapture.cookies where !value.isEmpty {
            let isOurs = name == "X-Dsid" ? value == dsid : TFLogin.cookieBelongs(name, dsid: dsid)
            if isOurs { raw[name] = value }
        }
        raw["X-Dsid"] = dsid

        let cookies = try whitelist(raw, dsid: dsid,
                                    requireMacCookies: requireMacCookies, log: log)
        try assertSigned(cookies, dsid: dsid)
        log("sign-in: dsid …" + String(dsid.suffix(4)) + " cookies " + String(cookies.count)
            + " [" + cookies.keys.sorted().joined(separator: ",") + "]")

        var headers = macHeaders
        headers["User-Agent"] = TFConstants.effectiveUserAgent
        // TestFlight presents a Mac identity; the storefront flavor
        // must match (,13 Mac App Store), not the Configurator ,34
        // the core login was issued under.
        headers["X-Apple-Store-Front"] = Self.macStoreFront(
            TFStoreCapture.storeFront ?? TFStoreCapture.defaultStoreFront)
        headers["X-Apple-Device-Model"] = TFConstants.macModel
        headers["X-Apple-TA-Device"] = TFConstants.macModel
        headers["X-Apple-TestFlight-iOS"] = "0"
        headers["X-Apple-Rosetta-Available"] = "0"
        guard let amdm = TFStoreCapture.amdm, !amdm.isEmpty else {
            throw TFError.invariant("X-Apple-AMD-M", expected: "登录响应里捕获", actual: "缺失")
        }
        headers["X-Apple-AMD-M"] = amdm

        let hardware20 = TFIdentity.hardware20()
        // `deviceVendorId` is 32 hex characters, uppercase — not a dashed UUID, not the udid.
        let vendorID = hardware20.prefix(16).map { String(format: "%02X", $0) }.joined()
        let fullFront = headers["X-Apple-Store-Front"] ?? TFStoreCapture.defaultStoreFront
        // The body's storefront drops the ",13" segment; the header keeps it whole.
        let shortFront = fullFront.split(separator: ",").first.map(String.init) ?? fullFront
        let udid = hardware20.map { String(format: "%02x", $0) }.joined()
        _ = try identityTag(dsid: dsid, udid: udid)

        var identity: [String: String] = [:]
        identity["User-Agent"] = TFConstants.effectiveUserAgent
        identity["X-Apple-Device-Model"] = TFConstants.macModel
        identity["X-Apple-TA-Device"] = TFConstants.macModel
        identity["X-Apple-TestFlight-iOS"] = "0"
        identity["X-Apple-Rosetta-Available"] = "0"
        identity["X-Apple-Store-Front"] = fullFront
        identity["X-Apple-AMD-M"] = amdm

        let payload: [String: Any] = [
            "deviceModel": TFConstants.macModel,
            "deviceName": "Asspp",
            "dsId": try numericDsid(dsid),
            "deviceVendorId": vendorID,
            "storeFrontIdentifier": shortFront,
            "storeCookies": cookies,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let dsidMasked = "…" + String(dsid.suffix(4))
        log("sign-in: body dsId=" + dsidMasked + " vendor=‹redacted›"
            + " front=" + shortFront + " name=Asspp cookies=" + String(cookies.count))
        log("sign-in: identity " + dsidMasked + ":‹udid› · headers " + String(identity.count) + " ["
            + identity.keys.sorted().joined(separator: ",") + "]")
        return TFContext(body: data, hardware20: hardware20,
                         storefront: fullFront, headers: identity, dsid: dsid,
                         storeCookies: cookies)
    }

    /// Rewrites a storefront's flavor segment to the Mac App Store
    /// flavor (,13), keeping region and language segments.
    public static func macStoreFront(_ front: String) -> String {
        var parts = front.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 2 { parts[1] = "13" } else { parts.append("13") }
        return parts.joined(separator: ",")
    }

    /// `kbSync` / `udid` / `DsPrsId` must describe one identity; a mixed set installs the
    /// wrong package or answers `500`, so the tag is compared, not assumed.
    public static func identityTag(dsid: String, udid: String) throws -> String {
        guard udid.count == 40, udid.allSatisfy(\.isHexDigit) else {
            throw TFError.invariant("udid", expected: "40 位 hex", actual: String(udid.count) + " 位")
        }
        _ = try numericDsid(dsid)
        return dsid + ":" + udid
    }
}
