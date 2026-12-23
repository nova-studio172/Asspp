//
//  RemoteStoreAuth.swift
//  Asspp
//
//  Remote-Anisette store sign-in fallback. ISOLATED by design:
//  this file is only reached when On-Device Anisette is OFF, it
//  never touches the Rust core / on-device session, and its
//  credentials live in a separate Keychain entry so a remote
//  sign-in can never overwrite or invalidate the working
//  on-device account. Any failure here leaves local state intact.
//
//  Flow (SideStore / ipaverse-style GrandSlam):
//   1. Fresh GrandSlam headers from the selected remote Anisette
//      server (AnisetteService.remoteHeadersIfEnabled).
//   2. GrandSlam SRP-6a (s2k / s2k_fo) against gsa.apple.com,
//      yielding adsid + PET (com.apple.gs.idms.pet) from the
//      decrypted spd. 2FA: trusted-device code via GsService2/
//      validate with identity token, or password+code retry.
//   3. MZFinance authenticate presenting the PET with the remote
//      headers + Mac identity, yielding store account fields
//      (dsid, storeFront, passwordToken, cookies).
//
//  Unverified on device. Note Apple currently SAP-signs
//  MZFinance authenticate; step 3 may be rejected (empty 403)
//  until the core exposes signing for externally-headed
//  requests — the error surfaces verbatim instead of the old
//  blanket "remote cannot sign in" block, and steps 1–2 (real
//  GrandSlam auth via remote Anisette) stand on their own.
//

import CommonCrypto
import CryptoKit
import Foundation

struct RemoteStoreAccount: Codable, Sendable {
    var email: String
    var adsid: String
    var pet: String
    var dsid: String?
    var storeFront: String?
    var passwordToken: String?
    var cookies: [String: String]
    var savedAt: Date
}

/// Separate Keychain storage for remote-mode credentials. Never
/// merged into AppStore.accounts (the on-device registry).
enum RemoteAccountStore {
    private static let key = "RemoteAnisetteAccounts"
    private static var storage: KeychainStorage {
        KeychainStorage(service: "wiki.qaq.Asspp.RemoteAnisette")
    }

    static func save(_ account: RemoteStoreAccount) {
        var all = loadAll().filter { $0.email != account.email }
        all.append(account)
        if let data = try? JSONEncoder().encode(all) {
            try? storage.set(data, forKey: key)
        }
    }

    static func loadAll() -> [RemoteStoreAccount] {
        guard let data = try? storage.data(forKey: key), let data,
              let all = try? JSONDecoder().decode([RemoteStoreAccount].self, from: data)
        else { return [] }
        return all
    }

    static func account(email: String) -> RemoteStoreAccount? {
        loadAll().first { $0.email == email }
    }
}

enum RemoteStoreAuth {
    /// Full remote sign-in. Throws StoreCoreError.twoFactorRequired
    /// when Apple wants a code and none was supplied, mirroring the
    /// on-device UI contract (code field appears, retry with code).
    static func login(email: String, password: String, authCode: String?) async throws -> RemoteStoreAccount {
        guard let remote = try await AnisetteService.remoteHeadersIfEnabled() else {
            throw StoreCoreError.message(String(localized: "On-Device Anisette is on; remote sign-in is not used."))
        }
        let gsa = try await GrandSlamClient(remote: remote)
            .authenticate(email: email, password: password, authCode: authCode)
        var account = RemoteStoreAccount(
            email: email, adsid: gsa.adsid, pet: gsa.pet,
            dsid: nil, storeFront: nil, passwordToken: nil,
            cookies: [:], savedAt: Date()
        )
        // Store exchange is best-effort on top of proven GrandSlam
        // auth: persist the PET session either way, surface the
        // store-stage error distinctly.
        do {
            let store = try await storeAuthenticate(email: email, pet: gsa.pet, remote: remote)
            account.dsid = store.dsid
            account.storeFront = store.storeFront
            account.passwordToken = store.passwordToken
            account.cookies = store.cookies
        } catch {
            RemoteAccountStore.save(account)
            throw StoreCoreError.message(String(
                format: String(localized: "Remote GrandSlam sign-in succeeded, but the App Store exchange failed: %@"),
                error.localizedDescription))
        }
        RemoteAccountStore.save(account)
        return account
    }

    // MARK: - MZFinance authenticate with PET + remote headers

    private struct StoreResult {
        var dsid: String?
        var storeFront: String?
        var passwordToken: String?
        var cookies: [String: String]
    }

    private static func storeAuthenticate(email: String, pet: String,
                                          remote: RemoteAnisetteHeaders) async throws -> StoreResult {
        var url = URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate")!
        for _ in 0 ..< 4 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-apple-plist", forHTTPHeaderField: "Content-Type")
            request.setValue(remote.userAgent, forHTTPHeaderField: "User-Agent")
            for (key, value) in remote.headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.httpBody = try PropertyListSerialization.data(
                fromPropertyList: [
                    "appleId": email,
                    "password": pet,
                    "guid": remoteDeviceGUID(),
                    "attempt": "1",
                    "createSession": "true",
                ], format: .xml, options: 0)
            let (data, response) = try await noRedirectSession.data(for: request)
            let http = response as? HTTPURLResponse
            if let http, (300 ..< 400).contains(http.statusCode),
               let location = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location)
            {
                url = next
                continue
            }
            guard let http, http.statusCode == 200, !data.isEmpty,
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                  let root = plist as? [String: Any]
            else {
                throw StoreCoreError.message(String(
                    format: String(localized: "App Store authenticate returned HTTP %lld with no usable response."),
                    Int64(http?.statusCode ?? 0)))
            }
            if let failure = root["failureType"] as? String {
                let message = root["customerMessage"] as? String ?? failure
                throw StoreCoreError.message(message)
            }
            var cookies: [String: String] = [:]
            for raw in http.allHeaderFields["Set-Cookie"] as? [String] ?? [] {
                if let pair = raw.split(separator: ";").first,
                   let eq = pair.firstIndex(of: "=")
                {
                    cookies[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
                }
            }
            let account = root["accountInfo"] as? [String: Any]
            return StoreResult(
                dsid: (root["dsPersonId"] as? NSNumber)?.stringValue
                    ?? root["dsPersonId"] as? String,
                storeFront: http.value(forHTTPHeaderField: "X-Apple-Store-Front"),
                passwordToken: root["passwordToken"] as? String
                    ?? account?["passwordToken"] as? String,
                cookies: cookies)
        }
        throw StoreCoreError.message(String(localized: "App Store authenticate redirected too many times."))
    }

    private static let noRedirectSession: URLSession = {
        final class NoRedirect: NSObject, URLSessionTaskDelegate {
            func urlSession(_: URLSession, task _: URLSessionTask,
                            willPerformHTTPRedirection _: HTTPURLResponse,
                            newRequest _: URLRequest,
                            completionHandler: @escaping (URLRequest?) -> Void)
            { completionHandler(nil) }
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private static func remoteDeviceGUID() -> String {
        let key = "RemoteAnisetteGUID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let guid = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        UserDefaults.standard.set(guid, forKey: key)
        return guid
    }
}

// MARK: - GrandSlam SRP-6a

struct GrandSlamResult {
    var adsid: String
    var pet: String
}

struct GrandSlamClient {
    let remote: RemoteAnisetteHeaders
    private let session = URLSession(configuration: .ephemeral)

    func authenticate(email: String, password: String, authCode: String?) async throws -> GrandSlamResult {
        let result = try await srp(email: email, password: password)
        // 2FA pending is signalled in spd/status; with a code,
        // validate then re-run SRP to mint a full PET.
        if result.needsTwoFactor {
            guard let authCode, !authCode.isEmpty else {
                throw StoreCoreError.twoFactorRequired
            }
            try await validateTwoFactor(adsid: result.adsid,
                                        identityToken: result.identityToken,
                                        code: authCode)
            let retry = try await srp(email: email, password: password)
            guard let pet = retry.pet else { throw StoreCoreError.twoFactorRequired }
            return GrandSlamResult(adsid: retry.adsid, pet: pet)
        }
        guard let pet = result.pet else {
            throw StoreCoreError.message(String(localized: "GrandSlam sign-in returned no PET."))
        }
        return GrandSlamResult(adsid: result.adsid, pet: pet)
    }

    private struct SRPResult {
        var adsid: String
        var pet: String?
        var identityToken: String?
        var needsTwoFactor: Bool
    }

    private func srp(email: String, password: String) async throws -> SRPResult {
        let n = SRPGroup.n
        let g = BigUInt(2)
        let a = BigUInt.random(bytes: 32)
        let A = g.modPow(a, modulus: n)
        let initResponse = try await gsaRequest([
            "A2k": A.bytes(paddedTo: 256),
            "ps": ["s2k", "s2k_fo"],
            "o": "init",
            "u": email,
        ])
        guard let salt = initResponse["s"] as? Data,
              let BData = initResponse["B"] as? Data,
              let iterations = (initResponse["i"] as? NSNumber)?.intValue,
              let protocolName = initResponse["sp"] as? String,
              let challenge = initResponse["c"] as? String
        else {
            throw StoreCoreError.message(String(localized: "GrandSlam init returned an unexpected response."))
        }
        let B = BigUInt(bytes: BData)
        let derived = derivePassword(password, salt: salt, iterations: iterations,
                                     protocolName: protocolName)
        // x = H(salt | H(email ":" derived))
        let inner = sha256(Data("\(email):".utf8) + derived)
        let x = BigUInt(bytes: sha256(salt + inner))
        let k = BigUInt(bytes: sha256(n.bytes(paddedTo: 256) + g.bytes(paddedTo: 256)))
        let u = BigUInt(bytes: sha256(A.bytes(paddedTo: 256) + B.bytes(paddedTo: 256)))
        // S = (B - k*g^x) ^ (a + u*x) mod N
        let base = B.subtractingMod(k.multiplyMod(g.modPow(x, modulus: n), modulus: n), modulus: n)
        let S = base.modPow(a + u * x, modulus: n)
        let K = sha256(S.bytes(paddedTo: 256))
        // M1 = H( H(N) xor H(g) | H(email) | salt | A | B | K )
        var xor = [UInt8](repeating: 0, count: 32)
        let hN = [UInt8](sha256(n.bytes(paddedTo: 256)))
        let hG = [UInt8](sha256(g.bytes(paddedTo: 256)))
        for i in 0 ..< 32 { xor[i] = hN[i] ^ hG[i] }
        let M1 = sha256(Data(xor) + sha256(Data(email.utf8)) + salt
            + A.bytes(paddedTo: 256) + B.bytes(paddedTo: 256) + K)
        let complete = try await gsaRequest([
            "c": challenge,
            "M1": M1,
            "o": "complete",
            "u": email,
        ])
        if let status = complete["Status"] as? [String: Any],
           let code = (status["ec"] as? NSNumber)?.intValue, code != 0
        {
            if code == -20101 || code == -22406 {
                throw StoreCoreError.invalidCredentials
            }
            let message = status["em"] as? String ?? "ec \(code)"
            throw StoreCoreError.message(String(
                format: String(localized: "GrandSlam sign-in failed: %@"), message))
        }
        guard let spdData = complete["spd"] as? Data,
              let spd = decryptSPD(spdData, sessionKey: K)
        else {
            throw StoreCoreError.message(String(localized: "GrandSlam sign-in returned no account data."))
        }
        let adsid = spd["adsid"] as? String ?? ""
        let tokens = spd["t"] as? [String: Any]
        let pet = (tokens?["com.apple.gs.idms.pet"] as? [String: Any])?["token"] as? String
        let identity = spd["GsIdmsToken"] as? String
        let status = complete["Status"] as? [String: Any]
        let needs2FA = (status?["au"] as? String) != nil && pet == nil
        return SRPResult(adsid: adsid, pet: pet, identityToken: identity,
                         needsTwoFactor: needs2FA)
    }

    private func validateTwoFactor(adsid: String, identityToken: String?, code: String) async throws {
        var request = URLRequest(url: URL(string: "https://gsa.apple.com/grandslam/GsService2/validate")!)
        request.httpMethod = "POST"
        applyRemoteHeaders(&request)
        if let identityToken {
            let token = Data("\(adsid):\(identityToken)".utf8).base64EncodedString()
            request.setValue(token, forHTTPHeaderField: "X-Apple-Identity-Token")
        }
        request.setValue(code, forHTTPHeaderField: "security-code")
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw StoreCoreError.twoFactorRequired
        }
    }

    private func gsaRequest(_ fields: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://gsa.apple.com/grandslam/GsService2")!)
        request.httpMethod = "POST"
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        applyRemoteHeaders(&request)
        var body = fields
        body["cpd"] = clientProvidedData()
        request.httpBody = try PropertyListSerialization.data(
            fromPropertyList: ["Header": ["Version": "1.0.1"], "Request": body],
            format: .xml, options: 0)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let root = plist as? [String: Any],
              let responseBody = root["Response"] as? [String: Any]
        else {
            throw StoreCoreError.message(String(localized: "GrandSlam request failed. Check the remote Anisette server and try again."))
        }
        return responseBody
    }

    private func applyRemoteHeaders(_ request: inout URLRequest) {
        request.setValue(remote.userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in remote.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    private func clientProvidedData() -> [String: Any] {
        var cpd: [String: Any] = [
            "bootstrap": true,
            "capp": "AppStore",
            "ckgen": true,
            "loc": "en_US",
            "pbe": false,
            "prtn": "ME349",
            "svct": "iTunes",
            "X-Apple-I-Client-Time": ISO8601DateFormatter().string(from: Date()),
        ]
        for (key, value) in remote.headers where key.hasPrefix("X-Apple-I-MD") {
            cpd[key] = value
        }
        return cpd
    }

    private func derivePassword(_ password: String, salt: Data, iterations: Int,
                                protocolName: String) -> Data {
        let hashed = sha256(Data(password.utf8))
        let input = protocolName == "s2k_fo"
            ? Data(hashed.map { String(format: "%02x", $0) }.joined().utf8)
            : hashed
        var derived = Data(count: 32)
        _ = derived.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
                        input.count,
                        saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        out.baseAddress?.assumingMemoryBound(to: UInt8.self), 32)
                }
            }
        }
        return derived
    }

    private func decryptSPD(_ data: Data, sessionKey: Data) -> [String: Any]? {
        let key = hmacSHA256(key: sessionKey, message: Data("extra data key:".utf8))
        let iv = hmacSHA256(key: sessionKey, message: Data("extra data iv:".utf8)).prefix(16)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count,
                                ivBytes.baseAddress,
                                input.baseAddress, data.count,
                                out.baseAddress, output.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = moved
        return (try? PropertyListSerialization.propertyList(from: output, format: nil))
            as? [String: Any]
    }
}

private func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

private func hmacSHA256(key: Data, message: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
}

// MARK: - Minimal 2048-bit unsigned arithmetic for SRP

enum SRPGroup {
    /// RFC 5054 2048-bit group prime, generator 2.
    static let n = BigUInt(hex: """
    FFFFFFFF FFFFFFFF C90FDAA2 2168C234 C4C6628B 80DC1CD1 29024E08 8A67CC74 \
    020BBEA6 3B139B22 514A0879 8E3404DD EF9519B3 CD3A431B 302B0A6D F25F1437 \
    4FE1356D 6D51C245 E485B576 625E7EC6 F44C42E9 A637ED6B 0BFF5CB6 F406B7ED \
    EE386BFB 5A899FA5 AE9F2411 7C4B1FE6 49286651 ECE45B3D C2007CB8 A163BF05 \
    98DA4836 1C55D39A 69163FA8 FD24CF5F 83655D23 DCA3AD96 1C62F356 208552BB \
    9ED52907 7096966D 670C354E 4ABC9804 F1746C08 CA18217C 32905E46 2E36CE3B \
    E39E772C 180E8603 9B2783A2 EC07A28F B5C55DF0 6F4C52C9 DE2BCBF6 95581718 \
    3995497C EA956AE5 15D22618 98FA0510 15728E5A 8AACAA68 FFFFFFFF FFFFFFFF
    """)
}

/// Little-endian 64-bit limbs; only what SRP needs.
struct BigUInt: Equatable {
    private(set) var limbs: [UInt64]

    init(_ value: UInt64) { limbs = value == 0 ? [] : [value] }

    init(bytes: Data) {
        var result: [UInt64] = []
        var index = bytes.count
        while index > 0 {
            var limb: UInt64 = 0
            let start = max(0, index - 8)
            for byte in bytes[start ..< index] { limb = limb << 8 | UInt64(byte) }
            result.append(limb)
            index = start
        }
        limbs = result
        normalize()
    }

    init(hex: String) {
        let cleaned = hex.filter { !$0.isWhitespace }
        var data = Data()
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            data.append(UInt8(cleaned[index ..< next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes: data)
    }

    static func random(bytes count: Int) -> BigUInt {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!)
        }
        return BigUInt(bytes: data)
    }

    private mutating func normalize() {
        while limbs.last == 0 { limbs.removeLast() }
    }

    func bytes(paddedTo count: Int) -> Data {
        var data = Data()
        for limb in limbs.reversed() {
            var big = limb.bigEndian
            withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
        }
        while data.first == 0, data.count > 1 { data.removeFirst() }
        if data.count < count {
            data = Data(count: count - data.count) + data
        }
        return data
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count { return lhs.limbs.count < rhs.limbs.count }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) where lhs.limbs[i] != rhs.limbs[i] {
            return lhs.limbs[i] < rhs.limbs[i]
        }
        return false
    }

    static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        var result: [UInt64] = []
        var carry: UInt64 = 0
        for i in 0 ..< max(lhs.limbs.count, rhs.limbs.count) {
            let a = i < lhs.limbs.count ? lhs.limbs[i] : 0
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            let (sum, overflow1) = a.addingReportingOverflow(b)
            let (total, overflow2) = sum.addingReportingOverflow(carry)
            result.append(total)
            carry = (overflow1 || overflow2) ? 1 : 0
        }
        if carry > 0 { result.append(carry) }
        var value = BigUInt(0)
        value.limbs = result
        value.normalize()
        return value
    }

    static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs.limbs.isEmpty || rhs.limbs.isEmpty { return BigUInt(0) }
        var result = [UInt64](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in lhs.limbs.indices {
            var carry: UInt64 = 0
            for j in rhs.limbs.indices {
                let product = lhs.limbs[i].multipliedFullWidth(by: rhs.limbs[j])
                let (sum, overflow) = result[i + j].addingReportingOverflow(product.low)
                let (total, overflow2) = sum.addingReportingOverflow(carry)
                result[i + j] = total
                carry = product.high &+ (overflow ? 1 : 0) &+ (overflow2 ? 1 : 0)
            }
            result[i + rhs.limbs.count] = carry
        }
        var value = BigUInt(0)
        value.limbs = result
        value.normalize()
        return value
    }

    /// self - other, assuming self >= other.
    func subtracting(_ other: BigUInt) -> BigUInt {
        var result: [UInt64] = []
        var borrow: UInt64 = 0
        for i in limbs.indices {
            let b = i < other.limbs.count ? other.limbs[i] : 0
            let (diff, underflow1) = limbs[i].subtractingReportingOverflow(b)
            let (total, underflow2) = diff.subtractingReportingOverflow(borrow)
            result.append(total)
            borrow = (underflow1 || underflow2) ? 1 : 0
        }
        var value = BigUInt(0)
        value.limbs = result
        value.normalize()
        return value
    }

    func modulo(_ modulus: BigUInt) -> BigUInt {
        guard !(self < modulus) else { return self }
        // Binary long division; 2048-bit operands, SRP-time only.
        var remainder = BigUInt(0)
        let bitCount = limbs.count * 64
        for bit in stride(from: bitCount - 1, through: 0, by: -1) {
            remainder = remainder.shiftedLeftByOne()
            if (limbs[bit / 64] >> UInt64(bit % 64)) & 1 == 1 {
                remainder = remainder + BigUInt(1)
            }
            if !(remainder < modulus) {
                remainder = remainder.subtracting(modulus)
            }
        }
        return remainder
    }

    private func shiftedLeftByOne() -> BigUInt {
        var result: [UInt64] = []
        var carry: UInt64 = 0
        for limb in limbs {
            result.append(limb << 1 | carry)
            carry = limb >> 63
        }
        if carry > 0 { result.append(carry) }
        var value = BigUInt(0)
        value.limbs = result
        value.normalize()
        return value
    }

    func multiplyMod(_ other: BigUInt, modulus: BigUInt) -> BigUInt {
        (self * other).modulo(modulus)
    }

    func subtractingMod(_ other: BigUInt, modulus: BigUInt) -> BigUInt {
        self < other ? (self + modulus).subtracting(other) : subtracting(other)
    }

    func modPow(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        var result = BigUInt(1)
        var base = modulo(modulus)
        let bitCount = exponent.limbs.count * 64
        for bit in 0 ..< bitCount {
            if (exponent.limbs[bit / 64] >> UInt64(bit % 64)) & 1 == 1 {
                result = result.multiplyMod(base, modulus: modulus)
            }
            base = base.multiplyMod(base, modulus: modulus)
        }
        return result
    }
}
