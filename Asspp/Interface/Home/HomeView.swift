//
//  HomeView.swift
//  Asspp
//
//  Home overview replacing the welcome page: account switcher,
//  Purchased/TestFlight segmented control, native app list.
//  Styling follows existing grouped Form rows (e.g. Show Download)
//  and the system tab bar; no custom card system.
//

import SwiftUI

struct HomeView: View {
    @State private var appStore = AppStore.this
    @State private var store = HomeStore()
    @State private var navigationPath = NavigationPath()

    private var account: AppStore.UserAccount? {
        store.selectedAccount(in: appStore.accounts)
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Form {
                accountSwitcherSection
                segmentSection
                contentSection
            }
            .formStyle(.grouped)
            .navigationTitle("Home")
            .searchable(text: $store.searchText, prompt: "Search")
            .refreshable {
                await store.reload(account: account)
            }
            .navigationDestination(for: TestFlightApp.self) { app in
                // TestFlight has its own dedicated detail interface,
                // never the App Store product page.
                TestFlightDetailView(app: app, account: account, store: store)
            }
            .navigationDestination(for: PurchasedApp.self) { app in
                // Purchased items open the exact same ProductView as
                // search results, with enriched catalog metadata.
                ProductView(
                    archive: app.appPackage,
                    region: StorefrontCatalog.countryCode(
                        forStoreFront: account?.account.store ?? ""
                    ) ?? "US",
                    navigationPath: $navigationPath
                )
            }
            .navigationDestination(for: PackageManifest.self) { manifest in
                PackageView(pkg: manifest)
            }
            .task(id: account?.id) {
                await store.reload(account: account)
            }
            .onChange(of: store.segment) { _, _ in
                Task { await store.reload(account: account) }
            }
        }
        .demoModeEnvironment(appStore)
    }

    // MARK: - Account switcher

    /// Rounded list-row style matching the existing Show Download row:
    /// current account on the left, chevron/status on the right,
    /// native Menu for switching.
    private var accountSwitcherSection: some View {
        Section {
            Menu {
                ForEach(appStore.accounts) { candidate in
                    Button {
                        store.switchAccount(to: candidate)
                    } label: {
                        if candidate.id == account?.id {
                            Label(candidate.account.email, systemImage: "checkmark")
                        } else {
                            Text(candidate.account.email)
                        }
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account?.account.email ?? String(localized: "No Account"))
                            .foregroundStyle(.primary)
                            .sensitiveText(demoMode: appStore.demoMode)
                        if let account {
                            Text(StorefrontCatalog.displayLabel(forStoreFront: account.account.store))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .disabled(appStore.accounts.isEmpty)
        } header: {
            Text("Account")
        }
    }

    // MARK: - Segmented control

    private var segmentSection: some View {
        Section {
            Picker("Library", selection: $store.segment) {
                ForEach(HomeSegment.allCases) { segment in
                    Text(segment.title).tag(segment)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    // MARK: - App list

    @ViewBuilder
    private var contentSection: some View {
        if let errorMessage = store.errorMessage {
            Section {
                Text(errorMessage)
                    .foregroundStyle(.red)
            }
        }

        Section {
            if account == nil {
                ContentUnavailableView(
                    "No Accounts",
                    systemImage: "person.crop.circle.badge.questionmark",
                    description: Text("Add an account in the Accounts tab.")
                )
            } else if store.isLoading, currentListIsEmpty {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            } else {
                switch store.segment {
                case .purchased:
                    purchasedRows
                case .testFlight:
                    testFlightRows
                }
            }
        } header: {
            Text(store.segment.title)
        }
    }

    private var currentListIsEmpty: Bool {
        switch store.segment {
        case .purchased: store.filteredPurchased.isEmpty
        case .testFlight: store.filteredTestFlight.isEmpty
        }
    }

    @ViewBuilder
    private var purchasedRows: some View {
        if store.filteredPurchased.isEmpty {
            ContentUnavailableView(
                "No Purchased Apps",
                systemImage: "bag",
                description: Text("Pull to refresh your purchased library.")
            )
        }
        ForEach(store.filteredPurchased) { app in
            HStack(spacing: 12) {
                NavigationLink(value: app) {
                    HStack(spacing: 12) {
                        appIcon(url: app.artworkURL)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                                .lineLimit(2)
                            Text(app.developerName)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(app.bundleID)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .sensitiveText(demoMode: appStore.demoMode)
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    if let version = app.version {
                        Text(version)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if app.isDelisted {
                        Text("Delisted")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    if let fraction = DownloadCoordinator.shared.progress(bundleID: app.bundleID) {
                        ProgressView(value: fraction)
                            .frame(width: 64)
                        Text("\(Int(fraction * 100))%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Get") {
                            guard let account else { return }
                            Task { await store.downloadPurchased(app, account: account) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private var testFlightRows: some View {
        if store.filteredTestFlight.isEmpty {
            ContentUnavailableView(
                "No TestFlight Apps",
                systemImage: "airplane",
                description: Text("Pull to refresh your testing list.")
            )
        }
        ForEach(store.filteredTestFlight) { app in
            NavigationLink(value: app) {
                HStack(spacing: 12) {
                    appIcon(url: app.artworkURL)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .lineLimit(2)
                        Text(app.developerName)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(app.bundleID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .sensitiveText(demoMode: appStore.demoMode)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(app.versionLabel)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let days = app.daysUntilExpiry {
                            Text(days < 0
                                ? String(localized: "Expired")
                                : String(localized: "\(days) days left"))
                                .font(.caption)
                                .foregroundStyle(days < 0 ? .red : .secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func appIcon(url: URL?) -> some View {
        AsyncImage(url: url) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.secondary.opacity(0.15))
                .overlay {
                    Image(systemName: "app")
                        .foregroundStyle(.secondary)
                }
        }
        .frame(width: 50, height: 50)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}
