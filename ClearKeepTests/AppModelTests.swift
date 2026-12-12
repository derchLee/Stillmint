import AVFoundation
import Combine
import Photos
import UIKit
import XCTest
@testable import ClearKeep

@MainActor final class AppModelTests: XCTestCase {
    func testMinimalRemainingAllowanceReadHasNoPublicationAndMatchesGateCountRules() {
        for used in [0, 99, 100, -1, 101] {
            let ledger = FakeQuotaLedger()
            ledger.quota = FreeQuota(items: used, bytes: -1)
            let store = StoreService(ledger: ledger, liveEntitlements: false)
            var published = 0
            let token = store.objectWillChange.sink { published += 1 }
            let before = ledger.quota
            for _ in 0..<3 {
                XCTAssertEqual(store.remainingFreeDeletionItems, (0...100).contains(used) ? 100 - used : nil)
            }
            XCTAssertEqual(published, 0)
            XCTAssertEqual(ledger.quota, before)
            token.cancel()
        }
        let unreadable = StoreService(ledger: FakeQuotaLedger(readError: .corrupt), liveEntitlements: false)
        XCTAssertNil(unreadable.remainingFreeDeletionItems)
    }

    func testMinimalAllowancePreviewUsesCurrentSafePlanAndDoesNotSelectOrDebit() async {
        let item = FakePhotoLibrary.makeItem(id: "minimal-allowance", category: .screenshots)
        let library = FakePhotoLibrary(items: [item])
        let ledger = FakeQuotaLedger()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: StoreService(ledger: ledger, liveEntitlements: false), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: item.id)
        var published = 0
        let token = model.objectWillChange.sink { published += 1 }
        let preview = model.deletionAllowancePreview
        XCTAssertEqual(preview?.ordinaryItemCount, 1)
        XCTAssertEqual(preview?.potentialOriginalCleanupCount, 0)
        XCTAssertEqual(model.selectedIdentifiers, [item.id])
        XCTAssertTrue(library.deleteRequests.isEmpty)
        XCTAssertEqual(ledger.quota.items, 0)
        XCTAssertEqual(published, 0)
        token.cancel()
        model.prepareDeepScan()
        XCTAssertNil(model.deletionAllowancePreview, "Unconfirmed scan activity cannot present a safe execution plan")
    }

    func testDeepScanRequiresExplicitStartAndResumeAfterBackground() async {
        let library = FakePhotoLibrary(items: [])
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        await waitUntilAsync { !model.isScanning }
        XCTAssertEqual(library.deepScanCalls, 0)
        model.prepareDeepScan()
        XCTAssertTrue(model.isDeepScanActivityInProgress)
        XCTAssertEqual(library.deepScanCalls, 0)
        model.startDeepScan()
        await waitUntilAsync { library.deepScanCalls == 1 }
        model.suspendPhotoRefresh(inBackground: true)
        await waitUntilAsync { !model.isDeepScanActivityInProgress }
        XCTAssertEqual(model.deepScanProgress?.phase, .paused)
        model.refreshPhotoLibrary()
        await waitUntilAsync { !model.isScanning }
        XCTAssertEqual(library.deepScanCalls, 1)
        model.resumeDeepScan()
        await waitUntilAsync { library.deepScanCalls == 2 }
        model.cancelDeepScan()
        await waitUntilAsync { !model.isDeepScanActivityInProgress }
        XCTAssertNil(model.deepScanProgress)
    }

    func testDeepScanScopeLossClearsProgressAndDoesNotReprompt() async {
        let library = FakePhotoLibrary(items: [])
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        await waitUntilAsync { !model.isScanning }
        model.prepareDeepScan()
        model.startDeepScan()
        await waitUntilAsync { library.deepScanCalls == 1 }
        library.access = .denied
        model.refreshPhotoLibrary()
        await waitUntilAsync { !model.isDeepScanActivityInProgress }
        XCTAssertNil(model.deepScanProgress)
        XCTAssertTrue(model.libraryItems.isEmpty)
        XCTAssertTrue(library.deleteRequests.isEmpty)
        XCTAssertEqual(library.requestAccessCalls, 0)
    }

    func testCancelledDeepScanDoesNotOfferResumeAfterRelaunch() async {
        let library = FakePhotoLibrary(items: [])
        library.deepScanProgress = .init(phase: .running, checked: 2, pending: 1, unreadable: 0, technical: 0, totalKnown: true)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        await waitUntilAsync { !model.isScanning }
        XCTAssertEqual(model.deepScanProgress?.phase, .paused)
        XCTAssertEqual(library.deepScanCalls, 0, "Restoring a checkpoint never starts deep scan")
        model.cancelDeepScan()
        XCTAssertEqual(library.deepCancelCheckpointCalls, 1)
        let reopened = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        reopened.refreshPhotoLibrary()
        await waitUntilAsync { !reopened.isScanning }
        XCTAssertNil(reopened.deepScanProgress)
        XCTAssertEqual(library.deepScanCalls, 0)
    }

    func testDeepScanBlocksDeletionButKeepsSelectedItemsForReview() async {
        let item = FakePhotoLibrary.makeItem(id: "p0-deep-selection", category: .screenshots)
        let library = FakePhotoLibrary(items: [item])
        let rules = FileProtectionRulesStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("rules.json"))
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore(), rulesStore: rules)
        model.refreshPhotoLibrary()
        await waitUntilAsync { !model.isScanning }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: item.id)
        XCTAssertTrue(model.selectedIdentifiers.contains(item.id))
        model.prepareDeepScan()
        model.startDeepScan()
        await waitUntilAsync { library.deepScanCalls == 1 }
        XCTAssertEqual(model.deletionGate, .unavailable)
        await model.deleteSelected()
        XCTAssertTrue(library.deleteRequests.isEmpty)
        XCTAssertTrue(model.selectedIdentifiers.contains(item.id))
        model.cancelDeepScan()
        await waitUntilAsync { !model.isDeepScanActivityInProgress }
    }

    func testProductionModelHasNoMockFallback() {
        let library = FakePhotoLibrary(items: [], access: .notDetermined)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        XCTAssertTrue(model.libraryItems.isEmpty)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertEqual(library.requestAccessCalls, 0, "Fresh model initialization must not request Photos access")
    }

    func testExplicitPhotoAccessActionRequestsExactlyOnce() async {
        let library = FakePhotoLibrary(items: [], access: .notDetermined)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        XCTAssertEqual(library.requestAccessCalls, 0)
        await model.requestPhotoAccess()
        XCTAssertEqual(library.requestAccessCalls, 1)
    }

    func testReturningAuthorizationRestoresResultsBeforeIncrementalScanWithoutPrompt() async {
        let old = FakePhotoLibrary.makeItem(id: "old-screenshot", category: .screenshots)
        let added = FakePhotoLibrary.makeItem(id: "new-video", category: .largeVideos)
        let library = FakePhotoLibrary(items: [old, added], access: .limited)
        library.savedItems = [old]
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        XCTAssertTrue(model.finishedOnboarding)
        XCTAssertTrue(model.hasCompletedScan)
        XCTAssertEqual(model.libraryItems.map(\.id), [old.id])
        XCTAssertEqual(library.requestAccessCalls, 0)
        model.refreshPhotoLibrary()
        await waitUntilAsync { model.scanState == .complete }
        XCTAssertEqual(library.scanCalls, 1)
        XCTAssertEqual(Set(model.libraryItems.map(\.id)), [old.id, added.id])
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
    }

    private func preparedCandidateModel(behavior: FakePhotoLibrary.DeleteBehavior = .succeed) async -> (AppModel, FakePhotoLibrary, FakeQuotaLedger, MemoryDeletionJournalStore) {
        func grouped(_ id: String, _ group: String) -> ClearKeep.LibraryItem {
            .init(id: id, category: .similar, createdAt: Date(timeIntervalSince1970: 100), pixelWidth: 100, pixelHeight: 100, duration: 0, estimatedBytes: 10, isFavorite: false, isEdited: false, isVideo: false, duplicateGroup: group)
        }
        let items = [grouped("a0", "group-a"), grouped("a1", "group-a"), grouped("a2", "group-a"), grouped("b0", "group-b"), grouped("b1", "group-b"), FakePhotoLibrary.makeItem(id: "video", category: .largeVideos)]
        let library = FakePhotoLibrary(items: items, deleteBehavior: behavior), ledger = FakeQuotaLedger(), journal = MemoryDeletionJournalStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(deletionJournalStore: journal, photoLibrary: library, store: StoreService(ledger: ledger, liveEntitlements: false), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore(), rulesStore: FileProtectionRulesStore(url: root.appendingPathComponent("rules")), activityStore: FileActivityStore(url: root.appendingPathComponent("activity")), albumSnapshotProvider: { .init(fullAccess: true) })
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .similar)
        for id in ["a1", "a2", "b1"] { model.toggle(identifier: id) }
        model.beginReview(category: .largeVideos); model.toggle(identifier: "video")
        return (model, library, ledger, journal)
    }

    func testChoiceIdentityChangeBeforePreparingConfirmationRequiresReview() async {
        let (model, library, ledger, _) = await preparedCandidateModel()
        library.validationIdentities["a1"] = "edited-before-confirmation"
        XCTAssertFalse(model.prepareDeletion(scope: .subset(["a1"])), "A new baseline at prepare cannot authorize a different asset version")
        XCTAssertTrue(library.deleteRequests.isEmpty)
        XCTAssertEqual(ledger.quota.items, 0)
    }

    func testResumeComparesPersistedChoiceIdentityAndDoesNotActivateOnLoad() async {
        let items = ["a", "b"].map { FakePhotoLibrary.makeItem(id: $0, category: .screenshots) }
        let library = FakePhotoLibrary(items: items), checkpoint = InMemoryReviewCheckpointStore()
        let first = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        first.startScan(); await waitUntilAsync { first.scanState == .complete }
        first.beginReview(category: .screenshots); first.toggle(identifier: "a"); first.toggle(identifier: "b")
        library.validationIdentities["a"] = "edited-while-closed"
        let restored = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        restored.startScan(); await waitUntilAsync { restored.scanState == .complete }
        XCTAssertTrue(restored.selectedIdentifiers.isEmpty)
        restored.resumeReview()
        XCTAssertEqual(restored.selectedIdentifiers, ["b"])
        XCTAssertNotNil(restored.reviewLifecycleMessage)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testRescanRegroupingPreservesAssetKeepDecisionButInvalidatesDeletionAndRemovesMissingAssets() async throws {
        func item(_ id: String, group: String, keeper: Bool = false) -> ClearKeep.LibraryItem {
            FakePhotoLibrary.makeItem(id: id, category: .similar).regrouped(category: .similar, group: group, keeper: keeper)
        }
        let library = FakePhotoLibrary(items: [item("anchor", group: "old", keeper: true), item("keep", group: "old"), item("delete", group: "old"), item("missing", group: "old")])
        let checkpoint = InMemoryReviewCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary(); await waitUntilAsync { !model.isScanning }
        model.beginReview(category: .similar)
        model.setDecision(.keepForNow, for: "keep")
        model.setDecision(.keepForNow, for: "missing")
        model.toggle(identifier: "delete")
        XCTAssertEqual(model.selectedIdentifiers, ["delete"])

        library.items = [item("new-anchor", group: "new", keeper: true), item("keep", group: "new"), item("delete", group: "new")]
        library.existing = Set(library.items.map(\.id))
        model.startScan(); await waitUntilAsync { !model.isScanning }

        XCTAssertEqual(model.reviewSession?.decisions["keep"], .keepForNow)
        XCTAssertEqual(model.reviewSession?.candidates.first { $0.id == "keep" }?.groupID, "new")
        XCTAssertEqual(model.reviewSession?.decisions["delete"], .undecided)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertNil(model.reviewSession?.decisions["missing"])
        XCTAssertFalse(model.reviewSession?.candidates.contains { $0.id == "missing" } ?? true)
        let saved = try XCTUnwrap(checkpoint.load())
        XCTAssertEqual(saved.resolvedWorkspace.active?.decisions["keep"], .keepForNow)
        model.beginReview(category: .similar)
        XCTAssertEqual(model.reviewSession?.decisions["keep"], .keepForNow, "Opening the regrouped route must not lose the retained asset decision")
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testRescanSameGroupMembershipChangeKeepsNonDestructiveChoiceAndClearsStaleDelete() async {
        let items = ["anchor", "keep", "delete"].map {
            FakePhotoLibrary.makeItem(id: $0, category: .similar).regrouped(category: .similar, group: "same", keeper: $0 == "anchor")
        }
        let library = FakePhotoLibrary(items: items)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary(); await waitUntilAsync { !model.isScanning }
        model.beginReview(category: .similar)
        model.setDecision(.keepForNow, for: "keep")
        model.toggle(identifier: "delete")
        XCTAssertEqual(model.selectedIdentifiers, ["delete"])
        library.items.append(FakePhotoLibrary.makeItem(id: "new-member", category: .similar).regrouped(category: .similar, group: "same", keeper: false))
        library.existing.insert("new-member")
        model.startScan(); await waitUntilAsync { !model.isScanning }
        XCTAssertEqual(model.reviewSession?.decisions["keep"], .keepForNow)
        XCTAssertEqual(model.reviewSession?.decisions["delete"], .undecided)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testConfirmedSubsetAndPartialThenForegroundRefreshPreserveOtherDrafts() async {
        for partial in [false, true] {
            let (model, library, _, _) = await preparedCandidateModel(behavior: partial ? .partial : .succeed)
            let subset: Set<String> = partial ? ["a1", "a2"] : ["b1"]
            XCTAssertTrue(model.prepareDeletion(scope: .subset(subset)))
            await model.deleteSelected()
            let expected: Set<String> = partial ? ["a2", "b1", "video"] : ["a1", "a2", "video"]
            XCTAssertEqual(model.selectedIdentifiers, expected)
            library.items.removeAll { !library.existing.contains($0.id) || !partial && $0.id == "b0" }
            model.refreshPhotoLibrary()
            await waitUntilAsync { model.scanState == .complete }
            XCTAssertEqual(model.selectedIdentifiers, expected, "The refresh after Photos callbacks must not wipe unrelated reviewed choices")
            XCTAssertTrue(model.prepareDeletion(scope: .allPending))
            XCTAssertEqual(model.preparedDeletion?.identifiers, expected)
        }
    }

    func testLegacyNilChoiceIdentityIsNotRestoredAsDeletionIntent() async throws {
        let item = FakePhotoLibrary.makeItem(id: "legacy", category: .screenshots)
        var session = ReviewSession(category: .screenshots, candidates: [.init(id: item.id, groupID: nil, estimatedBytes: 10)])
        session.decisions[item.id] = .delete
        let checkpoint = InMemoryReviewCheckpointStore(); try checkpoint.save(.init(scopeFingerprint: "full", session: session))
        let library = FakePhotoLibrary(items: [item])
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.resumeReview()
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertNotNil(model.reviewLifecycleMessage)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testReopeningCategoryCannotRebaseOldDeleteIntentOntoEditedAssetIdentity() async {
        for sharedRoute in [false, true] {
            let item = FakePhotoLibrary.makeItem(id: "edited", category: .screenshots)
            let library = FakePhotoLibrary(items: [item])
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
            model.startScan(); await waitUntilAsync { model.scanState == .complete }
            model.beginReview(category: .screenshots); model.toggle(identifier: item.id)
            if sharedRoute { model.beginReview(category: .recommended) }
            library.validationIdentities[item.id] = "edited-v2"
            model.beginReview(category: .screenshots)
            if sharedRoute { model.beginReview(category: .recommended) }
            XCTAssertTrue(model.selectedIdentifiers.isEmpty, "Refreshing category metadata cannot authorize the old deletion decision")
            XCTAssertNotNil(model.reviewLifecycleMessage)
            XCTAssertFalse(model.prepareDeletion(scope: .allPending))
            XCTAssertTrue(library.deleteRequests.isEmpty)
        }
    }

    func testReturningToConfirmationRestoresOriginalPlanAndCannotReprepareChangedPendingScope() async throws {
        let (model, library, _, _) = await preparedCandidateModel()
        XCTAssertTrue(model.prepareDeletion(scope: .allPending))
        let original = try XCTUnwrap(model.preparedDeletion)
        model.clearPreparedDeletion()
        XCTAssertTrue(model.restorePreparedDeletion(original), "Unchanged Tab return may restore the identical plan")
        model.clearPreparedDeletion()
        model.beginReview(category: .similar); model.keep(identifier: "a2")
        XCTAssertEqual(model.selectedIdentifiers.count, 3)
        XCTAssertFalse(model.restorePreparedDeletion(original), "Changed draft must require a fresh explicit confirmation")
        XCTAssertEqual(model.preparedDeletion?.identifiers, original.identifiers, "The old confirmation cannot silently acquire a new operation")
        await model.deleteSelected()
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testFrozenUnifiedAndSingleScopeUseSameIDsForSummaryQuotaJournalAndPhotos() async {
        for single in [false, true] {
            let (model, library, ledger, journal) = await preparedCandidateModel()
            XCTAssertEqual(model.selectedIdentifiers, ["a1", "a2", "b1", "video"])
            let expected: Set<String> = single ? ["a1"] : ["a1", "a2", "b1", "video"]
            XCTAssertTrue(model.prepareDeletion(scope: single ? .subset(expected) : .allPending))
            XCTAssertEqual(model.preparedDeletion?.identifiers, expected)
            XCTAssertEqual(model.preparedDeletion?.estimatedBytes, Int64(expected.count * 10))
            XCTAssertEqual(model.deletionAllowancePreview?.ordinaryItemCount, expected.count)
            XCTAssertTrue(library.deleteRequests.isEmpty, "Opening a confirmation is not deletion")
            await model.deleteSelected()
            XCTAssertEqual(library.deleteRequests, [expected])
            XCTAssertEqual(journal.entries.first?.requested, expected)
            XCTAssertEqual(journal.entries.first?.confirmedDeleted, expected)
            XCTAssertEqual(ledger.quota.items, expected.count)
            XCTAssertEqual(model.selectedIdentifiers, single ? ["a2", "b1", "video"] : [])
        }
    }

    func testScopedCancelFailureAndPartialKeepEveryOtherPendingDraft() async {
        for behavior in [FakePhotoLibrary.DeleteBehavior.cancel, .fail, .partial] {
            let (model, library, ledger, journal) = await preparedCandidateModel(behavior: behavior)
            XCTAssertTrue(model.prepareDeletion(scope: .subset(["a1", "a2"])))
            await model.deleteSelected()
            XCTAssertEqual(library.deleteRequests, [["a1", "a2"]])
            if behavior == .partial {
                XCTAssertEqual(model.selectedIdentifiers, ["a2", "b1", "video"])
                XCTAssertEqual(ledger.quota.items, 1)
                XCTAssertEqual(journal.entries.first?.confirmedDeleted, ["a1"])
            } else {
                XCTAssertEqual(model.selectedIdentifiers, ["a1", "a2", "b1", "video"])
                XCTAssertEqual(ledger.quota.items, 0)
            }
        }
    }

    func testFrozenScopeRejectsFreshIdentityRevisionKeeperAndPermissionChanges() async {
        for change in ["identity", "revision", "keeper", "permission", "draft"] {
            let (model, library, ledger, _) = await preparedCandidateModel()
            XCTAssertTrue(model.prepareDeletion(scope: .subset(["a1"])))
            switch change {
            case "identity": library.validationIdentities["a1"] = "changed"
            case "revision": library.validationRevision += 1
            case "permission": library.access = .limited
            case "keeper": model.beginReview(category: .similar); model.chooseKeeper("a1", groupID: "group-a")
            default: model.beginReview(category: .similar); model.keep(identifier: "a2")
            }
            await model.deleteSelected()
            XCTAssertTrue(library.deleteRequests.isEmpty, change)
            XCTAssertEqual(ledger.quota.items, 0, change)
        }
    }

    func testFrozenScopeRejectsJournalFailureAndChangesDuringAsyncAllowanceGate() async {
        let (model, library, ledger, journal) = await preparedCandidateModel()
        XCTAssertTrue(model.prepareDeletion(scope: .subset(["a1"])))
        journal.failAllWrites = true
        await model.deleteSelected()
        XCTAssertTrue(library.deleteRequests.isEmpty)
        XCTAssertEqual(model.selectedIdentifiers, ["a1", "a2", "b1", "video"])
        XCTAssertEqual(ledger.quota.items, 0)
        let (other, changedLibrary, changedLedger, _) = await preparedCandidateModel()
        XCTAssertTrue(other.prepareDeletion(scope: .allPending))
        changedLedger.onRead = { changedLibrary.validationRevision += 1 }
        await other.deleteSelected()
        XCTAssertTrue(changedLibrary.deleteRequests.isEmpty)
        XCTAssertEqual(changedLedger.quota.items, 0)
    }

    func testPendingChoicesAccumulateAcrossCategoriesAndReturningDoesNotClearThem() async {
        let a = FakePhotoLibrary.makeItem(id: "a", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "b", category: .largeVideos)
        let library = FakePhotoLibrary(items: [a,b])
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: a.id)
        model.beginReview(category: .largeVideos); model.toggle(identifier: b.id)
        XCTAssertEqual(model.selectedIdentifiers, [a.id,b.id])
        model.beginReview(category: .screenshots)
        XCTAssertEqual(model.reviewSession?.decisions[a.id], .delete)
        XCTAssertEqual(model.selectedIdentifiers, [a.id,b.id])
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testUnifiedPendingDeletionPlanIncludesSelectionsOutsideTheVisibleBatch() async {
        let items = (0..<25).map { FakePhotoLibrary.makeItem(id: "batch-\($0)", category: .screenshots) }
        let library = FakePhotoLibrary(items: items)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: items[0].id); model.toggle(identifier: items[24].id)
        XCTAssertEqual(model.deletionPlanIdentifiers, [items[0].id,items[24].id])
    }

    func testRescanRestoresUnknownTimestampThenUpdatesOnEverySuccessButNotFailureOrCancel() async {
        let item = FakePhotoLibrary.makeItem(id: "saved", category: .screenshots)
        let library = FakePhotoLibrary(items: [item])
        library.savedItems = [item]
        library.nextSuccessfulScanAt = Date(timeIntervalSince1970: 100)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        XCTAssertTrue(model.hasCompletedScan)
        XCTAssertNil(model.lastSuccessfulScanAt, "A legacy cache cannot fabricate a successful scan date")
        XCTAssertTrue(model.scanResultsNeedUpdate)
        await waitUntilAsync { model.scanState == .complete }
        XCTAssertEqual(model.lastSuccessfulScanAt, Date(timeIntervalSince1970: 100))
        XCTAssertFalse(model.scanResultsNeedUpdate)
        library.nextSuccessfulScanAt = Date(timeIntervalSince1970: 200)
        model.startScan()
        await waitUntilAsync { model.scanState == .complete }
        XCTAssertEqual(library.scanCalls, 2)
        XCTAssertEqual(model.lastSuccessfulScanAt, Date(timeIntervalSince1970: 200), "An unchanged result still completes a fresh check")
        library.scanError = NSError(domain: "FixtureSaveFailed", code: 1)
        model.startScan()
        await waitUntilAsync { model.scanState == .failed }
        XCTAssertEqual(model.lastSuccessfulScanAt, Date(timeIntervalSince1970: 200))
        XCTAssertEqual(model.libraryItems.map(\.id), [item.id])
        XCTAssertTrue(model.scanResultsNeedUpdate)
        library.scanError = nil
        library.suspendsScan = true
        model.startScan()
        await waitUntilAsync { library.scanCalls == 4 }
        model.pauseScan()
        await waitUntilAsync { model.scanState == .paused }
        XCTAssertEqual(model.lastSuccessfulScanAt, Date(timeIntervalSince1970: 200))
        XCTAssertTrue(model.scanResultsNeedUpdate)
    }

    func testRestoredSuccessfulScanDateRemainsVisibleDuringUpdateAndNewItemsAreNeverSelected() async {
        let saved = FakePhotoLibrary.makeItem(id: "old", category: .screenshots)
        let added = FakePhotoLibrary.makeItem(id: "new", category: .screenshots)
        let library = FakePhotoLibrary(items: [saved, added])
        library.savedItems = [saved]
        library.lastSuccessfulScanAt = Date(timeIntervalSince1970: 100)
        library.nextSuccessfulScanAt = Date(timeIntervalSince1970: 200)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        XCTAssertEqual(model.lastSuccessfulScanAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(model.libraryItems.map(\.id), [saved.id])
        await waitUntilAsync { model.scanState == .complete }
        XCTAssertEqual(Set(model.libraryItems.map(\.id)), [saved.id, added.id])
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertEqual(model.lastSuccessfulScanAt, Date(timeIntervalSince1970: 200))
    }

    func testForegroundScopeLossHidesOldResultsAndSelectionWithoutRequestingAgain() async {
        let item = FakePhotoLibrary.makeItem(id: "old-screenshot", category: .screenshots)
        let video = FakePhotoLibrary.makeItem(id: "old-video", category: .largeVideos)
        let library = FakePhotoLibrary(items: [item, video])
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: item.id)
        library.access = .denied
        model.refreshPhotoLibrary()
        XCTAssertFalse(model.finishedOnboarding)
        XCTAssertFalse(model.hasCompletedScan)
        XCTAssertTrue(model.path.isEmpty)
        XCTAssertTrue(model.libraryItems.isEmpty)
        XCTAssertTrue(model.videos.isEmpty)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertEqual(library.scanCalls, 1)
        XCTAssertEqual(library.requestAccessCalls, 0)
    }

    func testSameLimitedScopeNeverKeepsRemovedAssetInResultsOrSelection() async {
        let item = FakePhotoLibrary.makeItem(id: "removed-photo", category: .screenshots)
        let library = FakePhotoLibrary(items: [item], access: .limited)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: item.id)
        library.items = []; library.existing = []
        model.refreshPhotoLibrary()
        XCTAssertTrue(model.libraryItems.isEmpty)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        await waitUntilAsync { model.scanState == .complete }
        XCTAssertEqual(library.scanCalls, 2)
        XCTAssertEqual(library.requestAccessCalls, 0)
    }

    func testSameLimitedScopeClosesOpenPreviewCompareAndCompressionForUnselectedAsset() async {
        let removed = FakePhotoLibrary.makeItem(id: "removed", category: .largeVideos)
        let retained = FakePhotoLibrary.makeItem(id: "retained", category: .screenshots)
        let detailRoutes: [AppRoute] = [.preview(removed.id), .compare(retained.id, removed.id), .compression(removed.id)]
        for route in detailRoutes {
            let library = FakePhotoLibrary(items: [removed, retained], access: .limited)
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
            model.refreshPhotoLibrary()
            await waitUntilAsync { model.scanState == .complete }
            model.path = [.videos, route]
            XCTAssertTrue(model.selectedIdentifiers.isEmpty)
            library.items = [retained]; library.existing = [retained.id]
            model.refreshPhotoLibrary()
            XCTAssertEqual(model.path, [.videos], "An already loaded image/player must not remain visible after its access is removed")
            await waitUntilAsync { model.scanState == .complete }
        }
    }

    func testNewUserOnlyRequestsAccessWhenStartingReview() async {
        let library = FakePhotoLibrary(items: [], access: .notDetermined)
        library.requestResult = .full
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.refreshPhotoLibrary()
        XCTAssertFalse(model.finishedOnboarding)
        XCTAssertEqual(library.requestAccessCalls, 0)
        XCTAssertEqual(library.scanCalls, 0)
        await model.beginPhotoReview()
        await waitUntilAsync { model.scanState == .complete }
        XCTAssertTrue(model.finishedOnboarding)
        XCTAssertTrue(model.hasCompletedScan, "A checked but empty library is a completed scan")
        XCTAssertEqual(library.requestAccessCalls, 1)
        await model.beginPhotoReview()
        XCTAssertEqual(library.requestAccessCalls, 1)
    }

    func testCheckpointDoesNotRestoreBrokenGroupsAfterLimitedScopeNarrows() throws {
        let a = FakePhotoLibrary.makeItem(id: "photo-a", category: .similar).regrouped(category: .similar, group: "pair", keeper: true)
        let b = FakePhotoLibrary.makeItem(id: "photo-b", category: .similar).regrouped(category: .similar, group: "pair", keeper: false)
        let screenshot = FakePhotoLibrary.makeItem(id: "still-visible", category: .screenshots)
        var checkpoint = ScanCheckpoint(analyzedIdentifiers: [a.id, b.id, screenshot.id], items: [a, b, screenshot])
        checkpoint.completedCandidates = [a, b, screenshot]
        checkpoint.fingerprints = [a.id: "hash-a", b.id: "hash-b"]
        checkpoint.reconcile(currentIdentifiers: [a.id, screenshot.id])
        let restarted = try JSONDecoder().decode(ScanCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        XCTAssertEqual(restarted.completedCandidates?.map(\.id), [screenshot.id])
        XCTAssertEqual(restarted.analyzedIdentifiers, [a.id, screenshot.id])
        XCTAssertEqual(restarted.fingerprints, [a.id: "hash-a"])
    }

    func testVisionReusesOnlyUnchangedBucketsAndManualScanCanRetryUnavailable() async throws {
        let a = CKMediaCandidate(id: "offline-a", kind: .photo, createdAt: Date(timeIntervalSince1970: 300), pixelWidth: 100, pixelHeight: 100)
        let b = CKMediaCandidate(id: "offline-b", kind: .photo, createdAt: Date(timeIntervalSince1970: 300), pixelWidth: 100, pixelHeight: 100)
        let adapter = VisionSimilarityAdapter(threshold: 0.18, revision: 2)
        let cluster = SimilarityCluster(id: "cached", memberIDs: [a.id, b.id], keeper: nil, algorithmVersion: "test", whyGrouped: [])
        let versions = [a.id: "v1", b.id: "v1"]
        let cache = ["100-10": VisionBucketSnapshot(algorithm: "vision-near-anchor-v2/2/0.18", identities: versions, clusters: [cluster], unavailableIDs: [b.id], candidateSignature: VisionSimilarityAdapter.quickCandidateSignature([a,b]))]
        let automatic = try await adapter.analyze([a, b], identities: versions, cached: cache)
        XCTAssertEqual(automatic.clusters, [cluster])
        XCTAssertEqual(automatic.analyzedCount, 0)
        XCTAssertEqual(automatic.unavailableIDs, [b.id])
        let manual = try await adapter.analyze([a, b], identities: versions, cached: cache, retryUnavailable: true)
        XCTAssertTrue(manual.clusters.isEmpty)
        let edited = try await adapter.analyze([a, b], identities: [a.id: "v1", b.id: "v2"], cached: cache)
        XCTAssertTrue(edited.clusters.isEmpty)
        XCTAssertEqual(edited.buckets["100-10"]?.identities[b.id], "v2")
    }

    func testPhotoLibraryChangeCallbackBridgesFromBackgroundToMainActorOnce() async {
        let service = PhotoLibraryService()
        let initialToken = service.changeToken
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                service.enqueueLibraryChange()
                continuation.resume()
            }
        }
        await waitUntilAsync { service.changeToken == initialToken + 1 }
        XCTAssertEqual(service.changeToken, initialToken + 1)
    }

    func testContinuationBridgeResumesSafelyFromBackgroundExactlyOnce() async {
        let value: Int = await withCheckedContinuation { continuation in
            let box = OneShotContinuationBox(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                box.resume(returning: 42)
                box.resume(returning: 99)
            }
        }
        XCTAssertEqual(value, 42)
    }

    func testCategoryAndPreviewIdentityCannotSelectDifferentAsset() {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "B", category: .largeVideos)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [a, b]), store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan()
        waitUntil { model.scanState == .complete }
        XCTAssertEqual(model.items(in: .screenshots).map(\.id), ["A"])
        model.beginReview(category: .screenshots)
        model.toggle(identifier: "A")
        XCTAssertEqual(model.selectedIdentifiers, ["A"])
        XCTAssertFalse(model.selectedIdentifiers.contains("B"))
    }

    func testProtectedRequiresExplicitUnlock() {
        let protected = FakePhotoLibrary.makeItem(id: "P", category: .screenshots, favorite: true)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [protected]), store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); waitUntil { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: "P"); XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        model.unlockedIdentifiers.insert("P"); model.toggle(identifier: "P")
        XCTAssertEqual(model.selectedIdentifiers, ["P"])
    }

    func testReadonlyGroupCountIsZeroWhenOnlyRemainderIsProtected() async {
        let a = FakePhotoLibrary.makeItem(id: "count-keep", category: .exactDuplicates).regrouped(category: .exactDuplicates, group: "count-pair", keeper: true)
        let b = FakePhotoLibrary.makeItem(id: "count-protected", category: .exactDuplicates, favorite: true).regrouped(category: .exactDuplicates, group: "count-pair", keeper: false)
        let library = FakePhotoLibrary(items: [a, b])
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .exactDuplicates)
        model.chooseKeeper(a.id, groupID: "count-pair")
        let before = model.reviewSession
        XCTAssertEqual(model.eligibleGroupSelectionCount(in: SimilarityGroup(id: "count-pair", items: [a, b])), 0)
        XCTAssertFalse(model.canSelectOtherItemsInCurrentBatch)
        XCTAssertEqual(model.reviewSession, before)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testVideoKeeperChoiceChangesPreferenceWithoutMarkingEitherVideo() async {
        for category in [MediaCategory.exactDuplicateVideos, .similarVideos] {
            let a = FakePhotoLibrary.makeItem(id: "video-a", category: .largeVideos).regrouped(category: category, group: "video-pair", keeper: true)
            let b = FakePhotoLibrary.makeItem(id: "video-b", category: .largeVideos).regrouped(category: category, group: "video-pair", keeper: false)
            let library = FakePhotoLibrary(items: [a, b])
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
            model.startScan(); await waitUntilAsync { model.scanState == .complete }
            model.beginReview(category: category)
            let group = SimilarityGroup(id: "video-pair", items: [a, b])
            XCTAssertEqual(model.keeperID(for: group), a.id)
            XCTAssertTrue(model.canChooseKeeper(b.id, groupID: group.id))
            model.chooseKeeper(b.id, groupID: group.id)
            XCTAssertEqual(model.reviewSession?.keeperOverrides?[group.id], b.id)
            XCTAssertEqual(model.keeperID(for: group), b.id)
            XCTAssertTrue(model.selectedIdentifiers.isEmpty)
            XCTAssertTrue(model.deletionPlanIdentifiers.isEmpty)
            XCTAssertTrue(library.deleteRequests.isEmpty)
        }
    }

    func testBulkGroupSelectionRetainsKeeperAndNeverMarksUnlockedProtectedItems() async {
        let a = FakePhotoLibrary.makeItem(id: "keep", category: .similar).regrouped(category: .similar, group: "group", keeper: true)
        let b = FakePhotoLibrary.makeItem(id: "candidate", category: .similar).regrouped(category: .similar, group: "group", keeper: false)
        let c = FakePhotoLibrary.makeItem(id: "favorite", category: .similar, favorite: true).regrouped(category: .similar, group: "group", keeper: false)
        let library = FakePhotoLibrary(items: [a, b, c])
        let checkpoint = CountingGroupCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .similar)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        let group = SimilarityGroup(id: "group", items: [a, b])
        XCTAssertEqual(model.reviewGroup(id: group.id)?.items.count, 3)
        XCTAssertEqual(model.keeperID(for: group), c.id)
        model.chooseKeeper(a.id, groupID: group.id)
        model.toggle(identifier: a.id)
        model.unlockedIdentifiers.insert(c.id)
        model.toggle(identifier: c.id)
        let saves = checkpoint.saves
        XCTAssertTrue(model.canSelectOtherItems(in: group))
        XCTAssertEqual(model.eligibleGroupSelectionCount(in: group), 1)
        model.selectOtherItems(in: group)
        XCTAssertEqual(model.selectedIdentifiers, [b.id])
        XCTAssertEqual(model.deletionPlanIdentifiers, [b.id])
        XCTAssertEqual(checkpoint.saves, saves + 1)
        XCTAssertTrue(library.deleteRequests.isEmpty)
        model.toggle(identifier: a.id)
        XCTAssertEqual(model.selectedIdentifiers, [b.id])
        model.chooseKeeper(b.id, groupID: group.id)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        model.toggle(identifier: b.id)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        model.toggle(identifier: a.id)
        XCTAssertEqual(model.selectedIdentifiers, [a.id])
    }

    func testOrdinaryBatchShortcutOnlyMarksCurrentEligibleItemsAndPersistsOnce() async {
        for category in [MediaCategory.screenshots, .screenRecordings] {
            let items = (0..<24).map { FakePhotoLibrary.makeItem(id: "batch-\($0)", category: category, favorite: $0 == 1) }
            let library = FakePhotoLibrary(items: items)
            let checkpoint = CountingGroupCheckpointStore()
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
            model.startScan(); await waitUntilAsync { model.scanState == .complete }
            model.beginReview(category: category)
            model.toggle(identifier: items[0].id)
            let batch = Set(model.currentReviewBatch?.candidateIDs ?? [])
            let saves = checkpoint.saves
            XCTAssertEqual(model.eligibleBatchSelectionCount(for: category), batch.count)
            XCTAssertTrue(model.canSelectEligibleItemsInCurrentBatch(for: category))
            model.selectEligibleItemsInCurrentBatch(for: category)
            XCTAssertEqual(model.selectedIdentifiers, batch)
            XCTAssertFalse(model.selectedIdentifiers.contains(items[1].id))
            XCTAssertFalse(model.selectedIdentifiers.contains(items[23].id))
            XCTAssertEqual(checkpoint.saves, saves + 1)
            model.selectEligibleItemsInCurrentBatch(for: category)
            XCTAssertEqual(checkpoint.saves, saves + 1)
            model.toggle(identifier: items[0].id)
            XCTAssertFalse(model.selectedIdentifiers.contains(items[0].id))
            XCTAssertTrue(library.deleteRequests.isEmpty)
        }
    }

    func testBulkBatchSelectionRejectsMissingKeeperAtomicallyAndNeverSelectsNextBatch() async {
        let items = (0..<12).flatMap { i in
            ["keep", "other"].map { role in
                FakePhotoLibrary.makeItem(id: "\(role)-\(i)", category: .exactDuplicates)
                    .regrouped(category: .exactDuplicates, group: "group-\(i)", keeper: role == "keep")
            }
        }
        let library = FakePhotoLibrary(items: items)
        let checkpoint = CountingGroupCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .exactDuplicates)
        XCTAssertTrue(model.canSelectOtherItemsInCurrentBatch)
        library.existing.remove("keep-0")
        XCTAssertNil(model.eligibleBatchSelectionCount(for: .screenshots))
        let saves = checkpoint.saves
        model.selectOtherItemsInCurrentBatch()
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertTrue(model.batchSelectionNeedsReview)
        XCTAssertEqual(checkpoint.saves, saves)
        library.existing.insert("keep-0")
        model.selectOtherItemsInCurrentBatch()
        XCTAssertEqual(model.selectedIdentifiers, Set((0..<10).map { "other-\($0)" }))
        XCTAssertFalse(model.batchSelectionNeedsReview)
        XCTAssertEqual(checkpoint.saves, saves + 1)
        model.selectOtherItemsInCurrentBatch()
        XCTAssertEqual(checkpoint.saves, saves + 1)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testOrdinaryBatchFailsAtomicallyWithMissingItemAndNeverMarksUnlockedFavorite() async {
        let rows = [FakePhotoLibrary.makeItem(id: "manual", category: .screenshots),
                    FakePhotoLibrary.makeItem(id: "disappeared", category: .screenshots),
                    FakePhotoLibrary.makeItem(id: "favorite", category: .screenshots, favorite: true)]
        let library = FakePhotoLibrary(items: rows)
        let checkpoint = CountingGroupCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.unlockedIdentifiers.insert("favorite")
        model.toggle(identifier: "manual")
        let saves = checkpoint.saves
        library.existing.remove("disappeared")
        model.selectEligibleItemsInCurrentBatch(for: .screenshots)
        XCTAssertEqual(model.selectedIdentifiers, ["manual"])
        XCTAssertEqual(checkpoint.saves, saves)
        XCTAssertTrue(model.batchSelectionNeedsReview)
        library.existing.insert("disappeared")
        model.selectEligibleItemsInCurrentBatch(for: .screenshots)
        XCTAssertEqual(model.selectedIdentifiers, ["manual", "disappeared"])
        XCTAssertFalse(model.batchSelectionNeedsReview)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testBatchSelectionAcrossExactVideoGroupsButNotSimilarVideoGroups() async {
        for category in [MediaCategory.exactDuplicateVideos, .similarVideos] {
            let items = (0..<2).flatMap { i in
                [true, false].map { keeper in
                    FakePhotoLibrary.makeItem(id: "\(i)-\(keeper)", category: .largeVideos)
                        .regrouped(category: category, group: "video-\(i)", keeper: keeper)
                }
            }
            let library = FakePhotoLibrary(items: items)
            let checkpoint = CountingGroupCheckpointStore()
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
            model.startScan(); await waitUntilAsync { model.scanState == .complete }
            model.beginReview(category: category)
            let exact = category == .exactDuplicateVideos
            let saves = checkpoint.saves
            XCTAssertEqual(model.canSelectOtherItemsInCurrentBatch, exact)
            model.selectOtherItemsInCurrentBatch()
            XCTAssertEqual(model.selectedIdentifiers, exact ? ["0-false", "1-false"] : [])
            XCTAssertEqual(checkpoint.saves, saves + (exact ? 1 : 0))
            model.selectOtherItemsInCurrentBatch()
            XCTAssertEqual(checkpoint.saves, saves + (exact ? 1 : 0))
            XCTAssertTrue(library.deleteRequests.isEmpty)
        }
    }

    func testBulkRetainedKeeperIsEnforcedAfterRestoringCheckpointAndIfKeeperDisappears() async {
        let a = FakePhotoLibrary.makeItem(id: "keep", category: .exactDuplicates).regrouped(category: .exactDuplicates, group: "pair", keeper: true)
        let b = FakePhotoLibrary.makeItem(id: "other", category: .exactDuplicates).regrouped(category: .exactDuplicates, group: "pair", keeper: false)
        let items = [a, b]
        let checkpoint = CountingGroupCheckpointStore()
        let library = FakePhotoLibrary(items: items)
        let original = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        original.startScan(); await waitUntilAsync { original.scanState == .complete }
        original.beginReview(category: .exactDuplicates)
        original.selectOtherItemsInCurrentBatch()
        XCTAssertEqual(original.selectedIdentifiers, [b.id])
        let restored = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpoint, protectedItemStore: InMemoryProtectedItemStore())
        restored.startScan(); await waitUntilAsync { restored.scanState == .complete }
        restored.resumeReview()
        restored.toggle(identifier: a.id)
        XCTAssertEqual(restored.selectedIdentifiers, [b.id])
        library.existing.remove(a.id)
        XCTAssertTrue(restored.deletionPlanIdentifiers.isEmpty)
        XCTAssertEqual(restored.deletionGate, .unavailable)
        await restored.deleteSelected()
        XCTAssertTrue(library.deleteRequests.isEmpty)
        XCTAssertEqual(restored.result, .changedLibrary)
    }

    func testDeleteReconcilesRealIdentifiers() async {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let fake = FakePhotoLibrary(items: [a]); let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: fake, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: "A"); await model.deleteSelected()
        XCTAssertEqual(model.deleteOutcome.deleted, ["A"])
        XCTAssertTrue(model.deleteOutcome.unchanged.isEmpty)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertEqual(model.deleteOutcome.estimatedDeletedBytes, 10)
    }

    func testFreeQuotaAndPaidEntitlementGate() {
        let defaults = isolatedDefaults(); let freeStore = StoreService(defaults: defaults, durableQuota: false)
        XCTAssertEqual(freeStore.deletionGate(itemCount: 100, bytes: 1_024), .allowed)
        freeStore.recordFreeDeletion(items: 100, bytes: 1_024)
        XCTAssertEqual(freeStore.deletionGate(itemCount: 1, bytes: 1), .unavailable)
        let lifetime = StoreService(defaults: isolatedDefaults(), initialEntitlement: .lifetime, durableQuota: false)
        XCTAssertEqual(lifetime.deletionGate(itemCount: 1_000, bytes: Int64.max / 2), .allowed)
        let expired = StoreService(defaults: isolatedDefaults(), initialEntitlement: .legacy(expires: Date().addingTimeInterval(-1)), durableQuota: false)
        XCTAssertEqual(expired.deletionGate(itemCount: 101, bytes: 1), .unavailable)
        XCTAssertTrue(expired.recordFreeDeletion(items: 100, bytes: 1))
        XCTAssertEqual(expired.deletionGate(itemCount: 1, bytes: 1), .unavailable)
        let activeLegacy = StoreService(defaults: isolatedDefaults(), initialEntitlement: .legacy(expires: Date().addingTimeInterval(60)), durableQuota: false)
        XCTAssertEqual(activeLegacy.deletionGate(itemCount: 101, bytes: 1), .allowed)
    }

    func testSaleCatalogContainsOnlyConfiguredLifetimeIdentifier() {
        let store = StoreService(defaults: isolatedDefaults(), durableQuota: false, liveEntitlements: false, lifetimeProductID: "com.test.lifetime")
        XCTAssertEqual(store.saleIdentifiers, ["com.test.lifetime"])
        XCTAssertFalse(store.saleIdentifiers.contains(StoreService.legacyCleanupPassProductID))
        XCTAssertFalse(store.saleIdentifiers.contains(StoreService.legacyAnnualProductID))
    }

    func testFreeDeletionAllowsHundredthItemRegardlessOfLegacyByteUsage() {
        let ledger = FakeQuotaLedger()
        ledger.quota = FreeQuota(items: 99, bytes: 8_000_000_000)
        let store = StoreService(ledger: ledger, liveEntitlements: false)
        XCTAssertEqual(store.deletionGate(itemCount: 1, bytes: 4_000_000_000), .allowed)
        XCTAssertTrue(store.recordFreeDeletion(items: 1, bytes: 4_000_000_000))
        XCTAssertEqual(ledger.quota.items, 100)
        XCTAssertNotEqual(store.deletionGate(itemCount: 1, bytes: 0), .allowed)
    }

    func testFreeDeletionAllowsSingleLargeVideoWithNoByteCap() {
        let store = isolatedStore()
        XCTAssertEqual(store.deletionGate(itemCount: 1, bytes: 40_000_000_000), .allowed)
    }

    func testFreeDeletionRejectsInvalidOrOverflowingItemCounts() {
        let ledger = FakeQuotaLedger()
        ledger.quota = FreeQuota(items: 99, bytes: 0)
        let store = StoreService(ledger: ledger, liveEntitlements: false)
        XCTAssertNotEqual(store.deletionGate(itemCount: -1, bytes: 0), .allowed)
        // A large request must be rejected without overflowing the count addition.
        XCTAssertNotEqual(store.deletionGate(itemCount: Int.max - 99, bytes: 0), .allowed)
    }

    func testLegacyDefaultsQuotaRetainsItemUsageAcrossReloadWithoutByteGate() {
        let defaults = isolatedDefaults()
        defaults.set(98, forKey: "clearkeep.free.deletedItems")
        defaults.set(40_000_000_000 as Int64, forKey: "clearkeep.free.deletedBytes")
        let store = StoreService(defaults: defaults, durableQuota: false, liveEntitlements: false)
        XCTAssertEqual(store.deletionGate(itemCount: 2, bytes: 40_000_000_000), .allowed)
        XCTAssertTrue(store.recordFreeDeletion(items: 2, bytes: 40_000_000_000))
        let reloaded = StoreService(defaults: defaults, durableQuota: false, liveEntitlements: false)
        XCTAssertEqual(defaults.integer(forKey: "clearkeep.free.deletedItems"), 100)
        XCTAssertNotEqual(reloaded.deletionGate(itemCount: 1, bytes: 0), .allowed)
    }

    func testFailedCancelledAndUnchangedDeletionDoNotConsumeQuota() async {
        for behavior in [FakePhotoLibrary.DeleteBehavior.fail, .cancel, .noOp] {
            let ledger = FakeQuotaLedger()
            ledger.quota = FreeQuota(items: 99, bytes: 8_000_000_000)
            let item = FakePhotoLibrary.makeItem(id: "quota-item", category: .screenshots)
            let library = FakePhotoLibrary(items: [item], deleteBehavior: behavior)
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: StoreService(ledger: ledger, liveEntitlements: false), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
            model.startScan(); await waitUntilAsync { model.scanState == .complete }
            model.beginReview(category: .screenshots); model.toggle(identifier: item.id)
            await model.deleteSelected()
            XCTAssertEqual(library.deleteRequests.count, 1)
            XCTAssertTrue(model.deleteOutcome.deleted.isEmpty)
            XCTAssertEqual(ledger.quota, FreeQuota(items: 99, bytes: 8_000_000_000))
        }
    }

    func testPrimaryLifetimeSKUUsesConfirmedAppStoreConnectProduct() {
        XCTAssertEqual(StoreService.defaultLifetimeProductID, "com.upupdays.stillmint")
        let store = StoreService(defaults: isolatedDefaults(), durableQuota: false, liveEntitlements: false, lifetimeProductID: "com.upupdays.stillmint")
        XCTAssertEqual(store.saleIdentifiers, ["com.upupdays.stillmint"])
        XCTAssertFalse(store.saleIdentifiers.contains("com.clearkeep.lifetime"))
    }

    func testFormerLifetimePurchaseRemainsPermanentAfterPrimarySKUMigration() {
        let old = EntitlementRecord(productID: "com.clearkeep.lifetime", purchaseDate: .distantPast, expirationDate: nil, isRevoked: false)
        XCTAssertEqual(StoreService.resolveEntitlement(records: [old], lifetimeProductID: "com.upupdays.stillmint", now: .distantFuture), .lifetime)
        let current = EntitlementRecord(productID: "com.upupdays.stillmint", purchaseDate: .distantPast, expirationDate: nil, isRevoked: false)
        XCTAssertEqual(StoreService.resolveEntitlement(records: [current], lifetimeProductID: "com.upupdays.stillmint", now: .distantFuture), .lifetime)
    }

    func testMigratedLifetimeRejectsRevocationAndUnrecognizedProducts() {
        for identifier in ["com.clearkeep.lifetime", "com.upupdays.stillmint"] {
            let revoked = EntitlementRecord(productID: identifier, purchaseDate: .distantPast, expirationDate: nil, isRevoked: true)
            XCTAssertEqual(StoreService.resolveEntitlement(records: [revoked], lifetimeProductID: "com.upupdays.stillmint"), .none)
        }
        let unknown = EntitlementRecord(productID: "com.other.lifetime", purchaseDate: .distantPast, expirationDate: nil, isRevoked: false)
        XCTAssertEqual(StoreService.resolveEntitlement(records: [unknown], lifetimeProductID: "com.upupdays.stillmint"), .none)
        XCTAssertFalse(StoreService.catalogIsAvailable(loadedProductIDs: ["com.clearkeep.lifetime"], saleIdentifiers: ["com.upupdays.stillmint"]))
    }

    func testLifetimeEntitlementIsPermanentAcrossRefreshAndRestoreResolution() {
        let purchase = EntitlementRecord(productID: StoreService.defaultLifetimeProductID, purchaseDate: .distantPast, expirationDate: nil, isRevoked: false)
        XCTAssertEqual(StoreService.resolveEntitlement(records: [purchase], now: .distantFuture), .lifetime)
        XCTAssertEqual(StoreService.resolveEntitlement(records: [purchase], now: Date().addingTimeInterval(10_000_000)), .lifetime)
    }

    func testRevokedLifetimeDoesNotUnlock() {
        let revoked = EntitlementRecord(productID: StoreService.defaultLifetimeProductID, purchaseDate: .distantPast, expirationDate: nil, isRevoked: true)
        XCTAssertEqual(StoreService.resolveEntitlement(records: [revoked]), .none)
    }

    func testLegacyEntitlementsRemainExpiryBoundAndNeverEnterSaleCatalog() {
        let now = Date()
        let activePass = EntitlementRecord(productID: StoreService.legacyCleanupPassProductID, purchaseDate: now, expirationDate: nil, isRevoked: false)
        guard case .legacy(let expiry) = StoreService.resolveEntitlement(records: [activePass], now: now) else { return XCTFail("Expected active legacy entitlement") }
        XCTAssertEqual(expiry.timeIntervalSince1970, now.addingTimeInterval(30 * 24 * 60 * 60).timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(StoreService.resolveEntitlement(records: [activePass], now: now.addingTimeInterval(31 * 24 * 60 * 60)), .none)
    }

    func testMissingLifetimeProductFailsCatalogClosed() {
        XCTAssertFalse(StoreService.catalogIsAvailable(loadedProductIDs: [], saleIdentifiers: [StoreService.defaultLifetimeProductID]))
        XCTAssertFalse(StoreService.catalogIsAvailable(loadedProductIDs: [StoreService.legacyAnnualProductID], saleIdentifiers: [StoreService.defaultLifetimeProductID]))
        XCTAssertTrue(StoreService.catalogIsAvailable(loadedProductIDs: [StoreService.defaultLifetimeProductID], saleIdentifiers: [StoreService.defaultLifetimeProductID]))
    }

    func testQuotaLedgerReadAndWriteErrorsFailClosed() {
        let readFailure = FakeQuotaLedger(readError: .corrupt)
        let store = StoreService(ledger: readFailure, liveEntitlements: false)
        XCTAssertEqual(store.deletionGate(itemCount: 1, bytes: 1), .unavailable)
        let writeFailure = FakeQuotaLedger(writeError: .writeFailed(-50))
        let writeStore = StoreService(ledger: writeFailure, liveEntitlements: false)
        XCTAssertFalse(writeStore.recordFreeDeletion(items: 1, bytes: 1))
        XCTAssertEqual(writeStore.deletionGate(itemCount: 1, bytes: 1), .unavailable)
    }

    func testReadingDeletionGateDoesNotPublishStoreChangesOnFailureOrExpiry() {
        let failedStore = StoreService(ledger: FakeQuotaLedger(readError: .unavailable(-34018)), liveEntitlements: false)
        var failedPublications = 0
        let failureObserver = failedStore.objectWillChange.sink { failedPublications += 1 }
        defer { failureObserver.cancel() }
        let initialState = failedStore.state
        for _ in 0..<4 {
            XCTAssertEqual(failedStore.deletionGate(itemCount: 1, bytes: 1), .unavailable)
        }
        XCTAssertEqual(failedPublications, 0, "Reading the summary must not invalidate the view that is rendering it")
        XCTAssertEqual(failedStore.state, initialState)

        let expiredStore = StoreService(initialEntitlement: .legacy(expires: .distantPast), ledger: FakeQuotaLedger(), liveEntitlements: false)
        var expiredPublications = 0
        let expiredObserver = expiredStore.objectWillChange.sink { expiredPublications += 1 }
        defer { expiredObserver.cancel() }
        XCTAssertEqual(expiredStore.deletionGate(itemCount: 101, bytes: 1), .unavailable, "An expired pass must not bypass the free limit")
        XCTAssertEqual(expiredPublications, 0)
    }

    func testDeletionSummaryQueriesLivePhotosOnlyOnceForLargeCandidateList() async {
        let items = (0..<100).map { FakePhotoLibrary.makeItem(id: "summary-photo-\($0)", category: .screenshots) }
        let library = FakePhotoLibrary(items: items)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: items[0].id)
        let before = library.existingIdentifierQueries
        XCTAssertEqual(model.deletionGate, .allowed)
        XCTAssertEqual(library.existingIdentifierQueries - before, 1, "Resolve the live plan once rather than once per candidate")
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testDeleteCancellationAndFailureAreDistinct() async {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let cancelled = FakePhotoLibrary(items: [item], deleteBehavior: .cancel)
        let cancelModel = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: cancelled, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        cancelModel.startScan(); await waitUntilAsync { cancelModel.scanState == .complete }; cancelModel.beginReview(category: .screenshots); cancelModel.toggle(identifier: "A"); await cancelModel.deleteSelected()
        XCTAssertEqual(cancelModel.result, .cancelled); XCTAssertEqual(cancelModel.deleteOutcome.unchanged, ["A"])
        let failed = FakePhotoLibrary(items: [item], deleteBehavior: .fail)
        let failModel = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: failed, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        failModel.startScan(); await waitUntilAsync { failModel.scanState == .complete }; failModel.beginReview(category: .screenshots); failModel.toggle(identifier: "A"); await failModel.deleteSelected()
        XCTAssertEqual(failModel.result, .failed); XCTAssertEqual(failModel.deleteOutcome.unchanged, ["A"])
    }

    func testPermissionUsesSingleServiceStateAndManageAction() {
        let fake = FakePhotoLibrary(items: [], access: .limited)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: fake, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        XCTAssertEqual(model.access, .limited)
        model.managePhotoAccess(); XCTAssertEqual(fake.manageAccessCalls, 1)
    }

    func testPauseCancelsAndPreventsConcurrentScan() {
        let fake = FakePhotoLibrary(items: [], suspendsScan: true)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: fake, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); waitUntil { fake.scanCalls == 1 }; model.startScan(); XCTAssertEqual(fake.scanCalls, 1)
        model.pauseScan(); waitUntil { model.scanState == .paused }
        XCTAssertFalse(model.isScanning)
    }

    func testEmptyLibraryPrunesEntireCheckpoint() {
        var checkpoint = ScanCheckpoint(analyzedIdentifiers: ["old"], items: [FakePhotoLibrary.makeItem(id: "old", category: .screenshots)], fingerprints: ["old": "hash"])
        checkpoint.reconcile(currentIdentifiers: [])
        XCTAssertTrue(checkpoint.analyzedIdentifiers.isEmpty)
        XCTAssertTrue(checkpoint.items.isEmpty)
        XCTAssertTrue(checkpoint.fingerprints.isEmpty)
    }

    func testResultCanExitBackToStorageMap() {
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: []), store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.path = [.review(.screenshots), .summary, .result]
        model.libraryChanged = true
        model.finishResult()
        XCTAssertTrue(model.path.isEmpty)
        XCTAssertFalse(model.libraryChanged)
    }

    func testUnavailableCloudCountIsTruthfullyExposed() {
        let fake = FakePhotoLibrary(items: [])
        fake.unavailableAssetCount = 3
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: fake, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        XCTAssertEqual(model.unavailableAssetCount, 3)
    }

    func testReviewUnchangedItemsReturnsToSummaryWithOnlyRemainingSelection() async {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "B", category: .screenshots)
        let fake = FakePhotoLibrary(items: [a, b], deleteBehavior: .partial)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: fake, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: "A"); model.toggle(identifier: "B")
        await model.deleteSelected()
        XCTAssertEqual(model.result, .partial)
        model.reviewUnchangedItems()
        XCTAssertEqual(model.selectedIdentifiers, ["B"])
        XCTAssertEqual(model.path, [.summary])
    }

    func testPartialDeleteReducesCheckpointAndRelaunchKeepsOnlyUnchangedReviewable() async throws {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "B", category: .screenshots)
        let checkpointStore = InMemoryReviewCheckpointStore()
        let protectedStore = InMemoryProtectedItemStore()
        let library = FakePhotoLibrary(items: [a, b], deleteBehavior: .partial)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: protectedStore)
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: "A"); model.toggle(identifier: "B")

        await model.deleteSelected()

        XCTAssertEqual(model.deleteOutcome.deleted, ["A"])
        XCTAssertEqual(model.reviewSession?.candidates.map(\.id), ["B"])
        XCTAssertEqual(model.reviewSession?.decisions["B"], .delete)
        XCTAssertNil(model.reviewSession?.decisions["A"])
        XCTAssertEqual(try checkpointStore.load()?.session, model.reviewSession)

        let relaunched = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: protectedStore)
        relaunched.resumeReview()
        XCTAssertEqual(relaunched.selectedIdentifiers, ["B"])
        XCTAssertEqual(relaunched.reviewSession?.candidates.map(\.id), ["B"])
    }

    func testCancelledDeletePreservesReviewSelectionCheckpointAndQuota() async throws {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let checkpointStore = InMemoryReviewCheckpointStore()
        let ledger = FakeQuotaLedger()
        let model = AppModel(
            deletionJournalStore: MemoryDeletionJournalStore(),
            photoLibrary: FakePhotoLibrary(items: [item], deleteBehavior: .cancel),
            store: StoreService(ledger: ledger, liveEntitlements: false),
            reviewCheckpointStore: checkpointStore,
            protectedItemStore: InMemoryProtectedItemStore()
        )
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: "A")
        let checkpointBefore = try checkpointStore.load()

        await model.deleteSelected()

        XCTAssertEqual(model.result, .cancelled)
        XCTAssertEqual(model.selectedIdentifiers, ["A"])
        XCTAssertEqual(try checkpointStore.load(), checkpointBefore)
        XCTAssertEqual(ledger.quota, FreeQuota(items: 0, bytes: 0))
    }

    func testDeletePlanUsesOnlyCurrentBatchExplicitDeletesAndExistingNonSkippedIDs() async {
        let items = ["A", "B", "C"].map { FakePhotoLibrary.makeItem(id: $0, category: .screenshots) }
        let library = FakePhotoLibrary(items: items)
        let protectedStore = InMemoryProtectedItemStore()
        let now = Date()
        try? protectedStore.upsert(ProtectedItemRecord(id: "B", reasons: [.userSkipped], createdAt: now, lastSeenAt: now))
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: protectedStore)
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: "A")
        model.toggle(identifier: "B") // Protected: cannot add a deletion intent.
        library.existing.remove("C")

        await model.deleteSelected()

        XCTAssertEqual(library.deleteRequests, [["A"]])
    }

    func testCorruptProtectedStoreFailsClosedAndNeverCallsDeletionClient() async {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let library = FakePhotoLibrary(items: [item])
        let store = FailingProtectedItemStore(readError: TestStoreError.corrupt)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: store)
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: "A")

        await model.deleteSelected()

        XCTAssertNotNil(model.reviewPersistenceMessage)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testProtectionWriteFailureDoesNotClaimItemIsProtected() async {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let store = FailingProtectedItemStore(writeError: TestStoreError.writeFailed)
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [item]), store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: store)
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: "A")

        model.skipAndProtect(identifier: "A")

        XCTAssertFalse(model.userSkippedIDs.contains("A"))
        XCTAssertEqual(model.selectedIdentifiers, ["A"])
        XCTAssertEqual(model.reviewSession?.decisions["A"], .delete)
        XCTAssertNotNil(model.reviewPersistenceMessage)
    }

    func testUserSkippedItemsStayExcludedAfterRestartAndRescan() async {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "B", category: .screenshots)
        let protectionStore = InMemoryProtectedItemStore()
        let first = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [a, b]), store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: protectionStore)
        first.startScan(); await waitUntilAsync { first.scanState == .complete }
        first.beginReview(category: .screenshots); first.skipAndProtect(identifier: "A")
        XCTAssertEqual(first.items(in: .screenshots).map(\.id), ["B"])

        let relaunched = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [a, b]), store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: protectionStore)
        relaunched.startScan(); await waitUntilAsync { relaunched.scanState == .complete }
        XCTAssertEqual(relaunched.items(in: .screenshots).map(\.id), ["B"])
    }

    func testSelectedBytesAndGateExcludeUserSkippedItems() async {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "B", category: .screenshots)
        let protectionStore = InMemoryProtectedItemStore()
        let now = Date()
        try? protectionStore.upsert(ProtectedItemRecord(id: "A", reasons: [.userSkipped], createdAt: now, lastSeenAt: now))
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [a, b]), store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(), protectedItemStore: protectionStore)
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.toggle(identifier: "A"); model.toggle(identifier: "B")
        XCTAssertEqual(model.selectedBytes, 10)
    }

    func testCorruptCheckpointClearsSelectionAndBlocksDeletionClient() async {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let library = FakePhotoLibrary(items: [item])
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: InMemoryReviewCheckpointStore(rawData: Data("bad".utf8)), protectedItemStore: InMemoryProtectedItemStore())
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        model.toggle(identifier: "A")

        await model.deleteSelected()

        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertTrue(library.deleteRequests.isEmpty)
    }

    func testResumeReconcilesMissingAssetsSavesCheckpointAndShowsOneTimeLibraryChangedMessage() throws {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "B", category: .screenshots)
        var session = ReviewSession(category: .screenshots, candidates: [
            .init(id: "A", groupID: nil, estimatedBytes: 10),
            .init(id: "B", groupID: nil, estimatedBytes: 10)
        ])
        session.decisions = ["A": .delete, "B": .delete]
        let checkpointStore = InMemoryReviewCheckpointStore()
        try checkpointStore.save(.init(scopeFingerprint: "full", session: session))
        let library = FakePhotoLibrary(items: [a, b]); library.existing.remove("A")
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())

        model.resumeReview()

        XCTAssertEqual(model.reviewSession?.candidates.map(\.id), ["B"])
        XCTAssertEqual(try checkpointStore.load()?.session.candidates.map(\.id), ["B"])
        XCTAssertTrue(model.selectedIdentifiers.isEmpty, "Legacy choices without identity need explicit re-marking")
        XCTAssertNotNil(model.reviewLifecycleMessage)
        model.dismissReviewLifecycleMessage()
        XCTAssertNil(model.reviewLifecycleMessage)
    }

    func testResumeWhenEveryCandidateDisappearedClearsSessionOfferAndStore() throws {
        let session = ReviewSession(category: .screenshots, candidates: [.init(id: "A", groupID: nil, estimatedBytes: 10)])
        let checkpointStore = InMemoryReviewCheckpointStore()
        try checkpointStore.save(.init(scopeFingerprint: "full", session: session))
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: []), store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())

        model.resumeReview()

        XCTAssertNil(model.reviewSession)
        XCTAssertNil(model.resumeReviewOffer)
        XCTAssertNil(try checkpointStore.load())
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
    }

    func testCompletingAllBatchesClearsSessionOfferAndCheckpoint() async throws {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let checkpointStore = InMemoryReviewCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [item]), store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)

        model.completeCurrentBatch()

        XCTAssertNil(model.reviewSession)
        XCTAssertNil(model.resumeReviewOffer)
        XCTAssertNil(try checkpointStore.load())
    }

    func testPartialAndCancelledResultsKeepReviewCheckpoint() async throws {
        for behavior in [FakePhotoLibrary.DeleteBehavior.partial, .cancel] {
            let items = ["A", "B"].map { FakePhotoLibrary.makeItem(id: $0, category: .screenshots) }
            let checkpointStore = InMemoryReviewCheckpointStore()
            let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: items, deleteBehavior: behavior), store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())
            model.startScan(); await waitUntilAsync { model.scanState == .complete }
            model.beginReview(category: .screenshots); model.toggle(identifier: "A"); model.toggle(identifier: "B")
            await model.deleteSelected()
            model.finishResult()
            XCTAssertNotNil(model.reviewSession)
            XCTAssertNotNil(model.resumeReviewOffer)
            XCTAssertNotNil(try checkpointStore.load())
        }
    }

    func testFinishResultClearsCheckpointOnlyWhenSessionIsActuallyComplete() async throws {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let checkpointStore = InMemoryReviewCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [item]), store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots)
        model.setDecision(.keepForNow, for: "A")

        model.finishResult()

        XCTAssertNil(model.reviewSession)
        XCTAssertNil(model.resumeReviewOffer)
        XCTAssertNil(try checkpointStore.load())
    }

    func testStartOverExplicitlyClearsReviewStateSelectionAndCheckpoint() async throws {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let checkpointStore = InMemoryReviewCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: FakePhotoLibrary(items: [item]), store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: "A")

        model.startOverReview()

        XCTAssertNil(model.reviewSession)
        XCTAssertNil(model.resumeReviewOffer)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertNil(try checkpointStore.load())
    }

    func testRevokedPhotoAccessClearsReviewLifecycle() async throws {
        let item = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let library = FakePhotoLibrary(items: [item], access: .full)
        let checkpointStore = InMemoryReviewCheckpointStore()
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())
        model.startScan(); await waitUntilAsync { model.scanState == .complete }
        model.beginReview(category: .screenshots); model.toggle(identifier: "A")
        library.access = .denied

        await model.requestPhotoAccess()

        XCTAssertEqual(model.access, .denied)
        XCTAssertNil(model.reviewSession)
        XCTAssertNil(model.resumeReviewOffer)
        XCTAssertTrue(model.selectedIdentifiers.isEmpty)
        XCTAssertNil(try checkpointStore.load())
    }

    func testLimitedScopeTransitionReconcilesInsteadOfBlindlyClearing() throws {
        let a = FakePhotoLibrary.makeItem(id: "A", category: .screenshots)
        let b = FakePhotoLibrary.makeItem(id: "B", category: .screenshots)
        let session = ReviewSession(category: .screenshots, candidates: [
            .init(id: "A", groupID: nil, estimatedBytes: 10),
            .init(id: "B", groupID: nil, estimatedBytes: 10)
        ], decisions: ["A": .delete, "B": .delete])
        let checkpointStore = InMemoryReviewCheckpointStore()
        try checkpointStore.save(.init(scopeFingerprint: "full", session: session))
        let library = FakePhotoLibrary(items: [a, b], access: .limited); library.existing.remove("A")
        let model = AppModel(deletionJournalStore: MemoryDeletionJournalStore(), photoLibrary: library, store: isolatedStore(), reviewCheckpointStore: checkpointStore, protectedItemStore: InMemoryProtectedItemStore())

        model.resumeReview()

        XCTAssertEqual(model.reviewSession?.candidates.map(\.id), ["B"])
        XCTAssertEqual(try checkpointStore.load()?.scopeFingerprint, "limited")
        XCTAssertTrue(model.selectedIdentifiers.isEmpty, "A scope change must not restore old deletion intent")
        XCTAssertFalse(model.reviewSession?.decisions.values.contains(.delete) ?? true)
        XCTAssertNotNil(model.reviewLifecycleMessage)
    }

    func testCandidateFinalizationScalesAndPreservesGroupsAndKeeperIdentity() {
        let base = Date(timeIntervalSince1970: 3_000_000)
        var paired: [ClearKeep.LibraryItem] = []
        for group in 0..<2_000 {
            let date = base.addingTimeInterval(TimeInterval(group * 6))
            paired.append(FakePhotoLibrary.makeItem(id: "keeper-\(group)", category: .exactDuplicates, createdAt: date))
            paired.append(FakePhotoLibrary.makeItem(id: "candidate-\(group)", category: .exactDuplicates, createdAt: date.addingTimeInterval(1)))
        }
        // A repeated identifier must never be emitted twice.
        paired.append(paired[0])
        let pairedResult = PhotoLibraryService.finalizePhotoCandidates(paired, fingerprints: [:])
        XCTAssertEqual(Set(pairedResult.items.map { $0.id }).count, pairedResult.items.count)
        XCTAssertLessThanOrEqual(pairedResult.operationCount, paired.count * 6)
        let firstKeeper = pairedResult.items.first { $0.id == "keeper-0" }
        let firstCandidate = pairedResult.items.first { $0.id == "candidate-0" }
        XCTAssertEqual(firstKeeper?.duplicateGroup, firstCandidate?.duplicateGroup)
        XCTAssertEqual(firstKeeper?.isSuggestedKeeper, true)
        XCTAssertEqual(firstCandidate?.isSuggestedKeeper, false)

        let burst = (0..<4_000).map { index in
            FakePhotoLibrary.makeItem(id: "burst-\(index)", category: .exactDuplicates, createdAt: base.addingTimeInterval(1))
        }
        let burstResult = PhotoLibraryService.finalizePhotoCandidates(burst, fingerprints: [:])
        XCTAssertEqual(burstResult.items.count, burst.count)
        XCTAssertEqual(burstResult.items.filter(\.isSuggestedKeeper).map(\.id), ["burst-0"])
        XCTAssertEqual(Set(burstResult.items.compactMap(\.duplicateGroup)).count, 1)
        XCTAssertLessThanOrEqual(burstResult.operationCount, burst.count * 6)
    }

    private func waitUntil(_ predicate: () -> Bool) {
        let end = Date().addingTimeInterval(1)
        while !predicate() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(predicate())
    }
    private func waitUntilAsync(_ predicate: @escaping @MainActor () -> Bool) async {
        let clock = ContinuousClock(); let deadline = clock.now.advanced(by: .seconds(1))
        while !predicate() && clock.now < deadline { await Task.yield() }
        XCTAssertTrue(predicate())
    }
    private func isolatedDefaults() -> UserDefaults { let name = "ClearKeepTests.\(UUID())"; return UserDefaults(suiteName: name)! }
    private func isolatedStore() -> StoreService { StoreService(defaults: isolatedDefaults(), durableQuota: false, liveEntitlements: false) }
}

@MainActor final class FakeQuotaLedger: QuotaLedger {
    var quota = FreeQuota(items: 0, bytes: 0)
    let readError: QuotaLedgerError?; let writeError: QuotaLedgerError?
    var onRead: (() -> Void)?
    init(readError: QuotaLedgerError? = nil, writeError: QuotaLedgerError? = nil) { self.readError = readError; self.writeError = writeError }
    func read() throws -> FreeQuota { if let readError { throw readError }; let callback = onRead; onRead = nil; callback?(); return quota }
    func write(_ quota: FreeQuota) throws { if let writeError { throw writeError }; self.quota = quota }
}

@MainActor final class FakePhotoLibrary: PhotoLibraryServing {
    var access: LibraryAccess
    var unavailableAssetCount = 0
    var items: [ClearKeep.LibraryItem]
    var existing: Set<String>
    var manageAccessCalls = 0
    var requestAccessCalls = 0
    var scanCalls = 0
    var deepScanCalls = 0
    var deepScanProgress: DeepScanProgress?
    var deepCancelCheckpointCalls = 0
    var existingIdentifierQueries = 0
    var requestResult: LibraryAccess?
    var savedItems: [ClearKeep.LibraryItem]?
    var deleteRequests: [Set<String>] = []
    var liveProtectionItems: [ClearKeep.LibraryItem]?
    var suspendsScan: Bool
    var scanError: Error?
    var lastSuccessfulScanAt: Date?
    var nextSuccessfulScanAt: Date?
    enum DeleteBehavior { case succeed, partial, cancel, fail, noOp, cancelAfterExternalRemoval, failAfterExternalRemoval }
    let deleteBehavior: DeleteBehavior
    init(items: [ClearKeep.LibraryItem], access: LibraryAccess = .full, suspendsScan: Bool = false, deleteBehavior: DeleteBehavior = .succeed) {
        self.items = items; self.existing = Set(items.map(\.id)); self.access = access; self.suspendsScan = suspendsScan; self.deleteBehavior = deleteBehavior
    }
    static func makeItem(id: String, category: MediaCategory, favorite: Bool = false, createdAt: Date? = nil) -> ClearKeep.LibraryItem {
        ClearKeep.LibraryItem(id: id, category: category, createdAt: createdAt, pixelWidth: 100, pixelHeight: 100, duration: 0, estimatedBytes: 10, isFavorite: favorite, isEdited: false, isVideo: category == .largeVideos, duplicateGroup: nil)
    }
    var validationRevision = 0
    var validationIdentities: [String: String] = [:]
    func validationSnapshot(identifiers: Set<String>) -> LibraryValidationSnapshot? {
        guard access.permitsReading else { return nil }
        let live = Dictionary((liveProtectionItems ?? items).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        return .init(access: access, revision: validationRevision, identities: Dictionary(uniqueKeysWithValues: identifiers.intersection(existing).compactMap { id in
            live[id].map { (id, "\(validationIdentities[id] ?? "v1")|\($0.isFavorite)|\($0.isEdited)|\($0.pixelWidth)|\($0.pixelHeight)|\($0.duration)") }
        }))
    }
    func refreshAccess() {}
    func requestAccess() async -> LibraryAccess { requestAccessCalls += 1; access = requestResult ?? access; return access }
    func restoreCompletedScan() -> [ClearKeep.LibraryItem]? { savedItems }
    func manageAccess() { manageAccessCalls += 1 }
    func scanIncrementally(progress: @escaping (Int, Int) -> Void) async throws -> [ClearKeep.LibraryItem] {
        scanCalls += 1
        if suspendsScan { while true { try Task.checkCancellation(); await Task.yield() } }
        if let scanError { throw scanError }
        lastSuccessfulScanAt = nextSuccessfulScanAt ?? Date()
        progress(items.count, items.count); return items
    }
    func scanDeepSegment(retryUnavailable: Bool, progress: @escaping (DeepScanProgress) -> Void) async throws -> DeepScanSegment {
        deepScanCalls += 1
        progress(.init(phase: .running, checked: 1, pending: 1, unreadable: 0, technical: 0, totalKnown: true))
        while true { try Task.checkCancellation(); await Task.yield() }
    }
    func cancelDeepScanCheckpoint() { deepCancelCheckpointCalls += 1; deepScanProgress = nil }
    func thumbnail(identifier: String, targetSize: CGSize) async -> UIImage? { nil }
    func image(identifier: String) async -> UIImage? { nil }
    func playerItem(identifier: String) async -> AVPlayerItem? { nil }
    func existingIdentifiers(_ identifiers: Set<String>) -> Set<String> { existingIdentifierQueries += 1; return existing.intersection(identifiers) }
    func refreshedProtectionItems(_ items: [ClearKeep.LibraryItem]) -> [ClearKeep.LibraryItem] {
        guard let liveProtectionItems else { return items }
        let live = Dictionary(uniqueKeysWithValues: liveProtectionItems.map { ($0.id, $0) })
        return items.map { live[$0.id] ?? $0 }
    }
    func delete(identifiers: Set<String>) async throws {
        deleteRequests.append(identifiers)
        switch deleteBehavior {
        case .succeed: existing.subtract(identifiers)
        case .partial: if let first = identifiers.sorted().first { existing.remove(first) }
        case .cancel: throw NSError(domain: PHPhotosErrorDomain, code: 3072)
        case .fail: throw NSError(domain: PHPhotosErrorDomain, code: -1)
        case .noOp: break
        case .cancelAfterExternalRemoval, .failAfterExternalRemoval:
            existing.subtract(identifiers)
            throw NSError(domain: PHPhotosErrorDomain, code: deleteBehavior == .cancelAfterExternalRemoval ? 3072 : -1)
        }
    }
}

private enum TestStoreError: Error { case corrupt, writeFailed }

private final class CountingGroupCheckpointStore: ReviewCheckpointStoring {
    private let store = InMemoryReviewCheckpointStore()
    private(set) var saves = 0
    var resumeOffer: ReviewCheckpoint? { store.resumeOffer }
    func load() throws -> ReviewCheckpoint? { try store.load() }
    func save(_ checkpoint: ReviewCheckpoint) throws { try store.save(checkpoint); saves += 1 }
    func clear() throws { try store.clear() }
}

private final class FailingProtectedItemStore: ProtectedItemStoring {
    let readError: Error?
    let writeError: Error?
    init(readError: Error? = nil, writeError: Error? = nil) { self.readError = readError; self.writeError = writeError }
    func records() throws -> [ProtectedItemRecord] { if let readError { throw readError }; return [] }
    func upsert(_ record: ProtectedItemRecord) throws { if let writeError { throw writeError } }
    func removeUserSkipped(id: String) throws { if let writeError { throw writeError } }
    func reconcile(existingIDs: Set<String>) throws { if let readError { throw readError } }
}
