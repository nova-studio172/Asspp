//
//  CopyableRow.swift
//  Asspp
//

import SwiftUI

struct CopyableRow: View {
    let label: String
    let value: String
    var monospaced: Bool = false

    var body: some View {
        // Same layout contract as DetailRow: label horizontal at
        // top-left, long values wrap below instead of squeezing.
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .font(monospaced ? .system(.body, design: .monospaced) : .body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }
}
