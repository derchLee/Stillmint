import Foundation
import UIKit

@MainActor final class ArchiveCoordinator {
    let source: any ArchiveSource
    let history: ArchiveHistoryStore
    private(set) var isBusy = false
    private static var processBusy = false
    private var cancellation: ArchiveCancellation?
    private var activeStage: Task<ArchiveStagedResource, Error>?
    init(source: any ArchiveSource, history: ArchiveHistoryStore = ArchiveHistoryStore()) { self.source = source; self.history = history
        if !Self.processBusy { try? history.recoverAbandonedJobs() }
    }
    func cancel(backgroundExpired: Bool = false) { cancellation?.cancel(expired: backgroundExpired); activeStage?.cancel() }
    func generate(_ session: ArchiveSelectionSession, allowance: ArchiveAllowance? = nil, consumesFreeAllowance: Bool = false, progress: @escaping @MainActor (ArchiveProgress) -> Void) async throws -> ArchiveResult {
        guard !isBusy, !Self.processBusy else { throw ArchiveFailure.writeFailure }
        guard !session.selectedCandidates.isEmpty, session.selectedIDs.count == session.selectedCandidates.count else { throw ArchiveFailure.noSelection }
        isBusy = true; Self.processBusy = true
        let token = ArchiveCancellation(); cancellation = token
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "Original ZIP") { [weak self] in
            Task { @MainActor in self?.cancel(backgroundExpired: true) }
        }
        defer {
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            isBusy = false; Self.processBusy = false; cancellation = nil
        }
        return try await withTaskCancellationHandler {
            do {
                if consumesFreeAllowance { guard let allowance else { throw ArchiveFailure.quotaUnavailable }; try allowance.requireAvailable() }
                let result = try await run(session, consumesFreeAllowance: consumesFreeAllowance, token: token, progress: progress)
                allowance?.settle(result)
                return result
            }
            catch {
                if let failure = error as? ArchiveFailure { throw failure }
                if error is CancellationError { throw ArchiveFailure.cancelled }
                let ns = error as NSError
                if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) || ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { throw ArchiveFailure.insufficientSpace }
                throw ArchiveFailure.writeFailure
            }
        } onCancel: { token.cancel() }
    }
    private func run(_ session: ArchiveSelectionSession, consumesFreeAllowance: Bool, token: ArchiveCancellation, progress: @escaping @MainActor (ArchiveProgress) -> Void) async throws -> ArchiveResult {
        try token.check()
        try history.recoverPublication()
        progress(.init(stage: .preparing, completedResources: 0, totalResources: 0, completedBytes: 0))
        let plan = try await source.plan(session)
        guard !plan.resources.isEmpty else { throw ArchiveFailure.noSelection }
        try token.check()
        try history.recoverAbandonedJobs()
        try ArchiveFileSafety.directory(history.archivesDirectory)
        try ArchiveFileSafety.directory(history.supportDirectory)
        let jobs = history.supportDirectory.appendingPathComponent("Jobs", isDirectory: true)
        try ArchiveFileSafety.directory(jobs)
        let job = jobs.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try ArchiveFileSafety.directory(job)
        defer { try? FileManager.default.removeItem(at: job) }
        try Data("StillmintArchiveJob-v1".utf8).write(to: job.appendingPathComponent("owned-v1"), options: .withoutOverwriting)
        let zip = job.appendingPathComponent("archive.zip")
        let writer = try await Task.detached { try StoredZIPWriter(url: zip, cancellation: token) }.value
        var entries: [ArchiveManifestEntry] = []
        let candidates = session.selectedCandidates
        let total = plan.resources.count
        try await source.validate(plan)
        for (index, resource) in plan.resources.enumerated() {
            try token.check()
            try ArchiveFileSafety.checkSpace(at: job)
            let stage = job.appendingPathComponent("resource.stage")
            progress(.init(stage: .reading, completedResources: index, totalResources: total, completedBytes: 0))
            let reading = Task { try await source.stage(resource, to: stage) { bytes in
                Task { @MainActor in progress(.init(stage: .reading, completedResources: index, totalResources: total, completedBytes: bytes)) }
            } }
            activeStage = reading
            let staged: ArchiveStagedResource
            do { staged = try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() } }
            catch { activeStage = nil; try token.check(); throw error }
            activeStage = nil
            guard staged.bytes > 0 else { throw ArchiveFailure.resourceUnavailable(resource.ordinal) }
            try token.check()
            try ArchiveFileSafety.checkSpace(at: job, additional: staged.bytes)
            progress(.init(stage: .writing, completedResources: index, totalResources: total, completedBytes: staged.bytes))
            try await Task.detached {
                try writer.addStoredFile(path: resource.entryPath, source: stage, size: staged.bytes)
                try writer.verifyEntry(path: resource.entryPath, bytes: staged.bytes, sha256: staged.sha256)
            }.value
            try FileManager.default.removeItem(at: stage)
            guard let candidate = candidates.first(where: { $0.id == resource.assetID }) else { throw ArchiveFailure.sourceChanged }
            entries.append(.init(item: resource.ordinal, role: resource.role, originalFilename: resource.originalFilename, uti: resource.uti, entryPath: resource.entryPath, bytes: staged.bytes, sha256: staged.sha256, createdAt: candidate.createdAt, pairingGroup: "item-\(resource.ordinal)"))
        }
        try token.check(); try await source.validate(plan)
        let manifest = ArchiveManifest(policyVersion: 1, query: session.listing.query, entries: entries)
        let data = try ArchiveFileSafety.encoder().encode(manifest)
        let manifestURL = job.appendingPathComponent("manifest.stage")
        try data.write(to: manifestURL, options: .withoutOverwriting)
        progress(.init(stage: .verifying, completedResources: total, totalResources: total, completedBytes: entries.reduce(0) { $0.addingClamped($1.bytes) }))
        try await Task.detached {
            try writer.addStoredFile(path: "manifest.json", source: manifestURL, size: Int64(data.count))
            try writer.verify(entries, manifestData: data)
        }.value
        try token.check(); try await source.validate(plan)
        let now = Date()
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = TimeZone(identifier: session.listing.query.timeZoneID); format.dateFormat = "yyyyMMdd"
        let range = format.string(from: session.listing.query.startInclusive) + "-" + format.string(from: session.listing.query.endExclusive.addingTimeInterval(-1))
        format.dateFormat = "yyyyMMdd_HHmmss"
        let stem = "Stillmint_\(range)_\(format.string(from: now))"
        var filename = stem + ".zip", suffix = 2
        while FileManager.default.fileExists(atPath: history.archivesDirectory.appendingPathComponent(filename).path) { filename = stem + "_\(suffix).zip"; suffix += 1 }
        let destination = history.archivesDirectory.appendingPathComponent(filename)
        try ArchiveFileSafety.directory(history.archivesDirectory)
        try token.check()
        let size = (try FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw ArchiveFailure.verificationFailed }
        let archiveDigest = try await Task.detached { try ArchiveFileSafety.fileDigest(zip, checkCancellation: { try token.check() }) }.value
        try token.check()
        let result = ArchiveResult(id: UUID(), fileName: filename, itemCount: candidates.count, resourceCount: entries.count, actualBytes: size, createdAt: now, manifestDigest: ArchiveFileSafety.digest(data), archiveSHA256: archiveDigest, entries: entries, consumesFreeAllowance: consumesFreeAllowance)
        // Same-volume rename publishes a fully verified file; failure never overwrites an older archive.
        try history.preparePublication(result)
        do { try FileManager.default.moveItem(at: zip, to: destination) }
        catch { try? history.finishPublication(); throw error }
        do { try history.append(result); try history.finishPublication() }
        catch { /* Fully verified ZIP and receipt remain visible and recoverable. */ }
        return result
    }
}
