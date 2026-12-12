import XCTest
import UIKit
import Photos
import Vision
@testable import ClearKeep

final class VisionSimilarityAdapterTests: XCTestCase {
    func testDeepCompletionRequiresVersionScopeCoverageSearchAndMeasuredReferences() throws {
        var work = DeepScanWork(version: 1, scope: "scope")
        work.progress = .init(phase: .completed, checked: 1, pending: 0, unreadable: 0, technical: 0, totalKnown: true, comparisonPending: 0)
        let jobs: Set<String> = ["photoVisual:a"]
        work.states = ["photoVisual:a": .checked]
        func restored(_ value: DeepScanWork, scope: String = "scope", photos: [String] = ["a"], searched: [String] = ["a"], available: Bool = true) -> DeepScanProgress? {
            value.restoredProgress(scope: scope, jobs: jobs, photos: photos, videos: [], searchedPhotos: searched, searchedVideos: [], identities: ["a": "v1"], featureAvailable: { _ in available })
        }
        XCTAssertEqual(restored(work)?.phase, .needsReview, "Legacy completed is not global completion evidence")
        work.completion = .init(algorithm: DeepScanCompletion.algorithm, extraction: DeepPhotoFeatureStore.extractionVersion, scope: "scope", jobs: jobs, eligiblePhotos: ["a"], eligibleVideos: [])
        work.photoFeatureReferences = ["a": DeepPhotoFeatureStore.key(id: "a", identity: "v1")]
        work.photoSearch = .init(algorithm: VisionSimilarityAdapter.globalAlgorithm, scope: "scope", orderedIDs: ["a"])
        work.videoSearch = .init(algorithm: "video-global-anchor-v2", scope: "scope", orderedIDs: [])
        XCTAssertEqual(restored(work)?.phase, .needsReview, "Having a search is not completing it")
        XCTAssertNil(work.photoSearch?.nextPair(ready: ["a"], terminal: []))
        XCTAssertEqual(restored(work)?.phase, .completed)
        XCTAssertEqual(restored(work, scope: "changed")?.phase, .needsReview)
        XCTAssertEqual(restored(work, photos: [])?.phase, .needsReview, "New protection changes candidate scope")
        XCTAssertEqual(restored(work, searched: ["a", "missing"])?.phase, .needsReview)
        XCTAssertEqual(restored(work, available: false)?.phase, .needsReview)
        var changed = work; changed.completion?.extraction = "old"
        XCTAssertEqual(restored(changed)?.phase, .needsReview)
        changed = work; changed.completion?.algorithm = "old"
        XCTAssertEqual(restored(changed)?.phase, .needsReview)
        changed = work; changed.version = 999
        XCTAssertEqual(restored(changed)?.phase, .needsReview)
        changed = work; changed.progress?.comparisonPending = 1
        XCTAssertEqual(restored(changed)?.phase, .needsReview)
        changed = work; changed.states.removeValue(forKey: "photoVisual:a")
        XCTAssertEqual(restored(changed)?.phase, .needsReview)
        let decoded = try JSONDecoder().decode(DeepScanWork.self, from: JSONEncoder().encode(work))
        XCTAssertEqual(restored(decoded)?.phase, .completed)
    }

    func testDeepEmptyScopeCanCompleteAndPendingComparisonNeverCompletes() {
        var work = DeepScanWork(version: 1, scope: "empty")
        work.progress = .init(phase: .completed, checked: 0, pending: 0, unreadable: 0, technical: 0, totalKnown: true, comparisonPending: 0)
        work.completion = .init(algorithm: DeepScanCompletion.algorithm, extraction: DeepPhotoFeatureStore.extractionVersion, scope: "empty", jobs: [], eligiblePhotos: [], eligibleVideos: [])
        work.photoFeatureReferences = [:]
        work.photoSearch = .init(algorithm: VisionSimilarityAdapter.globalAlgorithm, scope: "empty", orderedIDs: [])
        work.videoSearch = .init(algorithm: "video-global-anchor-v2", scope: "empty", orderedIDs: [])
        XCTAssertEqual(work.restoredProgress(scope: "empty", jobs: [], photos: [], videos: [], searchedPhotos: [], searchedVideos: [], identities: [:], featureAvailable: { _ in false })?.phase, .completed)
        XCTAssertEqual(work.coverage(jobs: [], phase: .completed, comparisonPending: 1).phase, .running)
    }

    func testLocalVisualDiagnosticsAreAggregateAndPersistOnlyWhenExplicitlyEnabled() throws {
        let suite = "Stillmint.Diagnostics.Test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var summary = LocalVisionDiagnostics()
        summary.includeCandidates(9, defaults: defaults); summary.record(distance: 0.1, defaults: defaults)
        summary.publish(to: defaults)
        XCTAssertNil(defaults.data(forKey: LocalVisionDiagnostics.summaryKey))
        LocalVisionDiagnostics.setEnabled(true, to: defaults)
        summary.includeCandidates(2, defaults: defaults)
        for distance: Float in [0.1, 0.4, 0.8, 1.1] { summary.record(distance: distance, defaults: defaults) }
        summary.record(distance: nil, defaults: defaults); summary.publish(to: defaults)
        let data = try XCTUnwrap(defaults.data(forKey: LocalVisionDiagnostics.summaryKey))
        let result = try JSONDecoder().decode(LocalVisionDiagnostics.self, from: data)
        XCTAssertEqual(result.candidates, 2)
        XCTAssertEqual(result.comparisonSuccess, 4); XCTAssertEqual(result.comparisonFailure, 1); XCTAssertEqual(result.distanceRanges, [1,1,1,1])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["version", "candidates", "comparisonSuccess", "comparisonFailure", "distanceRanges"])
        LocalVisionDiagnostics.setEnabled(false, to: defaults)
        XCTAssertNil(defaults.data(forKey: LocalVisionDiagnostics.summaryKey))
        summary.record(distance: 0.1, defaults: defaults)
        LocalVisionDiagnostics.setEnabled(true, to: defaults)
        summary.record(distance: 0.2, defaults: defaults); summary.publish(to: defaults)
        let restarted = try JSONDecoder().decode(LocalVisionDiagnostics.self, from: XCTUnwrap(defaults.data(forKey: LocalVisionDiagnostics.summaryKey)))
        XCTAssertEqual(restarted.comparisonSuccess, 1); XCTAssertEqual(restarted.candidates, 0)
    }

    @MainActor
    func testQuickActualAdapterCrossBoundaryInvalidatesOldCacheAndHonorsAnchorTime() async throws {
        let image = fixture(alternate: false)
        let values = [("a", 2.7), ("b", 3.58), ("c", 5.58), ("d", 7.0)].map { id, seconds in
            CKMediaCandidate(id: id, kind: .photo, createdAt: Date(timeIntervalSince1970: 1_000_000_002 + seconds), pixelWidth: 384, pixelHeight: 384)
        }
        let identities = Dictionary(uniqueKeysWithValues: values.map { ($0.id, "v1") })
        let old = VisionBucketSnapshot(algorithm: "vision-anchor-v1/2/0.18", identities: identities, clusters: [], unavailableIDs: [])
        let adapter = VisionSimilarityAdapter()
        let result = try await adapter.analyze(values, identities: identities, cached: ["333333334-10": old], thumbnailData: { _ in image })
        XCTAssertEqual(result.clusters.map(\.memberIDs), [["a", "b", "c"]])
        XCTAssertTrue(result.buckets.values.allSatisfy { $0.algorithm.hasPrefix("vision-near-anchor-v2/") })
        XCTAssertEqual(result.analyzedCount, 4, "A legacy cache cannot hide a previously unexamined boundary pair")
        let shifted = zip(values, [2.7, 4.7, 6.7, 8.7]).map { item, seconds in
            CKMediaCandidate(id: item.id, kind: item.kind, createdAt: Date(timeIntervalSince1970: 1_000_000_002 + seconds), pixelWidth: item.pixelWidth, pixelHeight: item.pixelHeight)
        }
        let changedTime = try await adapter.analyze(shifted, identities: identities, cached: result.buckets, thumbnailData: { _ in image })
        XCTAssertEqual(changedTime.analyzedCount, 4, "Timing changes invalidate cached membership even when modification identities are unchanged")
        XCTAssertEqual(changedTime.clusters.map(\.memberIDs), [["a", "b"], ["c", "d"]])
    }

    func testQuickRecallsCrossBucketSingletonsWithoutTimeChainOrUnrelatedMatch() {
        let origin = 1_000_000_002.0 // divisible by three
        func item(_ id: String, _ time: Double) -> CKMediaCandidate {
            .init(id: id, kind: .photo, createdAt: Date(timeIntervalSince1970: origin + time), pixelWidth: 3024, pixelHeight: 4032)
        }
        for gap in [0.880, 1.326] {
            let values = [item("a", 2.7), item("b", 2.7 + gap)]
            XCTAssertTrue(VisionSimilarityAdapter.candidateBuckets(values).values.contains { Set($0.map(\.id)) == ["a", "b"] })
            XCTAssertEqual(SimilarityEngine.group(candidates: values, threshold: 0.18) { _, _ in 0.1 }.first?.memberIDs, ["a", "b"])
            XCTAssertTrue(SimilarityEngine.group(candidates: values, threshold: 0.18) { _, _ in 0.8 }.isEmpty)
        }
        let chain = [item("a", 2.7), item("b", 4.7), item("c", 6.7)]
        let groups = SimilarityEngine.group(candidates: chain, threshold: 0.18) { _, _ in 0.1 }
        XCTAssertEqual(groups.map(\.memberIDs), [["a", "b"]], "Every group member must remain within three seconds of its own anchor")
    }

    func test_globalRepresentativeCursorDoesNotDropEarlierAnchorsAcrossBudgetAndRestart() throws {
        let ids = (0..<65).map { String(format: "item-%03d", $0) } + ["z-copy"]
        var search = DeepRepresentativeSearch(algorithm: "v3", scope: "scope", orderedIDs: ids)
        var pairs = 0
        while !search.complete {
            var count = 0
            while count < 7, let pair = search.nextPair(ready: Set(ids), terminal: []) {
                search.record(matches: pair.anchor == "item-000" && pair.candidate == "z-copy")
                pairs += 1; count += 1
            }
            search = try JSONDecoder().decode(DeepRepresentativeSearch.self, from: JSONEncoder().encode(search))
            XCTAssertTrue(search.isCurrent(algorithm: "v3", scope: "scope", ids: ids))
        }
        XCTAssertEqual(pairs, 2081)
        XCTAssertEqual(search.clusteredIDs, [["item-000", "z-copy"]])
        XCTAssertFalse(search.isCurrent(algorithm: "v3", scope: "edited", ids: ids))
        XCTAssertFalse(search.isCurrent(algorithm: "v3", scope: "scope", ids: ids + ["added"]))
    }

    func test_globalRepresentativeWaitsForFeaturesAndSkipsTerminalFailureWithoutChainMerge() {
        let ids = ["a", "b", "bad", "c"]
        var search = DeepRepresentativeSearch(algorithm: "v3", scope: "s", orderedIDs: ids)
        XCTAssertNil(search.nextPair(ready: ["a"], terminal: ["bad"]))
        XCTAssertEqual(search.remaining, 3)
        let first = search.nextPair(ready: Set(ids), terminal: ["bad"])
        XCTAssertEqual(first?.anchor, "a"); XCTAssertEqual(first?.candidate, "b")
        search.record(matches: true)
        let second = search.nextPair(ready: Set(ids), terminal: ["bad"])
        XCTAssertEqual(second?.anchor, "a"); XCTAssertEqual(second?.candidate, "c")
        search.record(matches: false)
        XCTAssertNil(search.nextPair(ready: Set(ids), terminal: ["bad"]))
        XCTAssertTrue(search.complete)
        XCTAssertEqual(search.clusteredIDs, [["a", "b"]], "B≈C cannot chain C into A's group without A≈C")
    }

    func test_deepFeatureFilesBoundMemoryAndRejectCorruptOrWrongIdentity() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = DeepPhotoFeatureStore(directory: folder, capacity: 2)
        let value = DeepPhotoFeature(observation: Data([1,2,3]), sourceDigest: Data(repeating: 1, count: 32), pixelDigest: Data(repeating: 2, count: 32))
        let keys = (0..<4).map { DeepPhotoFeatureStore.key(id: "photo-\($0)", identity: "v1") }
        for key in keys { try cache.put(value, key: key) }
        XCTAssertEqual(cache.cachedCount, 2)
        XCTAssertEqual(cache.get(keys[0]), value)
        XCTAssertEqual(cache.cachedCount, 2)
        XCTAssertNil(cache.get(DeepPhotoFeatureStore.key(id: "photo-0", identity: "v2")))
        let fresh = DeepPhotoFeatureStore(directory: folder)
        try Data("broken".utf8).write(to: folder.appendingPathComponent(keys[0] + ".json"))
        XCTAssertNil(fresh.get(keys[0]))
        XCTAssertNil(fresh.get("../anything"))
    }

    func test_explicitRetryReopensCompletedRepresentativeSearchButAutomaticSliceDoesNot() {
        var search = DeepRepresentativeSearch(algorithm: "a", scope: "s", orderedIDs: ["a", "recovered"])
        XCTAssertNil(search.nextPair(ready: ["a"], terminal: ["recovered"]))
        XCTAssertTrue(search.complete)
        var work = DeepScanWork(version: 1, scope: "s")
        work.states = ["photoVisual:a": .checked, "photoVisual:recovered": .technical, "videoVisual:recovered": .unreadable]
        work.photoSearch = search; work.videoSearch = search
        XCTAssertEqual(work.ordered(["photoVisual:recovered"], retryUnavailable: false), [])
        XCTAssertTrue(work.photoSearch!.complete)
        work.resetExplicitRetries(["photoVisual:recovered", "videoVisual:recovered"])
        XCTAssertNil(work.photoSearch); XCTAssertNil(work.videoSearch)
        XCTAssertEqual(work.states["photoVisual:a"], .checked)
        var retry = DeepRepresentativeSearch(algorithm: "a", scope: "s", orderedIDs: ["a", "recovered"])
        XCTAssertEqual(retry.nextPair(ready: ["a", "recovered"], terminal: [])?.candidate, "recovered")
        XCTAssertFalse(retry.complete, "Successful re-extraction must still compare, not reuse an already-completed cursor")
        retry.record(matches: true)
        XCTAssertNil(retry.nextPair(ready: ["a", "recovered"], terminal: []))
        XCTAssertEqual(retry.clusteredIDs, [["a", "recovered"]])
    }

    func test_globalDeepCandidatesIncludeCrossTimeNilDatesAndDoNotUse48ItemBoundaries() {
        let photos = (0..<65).map { index in CKMediaCandidate(id: String(format: "%03d", index), kind: .photo,
            createdAt: index.isMultiple(of: 2) ? nil : Date(timeIntervalSince1970: Double(index) * 86_400), pixelWidth: 100 + index, pixelHeight: 100) }
        XCTAssertEqual(VisionSimilarityAdapter.deepCandidates(photos.reversed()).map(\.id), photos.map(\.id))
        XCTAssertTrue(VisionSimilarityAdapter.candidateBuckets(photos).isEmpty)
        let screenshot = CKMediaCandidate(id: "screenshot", kind: .screenshot, pixelWidth: 100, pixelHeight: 100)
        XCTAssertEqual(VisionSimilarityAdapter.deepCandidates(photos + [screenshot]).count, 65)
    }

    func test_inlineFeaturesMigrateToReferencesAndMissingFilesInvalidateComparisonOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = DeepPhotoFeatureStore(directory: folder)
        let value = DeepPhotoFeature(observation: Data([1,2,3]), sourceDigest: Data(repeating: 1, count: 32), pixelDigest: Data(repeating: 2, count: 32))
        var work = DeepScanWork(version: 1, scope: "s")
        work.photoFeatures = ["a": value]; work.states = ["photoVisual:a": .checked]
        work.photoSearch = .init(algorithm: "v3", scope: "s", orderedIDs: ["a"])
        work.migratePhotoFeatures(identifiers: ["a"], identities: ["a": "v1"], store: cache)
        XCTAssertTrue(work.photoFeatures.isEmpty)
        let key = try XCTUnwrap(work.photoFeatureReferences?["a"])
        XCTAssertEqual(cache.get(key), value)
        let data = try JSONEncoder().encode(work)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("observation"))
        var restored = try JSONDecoder().decode(DeepScanWork.self, from: data)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(key + ".json"))
        restored.migratePhotoFeatures(identifiers: ["a"], identities: ["a": "v1"], store: DeepPhotoFeatureStore(directory: folder))
        XCTAssertEqual(restored.states["photoVisual:a"], .technical)
        XCTAssertNil(restored.photoSearch)
        XCTAssertEqual(restored.ordered(["photoVisual:a"], retryUnavailable: false), [], "No infinite automatic missing→checked→missing loop")
        XCTAssertEqual(restored.coverage(jobs: ["photoVisual:a"], phase: .running, comparisonPending: 1).pending, 1)
        XCTAssertEqual(restored.coverage(jobs: ["photoVisual:a"], phase: .running, comparisonPending: 1).comparisonPending, 1)
    }

    @MainActor
    func test_globalPhotoGroupsSurviveQuickRefreshAndRealVisionComparisonAcrossDates() async throws {
        let adapter = VisionSimilarityAdapter()
        guard case .checked(let feature) = await adapter.archiveDeepFeature(fixture(alternate: false)) else { return XCTFail("Expected first-party feature") }
        let photos = [CKMediaCandidate(id: "a", kind: .photo, createdAt: nil, pixelWidth: 384, pixelHeight: 384),
                      CKMediaCandidate(id: "b", kind: .photo, createdAt: Date(timeIntervalSince1970: 80_000), pixelWidth: 384, pixelHeight: 384)]
        var search = DeepRepresentativeSearch(algorithm: VisionSimilarityAdapter.globalAlgorithm, scope: "s", orderedIDs: photos.map(\.id))
        let pair = try XCTUnwrap(search.nextPair(ready: ["a", "b"], terminal: []))
        XCTAssertEqual(pair.anchor, "a"); XCTAssertEqual(pair.candidate, "b")
        let result = await adapter.compareDeep(anchor: feature, candidate: feature)
        XCTAssertEqual(result, .match)
        search.record(matches: result == .match)
        XCTAssertNil(search.nextPair(ready: ["a", "b"], terminal: []))
        let cluster = SimilarityCluster(id: "visual-a", memberIDs: search.clusteredIDs[0], keeper: nil, algorithmVersion: VisionSimilarityAdapter.globalAlgorithm, whyGrouped: ["Visual feature match"])
        let snapshot = VisionBucketSnapshot(algorithm: VisionSimilarityAdapter.globalAlgorithm, identities: ["a": "v1", "b": "v1"], clusters: [cluster], unavailableIDs: [])
        let plan = VisionSimilarityAdapter.refreshPlan(candidates: photos, identities: ["a": "v1", "b": "v1"], deepWindows: ["global-visual-a": snapshot], retryUnavailable: false)
        XCTAssertEqual(plan.windows.flatMap(\.clusters), [cluster]); XCTAssertTrue(plan.candidates.isEmpty)
        XCTAssertEqual(VisionSimilarityAdapter.refreshPlan(candidates: photos, identities: ["a": "edited", "b": "v1"], deepWindows: ["global-visual-a": snapshot], retryUnavailable: false).windows.count, 0)
    }

    func test_videoCandidatesAndGroupsDoNotDropNinthNeighborAndRetainDeepGroupsDuringQuickRefresh() {
        func item(_ id: String, width: Int = 100) -> ClearKeep.LibraryItem {
            .init(id: id, category: .largeVideos, createdAt: nil, pixelWidth: width, pixelHeight: 100, duration: 5, estimatedBytes: 1, isFavorite: false, isEdited: false, isVideo: true, duplicateGroup: nil)
        }
        let values = [item("a")] + (0..<10).map { item("b-\($0)", width: 400) } + [item("z-copy")]
        XCTAssertEqual(VideoContentIndex.visualCandidates(values).count, values.count)
        var index = VideoContentIndex()
        let videoItems = [item("a")] + (0..<10).map { item(String(format: "b-%02d", $0)) } + [item("z-copy")]
        for (offset, video) in videoItems.enumerated() {
            let color = video.id == "z-copy" ? UInt8(0) : UInt8(offset * 3)
            let frame = Data([UInt8](repeating: color, count: 27) + [UInt8](repeating: 1, count: 264))
            index.visual[video.id] = .init(identity: "v1", value: .init(duration: 5, aspect: 1, audioTrackCount: 0, frames: Array(repeating: frame, count: 5)))
        }
        XCTAssertEqual(Set(index.grouped(videos: videoItems).map(\.id)), ["a", "z-copy"])
        XCTAssertTrue(index.grouped(videos: videoItems, comparisonLimit: 1).isEmpty)
        let cluster = SimilarityCluster(id: "video-visual-a", memberIDs: ["a", "z-copy"], keeper: nil, algorithmVersion: "video-global-anchor-v2", whyGrouped: [])
        var work = DeepScanWork(version: 1, scope: "s")
        work.videoWindows = [cluster.id: .init(algorithm: "video-global-anchor-v2", identities: ["a": "v1", "z-copy": "v1"], clusters: [cluster], unavailableIDs: [])]
        XCTAssertEqual(work.retainedVideoClusters(identities: ["a": "v1", "z-copy": "v1", "new": "v1"], eligibleIDs: ["a", "z-copy", "new"], exactIDs: []), [cluster])
        XCTAssertTrue(work.retainedVideoClusters(identities: ["a": "edited", "z-copy": "v1"], eligibleIDs: ["a", "z-copy"], exactIDs: []).isEmpty)
    }

    func test_pausePersistsComparisonCursorAndRejectsStaleScopeCheckpoint() throws {
        var search = DeepRepresentativeSearch(algorithm: "v3", scope: "s", orderedIDs: ["a", "b", "c"])
        XCTAssertNotNil(search.nextPair(ready: ["a", "b", "c"], terminal: []))
        search.record(matches: false)
        XCTAssertEqual(search.nextPair(ready: ["a", "b", "c"], terminal: [])?.candidate, "c")
        var work = DeepScanWork(version: 1, scope: "s")
        work.photoSearch = search; work.states = ["photoVisual:a": .checked, "photoVisual:b": .checked, "photoVisual:c": .checked]
        XCTAssertTrue(work.pause(jobs: Set(work.states.keys), comparisonPending: search.remaining, scopeIsCurrent: true, intentIsCurrent: true))
        let paused = try JSONDecoder().decode(DeepScanWork.self, from: JSONEncoder().encode(work))
        XCTAssertEqual(paused.photoSearch, search)
        XCTAssertEqual(paused.progress?.phase, .paused)
        XCTAssertEqual(paused.progress?.comparisonPending, 1)
        XCTAssertEqual(paused.progress?.pending, 1)
        let before = work
        XCTAssertFalse(work.pause(jobs: Set(work.states.keys), comparisonPending: 0, scopeIsCurrent: false, intentIsCurrent: true))
        XCTAssertEqual(work, before, "A revoked/stale scope cannot publish a replacement checkpoint or completion")
        XCTAssertTrue(work.pause(jobs: Set(work.states.keys), comparisonPending: 1, scopeIsCurrent: true, intentIsCurrent: false))
        XCTAssertNil(work.progress, "Explicit cancel must not resurrect old in-flight progress")
    }

    func test_albumAdapterLimitedAndDeniedNeverFetchOrClaimFullMembership() {
        var called = false
        for access in [PHAuthorizationStatus.limited, .denied, .restricted, .notDetermined] {
            let snapshot = PhotoAlbumAdapter.snapshot(access: access) { called = true; return .init(fullAccess: true) }
            XCTAssertFalse(snapshot.fullAccess)
            XCTAssertTrue(snapshot.membersByAlbumID.isEmpty)
        }
        XCTAssertFalse(called)
        XCTAssertTrue(PhotoAlbumAdapter.snapshot(access: .authorized) { .init(fullAccess: true) }.fullAccess)
    }
    @MainActor
    func test_nativeVisionSmokeGeneratesValidFiniteFeatureForFirstPartyFixture() async throws {
        let first = fixture(alternate: false)
        let adapter = VisionSimilarityAdapter()
        let same = try await adapter.distance(first: first, second: first)
        XCTAssertEqual(same, 0)
    }
    @MainActor
    func test_deepVisionFeaturesReopenAcrossSegmentsButCorruptionNeverCreatesMatch() async throws {
        let first = fixture(alternate: false)
        let adapter = VisionSimilarityAdapter()
        guard case .checked(let feature) = await adapter.archiveDeepFeature(first) else { return XCTFail("Expected secure Vision feature archive") }
        let persisted = try JSONEncoder().encode(feature)
        let restored = try JSONDecoder().decode(DeepPhotoFeature.self, from: persisted)
        let images = [CKMediaCandidate(id: "one", kind: .photo), CKMediaCandidate(id: "two", kind: .photo)]
        let reopened = await adapter.deepClusters(images, features: ["one": feature, "two": restored])
        XCTAssertEqual(reopened.map(\.memberIDs), [["one", "two"]])
        let malformed = DeepPhotoFeature(observation: Data([1, 2, 3]), sourceDigest: restored.sourceDigest)
        let invalid = await adapter.deepClusters(images, features: ["one": feature, "two": malformed])
        XCTAssertTrue(invalid.isEmpty)
        let mixed = await adapter.deepClusters([CKMediaCandidate(id: "corrupt", kind: .photo)] + images,
            features: ["corrupt": malformed, "one": feature, "two": restored])
        XCTAssertEqual(mixed.map(\.memberIDs), [["one", "two"]], "One failed observation must not block valid remaining photos")
    }
    func test_refreshPlanRechecksWholeChangedBucketButReusesUnchangedBucketAndHandles48ItemWindows() {
        func photo(_ id: String, time: Double = 300) -> CKMediaCandidate {
            .init(id: id, kind: .photo, createdAt: Date(timeIntervalSince1970: time), pixelWidth: 100, pixelHeight: 100)
        }
        func window(_ ids: [String]) -> VisionBucketSnapshot {
            .init(algorithm: VisionSimilarityAdapter.deepAlgorithm, identities: Dictionary(uniqueKeysWithValues: ids.map { ($0, "v1") }), clusters: [], unavailableIDs: [])
        }
        let a = photo("a"), b = photo("b"), c = photo("c"), d = photo("d", time: 600), e = photo("e", time: 600)
        let windows = ["deep-100-10-0": window(["a", "b"]), "deep-200-10-0": window(["d", "e"])]
        let current = [a,b,c,d,e]
        let identities = Dictionary(uniqueKeysWithValues: current.map { ($0.id, "v1") })
        for retry in [false, true] {
            let plan = VisionSimilarityAdapter.refreshPlan(candidates: current, identities: identities, deepWindows: windows, retryUnavailable: retry)
            XCTAssertEqual(plan.candidates.map(\.id), ["a", "b", "c"], "New C must be compared with the old A/B group")
            XCTAssertEqual(plan.windows.count, 1)
        }
        let many = (0..<49).map { photo("many-\($0)") }
        let versions = Dictionary(uniqueKeysWithValues: many.map { ($0.id, "v1") })
        let split = ["deep-100-10-0": window(Array(many.prefix(48)).map(\.id)), "deep-100-10-1": window([many[48].id])]
        XCTAssertTrue(VisionSimilarityAdapter.refreshPlan(candidates: many, identities: versions, deepWindows: split, retryUnavailable: false).candidates.isEmpty)
        let removed = VisionSimilarityAdapter.refreshPlan(candidates: Array(many.dropFirst()), identities: versions, deepWindows: split, retryUnavailable: false)
        XCTAssertEqual(removed.candidates.count, 48)
        let editedShards = VisionSimilarityAdapter.refreshPlan(candidates: many, identities: versions.merging([many[0].id: "v2"]) { $1 }, deepWindows: split, retryUnavailable: false)
        XCTAssertEqual(editedShards.candidates.count, 49)
        let oldAlgorithm = ["deep-100-10-0": VisionBucketSnapshot(algorithm: "vision-deep-v1", identities: ["a": "v1", "b": "v1"], clusters: [], unavailableIDs: [])]
        XCTAssertEqual(VisionSimilarityAdapter.refreshPlan(candidates: [a,b], identities: identities, deepWindows: oldAlgorithm, retryUnavailable: false).candidates.count, 2)
        let extra = photo("extra")
        let expanded = VisionSimilarityAdapter.refreshPlan(candidates: many + [extra], identities: versions.merging([extra.id: "v1"]) { $1 }, deepWindows: split, retryUnavailable: false)
        XCTAssertEqual(expanded.candidates.count, 50, "All shards of a changed bucket must be rechecked")
        let edited = VisionSimilarityAdapter.refreshPlan(candidates: [a,b], identities: ["a": "v2", "b": "v1"], deepWindows: windows, retryUnavailable: false)
        XCTAssertEqual(Set(edited.candidates.map(\.id)), ["a", "b"])
    }

    @MainActor
    func test_refreshPlanRegroupsNewSimilarPhotoWithOldMembersButDoesNotAddDistinctPhoto() async throws {
        let adapter = VisionSimilarityAdapter()
        guard case .checked(let matching) = await adapter.archiveDeepFeature(fixture(alternate: false)),
              case .checked(let distinct) = await adapter.archiveDeepFeature(fixture(alternate: true)) else { return XCTFail("Expected valid first-party features") }
        let members = ["a", "b", "c"].map { CKMediaCandidate(id: $0, kind: .photo, createdAt: Date(timeIntervalSince1970: 300), pixelWidth: 100, pixelHeight: 100) }
        let cached = VisionBucketSnapshot(algorithm: VisionSimilarityAdapter.deepAlgorithm, identities: ["a": "v1", "b": "v1"], clusters: [], unavailableIDs: [])
        let plan = VisionSimilarityAdapter.refreshPlan(candidates: members, identities: ["a": "v1", "b": "v1", "c": "v1"], deepWindows: ["deep-100-10-0": cached], retryUnavailable: false)
        let similar = await adapter.deepClusters(plan.candidates, features: ["a": matching, "b": matching, "c": matching])
        XCTAssertEqual(similar.map(\.memberIDs), [["a", "b", "c"]])
        let different = await adapter.deepClusters(plan.candidates, features: ["a": matching, "b": matching, "c": distinct])
        XCTAssertEqual(different.map(\.memberIDs), [["a", "b"]])
    }

    func test_featureVectorsAcceptFloatAndDoubleButRejectInvalidData() {
        func bytes<T>(_ values: [T]) -> Data { values.withUnsafeBytes { Data($0) } }
        XCTAssertTrue(VisionSimilarityAdapter.validFeatureData(bytes([Float(0.25), 0.75]), elementCount: 2, elementType: .float))
        XCTAssertTrue(VisionSimilarityAdapter.validFeatureData(bytes([Double(0.25), 0.75]), elementCount: 2, elementType: .double))
        for values in [[Double.zero, 0], [.nan, 1], [.infinity, 1]] {
            XCTAssertFalse(VisionSimilarityAdapter.validFeatureData(bytes(values), elementCount: 2, elementType: .double))
        }
        XCTAssertFalse(VisionSimilarityAdapter.validFeatureData(bytes([Double(1)]), elementCount: 2, elementType: .double))
        XCTAssertFalse(VisionSimilarityAdapter.validFeatureData(Data([1]), elementCount: 1, elementType: .double))
        XCTAssertFalse(VisionSimilarityAdapter.validFeatureData(Data(), elementCount: Int.max, elementType: .float))
        XCTAssertFalse(VisionSimilarityAdapter.validFeatureData(bytes([Float(1)]), elementCount: 1, elementType: .unknown))
    }

    func test_legacyFeaturesDecodeButInvalidateOnlyAffectedVisualWorkAndWindows() throws {
        let oldJSON = "{\"observation\":\"AQ==\",\"sourceDigest\":\"Ag==\"}"
        let legacy = try JSONDecoder().decode(DeepPhotoFeature.self, from: Data(oldJSON.utf8))
        XCTAssertNil(legacy.pixelDigest)
        var work = DeepScanWork(version: 1, scope: "fixture")
        work.photoFeatures = ["legacy": legacy, "current": .init(observation: Data([1]), sourceDigest: Data([2]), pixelDigest: Data([3]))]
        work.states = ["photoVisual:legacy": .checked, "photoExact:legacy": .checked, "photoVisual:current": .checked]
        let old = VisionBucketSnapshot(algorithm: "vision-deep-v1", identities: ["legacy": "v1"], clusters: [], unavailableIDs: [])
        let current = VisionBucketSnapshot(algorithm: "vision-deep-v1", identities: ["current": "v1"], clusters: [], unavailableIDs: [])
        XCTAssertFalse(old.canReuse(algorithm: VisionSimilarityAdapter.deepAlgorithm, identities: old.identities, retryUnavailable: false), "Older empty grouping decisions must not hide newly supported matches")
        let upgraded = VisionBucketSnapshot(algorithm: VisionSimilarityAdapter.deepAlgorithm, identities: current.identities, clusters: [], unavailableIDs: [])
        XCTAssertTrue(upgraded.canReuse(algorithm: VisionSimilarityAdapter.deepAlgorithm, identities: current.identities, retryUnavailable: false))
        work.photoWindows = ["old": old, "current": current]
        work.invalidateLegacyPhotoFeatures()
        XCTAssertNil(work.photoFeatures["legacy"])
        XCTAssertNil(work.states["photoVisual:legacy"])
        XCTAssertEqual(work.states["photoExact:legacy"], .checked)
        XCTAssertEqual(work.states["photoVisual:current"], .checked)
        XCTAssertEqual(work.photoWindows, ["current": current])
    }

    @MainActor
    func test_identicalDecodedPixelsWithDifferentJPEGMetadataCanFormAVisualGroup() async throws {
        let original = fixture(alternate: false)
        let comment = Data("Stillmint first-party fixture".utf8)
        let length = comment.count + 2
        var annotated = original.prefix(2)
        annotated.append(contentsOf: [0xff, 0xfe, UInt8(length >> 8), UInt8(length & 0xff)])
        annotated.append(comment)
        annotated.append(original.dropFirst(2))
        XCTAssertNotEqual(original, annotated)
        XCTAssertEqual(try VisionSimilarityAdapter.decodedPixelDigest(original), try VisionSimilarityAdapter.decodedPixelDigest(annotated))
        XCTAssertNotEqual(try VisionSimilarityAdapter.decodedPixelDigest(original), try VisionSimilarityAdapter.decodedPixelDigest(fixture(alternate: true)))
        let adapter = VisionSimilarityAdapter()
        guard case .checked(let a) = await adapter.archiveDeepFeature(original),
              case .checked(let b) = await adapter.archiveDeepFeature(annotated) else { return XCTFail("Expected valid first-party JPEG features") }
        let images = [CKMediaCandidate(id: "original", kind: .photo), CKMediaCandidate(id: "metadata-copy", kind: .photo)]
        let groups = await adapter.deepClusters(images, features: ["original": a, "metadata-copy": b])
        XCTAssertEqual(groups.map(\.memberIDs), [["original", "metadata-copy"]])
        let distance = try await adapter.distance(first: original, second: annotated)
        XCTAssertEqual(distance, 0)
    }

    @MainActor
    func test_nativeVisionDistinctFixtureEitherSeparatesOrExplicitlyRejectsDegenerateRuntimeSignal() async throws {
        let adapter = VisionSimilarityAdapter()
        let first = fixture(alternate: false), second = fixture(alternate: true)
        guard case .checked(let a) = await adapter.archiveDeepFeature(first),
              case .checked(let b) = await adapter.archiveDeepFeature(second) else { return XCTFail("Expected valid first-party JPEG features") }
        let images = [CKMediaCandidate(id: "first", kind: .photo), CKMediaCandidate(id: "distinct", kind: .photo)]
        let distinctGroups = await adapter.deepClusters(images, features: ["first": a, "distinct": b])
        XCTAssertTrue(distinctGroups.isEmpty)
        do {
            let distance = try await adapter.distance(first: first, second: second)
            XCTAssertTrue(distance.isFinite); XCTAssertGreaterThan(distance, 1e-7)
        } catch let error as VisionSimilarityAdapter.AdapterError {
            XCTAssertEqual(error, .degenerateSignal)
            print("Native Vision runtime produced a degenerate distinct-input distance; grouping is safely rejected. This is not an accuracy pass.")
        }
    }
    func test_zeroDifferentInputDistanceIsUnavailableAndCannotBecomeSimilarityEvidence() {
        XCTAssertThrowsError(try VisionSimilarityAdapter.checkedDistance(0, identicalInput: false)) { error in
            XCTAssertEqual(error as? VisionSimilarityAdapter.AdapterError, .degenerateSignal)
        }
        XCTAssertThrowsError(try VisionSimilarityAdapter.checkedDistance(.nan, identicalInput: false))
        XCTAssertNoThrow(try VisionSimilarityAdapter.checkedDistance(0, identicalInput: true))
    }
    @MainActor
    private func fixture(alternate: Bool) -> Data {
        let image = UIGraphicsImageRenderer(size: .init(width: 384, height: 384)).image { context in
            UIColor.white.setFill(); context.fill(.init(x: 0,y: 0,width: 384,height: 384))
            for y in 0..<48 { for x in 0..<48 {
                let seed = alternate ? (x * 71 + y * 197 + x * y * 13) % 251 : (x + y) % 2 == 0 ? 10 : 240
                UIColor(red: CGFloat(seed) / 255, green: alternate ? CGFloat((seed * 3) % 255) / 255 : CGFloat(seed) / 255, blue: alternate ? CGFloat((seed * 7) % 255) / 255 : CGFloat(seed) / 255, alpha: 1).setFill()
                context.fill(.init(x: x * 8,y: y * 8,width: 8,height: 8))
            } }
            if alternate {
                UIColor.black.setFill(); context.fill(.init(x: 70,y: 60,width: 250,height: 200))
                let text = "NEW YORK\nPHOTO 2026" as NSString
                text.draw(in: .init(x: 80,y: 90,width: 230,height: 140), withAttributes: [.font:UIFont.boldSystemFont(ofSize: 40),.foregroundColor:UIColor.white])
            }
        }
        return image.jpegData(compressionQuality: 0.9)!
    }
}
