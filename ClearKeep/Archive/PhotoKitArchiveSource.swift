import Foundation
import Photos
import CryptoKit
import UIKit

@MainActor final class PhotoKitArchiveSource: ArchiveSource {
    private let library: PhotoLibraryService
    private var resources: [String: PHAssetResource] = [:]
    private var plannedFingerprints: [String: String] = [:]
    private var plannedScope: ArchiveAccessScope = .denied
    init(library: PhotoLibraryService) { self.library = library }
    private var scope: ArchiveAccessScope {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) { case .authorized: .full; case .limited: .limited; default: .denied }
    }
    private func revision() throws -> String {
        let ids = try library.archiveAccessibleAssets().map(\.localIdentifier).sorted().joined(separator: "\n")
        return "\(scope.rawValue):\(library.changeToken):" + ArchiveFileSafety.digest(Data(ids.utf8))
    }
    func list(_ query: ArchiveDateQuery) async throws -> ArchiveListing {
        let assets = try library.archiveAccessibleAssets()
        let before = try revision()
        let candidates = assets.compactMap { asset -> ArchiveCandidate? in
            guard let date = asset.creationDate, query.contains(date) else { return nil }
            let video = asset.mediaType == .video
            let estimate: Int64 = video ? Int64(min(Double(Int64.max / 2), max(1, asset.duration) * 1_500_000)) : Int64(asset.pixelWidth) * Int64(asset.pixelHeight) / 3
            return .init(id: asset.localIdentifier, createdAt: date, kind: video ? .video : asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .photo, estimatedBytes: max(1, estimate))
        }.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
        guard before == (try revision()) else { throw ArchiveFailure.sourceChanged }
        return .init(query: query, candidates: candidates, undatedCount: assets.filter { $0.creationDate == nil }.count, accessScope: scope, libraryRevision: before)
    }
    private func fingerprint(_ asset: PHAsset) -> String {
        let inventory = PHAssetResource.assetResources(for: asset).map { "\($0.type.rawValue)|\($0.originalFilename)|\($0.uniformTypeIdentifier)" }.joined(separator: "\n")
        return ArchiveFileSafety.digest(Data("\(asset.localIdentifier)|\(String(describing: asset.creationDate))|\(String(describing: asset.modificationDate))|\(asset.mediaType.rawValue)|\(asset.pixelWidth)|\(asset.pixelHeight)|\(asset.duration)|\(inventory)".utf8))
    }
    func plan(_ session: ArchiveSelectionSession) async throws -> ArchivePlan {
        guard scope == session.listing.accessScope else { throw ArchiveFailure.permissionChanged }
        guard try revision() == session.listing.libraryRevision else { throw ArchiveFailure.sourceChanged }
        let selected = session.selectedCandidates
        let live = try library.archiveAssets(identifiers: session.selectedIDs)
        let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.localIdentifier, $0) })
        var output: [ArchiveResourcePlan] = [], fingerprints: [String: String] = [:]
        resources = [:]
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: session.listing.query.timeZoneID) ?? .gmt
        let dateFormatter = DateFormatter(); dateFormatter.calendar = calendar; dateFormatter.timeZone = calendar.timeZone; dateFormatter.locale = Locale(identifier: "en_US_POSIX"); dateFormatter.dateFormat = "yyyy-MM-dd"
        for candidate in selected {
            let offset = session.listing.candidates.firstIndex(where: { $0.id == candidate.id }) ?? 0
            guard let asset = byID[candidate.id], asset.creationDate == candidate.createdAt else { throw ArchiveFailure.sourceChanged }
            let originals = PHAssetResource.assetResources(for: asset)
            // A proxy-only inventory cannot establish original completeness. Unknown extra roles are retained.
            let rawRoles = Set(originals.map { $0.type.rawValue })
            guard !originals.isEmpty, rawRoles.contains(asset.mediaType == .video ? 2 : 1),
                  !asset.mediaSubtypes.contains(.photoLive) || rawRoles.contains(9) else { throw ArchiveFailure.resourceUnavailable(offset + 1) }
            fingerprints[candidate.id] = fingerprint(asset)
            for (index, resource) in originals.enumerated() {
                let name = try ArchiveFileSafety.safeFilename(resource.originalFilename)
                let path = "\(dateFormatter.string(from: candidate.createdAt))/item-\(String(format: "%06d", offset + 1))/\(String(format: "%02d", index + 1))-role\(resource.type.rawValue)-\(name)"
                guard ArchiveFileSafety.validEntry(path) else { throw ArchiveFailure.invalidPath }
                let key = candidate.id + "#\(index)"; resources[key] = resource
                output.append(.init(assetID: candidate.id, ordinal: offset + 1, resourceIndex: index, role: resource.type.rawValue, originalFilename: resource.originalFilename, uti: resource.uniformTypeIdentifier, entryPath: path))
            }
        }
        plannedFingerprints = fingerprints; plannedScope = scope
        let plan = ArchivePlan(session: session, resources: output, fingerprints: fingerprints)
        try await validate(plan); return plan
    }
    func validate(_ plan: ArchivePlan) async throws {
        try Task.checkCancellation()
        guard scope == plan.session.listing.accessScope, scope != .denied else { throw ArchiveFailure.permissionChanged }
        guard try revision() == plan.session.listing.libraryRevision else { throw ArchiveFailure.sourceChanged }
        for asset in try library.archiveAssets(identifiers: plan.session.selectedIDs) {
            guard plan.fingerprints[asset.localIdentifier] == fingerprint(asset) else { throw ArchiveFailure.sourceChanged }
        }
    }
    func stage(_ resource: ArchiveResourcePlan, to url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> ArchiveStagedResource {
        guard scope == plannedScope, scope != .denied else { throw ArchiveFailure.permissionChanged }
        guard let current = try library.archiveAssets(identifiers: [resource.assetID]).first, plannedFingerprints[resource.assetID] == fingerprint(current) else { throw ArchiveFailure.sourceChanged }
        guard let raw = resources[resource.assetID + "#\(resource.resourceIndex)"] else { throw ArchiveFailure.sourceChanged }
        let transfer = try ArchiveResourceTransfer(url: url, ordinal: resource.ordinal, progress: progress)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in transfer.start(raw, continuation: continuation) }
        } onCancel: { transfer.cancel() }
    }
    func thumbnail(id: String, size: CGSize) async -> UIImage? { await library.thumbnail(identifier: id, targetSize: size) }
    func requestAccess() async { _ = await library.requestAccess() }
    func manageAccess() { library.manageAccess() }
}

private final class ArchiveResourceTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private let manager = PHAssetResourceManager.default()
    private var request: PHAssetResourceDataRequestID?
    private var continuation: CheckedContinuation<ArchiveStagedResource, Error>?
    private var finished: Result<ArchiveStagedResource, Error>?
    private let handle: FileHandle
    private let url: URL
    private let ordinal: Int
    private let progress: @Sendable (Int64) -> Void
    private var bytes: Int64 = 0
    private var hash = SHA256()
    private var lastData = Date()
    private let started = Date()
    init(url: URL, ordinal: Int, progress: @escaping @Sendable (Int64) -> Void) throws {
        self.url = url; self.ordinal = ordinal; self.progress = progress
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw ArchiveFailure.writeFailure }
        handle = try FileHandle(forWritingTo: url)
    }
    func start(_ resource: PHAssetResource, continuation: CheckedContinuation<ArchiveStagedResource, Error>) {
        lock.lock()
        if let finished { lock.unlock(); continuation.resume(with: finished); return }
        self.continuation = continuation; lock.unlock()
        let options = PHAssetResourceRequestOptions(); options.isNetworkAccessAllowed = false
        let id = manager.requestData(for: resource, options: options) { [weak self] data in self?.receive(data) } completionHandler: { [weak self] error in self?.complete(error) }
        lock.lock(); request = id; let done = finished != nil; lock.unlock()
        if done { manager.cancelDataRequest(id) }
        watchdog()
    }
    private func receive(_ data: Data) {
        lock.lock()
        guard finished == nil else { lock.unlock(); return }
        do {
            if bytes / (8 * 1024 * 1024) != (bytes + Int64(data.count)) / (8 * 1024 * 1024) { try ArchiveFileSafety.checkSpace(at: url.deletingLastPathComponent()) }
            try handle.write(contentsOf: data); hash.update(data: data); bytes += Int64(data.count); lastData = Date()
            let count = bytes; lock.unlock(); progress(count)
        } catch { lock.unlock(); finish(.failure(error), cancelRequest: true) }
    }
    private func complete(_ error: Error?) {
        if let error {
            let ns = error as NSError
            let failure: Error = ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError || ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) ? ArchiveFailure.insufficientSpace : ArchiveFailure.resourceUnavailable(ordinal)
            finish(.failure(failure), cancelRequest: false)
        } else {
            lock.lock(); let count = bytes; let digest = hash.finalize().map { String(format: "%02x", $0) }.joined(); lock.unlock()
            finish(count > 0 ? .success(.init(bytes: count, sha256: digest)) : .failure(ArchiveFailure.resourceUnavailable(ordinal)), cancelRequest: false)
        }
    }
    func cancel() { finish(.failure(ArchiveFailure.cancelled), cancelRequest: true) }
    private func finish(_ result: Result<ArchiveStagedResource, Error>, cancelRequest: Bool) {
        lock.lock()
        guard finished == nil else { lock.unlock(); return }
        finished = result
        let continuation = continuation; self.continuation = nil
        let id = request
        var outcome = result
        do { try handle.synchronize(); try handle.close() } catch { outcome = .failure(error); finished = outcome }
        lock.unlock()
        if cancelRequest, let id { manager.cancelDataRequest(id) }
        continuation?.resume(with: outcome)
    }
    private func watchdog() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self else { return }
            lock.lock(); let done = finished != nil; let timedOut = Date().timeIntervalSince(lastData) > 60 || Date().timeIntervalSince(started) > 6 * 3600; lock.unlock()
            if !done { if timedOut { finish(.failure(ArchiveFailure.resourceUnavailable(ordinal)), cancelRequest: true) } else { watchdog() } }
        }
    }
}
