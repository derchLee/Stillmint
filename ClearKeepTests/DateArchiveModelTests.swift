import XCTest
import UIKit
import Security
@testable import ClearKeep

@MainActor final class DateArchiveModelTests: XCTestCase {
    func testConfirmedQuerySelectsOnceAndDateEditsRequireExplicitRequery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-ui-state-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DeferredArchiveSource()
        let model = DateArchiveModel(source: source, history: .init(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History")))
        XCTAssertFalse(model.canGenerate); XCTAssertEqual(source.pending.count, 0)
        model.query(); try await wait { source.pending.count == 1 }
        source.complete(0, ids: ["photo", "protected-live"])
        try await wait { !model.isQuerying }
        XCTAssertEqual(model.selectedCount, 2)
        model.toggle("photo")
        XCTAssertEqual(model.session?.selectedCandidates.map(\.id), ["protected-live"])
        XCTAssertTrue(model.canGenerate)
        // The detail and parent consume this same model; navigation does not query.
        let selectedAfterBack = model.session?.selectedIDs
        XCTAssertEqual(selectedAfterBack, ["protected-live"])
        model.startDate = Calendar.current.date(byAdding: .day, value: -1, to: model.startDate)!
        XCTAssertTrue(model.isDirty); XCTAssertFalse(model.canGenerate)
        XCTAssertEqual(source.pending.count, 1, "A date edit must not automatically query Photos")
        model.toggle("photo")
        XCTAssertEqual(model.session?.selectedIDs, selectedAfterBack, "Dirty dates freeze the old selection")
        model.query(); try await wait { source.pending.count == 2 }
        source.complete(1, ids: ["photo", "new-range-video"])
        try await wait { !model.isQuerying }
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.session?.selectedIDs, ["photo", "new-range-video"])
        model.selectAll(false); XCTAssertFalse(model.canGenerate)
    }

    func testRepeatedSameRangeAndRevisionPreservesUnticks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-ui-repeat-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DeferredArchiveSource()
        let model = DateArchiveModel(source: source, history: .init(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History")))
        model.query(); try await wait { source.pending.count == 1 }
        source.complete(0, ids: ["kept", "unticked"])
        try await wait { !model.isQuerying }
        model.toggle("unticked")
        model.query(); try await wait { source.pending.count == 2 }
        source.complete(1, ids: ["kept", "unticked"])
        try await wait { !model.isQuerying }
        XCTAssertEqual(model.session?.selectedIDs, ["kept"])
        XCTAssertTrue(model.canGenerate)
    }

    func testLateOldQueryCannotReplaceNewRangeOrSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-ui-generation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DeferredArchiveSource()
        let model = DateArchiveModel(source: source, history: .init(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History")))
        model.query(); try await wait { source.pending.count == 1 }
        model.startDate = Calendar.current.date(byAdding: .day, value: -1, to: model.startDate)!
        model.query(); try await wait { source.pending.count == 2 }
        source.complete(1, ids: ["new-photo", "new-video"])
        try await wait { !model.isQuerying }
        model.toggle("new-video")
        source.complete(0, ids: ["stale-photo"])
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(model.session?.listing.candidates.map(\.id), ["new-photo", "new-video"])
        XCTAssertEqual(model.session?.selectedIDs, ["new-photo"])
    }

    func testUnavailableItemUsesStableVisibleOrdinalAndKeepsSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-ui-failure-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = DeferredArchiveSource()
        let model = DateArchiveModel(source: source, history: .init(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History")))
        model.query(); try await wait { source.pending.count == 1 }
        source.complete(0, ids: ["first", "second"])
        try await wait { !model.isQuerying }
        model.toggle("first"); model.generate()
        try await wait { !model.isBusy }
        XCTAssertEqual(model.unavailableItemOrdinal, 2)
        XCTAssertEqual(model.session?.selectedIDs, ["second"])
        XCTAssertTrue(model.isAffected(try XCTUnwrap(model.session?.listing.candidates.last)))
        XCTAssertFalse(model.isAffected(try XCTUnwrap(model.session?.listing.candidates.first)))
        XCTAssertTrue(model.history.isEmpty); XCTAssertNil(model.result)
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Timed out waiting for asynchronous archive state")
    }
}

@MainActor private final class DeferredArchiveSource: ArchiveSource {
    struct Pending { let query: ArchiveDateQuery; let continuation: CheckedContinuation<ArchiveListing, Error> }
    var pending: [Pending] = []
    func list(_ query: ArchiveDateQuery) async throws -> ArchiveListing { try await withCheckedThrowingContinuation { pending.append(.init(query: query, continuation: $0)) } }
    func complete(_ index: Int, ids: [String]) {
        let request = pending[index]
        request.continuation.resume(returning: .init(query: request.query, candidates: ids.map { .init(id: $0, createdAt: request.query.startInclusive, kind: .photo, estimatedBytes: 100) }, undatedCount: 0, accessScope: .limited, libraryRevision: "fixture"))
    }
    func plan(_ session: ArchiveSelectionSession) async throws -> ArchivePlan {
        .init(session: session, resources: session.selectedCandidates.map { item in .init(assetID: item.id, ordinal: (session.listing.candidates.firstIndex(where: { $0.id == item.id }) ?? 0) + 1, resourceIndex: 0, role: 1, originalFilename: "fixture.heic", uti: "public.heic", entryPath: "safe/fixture.heic") }, fingerprints: [:])
    }
    func stage(_ resource: ArchiveResourcePlan, to url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> ArchiveStagedResource { throw ArchiveFailure.resourceUnavailable(resource.ordinal) }
    func validate(_ plan: ArchivePlan) async throws {}
    func thumbnail(id: String, size: CGSize) async -> UIImage? { nil }
    func requestAccess() async {}
    func manageAccess() {}
}

@MainActor final class Dec05ArchiveAllowanceTests: XCTestCase {
    func testDatesAlwaysKeepEndOnOrAfterStartAndKeepExplicitQuery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = DateArchiveModel(source: DeferredArchiveSource(), history: .init(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History")))
        let later = Calendar.current.date(byAdding: .day, value: 5, to: model.endDate)!
        model.startDate = later
        XCTAssertEqual(Calendar.current.startOfDay(for: model.endDate), Calendar.current.startOfDay(for: later))
        XCTAssertTrue(model.validDates); XCTAssertFalse(model.isQuerying); XCTAssertNil(model.session)
        model.endDate = later.addingTimeInterval(-86400)
        XCTAssertEqual(Calendar.current.startOfDay(for: model.endDate), Calendar.current.startOfDay(for: later))
        XCTAssertFalse(model.canGenerate)
    }
    func testFiveSuccessfulArchivesReplayDoesNotDoubleChargeAndOldHistoryDoesNotCharge() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = ArchiveHistoryStore(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History"))
        let ledger = InMemoryArchiveQuotaLedger(); let allowance = ArchiveAllowance(ledger: ledger, history: history)
        let legacy = result(free: nil)
        try history.append(legacy); allowance.refresh()
        XCTAssertEqual(allowance.remaining, 5)
        for _ in 0..<5 { try allowance.requireAvailable(); try history.append(result(free: true)); allowance.refresh() }
        XCTAssertEqual(allowance.remaining, 0)
        XCTAssertThrowsError(try allowance.requireAvailable()) { XCTAssertEqual($0 as? ArchiveFailure, .purchaseRequired) }
        allowance.refresh(); XCTAssertEqual(try ledger.read().consumedCount, 5)
        // An explicit nil field is omitted in JSON and must decode as a legacy record.
        let data = try ArchiveFileSafety.encoder().encode(legacy)
        XCTAssertNil(try ArchiveFileSafety.decoder().decode(ArchiveResult.self, from: data).consumesFreeAllowance)
    }
    func testPublishedReceiptRecoversAfterHistoryAndQuotaFailuresWithoutLosingZIP() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = ArchiveHistoryStore(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History"))
        let ledger = FaultArchiveLedger(); let allowance = ArchiveAllowance(ledger: ledger, history: history)
        let bytes = Data("verified synthetic ZIP payload".utf8)
        var published = result(free: true)
        published = ArchiveResult(id: published.id, fileName: published.fileName, itemCount: 1, resourceCount: 1, actualBytes: Int64(bytes.count), createdAt: Date(), manifestDigest: "fixture", archiveSHA256: ArchiveFileSafety.digest(bytes), entries: [], consumesFreeAllowance: true)
        try ArchiveFileSafety.directory(history.archivesDirectory)
        try history.preparePublication(published)
        try bytes.write(to: history.archivesDirectory.appendingPathComponent(published.fileName))
        // Simulates process termination after rename, before history.append.
        ledger.fail = true; allowance.refresh()
        XCTAssertNil(allowance.remaining)
        XCTAssertEqual(try history.list().map(\.id), [published.id])
        XCTAssertNotNil(try history.availableURL(for: published))
        ledger.fail = false
        let restarted = ArchiveAllowance(ledger: ledger, history: history); restarted.refresh()
        XCTAssertEqual(restarted.remaining, 4); restarted.refresh()
        XCTAssertEqual(try ledger.read().consumedCount, 1)
        // Manual moving/removing a previously successful file cannot refund quota.
        try FileManager.default.removeItem(at: history.archivesDirectory.appendingPathComponent(published.fileName))
        restarted.refresh(); XCTAssertEqual(restarted.remaining, 4)
    }
    func testUnpublishedIntentDoesNotConsumeAndPaidArchiveDoesNotConsume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = ArchiveHistoryStore(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("History"))
        let ledger = InMemoryArchiveQuotaLedger(); let allowance = ArchiveAllowance(ledger: ledger, history: history)
        try history.preparePublication(result(free: true)); allowance.refresh()
        XCTAssertEqual(allowance.remaining, 5); XCTAssertTrue(try history.list().isEmpty)
        try history.append(result(free: false)); allowance.refresh()
        XCTAssertEqual(allowance.remaining, 5)
    }
    private func result(free: Bool?) -> ArchiveResult {
        ArchiveResult(id: UUID(), fileName: UUID().uuidString + ".zip", itemCount: 1, resourceCount: 1, actualBytes: 1, createdAt: Date(), manifestDigest: "fixture", archiveSHA256: "fixture", entries: [], consumesFreeAllowance: free)
    }
}
@MainActor private final class FaultArchiveLedger: ArchiveQuotaLedger {
    var fail = false
    var snapshot = ArchiveQuotaSnapshot()
    func read() throws -> ArchiveQuotaSnapshot { snapshot }
    func commit(_ id: UUID) throws {
        if fail { throw ArchiveFailure.quotaUnavailable }
        if snapshot.operationIDs.contains(id) { return }
        guard snapshot.consumedCount < 5 else { throw ArchiveFailure.purchaseRequired }
        snapshot.operationIDs.insert(id)
    }
}

@MainActor final class Dec05CompressionQuotaMigrationTests: XCTestCase {
    func testOldTenCommittedIDsDecodeUnchangedUnderNewTwentyLimit() throws {
        let oldIDs = Set((0..<10).map { _ in UUID() })
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "snapshot": ["consumedOperationIDs": oldIDs.map { $0.uuidString }]])
        XCTAssertEqual(try KeychainCompressionQuotaLedger.decodeSnapshot(data).consumedOperationIDs, oldIDs)
        let newIDs = Set((0..<20).map { _ in UUID() })
        let full = try JSONSerialization.data(withJSONObject: ["version": 1, "snapshot": ["consumedOperationIDs": newIDs.map { $0.uuidString }]])
        XCTAssertEqual(try KeychainCompressionQuotaLedger.decodeSnapshot(full).consumedCount, 20)
        let invalid = try JSONSerialization.data(withJSONObject: ["version": 1, "snapshot": ["consumedOperationIDs": (0..<21).map { _ in UUID().uuidString }]])
        XCTAssertThrowsError(try KeychainCompressionQuotaLedger.decodeSnapshot(invalid))
        XCTAssertThrowsError(try KeychainCompressionQuotaLedger.decodeSnapshot(Data("corrupt".utf8)))
    }
}
