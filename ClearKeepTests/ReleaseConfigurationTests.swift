import XCTest
import Photos
import CryptoKit
@testable import ClearKeep

final class ReleaseConfigurationTests: XCTestCase {
    #if DEBUG
    func testPhysicalQAScopeRejectsForeignIDsEmptyOrOversizedScopesAndNeverAllowsDeletion() throws {
        let scope = try DeviceQAReadOnlyScope(identifiers: ["new-a", "new-b"])
        XCTAssertEqual(scope.permitted(["new-a", "existing-private"]), ["new-a"])
        XCTAssertTrue(scope.permitted(["existing-private"]).isEmpty)
        XCTAssertFalse(scope.allowsDeletion)
        let albums = try XCTUnwrap(PhotoAlbumAdapter.readOnlyQASnapshot(bundleID: "com.upupdays.stillmint.deviceqap0"))
        XCTAssertTrue(albums.fullAccess)
        XCTAssertTrue(albums.membersByAlbumID.isEmpty && albums.titlesByAlbumID.isEmpty)
        XCTAssertNil(PhotoAlbumAdapter.readOnlyQASnapshot(bundleID: "com.upupdays.stillmint"))
        XCTAssertThrowsError(try DeviceQAReadOnlyScope(identifiers: []))
        XCTAssertThrowsError(try DeviceQAReadOnlyScope(identifiers: Set((0...100).map(String.init))))
        XCTAssertThrowsError(try DeviceQAReadOnlyScope(identifiers: [""]))
        XCTAssertTrue(DeviceQAReadOnlyScope.authorized(bundleID: "com.upupdays.stillmint.deviceqap0", flag: "1", physical: true, hostSession: "deviceqa-p0-readonly-host"))
        XCTAssertFalse(DeviceQAReadOnlyScope.authorized(bundleID: "com.upupdays.stillmint", flag: "1", physical: true, hostSession: "deviceqa-p0-readonly-host"))
        XCTAssertFalse(DeviceQAReadOnlyScope.authorized(bundleID: "com.upupdays.stillmint.deviceqap0", flag: nil, physical: true, hostSession: "deviceqa-p0-readonly-host"))
        XCTAssertFalse(DeviceQAReadOnlyScope.authorized(bundleID: "com.upupdays.stillmint.deviceqap0", flag: "1", physical: false, hostSession: "deviceqa-p0-readonly-host"))
    }
    #endif
    func testSuccessfulScanDateIsIndependentOfCheckpointWriteDateAndLegacyCacheRemainsUnknown() throws {
        var checkpoint = ScanCheckpoint()
        checkpoint.updatedAt = Date(timeIntervalSince1970: 1_000)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(checkpoint)) as? [String: Any])
        legacy.removeValue(forKey: "lastSuccessfulScanAt")
        let restored = try JSONDecoder().decode(ScanCheckpoint.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(restored.lastSuccessfulScanAt)
        checkpoint.lastSuccessfulScanAt = Date(timeIntervalSince1970: 200)
        let roundTrip = try JSONDecoder().decode(ScanCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        XCTAssertEqual(roundTrip.lastSuccessfulScanAt, Date(timeIntervalSince1970: 200))
        XCTAssertEqual(roundTrip.updatedAt, Date(timeIntervalSince1970: 1_000))
    }

    func testDeepJobJournalRoundTripsAtomicallyAndOverwritesOnlySameLaneAndIdentifier() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StillmintJournalTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = DeepScanJobJournal(directory: root.appendingPathComponent("journal", isDirectory: true))
        let first = DeepScanJobRecord(scope: "scope-a", lane: "photoExact", id: "synthetic/one", identity: "version-a", state: .unreadable)
        try journal.record(first)
        XCTAssertEqual(journal.records(), [first])

        let proof = Data(SHA256.hash(data: Data("complete synthetic contents".utf8))).base64EncodedString()
        let completed = DeepScanJobRecord(scope: "scope-a", lane: "photoExact", id: first.id, identity: "version-b", state: .checked, digest: proof)
        try journal.record(completed)
        XCTAssertEqual(journal.records(), [completed], "A second record for the same job replaces the previous state instead of duplicating it")
        let otherLane = DeepScanJobRecord(scope: "scope-a", lane: "photoVisual", id: first.id, identity: "version-b", state: .technical)
        try journal.record(otherLane)
        XCTAssertEqual(Set(journal.records().map(\.lane)), ["photoExact", "photoVisual"])
        XCTAssertEqual(journal.records().count, 2)
        let files = try FileManager.default.contentsOfDirectory(at: journal.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2, "Completed atomic writes leave only the final small job records")
        XCTAssertTrue(files.allSatisfy { $0.pathExtension == "json" && $0.deletingPathExtension().lastPathComponent.count == 64 })
        XCTAssertEqual(try journal.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let reopened = DeepScanJobJournal(directory: journal.directory)
        XCTAssertEqual(Set(reopened.records().map(\.lane)), ["photoExact", "photoVisual"])
        journal.clear()
        XCTAssertTrue(reopened.records().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.directory.path))
    }

    func testDeepJobRecordsRejectStaleScopeIdentityVersionAndMissingCompletedProof() {
        let scoped = DeepScanJobRecord(scope: "scope-a", lane: "videoExact", id: "synthetic-one", identity: "version-a", state: .checked, digest: "a-complete-resource-digest")
        XCTAssertTrue(scoped.isCurrent(scope: "scope-a", identities: [scoped.id: scoped.identity]))
        XCTAssertFalse(scoped.isCurrent(scope: "scope-b", identities: [scoped.id: scoped.identity]))
        XCTAssertFalse(scoped.isCurrent(scope: "scope-a", identities: [scoped.id: "version-b"]))
        XCTAssertFalse(scoped.isCurrent(scope: "scope-a", identities: [:]))
        var obsolete = scoped; obsolete.version += 1
        XCTAssertFalse(obsolete.isCurrent(scope: scoped.scope, identities: [scoped.id: scoped.identity]))
        for lane in ["photoExact", "videoExact", "photoVisual", "videoVisual", "unsupported"] {
            var missingProof = DeepScanJobRecord(scope: "scope-a", lane: lane, id: scoped.id, identity: scoped.identity, state: .checked)
            XCTAssertFalse(missingProof.isCurrent(scope: "scope-a", identities: [scoped.id: scoped.identity]), "A checked marker alone is not a completed \(lane) proof")
            missingProof.digest = ""
            XCTAssertFalse(missingProof.isCurrent(scope: "scope-a", identities: [scoped.id: scoped.identity]))
        }
        let pendingLarge = DeepScanJobRecord(scope: "scope-a", lane: "videoExact", id: scoped.id, identity: scoped.identity, state: .deferredLarge)
        XCTAssertTrue(pendingLarge.isCurrent(scope: "scope-a", identities: [scoped.id: scoped.identity]))
        var coverage = DeepScanWork(version: DeepScanWork.currentVersion, scope: scoped.scope)
        coverage.states["videoExact:\(scoped.id)"] = pendingLarge.state
        XCTAssertEqual(coverage.coverage(jobs: ["videoExact:\(scoped.id)"], phase: .paused).checked, 0)
        XCTAssertEqual(coverage.coverage(jobs: ["videoExact:\(scoped.id)"], phase: .paused).pending, 1)
    }

    func testDeepJobJournalSkipsCorruptOversizedAndNonRecordFilesWithoutLosingValidJob() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StillmintJournalTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = DeepScanJobJournal(directory: root)
        let valid = DeepScanJobRecord(scope: "scope-a", lane: "videoVisual", id: "synthetic-one", identity: "version-a", state: .technical)
        try journal.record(valid)
        try Data("{incomplete".utf8).write(to: root.appendingPathComponent("broken.json"), options: .atomic)
        try Data(repeating: 0x20, count: 128 * 1_024 + 1).write(to: root.appendingPathComponent("oversized.json"), options: .atomic)
        try Data("not a job".utf8).write(to: root.appendingPathComponent("ignored.txt"), options: .atomic)
        try JSONEncoder().encode(valid).write(to: root.appendingPathComponent(".unfinished.json"), options: .atomic)
        XCTAssertEqual(journal.records(), [valid])
        XCTAssertTrue(valid.isCurrent(scope: "scope-a", identities: [valid.id: valid.identity]))
    }

    func testDeepJobJournalCannotTreatPartialStreamAsCompletedExactProof() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StillmintJournalTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = DeepScanJobJournal(directory: root)
        let chunk = Data("small synthetic stream".utf8)
        var stream = StreamedResourceDigest(byteLimit: Int64(chunk.count * 2))
        XCTAssertTrue(stream.append(chunk))
        let partial = DeepScanJobRecord(scope: "scope-a", lane: "videoExact", id: "synthetic-one", identity: "version-a", state: .checked, digest: stream.finish(completeEOF: false))
        try journal.record(partial)
        XCTAssertFalse(try XCTUnwrap(journal.records().first).isCurrent(scope: partial.scope, identities: [partial.id: partial.identity]))
        let complete = DeepScanJobRecord(scope: partial.scope, lane: partial.lane, id: partial.id, identity: partial.identity, state: .checked, digest: stream.finish(completeEOF: true))
        try journal.record(complete)
        let restarted = try XCTUnwrap(journal.records().first)
        XCTAssertTrue(restarted.isCurrent(scope: complete.scope, identities: [complete.id: complete.identity]))
        XCTAssertEqual(restarted.digest, Data(SHA256.hash(data: chunk)).base64EncodedString())
        XCTAssertEqual(journal.records().count, 1)
    }

    func testDeepCoverageDistinguishesPendingUnreadableTechnicalAndCheckedAcrossRestart() throws {
        let work = DeepScanWork(version: 1, scope: "fixture")
        var progress = work
        let jobs = (0..<5).map { "video:\($0)" }
        progress.states[jobs[0]] = .checked
        progress.states[jobs[1]] = .unreadable
        progress.states[jobs[2]] = .technical
        progress.states[jobs[3]] = .deferredLarge
        let restored = try JSONDecoder().decode(DeepScanWork.self, from: JSONEncoder().encode(progress))
        let coverage = restored.coverage(jobs: Set(jobs), phase: .running)
        XCTAssertEqual(coverage.checked, 1)
        XCTAssertEqual(coverage.unreadable, 1)
        XCTAssertEqual(coverage.technical, 1)
        XCTAssertEqual(coverage.pending, 2)
        XCTAssertEqual(restored.ordered(jobs, retryUnavailable: true), [jobs[4], jobs[1], jobs[2]])
        XCTAssertEqual(restored.ordered(jobs, retryUnavailable: false), [jobs[4]])
        XCTAssertEqual(restored.largeJobs(jobs), [jobs[3]])
    }

    func testDeepExplicitRetryClearsPersistedFailuresButAutomaticSlicesDoNotRepeatThem() throws {
        let jobs = ["photoVisual:one", "videoVisual:two", "photoExact:done", "videoExact:large", "photoVisual:pending"]
        var saved = DeepScanWork(version: 1, scope: "fixture")
        saved.states = [jobs[0]: .technical, jobs[1]: .unreadable, jobs[2]: .checked, jobs[3]: .deferredLarge]
        var work = try JSONDecoder().decode(DeepScanWork.self, from: JSONEncoder().encode(saved))
        for job in work.ordered(jobs, retryUnavailable: true) { work.states.removeValue(forKey: job) }
        XCTAssertEqual(work.ordered(jobs, retryUnavailable: false), [jobs[0], jobs[1], jobs[4]])
        XCTAssertEqual(work.states[jobs[2]], .checked)
        XCTAssertEqual(work.states[jobs[3]], .deferredLarge)
        work.states[jobs[0]] = .technical
        work.states[jobs[1]] = .unreadable
        work.states[jobs[4]] = .checked
        XCTAssertTrue(work.ordered(jobs, retryUnavailable: false).isEmpty, "Automatic segments must not endlessly retry failed work")
    }

    func testDeepLargeSHARequiresEOFUnderCapAndCanReadMoreThan256MiB() throws {
        let testChunk = Data(repeating: 0x33, count: 1024 * 1024)
        let cap = Int64(512 * 1024 * 1024)
        var resource = StreamedResourceDigest(byteLimit: cap)
        var reference = SHA256()
        for _ in 0..<257 {
            XCTAssertTrue(resource.append(testChunk))
            reference.update(data: testChunk)
        }
        XCTAssertNil(resource.finish(completeEOF: false))
        XCTAssertEqual(resource.finish(completeEOF: true), Data(reference.finalize()).base64EncodedString())
        var limited = StreamedResourceDigest(byteLimit: 256 * 1024 * 1024)
        for _ in 0..<256 { XCTAssertTrue(limited.append(testChunk)) }
        XCTAssertFalse(limited.append(testChunk))
        XCTAssertNil(limited.finish(completeEOF: true), "Incomplete cap hit cannot masquerade as EOF")
    }

    func testDeepCheckpointScopeInvalidationKeepsUnchangedJobsWithoutLeakingRestrictedCounts() throws {
        var checkpoint = ScanCheckpoint()
        checkpoint.analyzedIdentifiers = ["stable", "removed"]
        checkpoint.modificationIdentities = ["stable": "v1", "removed": "v1"]
        checkpoint.deepScan = DeepScanWork(version: 1, scope: "old")
        checkpoint.deepScan?.states["photoExact:stable"] = .checked
        checkpoint.deepScan?.states["photoExact:removed"] = .unreadable
        checkpoint.reconcile(currentIdentifiers: ["stable"])
        let actual = try XCTUnwrap(checkpoint.deepScan)
        XCTAssertEqual(actual.states, ["photoExact:stable": .checked])
        XCTAssertEqual(actual.coverage(jobs: ["photoExact:stable"], phase: .needsReview).unreadable, 0)
        XCTAssertTrue(checkpoint.needsAnalysis(identifier: "stable", modificationIdentity: "v2"))
        XCTAssertTrue(checkpoint.deepScan?.states.isEmpty == true)
    }

    func testDeepFairLaneCursorSurvivesCheckpointAndDoesNotRestartAtPhotoLane() throws {
        var work = DeepScanWork(version: 1, scope: "fixture")
        XCTAssertEqual(work.nextLane(laneCount: 5), 0)
        XCTAssertEqual(work.nextLane(laneCount: 5), 1)
        var reloaded = try JSONDecoder().decode(DeepScanWork.self, from: JSONEncoder().encode(work))
        XCTAssertEqual((0..<5).map { _ in reloaded.nextLane(laneCount: 5) }, [2, 3, 4, 0, 1])
    }

    func testMalformedDeepSectionDoesNotThrowAwayQuickIndex() throws {
        var checkpoint = ScanCheckpoint()
        checkpoint.fingerprints = ["safe": "confirmed"]
        let clean = try JSONEncoder().encode(checkpoint)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: clean) as? [String: Any])
        json["deepScan"] = ["scope": ["not-a-valid-checkpoint"]]
        let broken = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(ScanCheckpoint.self, from: broken)
        XCTAssertEqual(decoded.fingerprints, checkpoint.fingerprints)
        XCTAssertNil(decoded.deepScan)
    }

    func testProtectionMetadataNeverFetchesWithoutGrantedReadPermissionAndPreservesUnknownItems() {
        let item = metadataItem()
        for status in [PHAuthorizationStatus.notDetermined, .denied, .restricted] {
            var fetches = 0
            let result = PhotoMetadataReadAdapter.refresh([item], authorization: status) { fetches += 1; return [] }
            XCTAssertEqual(fetches, 0)
            XCTAssertEqual(result, [item], "Inaccessible is unknown, not confirmed missing")
        }
    }

    func testEmptyProtectionMetadataNeverInvokesPhotoKitEvenWithPermission() {
        for status in [PHAuthorizationStatus.authorized, .limited] {
            var fetches = 0
            let result = PhotoMetadataReadAdapter.refresh([], authorization: status) { fetches += 1; return [] }
            XCTAssertEqual(fetches, 0)
            XCTAssertTrue(result.isEmpty)
        }
    }

    func testAuthorizedMetadataRefreshesProtectionWithoutChangingReviewGrouping() {
        let item = metadataItem()
        var changed = metadataItem(favorite: true)
        changed = ClearKeep.LibraryItem(id: changed.id, category: .exactDuplicates, createdAt: nil, pixelWidth: 800, pixelHeight: 600, duration: 0, estimatedBytes: 20, isFavorite: true, isEdited: true, isVideo: false, duplicateGroup: nil)
        for status in [PHAuthorizationStatus.authorized, .limited] {
            var fetches = 0
            let result = PhotoMetadataReadAdapter.refresh([item], authorization: status) { fetches += 1; return [changed] }
            XCTAssertEqual(fetches, 1)
            XCTAssertEqual(result.first?.pixelWidth, 800)
            XCTAssertEqual(result.first?.isFavorite, true)
            XCTAssertEqual(result.first?.isEdited, true)
            XCTAssertEqual(result.first?.duplicateGroup, item.duplicateGroup)
            XCTAssertEqual(result.first?.category, item.category)
        }
    }

    private func metadataItem(favorite: Bool = false) -> ClearKeep.LibraryItem {
        ClearKeep.LibraryItem(id: "private-fixture", category: .similar, createdAt: nil, pixelWidth: 100, pixelHeight: 100, duration: 0, estimatedBytes: 10, isFavorite: favorite, isEdited: false, isVideo: false, duplicateGroup: "group")
    }

    // MARK: Official website routing
    func testOfficialWebsiteRoutesAllFourPagesInEachAppLanguage() throws {
        for language in ["en", "zh-Hans", "de", "es", "fr", "ja", "ko"] {
            for page in LegalLinks.Page.allCases {
                let url = try XCTUnwrap(LegalLinks.url(for: page, preferredLanguages: [language], configuredBaseURL: "https://stillmint.upupdays.com/"))
                let expectedPath = "/" + language + "/" + (page == .website ? "" : page.rawValue + "/")
                XCTAssertEqual(url.absoluteString, "https://stillmint.upupdays.com" + expectedPath)
            }
        }
    }

    func testOfficialWebsiteUsesAppLanguageAndSupportedPreferenceFallback() throws {
        let cases: [([String], String)] = [
            (["de-DE"], "de"), (["fr_CA"], "fr"), (["ES-mx"], "es"),
            (["ja-JP"], "ja"), (["ko-KR"], "ko"), (["zh-Hans-CN"], "zh-Hans"),
            (["zh-CN"], "zh-Hans"), (["zh-SG"], "zh-Hans"),
            (["zh-Hant-TW", "fr"], "fr"), (["pt-BR", "ko"], "ko"),
            (["unsupported"], "en"), ([], "en"), (["en-AU", "de"], "en")
        ]
        for (preferences, expected) in cases {
            let url = try XCTUnwrap(LegalLinks.url(for: .privacy, preferredLanguages: preferences, configuredBaseURL: "https://stillmint.upupdays.com"))
            XCTAssertEqual(url.path, "/" + expected + "/privacy", "App language preferences: \(preferences)")
        }
    }

    func testOfficialWebsiteRejectsUnconfiguredOrAmbiguousBaseWithoutFallbackSite() {
        let invalid: [String?] = [nil, "", "$(CK_WEBSITE_URL)", "https://YOUR-DOMAIN.example", "http://stillmint.upupdays.com", "https://stillmint.upupdays.com/old-privacy/", "https://stillmint.upupdays.com/?redirect=other", "https://user:pass@stillmint.upupdays.com", "https://stillmint.upupdays.com/#fragment"]
        for base in invalid {
            XCTAssertNil(LegalLinks.url(for: .support, preferredLanguages: ["ja"], configuredBaseURL: base), base ?? "nil")
        }
    }
    // MARK: Compiled website configuration

    func testCompiledAppPolicyURLsMatchVerifiedPublicPages() throws {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CKWebsiteURL") as? String, "https://stillmint.upupdays.com")
        for legacyKey in ["CKPrivacyPolicyURL", "CKTermsOfUseURL", "CKSupportURL"] {
            XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: legacyKey), "Old independent page settings must not override the common website origin")
        }
        let pages: [(LegalLinks.Page, URL?)] = [(.website, LegalLinks.website), (.privacy, LegalLinks.privacy), (.terms, LegalLinks.terms), (.support, LegalLinks.support)]
        for (page, link) in pages {
            let url = try XCTUnwrap(link, "The compiled app must configure its published \(page) page")
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "stillmint.upupdays.com")
            let components = url.pathComponents.filter { $0 != "/" }
            XCTAssertTrue(["en", "zh-Hans", "de", "es", "fr", "ja", "ko"].contains(try XCTUnwrap(components.first)))
            XCTAssertEqual(Array(components.dropFirst()), page == .website ? [] : [page.rawValue])
        }
    }

    func testCoverageSnapshotCannotBePresentedAfterPermissionOrLibraryRevisionChanges() {
        let coverage = ScanCoverage(metadataReviewedCount: 2, accessibleItemCount: 2, eligibleExactIDs: ["a"], fingerprintedIDs: ["a"], recordedAccess: .full, libraryRevision: 7)
        XCTAssertTrue(coverage.isCurrent(access: .full, libraryRevision: 7))
        XCTAssertFalse(coverage.isCurrent(access: .limited, libraryRevision: 7))
        XCTAssertFalse(coverage.isCurrent(access: .denied, libraryRevision: 7))
        XCTAssertFalse(coverage.isCurrent(access: .full, libraryRevision: 8))
    }

    func testCoverageExcludesEditedOrNoLongerAccessibleCachedFingerprints() {
        var checkpoint = ScanCheckpoint()
        checkpoint.analyzedIdentifiers = ["edited", "unchanged", "removed"]
        checkpoint.modificationIdentities = ["edited": "v1", "unchanged": "v1", "removed": "v1"]
        checkpoint.fingerprints = ["edited": "old-content", "unchanged": "current-content", "removed": "old-content"]
        XCTAssertTrue(checkpoint.needsAnalysis(identifier: "edited", modificationIdentity: "v2"))
        XCTAssertFalse(checkpoint.needsAnalysis(identifier: "unchanged", modificationIdentity: "v1"))
        checkpoint.reconcile(currentIdentifiers: ["edited", "unchanged"])
        let coverage = ScanCoverage(metadataReviewedCount: 2, accessibleItemCount: 2, eligibleExactIDs: ["edited", "unchanged"], fingerprintedIDs: Set(checkpoint.fingerprints.keys))
        XCTAssertEqual(coverage.exactCheckedCount, 1)
        XCTAssertEqual(coverage.exactRemainingCount, 1)
    }

    func testScanCoverageCountsOnlyCurrentEligibleFingerprintsAndDisclosesRemainingWork() {
        let coverage = ScanCoverage(metadataReviewedCount: 7_000, accessibleItemCount: 7_000, eligibleExactIDs: ["current", "pending"], fingerprintedIDs: ["current", "removed-cache", "not-eligible"])
        XCTAssertEqual(coverage.exactCheckedCount, 1)
        XCTAssertEqual(coverage.exactCandidateCount, 2)
        XCTAssertEqual(coverage.exactRemainingCount, 1)
        XCTAssertEqual(coverage.newHashLimit, 500)
        XCTAssertTrue(coverage.contentSummary.contains("1 of 2"))
        XCTAssertTrue(coverage.contentSummary.contains("500"))
        XCTAssertTrue(coverage.contentSummary.localizedCaseInsensitiveContains("not a complete"))
    }

    func testScanCoverageDoesNotTreatMetadataProgressOrAnEmptyCandidateSetAsContentCompleteness() {
        let coverage = ScanCoverage(metadataReviewedCount: 700, accessibleItemCount: 7_000, eligibleExactIDs: [], fingerprintedIDs: ["old"])
        XCTAssertEqual(coverage.exactCheckedCount, 0)
        XCTAssertEqual(coverage.exactRemainingCount, 0)
        // The runner fixes en_US; locale-aware grouping is part of the visible contract.
        XCTAssertEqual(coverage.metadataSummary, "Metadata checked: 700 of 7,000 accessible items.", coverage.metadataSummary)
        XCTAssertTrue(coverage.contentSummary.localizedCaseInsensitiveContains("not a complete"))
    }

    func testLegalLinksRejectMissingPlaceholdersAndUnsafeDestinations() {
        let invalid: [String?] = [nil, "", "$(CK_SUPPORT_URL)", "https://YOUR-DOMAIN.example/support", "https://example.com/support", "http://apple.com/privacy", "https:///missing", "https://localhost/support", "https://127.0.0.1/support", "https://host.invalid/support", "https://user:pass@apple.com/support", "https://apple.com/#placeholder"]
        for value in invalid {
            XCTAssertNil(LegalLinks.validatedURL(value), value ?? "nil")
        }
    }

    func testLegalLinksAcceptConfiguredPublicHTTPSWithoutInventingFallback() {
        XCTAssertEqual(LegalLinks.validatedURL("https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")?.scheme, "https")
        XCTAssertNil(LegalLinks.validatedURL(nil))
    }
}
