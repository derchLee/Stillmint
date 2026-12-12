import XCTest
import UIKit
@testable import ClearKeep

final class ArchiveWorkflowTests: XCTestCase {
    func testCalendarIncludesBothDaysAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        let query = try ArchiveDateQuery(start: start, end: start, calendar: calendar)
        XCTAssertEqual(query.endExclusive.timeIntervalSince(query.startInclusive), 23 * 3600)
        XCTAssertTrue(query.contains(start)); XCTAssertFalse(query.contains(query.endExclusive))
        XCTAssertThrowsError(try ArchiveDateQuery(start: query.endExclusive, end: start, calendar: calendar))
    }
    func testSelectionSurvivesValueNavigationWithoutReset() throws {
        let date = Date(); let query = try ArchiveDateQuery(start: date, end: date)
        let listing = ArchiveListing(query: query, candidates: [.init(id: "ordinary", createdAt: date, kind: .photo, estimatedBytes: 3), .init(id: "protected-live", createdAt: date, kind: .livePhoto, estimatedBytes: 9)], undatedCount: 2, accessScope: .limited, libraryRevision: "1")
        var session = ArchiveSelectionSession(listing: listing)
        XCTAssertEqual(session.selectedIDs.count, 2)
        session.selectedIDs.remove("ordinary")
        XCTAssertEqual(session.selectedCandidates.map(\.id), ["protected-live"])
        XCTAssertEqual(session.estimatedBytes, 9)
    }
    func testSafePathRejectsTraversalAndPreservesUnicode() throws {
        XCTAssertEqual(try ArchiveFileSafety.safeFilename("../家庭/😀.HEIC"), "___家庭_😀.HEIC")
    }
}

@MainActor final class ArchiveTransactionTests: XCTestCase {
    private func harness() throws -> (URL, ArchiveHistoryStore, TestArchiveSource, ArchiveSelectionSession) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-test-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let history = ArchiveHistoryStore(archivesDirectory: root.appendingPathComponent("Documents/Archives"), supportDirectory: root.appendingPathComponent("Support"))
        let source = TestArchiveSource()
        let query = try ArchiveDateQuery(start: Date(), end: Date())
        let listing = ArchiveListing(query: query, candidates: [.init(id: "private-photo-id", createdAt: Date(), kind: .livePhoto, estimatedBytes: 400), .init(id: "private-video-id", createdAt: Date(), kind: .video, estimatedBytes: 300)], undatedCount: 1, accessScope: .limited, libraryRevision: "test")
        return (root, history, source, ArchiveSelectionSession(listing: listing))
    }
    func testFreeFifthArchiveSerializesConcurrentRequestsAndSixthIsBlocked() async throws {
        let (root, history, source, session) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = InMemoryArchiveQuotaLedger(); for _ in 0..<4 { try ledger.commit(UUID()) }
        let allowance = ArchiveAllowance(ledger: ledger, history: history); allowance.refresh()
        let first = ArchiveCoordinator(source: source, history: history)
        source.holdNextStage = true
        let task = Task { try await first.generate(session, allowance: allowance, consumesFreeAllowance: true) { _ in } }
        for _ in 0..<200 { if source.stageContinuation != nil { break }; try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(source.stageContinuation)
        do { _ = try await ArchiveCoordinator(source: source, history: history).generate(session, allowance: allowance, consumesFreeAllowance: true) { _ in }; XCTFail("Concurrent ZIP must not start") }
        catch { XCTAssertEqual(error as? ArchiveFailure, .writeFailure) }
        source.stageContinuation?.resume(); source.stageContinuation = nil
        _ = try await task.value
        XCTAssertEqual(allowance.remaining, 0); XCTAssertEqual(try history.list().count, 1)
        do { _ = try await first.generate(session, allowance: allowance, consumesFreeAllowance: true) { _ in }; XCTFail("Sixth ZIP must not start") }
        catch { XCTAssertEqual(error as? ArchiveFailure, .purchaseRequired) }
        XCTAssertEqual(try ledger.read().consumedCount, 5)
    }
    func testActualHistoryAppendFailureRetainsPublishedZIPThenRecoversOneCharge() async throws {
        let (root, history, source, session) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = InMemoryArchiveQuotaLedger(); let allowance = ArchiveAllowance(ledger: ledger, history: history); allowance.refresh()
        let index = history.supportDirectory.appendingPathComponent("verified-v1.json")
        source.onFirstStage = { try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false) }
        let result = try await ArchiveCoordinator(source: source, history: history).generate(session, allowance: allowance, consumesFreeAllowance: true) { _ in }
        XCTAssertNotNil(try history.availableURL(for: result)); XCTAssertNil(allowance.remaining)
        XCTAssertEqual(try ledger.read().consumedCount, 0)
        try FileManager.default.removeItem(at: index)
        allowance.refresh(); XCTAssertEqual(allowance.remaining, 4)
        XCTAssertEqual(try history.list().map(\.id), [result.id])
        allowance.refresh(); XCTAssertEqual(try ledger.read().consumedCount, 1)
    }
    func testResourceFailureAndCancellationNeverConsumeFreeArchiveQuota() async throws {
        for mode in ["missing", "cancel"] {
            let (root, history, source, session) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
            let ledger = InMemoryArchiveQuotaLedger(); let allowance = ArchiveAllowance(ledger: ledger, history: history); allowance.refresh()
            source.mode = mode; let coordinator = ArchiveCoordinator(source: source, history: history)
            do { _ = try await coordinator.generate(session, allowance: allowance, consumesFreeAllowance: true) { if mode == "cancel", $0.stage == .verifying { coordinator.cancel() } }; XCTFail("Expected failure") } catch { }
            allowance.refresh(); XCTAssertEqual(allowance.remaining, 5); XCTAssertTrue(try history.list().isEmpty)
        }
    }
    func testByteExactMultiResourceSTOREWithManifestAndIndependentArtifact() async throws {
        let (root, history, source, session) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = ArchiveCoordinator(source: source, history: history)
        let result = try await coordinator.generate(session) { _ in }
        XCTAssertEqual(result.itemCount, 2); XCTAssertEqual(result.resourceCount, 4)
        XCTAssertEqual(source.staged, ["private-photo-id:0", "private-photo-id:1", "private-video-id:0", "private-video-id:1"])
        XCTAssertEqual(try history.list().count, 1)
        let url = try history.availableURL(for: result)
        XCTAssertGreaterThan(result.actualBytes, result.entries.reduce(0) { $0 + $1.bytes })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: history.supportDirectory.appendingPathComponent("Jobs").path).count, 0)
        // Durable synthetic-only evidence for an independent standard ZIP decoder.
        let evidence = URL(fileURLWithPath: "/tmp/stillmint-datezip-evidence")
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let copy = evidence.appendingPathComponent("synthetic-store.zip")
        try? FileManager.default.removeItem(at: copy); try FileManager.default.copyItem(at: url, to: copy)
        try ArchiveFileSafety.encoder().encode(result).write(to: evidence.appendingPathComponent("expected.json"))
    }
    func testResourceFailureAndCancellationNeverPublishOrTouchPreviousArchive() async throws {
        for mode in ["missing", "cancel", "verify-cancel", "expired", "changed", "disk"] {
            let (root, history, source, session) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
            try ArchiveFileSafety.directory(history.archivesDirectory)
            let previous = history.archivesDirectory.appendingPathComponent("older.zip"); try Data("previous".utf8).write(to: previous)
            source.mode = mode
            let coordinator = ArchiveCoordinator(source: source, history: history)
            do {
                _ = try await coordinator.generate(session) { progress in
                    if mode == "cancel", progress.stage == .writing { coordinator.cancel() }
                    if mode == "verify-cancel", progress.stage == .verifying { coordinator.cancel() }
                    if mode == "expired", progress.stage == .reading { coordinator.cancel(backgroundExpired: true) }
                }; XCTFail("Must fail atomically for \(mode)")
            } catch {
                XCTAssertTrue(error is ArchiveFailure)
            }
            XCTAssertEqual(try Data(contentsOf: previous), Data("previous".utf8))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: history.archivesDirectory.path), ["older.zip"])
            XCTAssertEqual(try history.list().count, 0)
            XCTAssertFalse(coordinator.isBusy)
        }
    }
    func testRemainingSelectionOnlyAndMovedFileUnavailable() async throws {
        let (root, history, source, initial) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
        var session = initial; session.selectedIDs.remove("private-photo-id")
        let result = try await ArchiveCoordinator(source: source, history: history).generate(session) { _ in }
        XCTAssertEqual(result.itemCount, 1); XCTAssertEqual(result.resourceCount, 2)
        XCTAssertEqual(source.staged, ["private-video-id:0", "private-video-id:1"])
        let url = try history.availableURL(for: result)
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("moved.zip"))
        XCTAssertThrowsError(try history.availableURL(for: result))
    }
    func testSymlinkArchiveFolderCannotEscapeOwnedDirectory() async throws {
        let (root, history, source, session) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        let outside = root.appendingPathComponent("outside"); try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: history.archivesDirectory, withDestinationURL: outside)
        do { _ = try await ArchiveCoordinator(source: source, history: history).generate(session) { _ in }; XCTFail("Symlink must fail") } catch { XCTAssertEqual(error as? ArchiveFailure, .invalidPath) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }
    func testPreexistingSymlinkRejectedBeforeHistoryInitialization() async throws {
        let (root, history, source, session) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        let outside = root.appendingPathComponent("outside"); try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: history.archivesDirectory, withDestinationURL: outside)
        let recreated = ArchiveHistoryStore(archivesDirectory: history.archivesDirectory, supportDirectory: history.supportDirectory)
        do { _ = try await ArchiveCoordinator(source: source, history: recreated).generate(session) { _ in }; XCTFail("Preexisting symlink must fail") }
        catch { XCTAssertEqual(error as? ArchiveFailure, .invalidPath) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }
    func testCrashRecoveryOnlyRemovesMarkedOwnedJobs() throws {
        let (root, history, source, _) = try harness(); defer { try? FileManager.default.removeItem(at: root) }
        let jobs = history.supportDirectory.appendingPathComponent("Jobs")
        try ArchiveFileSafety.directory(jobs)
        let owned = jobs.appendingPathComponent(UUID().uuidString)
        let other = jobs.appendingPathComponent(UUID().uuidString)
        try ArchiveFileSafety.directory(owned); try ArchiveFileSafety.directory(other)
        try Data("StillmintArchiveJob-v1".utf8).write(to: owned.appendingPathComponent("owned-v1"))
        try Data("incomplete".utf8).write(to: owned.appendingPathComponent("resource.stage"))
        try Data("leave me".utf8).write(to: other.appendingPathComponent("resource.stage"))
        _ = ArchiveCoordinator(source: source, history: history)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("resource.stage")), Data("leave me".utf8))
    }
}

@MainActor private final class TestArchiveSource: ArchiveSource {
    var mode = "normal"
    var staged: [String] = []
    var validates = 0
    var holdNextStage = false
    var stageContinuation: CheckedContinuation<Void, Never>?
    var onFirstStage: (() throws -> Void)?
    func list(_ query: ArchiveDateQuery) async throws -> ArchiveListing { fatalError("Test supplies explicit listing") }
    func plan(_ session: ArchiveSelectionSession) async throws -> ArchivePlan {
        let entries = session.selectedCandidates.enumerated().flatMap { offset, item in
            (0..<2).map { index in ArchiveResourcePlan(assetID: item.id, ordinal: offset + 1, resourceIndex: index, role: index == 0 ? 1 : 9, originalFilename: "家庭😀.\(index == 0 ? "HEIC" : "MOV")", uti: "public.data", entryPath: "2026-11-29/item-\(offset + 1)/\(index)-家庭😀.bin") }
        }
        return .init(session: session, resources: entries, fingerprints: [:])
    }
    func stage(_ resource: ArchiveResourcePlan, to url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> ArchiveStagedResource {
        if let hook = onFirstStage { onFirstStage = nil; try hook() }
        if holdNextStage { holdNextStage = false; await withCheckedContinuation { stageContinuation = $0 } }
        if mode == "missing", resource.resourceIndex == 1 { throw ArchiveFailure.resourceUnavailable(resource.ordinal) }
        if mode == "disk" { throw ArchiveFailure.insufficientSpace }
        let key = resource.assetID + ":\(resource.resourceIndex)"; staged.append(key)
        // Non-media arbitrary bytes catch accidental image/video decoding or re-encoding.
        let data = Data([0, 255, 13, 10]) + Data(key.utf8) + Data(repeating: UInt8(resource.resourceIndex), count: 300_001)
        try data.write(to: url); progress(Int64(data.count))
        return .init(bytes: Int64(data.count), sha256: ArchiveFileSafety.digest(data))
    }
    func validate(_ plan: ArchivePlan) async throws { validates += 1; if mode == "changed", !staged.isEmpty { throw ArchiveFailure.sourceChanged } }
    func thumbnail(id: String, size: CGSize) async -> UIImage? { nil }
    func requestAccess() async {}
    func manageAccess() {}
}
