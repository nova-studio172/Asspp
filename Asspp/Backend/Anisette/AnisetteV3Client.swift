//
//  AnisetteV3Client.swift
//  Asspp
//
//  Remote Anisette V3 client, used only when On-Device Anisette is
//  OFF. Implements the SideStore / anisette-v3-server contract:
//    GET  /v3/client_info          -> {client_info, user_agent}
//    WS   /v3/provisioning_session -> GiveIdentifier /
//         GiveStartProvisioningData (Apple midStartProvisioning ->
//         spim) / GiveEndProvisioningData{cpim} (Apple
//         midFinishProvisioning -> ptm, tk) /
//         ProvisioningSuccess{adi_pb}
//    POST /v3/get_headers {identifier, adi_pb}
//         -> {result: "Headers", X-Apple-I-MD, X-Apple-I-MD-M, ...}
//
//  These are GrandSlam (X-Apple-I-MD) headers. They do NOT replace
//  the Store ADI device proof (X-Apple-AMD) that App Store sign-in
//  requires; that proof is only generated on-device. Callers must
//  not present remote mode as a store sign-in path.
//

import Foundation

enum AnisetteError: LocalizedError {
    case noServerSelected
    case invalidServerAddress(String)
    case server(String)
    case provisioning(String)

    var errorDescription: String? {
        switch self {
        case .noServerSelected:
            String(localized: "No remote Anisette server is selected. Pick one in Settings > Anisette Servers, or turn On-Device Anisette on.")
        case let .invalidServerAddress(address):
            String(localized: "Invalid Anisette server address: \(address)")
        case let .server(message), let .provisioning(message):
            message
        }
    }
}

/// Fresh GrandSlam headers from the selected remote server, plus
/// the client identity the server reported (must be sent verbatim).
struct RemoteAnisetteHeaders: Sendable {
    var headers: [String: String]
    var clientInfo: String
    var userAgent: String
}

/// Entry point honoring the On-Device Anisette toggle.
enum AnisetteService {
    /// Returns remote headers when On-Device Anisette is OFF and a
    /// server is selected; nil when on-device mode is in effect
    /// (callers then rely on on-device generation only).
    static func remoteHeadersIfEnabled() async throws -> RemoteAnisetteHeaders? {
        guard !AnisetteStore.isOnDeviceEnabled() else { return nil }
        guard let address = AnisetteStore.effectiveRemoteAddress() else {
            throw AnisetteError.noServerSelected
        }
        return try await AnisetteV3Client(serverAddress: address).fetchHeaders()
    }
}

struct AnisetteV3Client {
    let baseURL: URL
    private let session: URLSession
    private let adiPBStore: AdiPBStore
    private let defaults: UserDefaults

    init(serverAddress: String,
         session: URLSession = .shared,
         adiPBStore: AdiPBStore = AdiPBStore(),
         defaults: UserDefaults = .standard) throws {
        var address = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        guard let url = URL(string: address),
              url.scheme == "https" || url.scheme == "http",
              url.host != nil
        else {
            throw AnisetteError.invalidServerAddress(serverAddress)
        }
        baseURL = url
        self.session = session
        self.adiPBStore = adiPBStore
        self.defaults = defaults
    }

    // MARK: - Public

    func fetchHeaders() async throws -> RemoteAnisetteHeaders {
        let info = try await clientInfo()
        do {
            return try await headers(clientInfo: info)
        } catch AnisetteError.server {
            // Stale provisioning (e.g. -45061): re-provision once.
            try adiPBStore.reset()
            defaults.removeObject(forKey: AnisetteStore.DefaultsKey.provisionedServer)
            return try await headers(clientInfo: info)
        }
    }

    // MARK: - client_info

    private struct ClientInfo: Sendable {
        var clientInfo: String
        var userAgent: String
    }

    private func clientInfo() async throws -> ClientInfo {
        let url = baseURL.appendingPathComponent("v3/client_info")
        let (data, response) = try await session.data(from: url)
        try requireOK(response, data: data)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientInfo = object["client_info"] as? String, !clientInfo.isEmpty,
              let userAgent = object["user_agent"] as? String, !userAgent.isEmpty
        else {
            throw AnisetteError.server(String(localized: "The Anisette server returned an invalid client_info response."))
        }
        return ClientInfo(clientInfo: clientInfo, userAgent: userAgent)
    }

    // MARK: - get_headers

    private func headers(clientInfo info: ClientInfo) async throws -> RemoteAnisetteHeaders {
        let (identifier, adiPB) = try await provisionedIdentity(clientInfo: info)
        var request = URLRequest(url: baseURL.appendingPathComponent("v3/get_headers"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "identifier": identifier.base64EncodedString(),
            "adi_pb": adiPB.base64EncodedString(),
        ])
        let (data, response) = try await session.data(for: request)
        try requireOK(response, data: data)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AnisetteError.server(String(localized: "The Anisette server returned an invalid get_headers response."))
        }
        if let result = object["result"] as? String, result != "Headers" {
            let message = object["message"] as? String ?? result
            throw AnisetteError.server(String(localized: "Anisette server error: \(message)"))
        }
        var headers: [String: String] = [:]
        for key in ["X-Apple-I-MD", "X-Apple-I-MD-M", "X-Apple-I-MD-RINFO"] {
            if let value = object[key] as? String, !value.isEmpty {
                headers[key] = value
            }
        }
        guard headers["X-Apple-I-MD"] != nil, headers["X-Apple-I-MD-M"] != nil else {
            throw AnisetteError.server(String(localized: "The Anisette server did not return the required headers."))
        }
        headers["X-MMe-Client-Info"] = info.clientInfo
        return RemoteAnisetteHeaders(headers: headers,
                                     clientInfo: info.clientInfo,
                                     userAgent: info.userAgent)
    }

    // MARK: - Provisioning

    /// Returns the persisted (identifier, adi_pb), provisioning a
    /// fresh identity when missing or bound to another server.
    private func provisionedIdentity(clientInfo info: ClientInfo) async throws -> (Data, Data) {
        let boundServer = defaults.string(forKey: AnisetteStore.DefaultsKey.provisionedServer)
        if boundServer == baseURL.absoluteString,
           let identifier = try adiPBStore.loadIdentifier(), identifier.count == 16,
           let adiPB = try adiPBStore.loadAdiPB(), !adiPB.isEmpty
        {
            return (identifier, adiPB)
        }
        let identifier = Data((0 ..< 16).map { _ in UInt8.random(in: .min ... .max) })
        let adiPB = try await provision(identifier: identifier, clientInfo: info)
        try adiPBStore.save(adiPB: adiPB, identifier: identifier)
        defaults.set(baseURL.absoluteString,
                     forKey: AnisetteStore.DefaultsKey.provisionedServer)
        return (identifier, adiPB)
    }

    private func provision(identifier: Data, clientInfo info: ClientInfo) async throws -> Data {
        let urls = try await appleProvisioningURLs(clientInfo: info)
        var components = URLComponents(url: baseURL.appendingPathComponent("v3/provisioning_session"),
                                       resolvingAgainstBaseURL: false)!
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        guard let wsURL = components.url else {
            throw AnisetteError.invalidServerAddress(baseURL.absoluteString)
        }
        let task = session.webSocketTask(with: wsURL)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        // Apple start data is fetched up front; the server asks for
        // it after the identifier.
        var spim: String?
        for _ in 0 ..< 8 {
            let message = try await receiveJSON(task)
            switch message["result"] as? String {
            case "GiveIdentifier":
                try await sendJSON(task, ["identifier": identifier.base64EncodedString()])
            case "GiveStartProvisioningData":
                if spim == nil {
                    spim = try await appleProvisioningStep(
                        url: urls.start, request: [:], field: "spim", clientInfo: info)
                }
                try await sendJSON(task, ["spim": spim!])
            case "GiveEndProvisioningData":
                guard let cpim = message["cpim"] as? String, !cpim.isEmpty else {
                    throw AnisetteError.provisioning(String(localized: "Anisette provisioning failed: missing cpim."))
                }
                let finish = try await appleProvisioningFinish(
                    url: urls.finish, cpim: cpim, clientInfo: info)
                try await sendJSON(task, ["ptm": finish.ptm, "tk": finish.tk])
            case "ProvisioningSuccess":
                guard let encoded = message["adi_pb"] as? String,
                      let adiPB = Data(base64Encoded: encoded), !adiPB.isEmpty
                else {
                    throw AnisetteError.provisioning(String(localized: "Anisette provisioning failed: missing adi_pb."))
                }
                return adiPB
            case "Timeout":
                throw AnisetteError.provisioning(String(localized: "Anisette provisioning timed out. Try again."))
            default:
                let detail = (message["message"] as? String)
                    ?? (message["result"] as? String) ?? "unknown"
                throw AnisetteError.provisioning(String(localized: "Anisette provisioning failed: \(detail)"))
            }
        }
        throw AnisetteError.provisioning(String(localized: "Anisette provisioning failed: too many steps."))
    }

    private func sendJSON(_ task: URLSessionWebSocketTask, _ object: [String: String]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func receiveJSON(_ task: URLSessionWebSocketTask) async throws -> [String: Any] {
        let message = try await task.receive()
        let data: Data
        switch message {
        case let .string(text): data = Data(text.utf8)
        case let .data(raw): data = raw
        @unknown default:
            throw AnisetteError.provisioning(String(localized: "Anisette provisioning failed: unexpected message."))
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AnisetteError.provisioning(String(localized: "Anisette provisioning failed: invalid message."))
        }
        return object
    }

    // MARK: - Apple provisioning endpoints

    private func appleProvisioningURLs(clientInfo info: ClientInfo) async throws -> (start: URL, finish: URL) {
        var request = URLRequest(url: URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!)
        request.setValue(info.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(info.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        try requireOK(response, data: data)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let root = plist as? [String: Any],
              let urls = root["urls"] as? [String: Any],
              let start = (urls["midStartProvisioning"] as? String).flatMap(URL.init(string:)),
              let finish = (urls["midFinishProvisioning"] as? String).flatMap(URL.init(string:))
        else {
            throw AnisetteError.provisioning(String(localized: "Could not load Apple provisioning endpoints."))
        }
        return (start, finish)
    }

    private func appleProvisioningStep(url: URL, request fields: [String: String],
                                       field: String, clientInfo info: ClientInfo) async throws -> String {
        let response = try await appleProvisioningRequest(url: url, fields: fields, clientInfo: info)
        guard let value = response[field] as? String, !value.isEmpty else {
            throw AnisetteError.provisioning(String(localized: "Apple provisioning failed: missing \(field)."))
        }
        return value
    }

    private func appleProvisioningFinish(url: URL, cpim: String,
                                         clientInfo info: ClientInfo) async throws -> (ptm: String, tk: String) {
        let response = try await appleProvisioningRequest(url: url, fields: ["cpim": cpim], clientInfo: info)
        guard let ptm = response["ptm"] as? String, !ptm.isEmpty,
              let tk = response["tk"] as? String, !tk.isEmpty
        else {
            throw AnisetteError.provisioning(String(localized: "Apple provisioning failed: missing ptm/tk."))
        }
        return (ptm, tk)
    }

    private func appleProvisioningRequest(url: URL, fields: [String: String],
                                          clientInfo info: ClientInfo) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(info.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(info.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = try PropertyListSerialization.data(
            fromPropertyList: ["Header": [String: String](), "Request": fields],
            format: .xml, options: 0)
        let (data, response) = try await session.data(for: request)
        try requireOK(response, data: data)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let root = plist as? [String: Any],
              let body = root["Response"] as? [String: Any]
        else {
            throw AnisetteError.provisioning(String(localized: "Apple provisioning returned an invalid response."))
        }
        return body
    }

    private func requireOK(_ response: URLResponse, data: Data) throws {
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw AnisetteError.server(String(localized: "Anisette request failed with HTTP \(http.statusCode)."))
        }
    }
}
