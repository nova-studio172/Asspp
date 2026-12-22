//
//  Downloads+UI.swift
//  Asspp
//
//  Created by 秋星桥 on 2024/7/13.
//

import ApplePackage
import Foundation
import SwiftUI

enum DownloadAction: Hashable {
    case suspend
    case resume
    case restart
    case delete
}

@MainActor
extension Downloads {
    func performDownloadAction(for request: PackageManifest, action: DownloadAction) {
        switch action {
        case .suspend:
            // suspend() cancels the coordinator/FFI transfer too,
            // so shared progress clears on every surface.
            suspend(request: request)
        case .resume, .restart:
            if isExternal(request) {
                // FFI/TestFlight manifests have no Digger URL to
                // resume; re-request through the coordinator,
                // replacing the stale manifest.
                let package = request.package
                let account = request.account
                delete(request: request)
                Task { @MainActor in
                    do {
                        try await DownloadCoordinator.shared.requestDownload(
                            package: package, account: account
                        )
                    } catch {
                        logger.error("download restart failed: \(StoreDiagnostics.errorSummary(error))")
                    }
                }
            } else if action == .resume {
                resume(request: request)
            } else {
                restart(request: request)
            }
        case .delete:
            // delete() cancels via DownloadCoordinator first.
            delete(request: request)
        }
    }

    /// Manifests projected from the FFI/TestFlight pipeline carry
    /// no real download URL (see PackageManifest external init).
    private func isExternal(_ request: PackageManifest) -> Bool {
        request.url.path == "/dev/null"
    }

    func getAvailableActions(for request: PackageManifest) -> [DownloadAction] {
        switch request.state.status {
        case .pending, .downloading:
            [.suspend, .delete]
        case .paused:
            [.resume, .restart, .delete]
        case .failed:
            [.restart, .delete]
        case .completed:
            [.delete]
        }
    }

    func getActionLabel(for action: DownloadAction) -> (title: String, systemImage: String, isDestructive: Bool) {
        switch action {
        case .suspend:
            (String(localized: "Pause"), "stop.fill", false)
        case .resume:
            (String(localized: "Resume"), "play.fill", false)
        case .restart:
            (String(localized: "Restart Download"), "arrow.clockwise", false)
        case .delete:
            (String(localized: "Delete"), "trash", true)
        }
    }
}
