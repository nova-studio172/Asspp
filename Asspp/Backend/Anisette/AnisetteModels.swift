//
//  AnisetteModels.swift
//  Asspp
//
//  SideStore-compatible Anisette server list models.
//
//  The live SideStore list encodes `kind` as an integer (0/1/2), while
//  custom lists may use a string or omit it entirely. Decoding must
//  tolerate all three so a missing or differently-typed `kind` never
//  fails the whole list.
//

import Foundation

/// One Anisette server entry from a `servers.json` document.
struct AnisetteServer: Codable, Identifiable, Hashable, Sendable {
    var name: String
    var address: String
    var kind: Kind?

    var id: String { address }

    var url: URL? { URL(string: address) }

    /// Server flavour. Raw values follow the live SideStore list:
    /// 1 = Windows ADI, 2 = Mac ADI, 0/other = other (often Android ADI).
    /// String values from custom lists are preserved for display.
    enum Kind: Codable, Hashable, Sendable {
        case windowsADI
        case macADI
        case other(String)

        var badgeText: String {
            switch self {
            case .windowsADI: "Windows ADI"
            case .macADI: "Mac ADI"
            case let .other(value): value
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let raw = try? container.decode(Int.self) {
                switch raw {
                case 1: self = .windowsADI
                case 2: self = .macADI
                default: self = .other(String(raw))
                }
            } else if let raw = try? container.decode(String.self) {
                switch raw.lowercased() {
                case "1", "windows", "windows adi": self = .windowsADI
                case "2", "mac", "mac adi", "macos": self = .macADI
                default: self = .other(raw)
                }
            } else {
                self = .other("")
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .windowsADI: try container.encode(1)
            case .macADI: try container.encode(2)
            case let .other(value): try container.encode(value)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case name, address, kind
    }

    init(name: String, address: String, kind: Kind? = nil) {
        self.name = name
        self.address = address
        self.kind = kind
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        address = try container.decode(String.self, forKey: .address)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind)
        if kind == .other("") { kind = nil }
    }
}

/// Top-level `servers.json` document. Unknown keys are ignored so
/// upstream additions never break decoding.
struct AnisetteServerList: Codable, Sendable {
    var servers: [AnisetteServer]
    /// Optional URL of a `.hash` file used for change detection.
    var cache: String?

    private enum CodingKeys: String, CodingKey {
        case servers, cache
        // `oda` (on-device ADI metadata in older SideStore lists) is
        // intentionally not decoded; unknown keys are ignored.
    }
}

/// Owns the on-disk Anisette provisioning state (`adi.pb` + identifier).
///
/// Join point: if provisioning state moves to the Keychain (as in
/// SideStore), replace this type's storage only; `AnisetteStore` and
/// the UI depend on this interface, not on the file layout.
struct AdiPBStore: Sendable {
    var directory: URL

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.directory = base
                .appendingPathComponent("Asspp", isDirectory: true)
                .appendingPathComponent("Anisette", isDirectory: true)
        }
    }

    /// `Application Support/Asspp/Anisette/adi.pb`
    var adiPBURL: URL { directory.appendingPathComponent("adi.pb") }
    var identifierURL: URL { directory.appendingPathComponent("identifier") }

    var hasProvisioningState: Bool {
        FileManager.default.fileExists(atPath: adiPBURL.path)
    }

    func loadAdiPB() throws -> Data? {
        guard hasProvisioningState else { return nil }
        return try Data(contentsOf: adiPBURL)
    }

    func loadIdentifier() throws -> Data? {
        guard FileManager.default.fileExists(atPath: identifierURL.path) else { return nil }
        return try Data(contentsOf: identifierURL)
    }

    func save(adiPB: Data, identifier: Data) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try adiPB.write(to: adiPBURL, options: .atomic)
        try identifier.write(to: identifierURL, options: .atomic)
    }

    /// Deletes the cached `adi.pb` and its paired identifier so the
    /// next sign-in provisions a fresh identity.
    func reset() throws {
        for url in [adiPBURL, identifierURL]
            where FileManager.default.fileExists(atPath: url.path)
        {
            try FileManager.default.removeItem(at: url)
        }
    }
}
