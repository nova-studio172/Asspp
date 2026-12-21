//
//  AnisetteStore.swift
//  Asspp
//
//  Remote Anisette server list state, aligned with SideStore:
//  tap to switch, no latency probing, local/LAN server kept only as
//  a fallback setting.
//

import Foundation
import Observation

@Observable
@MainActor
final class AnisetteStore {
    static let defaultSourceURLString = "https://servers.sidestore.io/servers.json"

    private enum DefaultsKey {
        static let sourceURL = "AnisetteSourceURL"
        static let selectedAddress = "AnisetteSelectedAddress"
        static let localFallbackAddress = "AnisetteLocalFallbackAddress"
    }

    private let defaults: UserDefaults
    private let session: URLSession
    let adiPBStore: AdiPBStore

    var servers: [AnisetteServer] = []
    var isLoading = false
    var errorMessage: String?

    var sourceURLString: String {
        didSet { defaults.set(sourceURLString, forKey: DefaultsKey.sourceURL) }
    }

    /// Address of the currently selected server, persisted across launches.
    var selectedAddress: String? {
        didSet { defaults.set(selectedAddress, forKey: DefaultsKey.selectedAddress) }
    }

    /// Optional local/LAN Anisette server kept as a fallback setting.
    /// It is never required and never probed automatically.
    var localFallbackAddress: String {
        didSet { defaults.set(localFallbackAddress, forKey: DefaultsKey.localFallbackAddress) }
    }

    var selectedServer: AnisetteServer? {
        servers.first { $0.address == selectedAddress }
    }

    init(
        defaults: UserDefaults = .standard,
        session: URLSession = .shared,
        adiPBStore: AdiPBStore = AdiPBStore()
    ) {
        self.defaults = defaults
        self.session = session
        self.adiPBStore = adiPBStore
        sourceURLString = defaults.string(forKey: DefaultsKey.sourceURL)
            ?? Self.defaultSourceURLString
        selectedAddress = defaults.string(forKey: DefaultsKey.selectedAddress)
        localFallbackAddress = defaults.string(forKey: DefaultsKey.localFallbackAddress) ?? ""
    }

    /// Restores the default list URL when the field was cleared.
    /// Called on blur, submit, back navigation, and page disappearance.
    func restoreDefaultSourceIfCleared() {
        if sourceURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceURLString = Self.defaultSourceURLString
        }
    }

    func select(_ server: AnisetteServer) {
        selectedAddress = server.address
    }

    func refresh() async {
        restoreDefaultSourceIfCleared()
        guard let url = URL(string: sourceURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https" || url.scheme == "http"
        else {
            errorMessage = String(localized: "Invalid server list URL.")
            return
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            let list = try JSONDecoder().decode(AnisetteServerList.self, from: data)
            servers = list.servers
            // Keep the current selection if it still exists; otherwise
            // fall back to the first entry without probing any server.
            if selectedServer == nil {
                selectedAddress = servers.first?.address
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Deletes the cached `adi.pb` provisioning state. Callers should
    /// also invalidate store sessions that used this identity, mirroring
    /// SideStore's reset-and-sign-out semantics.
    func resetAdiPB() {
        do {
            try adiPBStore.reset()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
