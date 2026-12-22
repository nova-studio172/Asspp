//
//  TFLogin.swift
//  Asspp
//
//  Ported from iPadn (https://github.com/mengangs/ipadn) by mengangs,
//  TestFlightKit/TFLogin.swift, with adaptations for Asspp (see
//  REWRITE_NOTES.md). Thank you to the iPadn author and contributors.
//
//  Copyright (C) mengangs and iPadn contributors.
//  This file is part of a combined work distributed under the
//  GNU General Public License, version 2. See LICENSE at the
//  repository root and NOTICE.md for third-party notices.
//

import Foundation

/// Bridges Asspp's store login to a TestFlight session.
///
/// Asspp adaptation: iPadn's `signIn(email:password:)` drove a GSA
/// login through AppleAuth `Device` identities (Mac identity first,
/// iPhone GSA login with two-factor, PET import, Mac store exchange).
/// AppleAuth is not part of the reference repository, and Asspp
/// already has that layer: the Rust store core performs SAP-signed
/// login with Store ADI device proof and exports the resulting
/// session (dsid, store front, cookies, AMD/AMD-M, guid) through
/// `StoreCoreService`. Porting iPadn's SAPSigner wasm / GSA device
/// provisioning as well would duplicate it, so it is deliberately
/// not ported. What is kept from iPadn is everything downstream of
/// the store session: the per-account cookie jar snapshot, the
/// strict ten-cookie whitelist and Mac-identity headers in
/// `StoreContextBuilder`, and the 2FA relays below (kept for a
/// future interactive re-login surface; the current bridge reuses
/// the Keychain credential through the Rust core instead). The Mac
/// PET store exchange itself also lives in the Rust core
/// (`StoreCoreService.macStoreExchange`, driven by `TFService`
/// when the jar lacks the Mac cookies or TestFlight rejects it);
/// its returned jar merges into the context built here with the
/// full ten-cookie whitelist enforced.
///
/// Nothing here logs a cookie, token, or session id value.
public enum TFLogin {
    /// Masked trusted phone number offered by Apple's GSA SMS challenge.
    public struct TrustedPhone: Identifiable, Sendable, Equatable {
        public let id: Int64
        public let displayNumber: String

        public init(id: Int64, displayNumber: String) {
            self.id = id
            self.displayNumber = displayNumber
        }
    }

    /// Which 2FA delivery channel Apple selected for the active login attempt.
    public enum VerificationChannel: Sendable, Equatable {
        case trustedDevice
        case sms(phoneDisplay: String?)
    }

    /// Hands a multi-phone SMS selection prompt to the UI and waits for the chosen phone ID.
    public actor PhoneRelay {
        private var waiting: CheckedContinuation<Int64, Error>?
        private var cancelled = false
        private let onRequest: (@Sendable ([TrustedPhone]) -> Void)?

        public init(onRequest: (@Sendable ([TrustedPhone]) -> Void)? = nil) {
            self.onRequest = onRequest
        }

        public func request(_ phones: [TrustedPhone]) async throws -> Int64 {
            if cancelled || Task.isCancelled {
                throw TFError.cancelled
            }
            onRequest?(phones)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if cancelled || Task.isCancelled {
                        continuation.resume(throwing: TFError.cancelled)
                        return
                    }
                    if let previous = waiting {
                        previous.resume(throwing: TFError.cancelled)
                    }
                    waiting = continuation
                }
            } onCancel: {
                Task { await self.cancel() }
            }
        }

        public func select(_ phoneID: Int64) {
            guard !cancelled else { return }
            if let waiting {
                self.waiting = nil
                waiting.resume(returning: phoneID)
            }
        }

        public func cancel() {
            cancelled = true
            waiting?.resume(throwing: TFError.cancelled)
            waiting = nil
        }
    }

    /// Hands a 2FA prompt to the UI and waits for the code.
    public actor CodeRelay {
        private var waiting: CheckedContinuation<String, Error>?
        private var pending: String?
        private var cancelled = false
        private let onRequest: (@Sendable () -> Void)?

        public init(onRequest: (@Sendable () -> Void)? = nil) {
            self.onRequest = onRequest
        }

        public func request() async throws -> String {
            if cancelled || Task.isCancelled {
                throw TFError.cancelled
            }
            if let pending {
                self.pending = nil
                return pending
            }
            onRequest?()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if cancelled || Task.isCancelled {
                        continuation.resume(throwing: TFError.cancelled)
                        return
                    }
                    if let previous = waiting {
                        previous.resume(throwing: TFError.cancelled)
                    }
                    waiting = continuation
                }
            } onCancel: {
                Task { await self.cancel() }
            }
        }

        public func submit(_ code: String) {
            guard !cancelled else { return }
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let waiting {
                self.waiting = nil
                waiting.resume(returning: trimmed)
            } else {
                pending = trimmed
            }
        }

        public func cancel() {
            cancelled = true
            pending = nil
            waiting?.resume(throwing: TFError.cancelled)
            waiting = nil
        }
    }

    /// Builds a `TFContext` from an already-authenticated store
    /// session exported by Asspp's Rust core. The exported cookie
    /// jar, AMD-M and store front are seeded into `TFStoreCapture`
    /// (the same slots iPadn filled from the wire), then the single
    /// `StoreContextBuilder.contextFromCookies` entry applies the
    /// ten-cookie whitelist and identity invariants. A partial jar
    /// fails there naming the missing cookies instead of producing
    /// a context Apple would 401.
    public static func context(dsid: String,
                               cookies: [String: String],
                               amdm: String?,
                               storeFront: String?,
                               requireMacCookies: Bool = false,
                               log: @escaping @Sendable (String) -> Void) throws -> TFContext {
        try TFInvariants.check(log: log)
        guard !dsid.isEmpty else {
            throw TFError.malformed("缺少可复用的 TestFlight 会话凭据")
        }
        AccountScope.activate(dsid: dsid, log: log)
        TFStoreCapture.reset()
        TFStoreCapture.amdm = amdm
        TFStoreCapture.storeFront = storeFront
        TFStoreCapture.cookies = cookies
        let context = try StoreContextBuilder.contextFromCookies(
            dsid: dsid, macHeaders: [:],
            requireMacCookies: requireMacCookies, log: log)
        // iPadn's cookies reached the shared jar from the store
        // exchange itself, and TFNet's shared-cookie sessions rely
        // on that. Asspp's exported jar never touched URLSession,
        // so seed the whitelisted ten explicitly.
        AccountScope.load(context.storeCookies)
        // Snapshot this account's jar so the next launch can restore
        // without touching another account's cookies.
        do {
            try AccountScope.store(dsid: dsid, wireCookies: context.storeCookies, log: log)
        } catch {
            log("jar: 快照未写入（" + shortDescription(error) + "），本次仍可继续")
        }
        log("sign-in: " + context.summary)
        return context
    }

    /// Rebuilds a `TFContext` strictly from this account's persisted 10-cookie snapshot
    /// (`AccountScope.cookies(for:)`) and stored Mac Store headers, passing through
    /// `TFInvariants.check()` and the single `StoreContextBuilder.contextFromCookies` entry.
    /// Never calls GSA and never touches another account's jar.
    public static func restoreContextFromSnapshot(dsid: String,
                                                  currentDsid: String? = nil,
                                                  amdm: String,
                                                  storeFront: String?,
                                                  log: @escaping @Sendable (String) -> Void) throws -> TFContext {
        try TFInvariants.check(log: log)
        // Always flush prior account cookies before validating the target snapshot so a missing
        // snapshot can never leave account A's cookies in HTTPCookieStorage.shared.
        if let currentDsid, currentDsid != dsid {
            AccountScope.writeBack(dsid: currentDsid)
        }
        AccountScope.clearSharedCookies()
        TFStoreCapture.reset()
        defer { TFStoreCapture.reset() }
        guard !dsid.isEmpty, !amdm.isEmpty else {
            throw TFError.malformed("缺少可复用的 TestFlight 会话凭据")
        }
        guard let snapshot = AccountScope.cookies(for: dsid) else {
            throw TFError.malformed("账号未保存 cookie 快照")
        }
        AccountScope.activate(dsid: dsid, currentDsid: nil, log: log)
        TFStoreCapture.amdm = amdm
        TFStoreCapture.storeFront = storeFront
        TFStoreCapture.cookies = snapshot
        let context = try StoreContextBuilder.contextFromCookies(dsid: dsid, macHeaders: [:], log: log)
        log("restore: " + context.summary)
        return context
    }

    /// True when the cookie carries no dsid suffix at all, or the suffix is this account's.
    /// Only a cookie bound to a *different* dsid is treated as foreign — dropping the
    /// unsuffixed ones (hsaccnt, X-Token, geo …) makes the install POST answer 500.
    static func cookieBelongs(_ name: String, dsid: String) -> Bool {
        let tail = name.split(separator: "-").last.map(String.init) ?? ""
        guard tail.count >= 6, tail.allSatisfy(\.isNumber) else { return true }
        return tail == dsid
    }

    /// Drops every apple.com cookie that belongs to a different account, both from the
    /// set we send and from the shared jar (so the next run cannot pick them up again).
    static func purgeForeignCookies(dsid: String, log: @escaping @Sendable (String) -> Void) {
        let all = HTTPCookieStorage.shared.cookies ?? []
        var dropped = 0
        for cookie in all where cookie.domain.contains("apple.com") {
            let isOurs = cookie.name == "X-Dsid"
                ? cookie.value == dsid
                : cookieBelongs(cookie.name, dsid: dsid)
            if !isOurs {
                HTTPCookieStorage.shared.deleteCookie(cookie)
                dropped += 1
            }
        }
        if dropped > 0 { log("sign-in: dropped " + String(dropped) + " cookie(s) from another account") }
    }

    public static func shortDescription(_ error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return TFRedaction.clean(text.replacingOccurrences(of: "\n", with: " "))
    }
}
