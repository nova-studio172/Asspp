//
//  DemoModeEnvironment.swift
//  Asspp
//
//  Demo Mode environment value. The single source of truth remains
//  `AppStore.this.demoMode` (Settings toggle); this only propagates
//  it to Home and detail pages.
//

import SwiftUI

private struct DemoModeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var demoMode: Bool {
        get { self[DemoModeKey.self] }
        set { self[DemoModeKey.self] = newValue }
    }
}

extension View {
    /// Injects the current Demo Mode value from `AppStore`.
    func demoModeEnvironment(_ appStore: AppStore = .this) -> some View {
        environment(\.demoMode, appStore.demoMode)
    }

    /// Redacts a sensitive text value in Demo Mode. Apply to the text
    /// itself, not to composite rows or controls: the existing
    /// `redacted(reason:isEnabled:)` helper replaces the whole view.
    @ViewBuilder
    func sensitiveText(demoMode: Bool) -> some View {
        redacted(reason: .placeholder, isEnabled: demoMode)
    }
}
