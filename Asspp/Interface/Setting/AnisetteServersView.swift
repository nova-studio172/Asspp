//
//  AnisetteServersView.swift
//  Asspp
//
//  SideStore-aligned Anisette server picker: vertically scrollable
//  list, tap to switch, no speed/latency probing, fixed bottom
//  action area. Styling follows the existing grouped Form lists.
//

import SwiftUI

struct AnisetteServersView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = AnisetteStore()
    @FocusState private var sourceFieldFocused: Bool
    @State private var showResetConfirmation = false

    var body: some View {
        Form {
            Section {
                Label("Not Yet Enabled", systemImage: "info.circle")
                    .foregroundStyle(.orange)
                Text("Anisette is not used for sign-in yet. Store sign-in currently runs on-device; this server list is kept for a future update and selecting a server has no effect for now.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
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
                Text("Tap a server to save it as your selection for when Anisette is enabled. Servers are not tested for speed or latency.")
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
        .navigationTitle("Anisette Servers")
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
            Text("This deletes the cached adi.pb provisioning data. It does not affect your current store sign-in.")
        }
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

            HStack(spacing: 10) {
                Button("Back") {
                    store.restoreDefaultSourceIfCleared()
                    dismiss()
                }
                .buttonStyle(.bordered)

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
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .background(.bar)
    }
}
