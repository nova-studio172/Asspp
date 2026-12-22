//
//  AppRowView.swift
//  Asspp
//
//  Shared app icon + row used by Home (Purchased/TestFlight) and
//  the TestFlight detail hero, so icon sizing/placeholder and row
//  text layout stay identical across surfaces.
//

import SwiftUI

struct AppIconView: View {
    let url: URL?
    var size: CGFloat = 50
    var placeholderSystemImage: String = "app"

    var body: some View {
        AsyncImage(url: url) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .fill(Color.secondary.opacity(0.15))
                .overlay {
                    Image(systemName: placeholderSystemImage)
                        .foregroundStyle(.secondary)
                }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

/// Icon + name/developer/bundle-id block shared by Home rows.
/// Bundle ID is redacted in Demo Mode.
struct AppRowView: View {
    let name: String
    let developerName: String
    let bundleID: String
    let artworkURL: URL?
    let demoMode: Bool

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(url: artworkURL)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .lineLimit(2)
                Text(developerName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(bundleID)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .redacted(reason: .placeholder, isEnabled: demoMode)
            }
        }
    }
}
