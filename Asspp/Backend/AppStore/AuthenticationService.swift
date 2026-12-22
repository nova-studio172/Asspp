//
//  AuthenticationService.swift
//  Asspp
//
//  Created by 秋星桥 on 2024/7/11.
//

import ApplePackage
import Foundation
import Logging

extension AppStore {
    enum AuthenticationError: Error {
        case accountNotFound
    }

    /// Token rotation through the modern core (silent re-login with
    /// the Keychain credential + re-bridge). macOS/simulator have no
    /// store core and the legacy protocol is dead, so they report
    /// that clearly instead of attempting it.
    @MainActor
    @discardableResult
    func rotate(id: UserAccount.ID) async throws -> UserAccount? {
        logger.info("starting account rotation")
        guard let account = accounts.first(where: { $0.id == id }) else {
            logger.error("account not found for rotation")
            throw AuthenticationError.accountNotFound
        }
        #if os(iOS) && !targetEnvironment(simulator)
            try await StoreCoreService.shared.relogin(for: account)
            logger.info("account rotation successful")
            return accounts.first(where: { $0.id == id })
        #else
            throw StoreCoreError.unavailableOnThisPlatform
        #endif
    }
}
