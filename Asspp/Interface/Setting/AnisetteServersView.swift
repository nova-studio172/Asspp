//
//  AnisetteServersView.swift
//  Asspp
//
//  SideStore-aligned Anisette settings: an "On-Device Anisette"
//  toggle at the top (default ON = device proof generated on this
//  device, the current store sign-in pipeline). While it is ON the
//  remote server list below is covered by a grey mask and cannot
//  be scrolled or changed. Turning it OFF removes the mask and
//  the selected remote server becomes the Anisette source for
//  GrandSlam-style headers.
//

import SwiftUI

struct AnisetteServersView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = AnisetteStore()
    @FocusState private var sourceFieldFocused: Bool
    @State private var showResetConfirmation = false

    var body: some View {
        Form {
            if let errorMessage = store.errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                }
            }

            Section {
                if store.servers.isEmpty, !store.isLoading {
                    ContentUnavailableView(
                        "No Servers",
                        systemImage: "server.rack",
                        description: Text("Refresh to load the server list.")
                    )
                }
                ForEach(store.servers) { server in
                    Button {
                        store.select(server)
                    } label: {
                        serverRow(server)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Anisette Servers")
            } footer: {
                Text("Tap a server to use it as the remote Anisette source. Servers are not tested for speed or latency.")
            }

            Section {
                TextField("Local / LAN Server (Optional)", text: $store.localFallbackAddress)
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    #endif
            } header: {
                Text("Fallback")
            } footer: {
                Text("A local or LAN Anisette server can be kept as a fallback. It is never required.")
            }
        }
        .formStyle(.grouped)
        // Grey mask over everything below the toggle while
        // On-Device Anisette is ON: no scrolling, no selecting.
        .disabled(store.onDeviceAnisette)
        .scrollDisabled(store.onDeviceAnisette)
        .overlay {
            if store.onDeviceAnisette {
                Color.gray.opacity(0.35)
                    .ignoresSafeArea(edges: .horizontal)
                    .contentShape(Rectangle())
            }
        }
        .navigationTitle("Anisette Servers")
        .safeAreaInset(edge: .top) {
            onDeviceToggle
        }
        .safeAreaInset(edge: .bottom) {
            bottomActionArea
        }
        .task {
            if store.servers.isEmpty {
                await store.refresh()
            }
        }
        .onChange(of: sourceFieldFocused) { _, focused in
            if !focused {
                store.restoreDefaultSourceIfCleared()
            }
        }
        .onDisappear {
            store.restoreDefaultSourceIfCleared()
        }
        .alert("Reset adi.pb?", isPresented: $showResetConfirmation) {
            Button("Reset adi.pb", role: .destructive) {
                store.resetAdiPB()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the cached adi.pb provisioning data. The next remote Anisette request will provision a fresh identity.")
        }
    }

    /// Pinned above the masked list so it stays tappable.
    private var onDeviceToggle: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("On-Device Anisette", isOn: $store.onDeviceAnisette)
                .font(.headline)
            Group {
                if store.onDeviceAnisette {
                    Text("Anisette data is generated on this device. This is the sign-in method Asspp currently uses.")
                } else {
                    Text("Anisette data comes from the remote server selected below. Sign-in uses GrandSlam authentication with the remote server; it is a fallback for when on-device generation is unavailable and does not affect your existing on-device session.")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func serverRow(_ server: AnisetteServer) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(server.name.isEmpty ? server.address : server.name)
                        .foregroundStyle(.primary)
                    if let kind = server.kind {
                        Text(kind.badgeText)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Text(server.address)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if store.selectedAddress == server.address {
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                    .fontWeight(.semibold)
            }
        }
        .contentShape(Rectangle())
    }

    /// Fixed bottom operation area: source URL, Back, Refresh, Reset.
    /// Everything except Back is masked while On-Device is ON.
    private var bottomActionArea: some View {
        VStack(spacing: 10) {
            TextField("Server List URL", text: $store.sourceURLString)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($sourceFieldFocused)
                .onSubmit {
                    store.restoreDefaultSourceIfCleared()
                }
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif
                .modifier(RemoteMasked(enabled: store.onDeviceAnisette))

            HStack(spacing: 10) {
                Button("Back") {
                    store.restoreDefaultSourceIfCleared()
                    dismiss()
                }
                .buttonStyle(.bordered)

                HStack(spacing: 10) {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        if store.isLoading {
                            ProgressView()
                        } else {
                            Text("Refresh Servers")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isLoading)

                    Button("Reset adi.pb", role: .destructive) {
                        showResetConfirmation = true
                    }
                    .buttonStyle(.bordered)
                }
                .modifier(RemoteMasked(enabled: store.onDeviceAnisette))
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .background(.bar)
    }
}

/// Grey overlay + disabled state for remote-Anisette controls
/// while On-Device Anisette is ON.
private struct RemoteMasked: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .disabled(enabled)
            .overlay {
                if enabled {
                    Color.gray.opacity(0.35)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
            }
    }
}
