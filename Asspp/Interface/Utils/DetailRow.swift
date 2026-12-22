//
//  DetailRow.swift
//  Asspp
//
//  Label/value row for detail tables. The label always stays
//  horizontal at the top-left of the block; a long value wraps
//  onto following lines instead of squeezing the label vertical
//  (the old .badge layout did that with long developer names).
//

import SwiftUI

struct DetailRow: View {
    let label: LocalizedStringKey
    let value: String
    var monospaced: Bool = false

    var body: some View {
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
