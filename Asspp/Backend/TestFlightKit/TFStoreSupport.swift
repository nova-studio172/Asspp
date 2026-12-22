//
//  TFStoreSupport.swift
//  Asspp
//
//  Asspp-side replacement for the `StoreSupport` surface that
//  iPadn's TestFlightKit reached through its native AppleAuth
//  module (https://github.com/mengangs/ipadn by mengangs).
//  AppleAuth is not part of the reference repository, so the three
//  entry points are reimplemented or refused honestly here instead
//  of being copied. Thank you to the iPadn author and contributors.
//
//  Copyright (C) mengangs and iPadn contributors, and the Asspp
//  contributors for the adaptations in this file.
//  This file is part of a combined work distributed under the
//  GNU General Public License, version 2. See LICENSE at the
//  repository root and NOTICE.md for third-party notices.
//

import Foundation

/// kbSync generation for the TestFlight install POST.
///
/// In iPadn this is `StoreSupport.generateKBSync(dsid:hardware:)`
/// in the native AppleAuth module; Asspp's Rust store core
/// generates kbSync internally for store downloads but does not
/// export it. Until the core exports a kbSync for a caller-chosen
/// hardware identity (or AppleAuth is ported), this returns nil
/// and `TFAPI.installMetadata` sends the install request without
/// kbSync, surfacing Apple's response verbatim rather than
/// fabricating a blob.
enum TFKBSync {
    static func generate(dsid: String, hardware20: Data) -> Data? {
        _ = dsid
        _ = hardware20
        return nil
    }
}

/// The `StoreSupport` entry points `TFDownload` calls.
enum TFStoreSupport {
    struct NormalizedInfo {
        var members: Int
        var encryptedImages: Int
        var clearImages: Int
    }

    /// Deciphers a `dpInfo`-wrapped TestFlight transport stream
    /// into the applezip archive.
    ///
    /// This is FairPlay stream deciphering from iPadn's native
    /// AppleAuth module; there is no Swift source for it in the
    /// reference repository and Asspp's Rust core does not expose
    /// it. Refuse loudly: a build whose install metadata carries
    /// `dpInfo` cannot be downloaded in this build yet, while the
    /// plain-zip variant (`dpInfo: null`) downloads end to end.
    static func unwrapTestFlight(source: URL, destination: URL,
                                 hardware20: Data, dpInfo88: Data) throws {
        _ = source
        _ = destination
        _ = hardware20
        _ = dpInfo88
        throw TFError.malformed(
            "该 build 的下载包带 dpInfo 传输加密，当前构建缺少原生解包组件，无法下载")
    }

    /// Validates an already-unwrapped archive and copies it to the
    /// base-IPA location. iPadn's native version also rewrote
    /// applezip member layout; the pure-Swift version only checks
    /// bundle identity and counts members / encrypted images, so a
    /// layout that needs rewriting fails validation downstream in
    /// `TFDownload.validate` instead of being silently shipped.
    static func normalizeIPA(source: URL, destination: URL,
                             expectedBundle: String) throws -> NormalizedInfo {
        guard let found = TFSINF.bundleID(ipa: source) else {
            throw TFError.malformed("applezip: 读不到 CFBundleIdentifier")
        }
        guard found.caseInsensitiveCompare(expectedBundle) == .orderedSame else {
            throw TFError.malformed("applezip: bundle \(found) != \(expectedBundle)")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
        var skipped: [String] = []
        let encrypted = TFSINF.encryptedMachOCount(ipa: destination, skipped: &skipped)
        return NormalizedInfo(members: TFSINF.memberCount(ipa: destination),
                              encryptedImages: encrypted,
                              clearImages: 0)
    }
}
