//
//  TestFlightDetailView.swift
//  Asspp
//
//  TestFlight beta detail page, per the text layout spec:
//  hero, capsule primary button, three-column summary, expandable
//  testing notes / description, app-info table, bottom statement.
//  Native grouped background and list-row styling throughout.
//

import SwiftUI

#if canImport(UIKit)
    import UIKit
#endif
#if canImport(AppKit) && !canImport(UIKit)
    import AppKit
#endif

struct TestFlightDetailView: View {
    let app: TestFlightApp
    let account: AppStore.UserAccount?
    @Bindable var store: HomeStore

    @Environment(\.demoMode) private var demoMode
    @State private var whatToTestExpanded = false
    @State private var descriptionExpanded = false
    @State private var copiedBundleID = false

    /// Live copy from the store so download state updates in place.
    private var currentApp: TestFlightApp {
        store.testFlight.first { $0.id == app.id } ?? app
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                heroSection
                summaryCard
                if let whatToTest = currentApp.whatToTest, !whatToTest.isEmpty {
                    expandableCard(
                        title: String(localized: "What to Test"),
                        text: whatToTest,
                        isExpanded: $whatToTestExpanded
                    )
                }
                if let description = currentApp.appDescription, !description.isEmpty {
                    expandableCard(
                        title: String(localized: "App Description"),
                        text: description,
                        isExpanded: $descriptionExpanded
                    )
                }
                infoCard
                footerStatement
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
        }
        .background(Color.groupedBackground)
        .navigationTitle(currentApp.name)
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if let publicTestingURL = currentApp.publicTestingURL {
                        ShareLink(item: publicTestingURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
    }

    // MARK: - Hero

    private var heroSection: some View {
        VStack(spacing: 10) {
            AsyncImage(url: currentApp.artworkURL) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.secondary.opacity(0.15))
                    .overlay {
                        Image(systemName: "airplane")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 100, height: 100)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

            Text(currentApp.name)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)

            if let subtitle = currentApp.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if (currentApp.subtitle ?? "").isEmpty, !currentApp.developerName.isEmpty {
                Text(currentApp.developerName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            primaryButton

            if case let .failed(message) = currentApp.downloadState {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    /// Full-width capsule primary button reflecting download state.
    private var primaryButton: some View {
        Button {
            guard let account else { return }
            Task { await store.downloadTestFlight(currentApp, account: account) }
        } label: {
            Group {
                switch currentApp.downloadState {
                case .idle:
                    Text("Get")
                case let .downloading(progress):
                    HStack(spacing: 8) {
                        ProgressView(value: progress)
                            .frame(width: 80)
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                    }
                case .downloaded:
                    Label("Downloaded", systemImage: "checkmark")
                case .installed:
                    Label("Installed", systemImage: "checkmark.circle.fill")
                case .failed:
                    Text("Retry")
                }
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .primaryCapsuleButtonStyle()
        .disabled(
            account == nil
                || currentApp.downloadState.isBusy
                || currentApp.downloadState == .installed
                || currentApp.isExpired
        )
    }

    // MARK: - Summary

    private var summaryCard: some View {
        HStack(alignment: .top, spacing: 0) {
            summaryColumn(
                title: String(localized: "Developer"),
                value: currentApp.developerName
            )
            Divider()
            summaryColumn(
                title: String(localized: "Version"),
                value: currentApp.versionLabel
            )
            Divider()
            summaryColumn(
                title: String(localized: "Expires"),
                value: expiryText
            )
        }
        .padding(.vertical, 12)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func summaryColumn(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
    }

    private var expiryText: String {
        guard let days = currentApp.daysUntilExpiry else {
            return String(localized: "Unknown")
        }
        if days < 0 {
            return String(localized: "Expired")
        }
        return String(localized: "\(days) days")
    }

    // MARK: - Expandable cards

    private func expandableCard(
        title: String,
        text: String,
        isExpanded: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            Text(text)
                .font(.body)
                .foregroundStyle(.secondary)
                .lineLimit(isExpanded.wrappedValue ? nil : 3)
            Button(isExpanded.wrappedValue
                ? String(localized: "Less")
                : String(localized: "More"))
            {
                withAnimation(.spring) {
                    isExpanded.wrappedValue.toggle()
                }
            }
            .font(.subheadline.weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Info table

    private var infoCard: some View {
        VStack(spacing: 0) {
            infoRow(title: String(localized: "Developer"), value: currentApp.developerName)
            divider
            bundleIDRow
            if !currentApp.supportedDevices.isEmpty {
                divider
                infoRow(
                    title: String(localized: "Supported Devices"),
                    value: currentApp.supportedDevices.joined(separator: ", ")
                )
            }
            if let downloadSizeBytes = currentApp.downloadSizeBytes {
                divider
                infoRow(
                    title: String(localized: "Download Size"),
                    value: ByteCountFormatter.string(
                        fromByteCount: downloadSizeBytes,
                        countStyle: .file
                    )
                )
            }
            if let installedSizeBytes = currentApp.installedSizeBytes {
                divider
                infoRow(
                    title: String(localized: "Installed Size"),
                    value: ByteCountFormatter.string(
                        fromByteCount: installedSizeBytes,
                        countStyle: .file
                    )
                )
            }
            if let minimumOSVersion = currentApp.minimumOSVersion {
                divider
                infoRow(
                    title: String(localized: "Compatibility"),
                    value: "iOS \(minimumOSVersion)+"
                )
            }
            if let releaseDate = currentApp.releaseDate {
                divider
                infoRow(
                    title: String(localized: "Release Date"),
                    value: releaseDate.formatted(date: .abbreviated, time: .omitted)
                )
            }
            if let publicTestingURL = currentApp.publicTestingURL {
                divider
                HStack {
                    Text("Public Testing Link")
                    Spacer()
                    ShareLink(item: publicTestingURL) {
                        Text("Share")
                    }
                }
                .padding(.vertical, 10)
            }
            if let privacyPolicyURL = currentApp.privacyPolicyURL {
                divider
                HStack {
                    Text("Privacy Policy")
                    Spacer()
                    Link("View", destination: privacyPolicyURL)
                }
                .padding(.vertical, 10)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var divider: some View {
        Divider()
    }

    private func infoRow(title: String, value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 10)
    }

    private var bundleIDRow: some View {
        HStack {
            Text("Bundle ID")
            Spacer()
            Text(currentApp.bundleID)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .sensitiveText(demoMode: demoMode)
            Button {
                copyToPasteboard(currentApp.bundleID)
                copiedBundleID = true
            } label: {
                Image(systemName: copiedBundleID ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Copy Bundle ID")
        }
        .padding(.vertical, 10)
    }

    private func copyToPasteboard(_ value: String) {
        #if canImport(UIKit)
            UIPasteboard.general.string = value
        #elseif canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        #endif
    }

    // MARK: - Footer

    private var footerStatement: some View {
        Text("Testing data and crash logs may be sent to the developer to help improve the app. Only install beta builds from developers you trust.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
    }
}

// MARK: - Native styling helpers

private extension Color {
    static var groupedBackground: Color {
        #if canImport(UIKit)
            Color(uiColor: .systemGroupedBackground)
        #else
            Color(nsColor: .windowBackgroundColor)
        #endif
    }

    static var cardBackground: Color {
        #if canImport(UIKit)
            Color(uiColor: .secondarySystemGroupedBackground)
        #else
            Color(nsColor: .controlBackgroundColor)
        #endif
    }
}

private extension View {
    /// Liquid Glass prominent capsule on iOS 26, native prominent
    /// capsule on earlier systems.
    @ViewBuilder
    func primaryCapsuleButtonStyle() -> some View {
        #if os(iOS)
            if #available(iOS 26.0, *) {
                buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
            } else {
                buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
            }
        #else
            buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
        #endif
    }
}
