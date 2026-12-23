//
//  AppPackage.swift
//  Asspp
//
//  Created by 秋星桥 on 2024/7/11.
//

import ApplePackage
import Foundation

extension AppStore {
    struct AppPackage: Codable, Identifiable, Hashable {
        var id: String {
            software.bundleID
        }

        var software: ApplePackage.Software
        var releaseDate: Date?
        var downloadOutput: ApplePackage.DownloadOutput?
        var externalVersionID: String?
        /// TestFlight build number when this package came from a
        /// TestFlight download; nil for store downloads. Optional so
        /// manifests persisted before it existed still decode.
        var testFlightBuild: String?

        /// Version-aware download identity. Bundle ID alone collides
        /// across versions/builds of the same app: concurrent
        /// downloads of two versions shared one manifest and one
        /// progress slot, so progress bars jumped between them.
        /// The marketing version is the discriminator for store
        /// downloads (a "latest" request with no externalVersionID
        /// and a version-history request for that same version are
        /// the same download); TestFlight adds the build number.
        var downloadIdentity: String {
            let discriminator: String
            if let testFlightBuild, !testFlightBuild.isEmpty {
                discriminator = "tf:\(software.version)(\(testFlightBuild))"
            } else if !software.version.isEmpty {
                discriminator = "v:\(software.version)"
            } else {
                discriminator = externalVersionID ?? "latest"
            }
            return "\(software.bundleID)|\(discriminator)"
        }
        /// Optional so archives created before platform-aware downloads still decode.
        var entityType: ApplePackage.EntityType?

        init(software: ApplePackage.Software, entityType: ApplePackage.EntityType? = nil) {
            self.software = software
            self.entityType = entityType
            releaseDate = ISO8601DateFormatter().date(from: software.releaseDate)
        }

        static func == (lhs: AppPackage, rhs: AppPackage) -> Bool {
            lhs.id == rhs.id
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
        }
    }
}
