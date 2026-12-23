//
//  Downloads.swift
//  Asspp
//
//  Created by 秋星桥 on 2024/7/11.
//

import ApplePackage
@preconcurrency import Digger
import Foundation
import Logging

@Observable
@MainActor
class Downloads {
    static let this = Downloads()

    @ObservationIgnored
    private var _manifests = Persist<[PackageManifest]>(key: "DownloadRequests", defaultValue: [])

    @ObservationIgnored
    private var lastProgressUpdates: [UUID: CFAbsoluteTime] = [:]

    /// Manifest IDs whose Digger callbacks are already attached, so a
    /// pause/resume cycle does not register a second completion handler (which
    /// would run finalize() twice and destroy the downloaded bytes).
    @ObservationIgnored
    private var registeredCallbacks: Set<UUID> = []

    private static let speedFormatter: ByteCountFormatter = {
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = .useAll
        fmt.countStyle = .file
        return fmt
    }()

    var manifests: [PackageManifest] {
        get {
            access(keyPath: \.manifests)
            return _manifests.wrappedValue
        }
        set {
            withMutation(keyPath: \.manifests) {
                _manifests.wrappedValue = newValue
            }
        }
    }

    /// Stored, not computed: a computed property would read each manifest's
    /// `state`, so every download progress tick would invalidate the badge,
    /// sidebar, and AppDelegate observers and re-render the whole TabView.
    /// Refresh it only when a status actually transitions.
    private(set) var runningTaskCount: Int = 0

    private func refreshRunningTaskCount() {
        runningTaskCount = manifests.count(where: { $0.state.status == .downloading })
    }

    private init() {
        for idx in manifests.indices {
            manifests[idx].state.resetIfNotCompleted()
        }
        refreshRunningTaskCount()
        // Reclaim space from duplicate IPAs left in the core store by
        // older builds, even if the user already deleted everything.
        StoreCoreService.shared.purgeCoreDownloadStore()
    }

    func saveManifests() {
        _manifests.save()
    }

    func downloadRequest(forArchive archive: AppStore.AppPackage) -> PackageManifest? {
        manifests.first { $0.package.downloadIdentity == archive.downloadIdentity }
    }

    func add(request: PackageManifest) -> PackageManifest {
        logger.info("adding download request \(request.id) - \(request.package.software.name)")
        manifests.removeAll { $0.id == request.id }
        manifests.append(request)
        return request
    }


    // MARK: - External (FFI) download projection

    /// Registers an in-progress download driven outside Digger so it
    /// is visible in the Downloads tab from the moment it starts.
    @discardableResult
    func beginExternalDownload(account: AppStore.UserAccount, package: AppStore.AppPackage) -> PackageManifest {
        // Identity includes version/build: a different version of
        // the same app gets its own manifest, never this one.
        if let existing = manifests.first(where: {
            $0.package.downloadIdentity == package.downloadIdentity
                && $0.state.status == .downloading
        }) {
            return existing
        }
        let manifest = PackageManifest(account: account, package: package)
        manifest.state.status = .downloading
        manifest.state.percent = 0
        manifests.append(manifest)
        refreshRunningTaskCount()
        saveManifests()
        return manifest
    }

    func updateExternalDownload(_ manifest: PackageManifest, percent: Double) {
        guard manifest.state.status == .downloading else { return }
        manifest.state.percent = min(max(percent, 0), 1)
    }

    /// Copies the finished IPA into the Packages store and marks the
    /// manifest completed; PackageView can then install/share it.
    func finishExternalDownload(_ manifest: PackageManifest, ipaAt fileURL: URL) throws {
        // Deleted while downloading: do not resurrect it, and remove
        // whatever partial/finished file the transfer produced.
        guard manifests.contains(where: { $0.id == manifest.id }) else {
            try? FileManager.default.removeItem(at: fileURL)
            StoreCoreService.shared.purgeCoreDownloadStore()
            return
        }
        let target = manifest.targetLocation
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: target)
        if fileURL.standardizedFileURL != target.standardizedFileURL {
            // Move, not copy: the core's own download store would
            // otherwise keep a second full IPA forever, and deleting
            // from Downloads only removed this copy (1GB leak).
            do {
                try FileManager.default.moveItem(at: fileURL, to: target)
            } catch {
                try FileManager.default.copyItem(at: fileURL, to: target)
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        manifest.state.complete()
        refreshRunningTaskCount()
        saveManifests()
    }

    func failExternalDownload(_ manifest: PackageManifest, message: String) {
        guard manifests.contains(where: { $0.id == manifest.id }) else {
            StoreCoreService.shared.purgeCoreDownloadStore()
            return
        }
        manifest.state.error = message
        refreshRunningTaskCount()
        saveManifests()
    }

    func suspend(request: PackageManifest) {
        logger.info("suspending download request id: \(request.id)")
        DownloadCoordinator.shared.cancelDownload(manifest: request)
        DiggerManager.shared.stopTask(for: request.url)
        request.state.resetIfNotCompleted()
        refreshRunningTaskCount()
        saveManifests()
    }

    func resume(request: PackageManifest) {
        logger.info("resuming download request id: \(request.id)")
        request.state.start()
        let seed = DiggerManager.shared.download(with: request.url)

        // Only attach callbacks once per manifest; a pause/resume cycle reuses
        // the existing Digger seed and must not stack a second completion.
        guard registeredCallbacks.insert(request.id).inserted else {
            DiggerManager.shared.startTask(for: request.url)
            saveManifests()
            return
        }

        seed
            .speed { speedBytes in
                Task { @MainActor in
                    guard request.state.status == .downloading || request.state.status == .pending else { return }
                    let wasDownloading = request.state.status == .downloading
                    var newState = request.state
                    newState.status = .downloading
                    newState.speed = Self.speedFormatter.string(fromByteCount: Int64(speedBytes))
                    request.state = newState
                    if !wasDownloading {
                        self.refreshRunningTaskCount()
                    }
                }
            }
            .progress { progress in
                Task { @MainActor in
                    guard request.state.status == .downloading || request.state.status == .pending else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    let fraction = progress.fractionCompleted
                    let last = self.lastProgressUpdates[request.id] ?? 0
                    guard fraction >= 1.0 || (now - last) >= 0.2 else { return }
                    self.lastProgressUpdates[request.id] = now

                    let wasDownloading = request.state.status == .downloading
                    var newState = request.state
                    newState.status = .downloading
                    newState.percent = fraction
                    request.state = newState
                    if !wasDownloading {
                        self.refreshRunningTaskCount()
                    }
                }
            }
            .completion { completion in
                Task { @MainActor in
                    self.registeredCallbacks.remove(request.id)
                    switch completion {
                    case let .success(url):
                        Task.detached {
                            do {
                                try await self.finalize(manifest: request, preparedContentAt: url)
                                await MainActor.run {
                                    request.state.complete()
                                    self.refreshRunningTaskCount()
                                    self.saveManifests()
                                }
                            } catch {
                                await MainActor.run {
                                    request.state.error = error.localizedDescription
                                    self.refreshRunningTaskCount()
                                    self.saveManifests()
                                }
                            }
                        }
                    case let .failure(error):
                        let nsError = error as NSError
                        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                            // User-initiated cancellation via cancelTask(), not an error
                        } else if error is CancellationError {
                            // Swift structured concurrency cancellation
                        } else {
                            request.state.error = error.localizedDescription
                            self.saveManifests()
                        }
                        self.refreshRunningTaskCount()
                    }
                }
            }
        DiggerManager.shared.startTask(for: request.url)
        saveManifests()
    }

    private func finalize(manifest: PackageManifest, preparedContentAt downloadedFile: URL) async throws {
        // Verify the main bundle identity and platform before signature injection.
        try StorePackageValidator.validate(at: downloadedFile, package: manifest.package)
        try? FileManager.default.createDirectory(
            at: manifest.targetLocation.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try? FileManager.default.removeItem(at: manifest.targetLocation)

        let tempFile = manifest.targetLocation
            .deletingLastPathComponent()
            .appendingPathComponent(".\(manifest.targetLocation.lastPathComponent).unsigned")
        try? FileManager.default.removeItem(at: tempFile)

        logger.info("preparing signature: \(manifest.id)")
        try FileManager.default.moveItem(at: downloadedFile, to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        logger.info("injecting signatures: \(manifest.id)")
        try await SignatureInjector.inject(
            sinfs: manifest.signatures,
            iTunesMetadata: manifest.iTunesMetadata,
            into: tempFile.path,
        )

        logger.info("moving finalized file: \(manifest.id)")
        try FileManager.default.moveItem(at: tempFile, to: manifest.targetLocation)
    }

    func delete(request: PackageManifest) {
        logger.info("deleting download request id: \(request.id)")
        // Cancel the underlying transfer + clear shared progress
        // first, so Home/detail rows stop showing it as running.
        DownloadCoordinator.shared.cancelDownload(manifest: request)
        DiggerManager.shared.cancelTask(for: request.url)
        registeredCallbacks.remove(request.id)
        request.delete()
        StoreCoreService.shared.purgeCoreDownloadStore()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            StoreCoreService.shared.purgeCoreDownloadStore()
        }
        manifests.removeAll(where: { $0.id == request.id })
        refreshRunningTaskCount()
    }

    func restart(request: PackageManifest) {
        logger.info("restarting download request id: \(request.id)")
        DiggerManager.shared.cancelTask(for: request.url)
        registeredCallbacks.remove(request.id)
        request.delete()
        request.state = .init()
        resume(request: request)
    }

    func removeAll() {
        manifests.forEach { DownloadCoordinator.shared.cancelDownload(manifest: $0) }
        manifests.forEach { $0.delete() }
        StoreCoreService.shared.purgeCoreDownloadStore()
        manifests.removeAll()
        registeredCallbacks.removeAll()
        refreshRunningTaskCount()
    }
}
