import AVKit
import CryptoKit
import Photos
import PhotosUI
import Security
import StoreKit
import SwiftUI

enum LibraryAccess: Equatable {
    case notDetermined, limited, full, denied
    var permitsReading: Bool { self == .full || self == .limited }
}

enum DeepScanPhase: String, Codable, Equatable { case preparing, running, paused, needsReview, completed }

/// Display-only reasons. Missing on older saved progress; never infer a cause from aggregate failures.
struct DeepScanExplanation: Codable, Equatable {
    var unsupportedOriginalPhotos: Int
    var similarPhotosComplete: Bool
    var pausedForHeat: Bool
}

struct DeepScanProgress: Codable, Equatable {
    var phase: DeepScanPhase
    var checked: Int
    var pending: Int
    var unreadable: Int
    var technical: Int
    var totalKnown: Bool
    var comparisonPending: Int? = nil
    var reviewReason: String? = nil
    var explanation: DeepScanExplanation? = nil

    var otherUnfinishedChecks: Int { max(0, technical - (explanation?.unsupportedOriginalPhotos ?? 0)) }
    var statusKey: String {
        switch phase {
        case .preparing: return "Ready to start"
        case .running: return "Deep scan is running"
        case .paused: return explanation?.pausedForHeat == true ? "Your iPhone is warm. Paused; continue after it cools." : "Paused. You can continue."
        case .needsReview: return "Check the photos available to Stillmint, then start again."
        case .completed:
            guard totalKnown, unreadable == 0, otherUnfinishedChecks == 0, pending == 0 else { return "Check ended. Some checks could not finish." }
            if explanation?.unsupportedOriginalPhotos ?? 0 > 0 {
                return explanation?.similarPhotosComplete == true ? "Similar-photo checks are complete." : "Check ended. Some checks could not finish."
            }
            return checked == 0 ? "No eligible deep scan checks were needed." : "Planned deep scan checks are complete."
        }
    }

    static func unknown(_ phase: DeepScanPhase) -> Self {
        .init(phase: phase, checked: 0, pending: 0, unreadable: 0, technical: 0, totalKnown: false)
    }
}

struct DeepScanSegment {
    let items: [LibraryItem]
    let progress: DeepScanProgress
}

enum DeepScanError: Error { case unsupported }

private enum DeepScanLane: String, CaseIterable {
    case photoExact, photoVisual, videoExact, videoVisual, largeVideo
    var limit: Int { switch self { case .photoExact, .photoVisual: 24; case .videoExact, .videoVisual: 8; case .largeVideo: 1 } }
    func key(_ id: String) -> String { "\(self == .largeVideo ? Self.videoExact.rawValue : rawValue):\(id)" }
}

struct DeepScanCompletion: Codable, Equatable {
    static let algorithm = "global-completion-v1/" + VisionSimilarityAdapter.globalAlgorithm + "/video-global-anchor-v2"
    var algorithm: String
    var extraction: String
    var scope: String
    var jobs: Set<String>
    var eligiblePhotos: [String]
    var eligibleVideos: [String]
}

struct DeepScanWork: Codable, Equatable {
    enum State: String, Codable { case checked, unreadable, technical, deferredLarge }
    static let currentVersion = 1
    var version: Int
    var scope: String
    var states: [String: State] = [:]
    var progress: DeepScanProgress?
    var laneCursor: Int = 0
    var photoFeatures: [String: DeepPhotoFeature] = [:]
    var photoWindows: [String: VisionBucketSnapshot] = [:]
    var photoFeatureReferences: [String: String]?
    var photoSearch: DeepRepresentativeSearch?
    var videoSearch: DeepRepresentativeSearch?
    var videoWindows: [String: VisionBucketSnapshot]?
    var completion: DeepScanCompletion? = nil

    static let reviewReason = "Deep Scan needs a new check because its saved algorithm or coverage cannot be verified. Check your Photos scope, then tap Start or Resume."
    static var reviewRequired: DeepScanProgress {
        var result = DeepScanProgress.unknown(.needsReview); result.reviewReason = reviewReason; return result
    }

    func restoredProgress(scope: String, jobs: Set<String>, photos: [String], videos: [String], searchedPhotos: [String], searchedVideos: [String], identities: [String: String], featureAvailable: (String) -> Bool) -> DeepScanProgress? {
        guard var progress else { return nil }
        guard version == Self.currentVersion, self.scope == scope else { return Self.reviewRequired }
        if progress.phase == .running { progress.phase = .paused }
        guard progress.phase == .completed else { return progress }
        guard let completion, completion.algorithm == DeepScanCompletion.algorithm,
              completion.extraction == DeepPhotoFeatureStore.extractionVersion, completion.scope == scope,
              completion.jobs == jobs, completion.eligiblePhotos == photos, completion.eligibleVideos == videos,
              progress.totalKnown, progress.pending == 0, progress.comparisonPending == 0,
              coverage(jobs: jobs, phase: .completed).pending == 0,
              let photoSearch, photoSearch.complete,
              photoSearch.isCurrent(algorithm: VisionSimilarityAdapter.globalAlgorithm, scope: scope, ids: searchedPhotos),
              Set(photoSearch.orderedIDs).isSubset(of: Set(photos)),
              let videoSearch, videoSearch.complete,
              videoSearch.isCurrent(algorithm: "video-global-anchor-v2", scope: scope, ids: searchedVideos),
              Set(videoSearch.orderedIDs).isSubset(of: Set(videos)),
              photoFeatureReferences != nil else { return Self.reviewRequired }
        for id in photoSearch.orderedIDs where states["photoVisual:" + id] == .checked {
            guard let identity = identities[id], let reference = photoFeatureReferences?[id],
                  reference == DeepPhotoFeatureStore.key(id: id, identity: identity), featureAvailable(reference) else { return Self.reviewRequired }
        }
        return progress
    }


    mutating func resetExplicitRetries(_ jobs: Set<String>) {
        let failures = jobs.filter { states[$0] == .technical || states[$0] == .unreadable }
        if failures.contains(where: { $0.hasPrefix("photoVisual:") }) { photoSearch = nil }
        if failures.contains(where: { $0.hasPrefix("videoVisual:") }) { videoSearch = nil }
        for job in ordered(Array(jobs), retryUnavailable: true) { states.removeValue(forKey: job) }
    }

    func ordered(_ jobs: [String], retryUnavailable: Bool) -> [String] {
        jobs.filter { states[$0] == nil } + (retryUnavailable ? jobs.filter { states[$0] == .unreadable || states[$0] == .technical } : [])
    }

    func largeJobs(_ jobs: [String]) -> [String] { jobs.filter { states[$0] == .deferredLarge } }

    mutating func migratePhotoFeatures(identifiers: [String], identities: [String: String], store: DeepPhotoFeatureStore) {
        if photoFeatureReferences == nil { photoFeatureReferences = [:] }
        for id in identifiers {
            guard let identity = identities[id] else { continue }
            let key = DeepPhotoFeatureStore.key(id: id, identity: identity)
            if let legacy = photoFeatures[id] {
                do { try store.put(legacy, key: key); photoFeatureReferences?[id] = key }
                catch { states["photoVisual:" + id] = .technical; photoSearch = nil }
                photoFeatures.removeValue(forKey: id)
            }
            if photoFeatureReferences?[id] != key || !store.contains(key) {
                photoFeatureReferences?.removeValue(forKey: id)
                if states["photoVisual:" + id] == .checked { states["photoVisual:" + id] = .technical; photoSearch = nil }
            }
        }
    }

    func retainedVideoClusters(identities: [String: String], eligibleIDs: Set<String>, exactIDs: Set<String>) -> [SimilarityCluster] {
        (videoWindows ?? [:]).values.filter { snapshot in
            snapshot.algorithm == "video-global-anchor-v2"
                && snapshot.identities.allSatisfy { id, identity in identities[id] == identity && eligibleIDs.contains(id) && !exactIDs.contains(id) }
                && snapshot.clusters.allSatisfy { $0.memberIDs.count > 1 && Set($0.memberIDs).count == $0.memberIDs.count && Set($0.memberIDs).isSubset(of: Set(snapshot.identities.keys)) }
        }.flatMap(\.clusters)
    }

    mutating func invalidateLegacyPhotoFeatures() {
        let legacy = Set(photoFeatures.filter { $0.value.pixelDigest == nil }.keys)
        for id in legacy {
            photoFeatures.removeValue(forKey: id)
            states.removeValue(forKey: "photoVisual:\(id)")
        }
        photoWindows = photoWindows.filter { legacy.isDisjoint(with: $0.value.identities.keys) }
    }

    mutating func pause(jobs: Set<String>, comparisonPending: Int, scopeIsCurrent: Bool, intentIsCurrent: Bool) -> Bool {
        guard scopeIsCurrent else { return false }
        progress = intentIsCurrent ? coverage(jobs: jobs, phase: .paused, comparisonPending: comparisonPending) : nil
        return true
    }

    mutating func nextLane(laneCount: Int) -> Int {
        guard laneCount > 0 else { return 0 }
        let current = max(0, laneCursor) % laneCount
        laneCursor = (current + 1) % laneCount
        return current
    }

    func coverage(jobs: Set<String>, phase: DeepScanPhase, comparisonPending: Int = 0) -> DeepScanProgress {
        var result = DeepScanProgress(phase: phase, checked: 0, pending: 0, unreadable: 0, technical: 0, totalKnown: true)
        for job in jobs {
            switch states[job] {
            case .checked: result.checked += 1
            case .unreadable: result.unreadable += 1
            case .technical: result.technical += 1
            case .deferredLarge, nil: result.pending += 1
            }
        }
        result.pending += max(0, comparisonPending)
        result.comparisonPending = max(0, comparisonPending)
        if result.phase == .completed && result.pending > 0 { result.phase = .running }
        return result
    }

    func explanation(jobs: Set<String>, excludedExactPhotoIDs: Set<String>, comparisonsComplete: Bool, pausedForHeat: Bool = false) -> DeepScanExplanation {
        let unsupported = excludedExactPhotoIDs.filter { jobs.contains("photoExact:" + $0) && states["photoExact:" + $0] == .technical }.count
        let visualJobs = jobs.filter { $0.hasPrefix("photoVisual:") }
        return .init(unsupportedOriginalPhotos: unsupported,
                     similarPhotosComplete: comparisonsComplete && !visualJobs.isEmpty && visualJobs.allSatisfy { states[$0] == .checked },
                     pausedForHeat: pausedForHeat)
    }

    mutating func reconcile(validIDs: Set<String>) {
        states = states.filter { key, _ in key.split(separator: ":", maxSplits: 1).last.map { validIDs.contains(String($0)) } == true }
        photoFeatures = photoFeatures.filter { validIDs.contains($0.key) }
        photoFeatureReferences = photoFeatureReferences?.filter { validIDs.contains($0.key) }
        if photoSearch?.orderedIDs.allSatisfy(validIDs.contains) == false { photoSearch = nil }
        if videoSearch?.orderedIDs.allSatisfy(validIDs.contains) == false { videoSearch = nil }
        photoWindows = photoWindows.filter { $0.value.identities.keys.allSatisfy(validIDs.contains) }
        videoWindows = videoWindows?.filter { $0.value.identities.keys.allSatisfy(validIDs.contains) }
    }

    mutating func discard(identifier: String) {
        for lane in ["photoExact", "photoVisual", "videoExact", "videoVisual"] { states.removeValue(forKey: "\(lane):\(identifier)") }
        photoFeatures.removeValue(forKey: identifier)
        photoFeatureReferences?.removeValue(forKey: identifier)
        if photoSearch?.orderedIDs.contains(identifier) == true { photoSearch = nil }
        if videoSearch?.orderedIDs.contains(identifier) == true { videoSearch = nil }
        photoWindows = photoWindows.filter { !$0.value.identities.keys.contains(identifier) }
        videoWindows = videoWindows?.filter { !$0.value.identities.keys.contains(identifier) }
    }
}

struct DeepScanJobRecord: Codable, Equatable {
    var version = DeepScanWork.currentVersion
    let scope: String
    let lane: String
    let id: String
    let identity: String
    let state: DeepScanWork.State
    var digest: String?
    var photo: DeepPhotoFeature?
    var video: VideoVisualFingerprint?
    var photoReference: String? = nil

    func isCurrent(scope: String, identities: [String: String]) -> Bool {
        guard version == DeepScanWork.currentVersion, self.scope == scope, identities[id] == identity,
              ["photoExact", "photoVisual", "videoExact", "videoVisual"].contains(lane) else { return false }
        if state != .checked { return true }
        switch lane {
        case "photoExact", "videoExact": return digest?.isEmpty == false
        case "photoVisual": return photo != nil || photoReference != nil
        case "videoVisual": return video != nil
        default: return false
        }
    }
}

/// A completed job lands in a small protected atomic file before another job
/// starts. A hard kill loses at most the incomplete read/unfinished atomic save,
/// rather than losing verified work for the rest of a segment.
struct DeepScanJobJournal {
    let directory: URL
    func record(_ value: DeepScanJobRecord) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var localDirectory = directory
        var properties = URLResourceValues(); properties.isExcludedFromBackup = true
        try localDirectory.setResourceValues(properties)
        let key = SHA256.hash(data: Data("\(value.lane):\(value.id)".utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(key + ".json")
        try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtection])
    }
    func records() -> [DeepScanJobRecord] {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return [] }
        return urls.compactMap { url in
            guard url.pathExtension == "json", let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  bytes <= 128 * 1_024, let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(DeepScanJobRecord.self, from: data)
        }
    }
    func clear() { try? FileManager.default.removeItem(at: directory) }
}

struct StreamedResourceDigest {
    let byteLimit: Int64
    private(set) var bytes: Int64 = 0
    private(set) var exceeded = false
    private var hasher = SHA256()

    init(byteLimit: Int64) { self.byteLimit = max(0, byteLimit) }

    mutating func append(_ data: Data) -> Bool {
        guard !exceeded, Int64(data.count) <= byteLimit - bytes else { exceeded = true; return false }
        bytes += Int64(data.count); hasher.update(data: data)
        return true
    }

    func finish(completeEOF: Bool) -> String? {
        guard completeEOF, !exceeded, bytes > 0 else { return nil }
        return Data(hasher.finalize()).base64EncodedString()
    }
}

enum PhotoKitReadAccess {
    static func permits(_ status: PHAuthorizationStatus) -> Bool { status == .authorized || status == .limited }
    static var isGranted: Bool { permits(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }
}

enum PhotoMetadataReadAdapter {
    static func refresh(_ items: [LibraryItem], authorization: PHAuthorizationStatus, staleGroupedIDs: Set<String> = [], fetch: () -> [LibraryItem]) -> [LibraryItem] {
        guard !items.isEmpty else { return [] }
        guard PhotoKitReadAccess.permits(authorization) else { return items }
        let fresh = Dictionary(fetch().map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let invalidGroups = Set(items.compactMap { fresh[$0.id] == nil || staleGroupedIDs.contains($0.id) ? $0.duplicateGroup : nil })
        return items.compactMap { item in
            guard let value = fresh[item.id] else { return nil }
            if let group = item.duplicateGroup, invalidGroups.contains(group) {
                // A legacy large-video/recording can still be reviewed individually;
                // a stale group must never remain a bulk deletion candidate.
                guard value.isVideo && (value.category == .screenRecordings || value.estimatedBytes >= 100 * 1_024 * 1_024) else { return nil }
                return value.regrouped(category: value.category == .screenRecordings ? .screenRecordings : .largeVideos, group: nil, keeper: false)
            }
            return LibraryItem(id: item.id, category: item.category, createdAt: value.createdAt, pixelWidth: value.pixelWidth, pixelHeight: value.pixelHeight, duration: value.duration, estimatedBytes: value.estimatedBytes, isFavorite: value.isFavorite, isEdited: value.isEdited, isVideo: value.isVideo, duplicateGroup: item.duplicateGroup, isSuggestedKeeper: item.isSuggestedKeeper)
        }
    }
}
enum MediaCategory: String, CaseIterable, Codable {
    case recommended = "Recommended first batch"
    case screenshots = "Screenshots"
    case screenRecordings = "Screen recordings"
    case largeVideos = "Large videos"
    case exactDuplicates = "Exact duplicates"
    case similar = "Similar photos"
    case exactDuplicateVideos = "Exact duplicate videos"
    case similarVideos = "Similar videos"
}

struct LibraryItem: Identifiable, Hashable, Codable {
    let id: String
    let category: MediaCategory
    let createdAt: Date?
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: TimeInterval
    let estimatedBytes: Int64
    let isFavorite: Bool
    let isEdited: Bool
    let isVideo: Bool
    let duplicateGroup: String?
    var isSuggestedKeeper: Bool = false

    var isProtected: Bool { isFavorite || isEdited }
    var title: String { isVideo ? L10n.text("Video") : L10n.text("Photo") }
    func regrouped(category: MediaCategory, group: String?, keeper: Bool) -> LibraryItem {
        LibraryItem(id: id, category: category, createdAt: createdAt, pixelWidth: pixelWidth, pixelHeight: pixelHeight, duration: duration, estimatedBytes: estimatedBytes, isFavorite: isFavorite, isEdited: isEdited, isVideo: isVideo, duplicateGroup: group, isSuggestedKeeper: keeper)
    }
    var optimizationCandidate: CKMediaCandidate {
        let kind: CKMediaKind = isVideo ? (category == .screenRecordings ? .screenRecording : .video) : category == .screenshots ? .screenshot : category == .similar ? .similar : duplicateGroup == nil ? .photo : .exactDuplicate
        return CKMediaCandidate(id: id, groupID: duplicateGroup, kind: kind, createdAt: createdAt, estimatedBytes: estimatedBytes, pixelWidth: pixelWidth, pixelHeight: pixelHeight, isFavorite: isFavorite, isEdited: isEdited, previewAvailable: isVideo)
    }
}

struct ScanCheckpoint: Codable, Equatable {
    // v3 stores raw metadata and content modification identities. Legacy caches rescan.
    var schemaVersion = 3
    var modificationIdentities: [String: String] = [:]
    var analyzedIdentifiers: Set<String> = []
    var items: [LibraryItem] = []
    var fingerprints: [String: String] = [:]
    var updatedAt = Date()
    var lastSuccessfulScanAt: Date?
    // Optional additions allow existing metadata checkpoints to be reused on upgrade.
    var includesAllVideos: Bool?
    var completedCandidates: [LibraryItem]?
    var visionBuckets: [String: VisionBucketSnapshot]?
    var unavailableExactIDs: Set<String>?
    var videoContent: VideoContentIndex?
    var exactPhotoResourcePolicy: Int?
    var excludedExactPhotoIDs: Set<String>?
    var deepScan: DeepScanWork?

    mutating func migratePhotoExactResourcePolicy() {
        guard exactPhotoResourcePolicy != 1 else { return }
        fingerprints.removeAll()
        unavailableExactIDs = nil
        excludedExactPhotoIDs = nil
        completedCandidates?.removeAll { $0.category == .exactDuplicates }
        exactPhotoResourcePolicy = 1
    }

    mutating func needsAnalysis(identifier: String, modificationIdentity: String?) -> Bool {
        let changed = !analyzedIdentifiers.contains(identifier) || modificationIdentity == nil || modificationIdentities[identifier] != modificationIdentity
        if changed {
            fingerprints.removeValue(forKey: identifier)
            unavailableExactIDs?.remove(identifier)
            excludedExactPhotoIDs?.remove(identifier)
            videoContent?.exact.removeValue(forKey: identifier)
            videoContent?.visual.removeValue(forKey: identifier)
            videoContent?.deferredExactIDs?.remove(identifier)
            deepScan?.discard(identifier: identifier)
            modificationIdentities[identifier] = modificationIdentity
            analyzedIdentifiers.insert(identifier)
        }
        return changed
    }

    mutating func reconcile(currentIdentifiers: Set<String>) {
        analyzedIdentifiers.formIntersection(currentIdentifiers)
        items.removeAll { !currentIdentifiers.contains($0.id) }
        fingerprints = fingerprints.filter { currentIdentifiers.contains($0.key) }
        modificationIdentities = modificationIdentities.filter { currentIdentifiers.contains($0.key) }
        completedCandidates = completedCandidates.map { Self.visibleCandidates($0, identifiers: currentIdentifiers) }
        visionBuckets = visionBuckets?.filter { $0.value.identities.keys.allSatisfy(currentIdentifiers.contains) }
        unavailableExactIDs?.formIntersection(currentIdentifiers)
        excludedExactPhotoIDs?.formIntersection(currentIdentifiers)
        deepScan?.reconcile(validIDs: currentIdentifiers)
        if var index = videoContent {
            index.exact = index.exact.filter { currentIdentifiers.contains($0.key) }
            index.visual = index.visual.filter { currentIdentifiers.contains($0.key) }
            index.deferredExactIDs?.formIntersection(currentIdentifiers)
            videoContent = index
        }
    }

    static func visibleCandidates(_ candidates: [LibraryItem], identifiers: Set<String>) -> [LibraryItem] {
        let brokenGroups = Set(candidates.compactMap { identifiers.contains($0.id) ? nil : $0.duplicateGroup })
        return candidates.filter { identifiers.contains($0.id) && ($0.duplicateGroup.map { !brokenGroups.contains($0) } ?? true) }
    }
}

extension ScanCheckpoint {
    enum CodingKeys: String, CodingKey {
        case schemaVersion, modificationIdentities, analyzedIdentifiers, items, fingerprints, updatedAt, lastSuccessfulScanAt, includesAllVideos,
             completedCandidates, visionBuckets, unavailableExactIDs, videoContent, exactPhotoResourcePolicy, excludedExactPhotoIDs, deepScan
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        modificationIdentities = try values.decode([String: String].self, forKey: .modificationIdentities)
        analyzedIdentifiers = try values.decode(Set<String>.self, forKey: .analyzedIdentifiers)
        items = try values.decode([LibraryItem].self, forKey: .items)
        fingerprints = try values.decode([String: String].self, forKey: .fingerprints)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        lastSuccessfulScanAt = try values.decodeIfPresent(Date.self, forKey: .lastSuccessfulScanAt)
        includesAllVideos = try values.decodeIfPresent(Bool.self, forKey: .includesAllVideos)
        completedCandidates = try values.decodeIfPresent([LibraryItem].self, forKey: .completedCandidates)
        visionBuckets = try values.decodeIfPresent([String: VisionBucketSnapshot].self, forKey: .visionBuckets)
        unavailableExactIDs = try values.decodeIfPresent(Set<String>.self, forKey: .unavailableExactIDs)
        videoContent = try values.decodeIfPresent(VideoContentIndex.self, forKey: .videoContent)
        exactPhotoResourcePolicy = try values.decodeIfPresent(Int.self, forKey: .exactPhotoResourcePolicy)
        excludedExactPhotoIDs = try values.decodeIfPresent(Set<String>.self, forKey: .excludedExactPhotoIDs)
        // Corrupt optional deep work must not discard existing quick results or hashes.
        deepScan = try? values.decodeIfPresent(DeepScanWork.self, forKey: .deepScan)
    }
}

struct CandidateFinalization {
    let items: [LibraryItem]
    /// Deterministic collection/membership operations for scale regression tests.
    let operationCount: Int
}

struct VideoContentIndex: Codable, Equatable {
    struct Entry<Value: Codable & Equatable>: Codable, Equatable {
        let identity: String
        let value: Value?
    }
    static let algorithm = 1
    static let exactCountLimit = 32
    static let exactByteLimit: Int64 = 256 * 1_024 * 1_024
    static let visualCountLimit = 32
    static let visualDurationLimit: TimeInterval = 600

    var version = Self.algorithm
    var exact: [String: Entry<String>] = [:]
    var visual: [String: Entry<VideoVisualFingerprint>] = [:]
    var deferredExactIDs: Set<String>?
    var visualAlgorithm: Int?
    static let currentVisualAlgorithm = 2

    mutating func migrateVisualAlgorithm() {
        guard visualAlgorithm != Self.currentVisualAlgorithm else { return }
        // Reconsider old negative static-frame decisions; exact proofs are unrelated.
        visual = visual.filter { $0.value.value != nil }
        visualAlgorithm = Self.currentVisualAlgorithm
    }

    static func deepVisualCandidates(_ videos: [LibraryItem]) -> [LibraryItem] {
        videos.filter { $0.duration >= 0.5 && $0.duration <= visualDurationLimit && aspect($0) > 0 }.sorted { $0.id < $1.id }
    }

    static func aspect(_ item: LibraryItem) -> Double {
        guard item.pixelWidth > 0, item.pixelHeight > 0 else { return 0 }
        return Double(item.pixelWidth) / Double(item.pixelHeight)
    }

    static func exactCandidates(_ videos: [LibraryItem]) -> [LibraryItem] {
        let byMetadata = Dictionary(grouping: videos.filter { !$0.isEdited }) { item in
            "\(item.pixelWidth)x\(item.pixelHeight)-\(item.duration.bitPattern)"
        }
        return byMetadata.values.filter { $0.count > 1 }.flatMap { $0 }.sorted { $0.id < $1.id }
    }

    static func visualCandidates(_ videos: [LibraryItem]) -> [LibraryItem] {
        // Eligibility does not silently drop an item behind eight metadata neighbors.
        // Quick extraction still has its existing 32-item budget; deep resumes all.
        deepVisualCandidates(videos).sorted { $0.duration == $1.duration ? $0.id < $1.id : $0.duration < $1.duration }
    }

    func exactGroups(videos: [LibraryItem]) -> [String: [LibraryItem]] {
        let confirmed = videos.filter { !$0.isEdited && exact[$0.id]?.value != nil }
        return Dictionary(grouping: confirmed) { exact[$0.id]!.value! }.filter { $0.value.count > 1 }
    }

    func grouped(videos: [LibraryItem], comparisonLimit: Int = 1_024) -> [LibraryItem] {
        var output: [LibraryItem] = []
        func append(_ members: [LibraryItem], category: MediaCategory, group: String) {
            let candidates = members.map(\.optimizationCandidate)
            let keeper = KeeperPolicy.suggest(candidates)?.id ?? members.map(\.id).min()
            output += members.map { $0.regrouped(category: category, group: group, keeper: $0.id == keeper) }
        }
        for (hash, members) in exactGroups(videos: videos).sorted(by: { $0.key < $1.key }) {
            append(members, category: .exactDuplicateVideos, group: "video-exact-\(hash)")
        }
        let exactIDs = Set(output.map(\.id))
        let remaining = videos.filter { !exactIDs.contains($0.id) }
            .sorted { $0.duration == $1.duration ? $0.id < $1.id : $0.duration < $1.duration }
        var active: [[LibraryItem]] = []
        func flush(_ members: [LibraryItem]) {
            guard members.count > 1 else { return }
            append(members, category: .similarVideos, group: "video-visual-\(members[0].id)")
        }
        var comparisons = 0
        for item in remaining {
            guard comparisons < comparisonLimit else { break }
            guard let fingerprint = visual[item.id]?.value else { continue }
            while let first = active.first?.first, item.duration - first.duration > 0.35 { flush(active.removeFirst()) }
            let match = active.indices.first { index in
                guard let anchor = active[index].first, let other = visual[anchor.id]?.value else { return false }
                guard comparisons < comparisonLimit else { return false }
                comparisons += 1
                return fingerprint.isSimilar(to: other)
            }
            if let match { active[match].append(item) }
            else {
                active.append([item])
            }
        }
        for members in active { flush(members) }
        return output
    }
}

final class OneShotContinuationBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func resume(returning value: sending Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

final class ResourceStatsContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Int64, String)?, Never>?
    private var bytes: Int64 = 0
    private var hasher = SHA256()

    init(_ continuation: CheckedContinuation<(Int64, String)?, Never>) { self.continuation = continuation }

    func append(_ data: Data) {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        bytes += Int64(data.count)
        hasher.update(data: data)
        lock.unlock()
    }

    func finish(error: Error?) {
        lock.lock()
        let pending = continuation
        continuation = nil
            let result = error == nil && bytes > 0 ? (bytes, Data(hasher.finalize()).base64EncodedString()) : nil
        lock.unlock()
        pending?.resume(returning: result)
    }
}

private struct BoundedResourceStats: Sendable {
    enum Stop: Sendable { case unreadable, byteLimit, deadline, thermal, cancelled }
    let bytesRead: Int64
    let digest: String?
    let stop: Stop?
}

private final class BoundedResourceHash: @unchecked Sendable {
    private let lock = NSLock()
    private let byteLimit: Int64
    private var continuation: CheckedContinuation<BoundedResourceStats, Never>?
    private var requestID: PHAssetResourceDataRequestID?
    private var finished = false
    private var cancelled = false
    private var stream: StreamedResourceDigest
    private var result: BoundedResourceStats?

    init(byteLimit: Int64) { self.byteLimit = byteLimit; stream = StreamedResourceDigest(byteLimit: byteLimit) }

    func install(_ next: CheckedContinuation<BoundedResourceStats, Never>) -> Bool {
        let immediate = lock.withLock { () -> BoundedResourceStats? in
            if let result { return result }
            continuation = next; return nil
        }
        if let immediate { next.resume(returning: immediate); return false }
        return true
    }

    func record(requestID: PHAssetResourceDataRequestID) {
        let shouldCancel = lock.withLock { self.requestID = requestID; return cancelled }
        if shouldCancel { PHAssetResourceManager.default().cancelDataRequest(requestID) }
    }

    func append(_ data: Data) {
        let exceeded = lock.withLock { () -> Bool in
            guard !finished else { return false }
            return !stream.append(data)
        }
        if exceeded { finish(stop: .byteLimit) }
    }

    func finish(stop: BoundedResourceStats.Stop?) {
        let action = lock.withLock { () -> (CheckedContinuation<BoundedResourceStats, Never>?, BoundedResourceStats, PHAssetResourceDataRequestID?)? in
            guard !finished else { return nil }
            let reason = stream.exceeded ? .byteLimit : stop
            finished = true; cancelled = reason != nil && reason != .unreadable
            let pending = continuation; continuation = nil
            let digest = stream.finish(completeEOF: reason == nil)
            let result = BoundedResourceStats(bytesRead: stream.exceeded ? byteLimit : stream.bytes, digest: digest, stop: digest == nil ? reason ?? .unreadable : nil)
            self.result = result
            return (pending, result, cancelled ? requestID : nil)
        }
        if let requestID = action?.2 { PHAssetResourceManager.default().cancelDataRequest(requestID) }
        if let action { action.0?.resume(returning: action.1) }
    }
}

enum PhotoKitCallbackBridge {
    @MainActor fileprivate static func boundedResourceStats(_ resource: PHAssetResource, byteLimit: Int64, timeout: Duration? = nil) async -> BoundedResourceStats {
        let bridge = BoundedResourceHash(byteLimit: byteLimit)
        let timer = timeout.map { duration in
            Task { @Sendable in
                let clock = ContinuousClock(), deadline = clock.now.advanced(by: duration)
                do {
                    while clock.now < deadline {
                        try await Task.sleep(for: .milliseconds(250))
                        let thermal = ProcessInfo.processInfo.thermalState
                        if thermal == .serious || thermal == .critical { bridge.finish(stop: .thermal); return }
                    }
                    bridge.finish(stop: .deadline)
                } catch {}
            }
        }
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard bridge.install(continuation) else { return }
                let options = PHAssetResourceRequestOptions(); options.isNetworkAccessAllowed = false
                let receive: @Sendable (Data) -> Void = { bridge.append($0) }
                let complete: @Sendable (Error?) -> Void = { bridge.finish(stop: $0 == nil ? nil : .unreadable) }
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: receive, completionHandler: complete)
                bridge.record(requestID: id)
            }
        } onCancel: { bridge.finish(stop: .cancelled) }
    }

    @MainActor static func resourceStats(_ resource: PHAssetResource) async -> (Int64, String)? {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            let box = ResourceStatsContinuationBox(continuation)
            let receive: @Sendable (Data) -> Void = { data in
                box.append(data)
            }
            let complete: @Sendable (Error?) -> Void = { error in
                box.finish(error: error)
            }
            PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: receive, completionHandler: complete)
        }
    }

    static func thumbnail(manager: PHImageManager, asset: PHAsset, targetSize: CGSize) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let box = OneShotContinuationBox<UIImage?>(continuation)
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.isNetworkAccessAllowed = false
            manager.requestImage(for: asset, targetSize: targetSize, contentMode: .aspectFill, options: options) { image, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                if !degraded { box.resume(returning: image) }
            }
        }
    }

    static func image(manager: PHImageManager, asset: PHAsset) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let box = OneShotContinuationBox<UIImage?>(continuation)
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            manager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                box.resume(returning: data.flatMap(UIImage.init(data:)))
            }
        }
    }

    static func playerItem(manager: PHImageManager, asset: PHAsset) async -> AVPlayerItem? {
        await withCheckedContinuation { continuation in
            let box = OneShotContinuationBox<AVPlayerItem?>(continuation)
            let options = PHVideoRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            manager.requestPlayerItem(forVideo: asset, options: options) { item, _ in
                box.resume(returning: item)
            }
        }
    }
}

struct LibraryValidationSnapshot: Equatable {
    let access: LibraryAccess
    let revision: Int
    let identities: [String: String]
}

@MainActor
protocol PhotoLibraryServing: AnyObject {
    var access: LibraryAccess { get }
    var unavailableAssetCount: Int { get }
    var visualUnavailableCount: Int { get }
    var scanCoverage: ScanCoverage? { get }
    var lastSuccessfulScanAt: Date? { get }
    var deepScanProgress: DeepScanProgress? { get }
    func validationSnapshot(identifiers: Set<String>) -> LibraryValidationSnapshot?
    func refreshAccess()
    func requestAccess() async -> LibraryAccess
    func manageAccess()
    func scanIncrementally(progress: @escaping (Int, Int) -> Void) async throws -> [LibraryItem]
    func scanIncrementally(retryUnavailable: Bool, progress: @escaping (Int, Int) -> Void) async throws -> [LibraryItem]
    func scanDeepSegment(retryUnavailable: Bool, progress: @escaping (DeepScanProgress) -> Void) async throws -> DeepScanSegment
    func cancelDeepScanCheckpoint()
    func restoreCompletedScan() -> [LibraryItem]?
    func thumbnail(identifier: String, targetSize: CGSize) async -> UIImage?
    func image(identifier: String) async -> UIImage?
    func playerItem(identifier: String) async -> AVPlayerItem?
    func existingIdentifiers(_ identifiers: Set<String>) -> Set<String>
    func delete(identifiers: Set<String>) async throws
    var allVideos: [LibraryItem] { get }
    var similarityClusters: [SimilarityCluster] { get }
    func setScanProtection(rules: ProtectionRules, manuallyProtectedIDs: Set<String>)
    func refreshedProtectionItems(_ items: [LibraryItem]) -> [LibraryItem]
}

extension PhotoLibraryServing {
    func validationSnapshot(identifiers: Set<String>) -> LibraryValidationSnapshot? { nil }
    var scanCoverage: ScanCoverage? { nil }
    var lastSuccessfulScanAt: Date? { nil }
    var deepScanProgress: DeepScanProgress? { nil }
    func scanDeepSegment(retryUnavailable: Bool, progress: @escaping (DeepScanProgress) -> Void) async throws -> DeepScanSegment { throw DeepScanError.unsupported }
    func cancelDeepScanCheckpoint() {}
    var visualUnavailableCount: Int { 0 }
    var allVideos: [LibraryItem] { [] }
    var similarityClusters: [SimilarityCluster] { [] }
    func scanIncrementally(retryUnavailable: Bool, progress: @escaping (Int, Int) -> Void) async throws -> [LibraryItem] { try await scanIncrementally(progress: progress) }
    func restoreCompletedScan() -> [LibraryItem]? { nil }
    func setScanProtection(rules: ProtectionRules, manuallyProtectedIDs: Set<String>) {}
    func refreshedProtectionItems(_ items: [LibraryItem]) -> [LibraryItem] { items }
}

#if DEBUG
/// Explicit test-only capability. It never grants write/delete authority.
struct DeviceQAReadOnlyScope {
    enum Invalid: Error { case scope, host }
    let identifiers: Set<String>
    var allowsDeletion: Bool { false }
    init(identifiers: Set<String>) throws {
        guard !identifiers.isEmpty, identifiers.count <= 100, identifiers.allSatisfy({ !$0.isEmpty }) else { throw Invalid.scope }
        self.identifiers = identifiers
    }
    func permitted(_ requested: Set<String>) -> Set<String> { requested.intersection(identifiers) }
    static func authorized(bundleID: String?, flag: String?, physical: Bool, hostSession: String?) -> Bool {
        bundleID == "com.upupdays.stillmint.deviceqap0" && flag == "1" && physical && hostSession == "deviceqa-p0-readonly-host"
    }
}
#endif

@MainActor
final class PhotoLibraryService: NSObject, ObservableObject, PhotoLibraryServing, PHPhotoLibraryChangeObserver {
    @Published private(set) var access: LibraryAccess = .notDetermined
    @Published private(set) var changeToken = 0
    @Published private(set) var unavailableAssetCount = 0
    private(set) var visualUnavailableCount = 0
    private var completedScanCoverage: ScanCoverage?
    private(set) var lastSuccessfulScanAt: Date?
    private var committedDeepProgress: DeepScanProgress?
    private var committedDeepRevision: Int?
    private var committedDeepAccess: LibraryAccess?
    private var deepIntentGeneration = 0
    var deepScanProgress: DeepScanProgress? {
        guard access.permitsReading, let committedDeepProgress else { return nil }
        let currentAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard PhotoKitReadAccess.permits(currentAuthorization), committedDeepAccess == (currentAuthorization == .authorized ? .full : .limited),
              committedDeepRevision == changeToken else { return DeepScanWork.reviewRequired }
        return committedDeepProgress
    }
    var scanCoverage: ScanCoverage? {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard PhotoKitReadAccess.permits(authorization), let completedScanCoverage,
              completedScanCoverage.isCurrent(access: authorization == .authorized ? .full : .limited, libraryRevision: changeToken) else { return nil }
        return completedScanCoverage
    }
    private(set) var allVideos: [LibraryItem] = []
    private(set) var similarityClusters: [SimilarityCluster] = []
    private var indexedIdentities: [String: String] = [:]
    private var scanRules = ProtectionRules()
    private var scanManualIDs = Set<String>()
    func setScanProtection(rules: ProtectionRules, manuallyProtectedIDs: Set<String>) { scanRules = rules; scanManualIDs = manuallyProtectedIDs }
    func refreshedProtectionItems(_ items: [LibraryItem]) -> [LibraryItem] {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard !items.isEmpty, PhotoKitReadAccess.permits(authorization) else { return items }
        let oldByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let safeItems = items.filter { permittedIdentifiers([$0.id]).contains($0.id) }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: safeItems.map(\.id), options: nil)
        var staleGroupedIDs = Set<String>()
        let live = (0..<fetch.count).compactMap { index -> LibraryItem? in
            let asset = fetch.object(at: index)
            let identity = modificationIdentity(asset)
            let old = oldByID[asset.localIdentifier]
            let unchanged = identity != nil && indexedIdentities[asset.localIdentifier] == identity
            if old?.duplicateGroup != nil && !unchanged { staleGroupedIDs.insert(asset.localIdentifier) }
            if let old, unchanged, old.isFavorite == asset.isFavorite { return old }
            return classifyMetadata(asset, includeSmallVideos: true)
        }
        return PhotoMetadataReadAdapter.refresh(safeItems, authorization: authorization, staleGroupedIDs: staleGroupedIDs) { live }
    }
    private let imageManager = PHCachingImageManager()
    private let checkpointURL: URL
    private var deepJournal: DeepScanJobJournal { .init(directory: checkpointURL.deletingLastPathComponent().appendingPathComponent("stillmint-deep-journal-v1", isDirectory: true)) }
    private lazy var deepFeatureStore = DeepPhotoFeatureStore(directory: checkpointURL.deletingLastPathComponent().appendingPathComponent("stillmint-derived-photo-features-v2", isDirectory: true))
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var isObservingChanges = false
    #if DEBUG
    private var qaIdentifiers: Set<String>?
    #endif

    override init() {
        checkpointURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("clearkeep-scan.json")
        #if DEBUG
        // A QA binary must fail closed even when accidentally opened without its
        // XCTest launch parameters. Never scan the phone's preexisting library.
        if Bundle.main.bundleIdentifier == "com.upupdays.stillmint.deviceqap0" { qaIdentifiers = [] }
        #endif
        super.init()
        refreshAccess()
    }

    #if DEBUG
    init(qaReadOnlyIdentifiers: Set<String>, checkpointURL: URL) throws {
        let process = ProcessInfo.processInfo
        let args = process.arguments
        let flag = args.firstIndex(of: "--e2e-session-id")
        let session = flag.flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        #if targetEnvironment(simulator)
        let physical = false
        #else
        let physical = true
        #endif
        guard args.contains("--clearkeep-e2e"), DeviceQAReadOnlyScope.authorized(bundleID: Bundle.main.bundleIdentifier, flag: process.environment["CK_DEVICE_QA"], physical: physical, hostSession: session) else { throw DeviceQAReadOnlyScope.Invalid.host }
        qaIdentifiers = try DeviceQAReadOnlyScope(identifiers: qaReadOnlyIdentifiers).identifiers
        self.checkpointURL = checkpointURL
        super.init()
        refreshAccess()
    }
    #endif

    private func permittedIdentifiers(_ requested: Set<String>) -> Set<String> {
        #if DEBUG
        if let qaIdentifiers { return requested.intersection(qaIdentifiers) }
        #endif
        return requested
    }

    private func accessibleAssets(options: PHFetchOptions? = nil) -> PHFetchResult<PHAsset> {
        #if DEBUG
        if let qaIdentifiers { return PHAsset.fetchAssets(withLocalIdentifiers: Array(qaIdentifiers).sorted(), options: options) }
        #endif
        return PHAsset.fetchAssets(with: options)
    }

    // Export-only access seam. Reuses the exact QA and current authorization boundary.
    func archiveAccessibleAssets() throws -> [PHAsset] {
        refreshAccess()
        guard PhotoKitReadAccess.permits(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else { throw ArchiveFailure.noAccess }
        let result = accessibleAssets()
        return (0..<result.count).map { result.object(at: $0) }.filter { $0.mediaType == .image || $0.mediaType == .video }
    }

    func archiveAssets(identifiers: Set<String>) throws -> [PHAsset] {
        refreshAccess()
        guard PhotoKitReadAccess.permits(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else { throw ArchiveFailure.permissionChanged }
        guard permittedIdentifiers(identifiers) == identifiers else { throw ArchiveFailure.permissionChanged }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
        let assets = (0..<result.count).map { result.object(at: $0) }
        guard Set(assets.map(\.localIdentifier)) == identifiers else { throw ArchiveFailure.sourceChanged }
        return assets
    }

    private func protectionAlbumSnapshot() -> AlbumSnapshot {
        #if DEBUG
        if qaIdentifiers != nil { return .init(fullAccess: true) }
        #endif
        return PhotoAlbumAdapter.snapshot()
    }

    deinit { if isObservingChanges { PHPhotoLibrary.shared().unregisterChangeObserver(self) } }

    func refreshAccess() {
        let current: LibraryAccess = switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        case .denied, .restricted: .denied
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
        if current.permitsReading { beginObservingChanges() }
        else {
            allVideos = []; similarityClusters = []; completedScanCoverage = nil
            unavailableAssetCount = 0; visualUnavailableCount = 0
            updateCommittedDeep(nil)
            if access.permitsReading { deepIntentGeneration &+= 1 }
            indexedIdentities = [:]
            // A cache is not an alternative source of permission.
            try? FileManager.default.removeItem(at: checkpointURL)
            deepJournal.clear()
        }
        if current != access { access = current }
    }

    func requestAccess() async -> LibraryAccess {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        refreshAccess()
        return access
    }

    private func beginObservingChanges() {
        guard !isObservingChanges else { return }
        PHPhotoLibrary.shared().register(self)
        isObservingChanges = true
    }

    func manageAccess() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController else { return }
        if access == .limited { PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: root) }
        else if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    func scanIncrementally(progress: @escaping (Int, Int) -> Void) async throws -> [LibraryItem] {
        try await scanIncrementally(retryUnavailable: true, progress: progress)
    }

    func restoreCompletedScan() -> [LibraryItem]? {
        let readAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard PhotoKitReadAccess.permits(readAuthorization) else { return nil }
        var checkpoint = loadCheckpoint()
        guard checkpoint.completedCandidates != nil else { return nil }
        lastSuccessfulScanAt = checkpoint.lastSuccessfulScanAt
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(permittedIdentifiers(checkpoint.analyzedIdentifiers)), options: nil)
        var currentIDs = Set<String>(), unchangedIDs = Set<String>()
        var liveIdentities: [String: String] = [:]
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            currentIDs.insert(asset.localIdentifier)
            if let identity = modificationIdentity(asset) {
                liveIdentities[asset.localIdentifier] = identity
                if checkpoint.modificationIdentities[asset.localIdentifier] == identity { unchangedIDs.insert(asset.localIdentifier) }
            }
        }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == readAuthorization else { return nil }
        if currentIDs != checkpoint.analyzedIdentifiers {
            checkpoint.reconcile(currentIdentifiers: currentIDs)
            try? save(checkpoint)
        }
        indexedIdentities = checkpoint.modificationIdentities
        allVideos = checkpoint.items.filter { $0.isVideo && unchangedIDs.contains($0.id) }
        let restoredClusters = (checkpoint.visionBuckets?.values.flatMap(\.clusters) ?? [])
            + (checkpoint.deepScan?.photoWindows.values.flatMap(\.clusters) ?? [])
        similarityClusters = restoredClusters.filter { $0.memberIDs.allSatisfy(unchangedIDs.contains) }
        if var work = checkpoint.deepScan, work.progress != nil {
            let fullCount = accessibleAssets().count
            if fullCount == currentIDs.count && work.scope == Self.deepScope(authorization: readAuthorization, ids: currentIDs, identities: liveIdentities) {
                let context = deepCompletionContext(checkpoint)
                updateCommittedDeep(context.flatMap { work.restoredProgress(scope: work.scope, jobs: $0.jobs, photos: $0.photos, videos: $0.videos, searchedPhotos: $0.searchedPhotos, searchedVideos: $0.searchedVideos, identities: liveIdentities, featureAvailable: deepFeatureStore.contains) } ?? DeepScanWork.reviewRequired)
            } else { updateCommittedDeep(DeepScanWork.reviewRequired) }
        }
        return checkpoint.completedCandidates.map { ScanCheckpoint.visibleCandidates($0, identifiers: unchangedIDs) }
    }

    private func updateCommittedDeep(_ progress: DeepScanProgress?) {
        committedDeepProgress = progress; committedDeepRevision = changeToken; committedDeepAccess = access
    }

    func cancelDeepScanCheckpoint() {
        deepIntentGeneration &+= 1
        guard PhotoKitReadAccess.isGranted else { updateCommittedDeep(nil); return }
        var checkpoint = loadCheckpoint()
        checkpoint.deepScan?.progress = nil
        try? save(checkpoint)
        updateCommittedDeep(nil)
    }

    private func deepCompletionContext(_ checkpoint: ScanCheckpoint) -> (jobs: Set<String>, photos: [String], videos: [String], searchedPhotos: [String], searchedVideos: [String])? {
        let raw = checkpoint.items
        let protection = scanRules.evaluate(candidates: raw.map(\.optimizationCandidate), albumSnapshot: protectionAlbumSnapshot(), manuallyProtectedIDs: scanManualIDs)
        guard !protection.unknownBoundary else { return nil }
        let stills = raw.filter { $0.category == .exactDuplicates && checkpoint.modificationIdentities[$0.id] != nil }
        let photoExact = Dictionary(grouping: stills.filter { !$0.isEdited }) { "\($0.pixelWidth)x\($0.pixelHeight)-\($0.estimatedBytes)" }.values.filter { $0.count > 1 }.flatMap { $0.map(\.id) }
        let videos = raw.filter(\.isVideo)
        let videoExact = VideoContentIndex.exactCandidates(videos).map(\.id).filter { checkpoint.modificationIdentities[$0] != nil }
        let videoVisual = VideoContentIndex.deepVisualCandidates(videos.filter { !protection.excludedIDs.contains($0.id) }).map(\.id).filter { checkpoint.modificationIdentities[$0] != nil }
        let photoVisual = VisionSimilarityAdapter.deepCandidates(stills.filter { !protection.excludedIDs.contains($0.id) }.map(\.optimizationCandidate)).map(\.id)
        let jobs = Set(photoExact.map { "photoExact:" + $0 } + videoExact.map { "videoExact:" + $0 } + photoVisual.map { "photoVisual:" + $0 } + videoVisual.map { "videoVisual:" + $0 })
        let photoGroups = Dictionary(grouping: photoExact.filter { checkpoint.fingerprints[$0] != nil }) { checkpoint.fingerprints[$0]! }.values.filter { $0.count > 1 }
        let exactPhotos = Set(photoGroups.flatMap { $0 })
        let exactVideos = Set((checkpoint.videoContent ?? VideoContentIndex()).exactGroups(videos: videos).values.flatMap { $0.map(\.id) })
        return (jobs, photoVisual, videoVisual, photoVisual.filter { !exactPhotos.contains($0) }, videoVisual.filter { !exactVideos.contains($0) })
    }

    private static func deepScope(authorization: PHAuthorizationStatus, ids: Set<String>, identities: [String: String]) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(authorization.rawValue)\n".utf8))
        for id in ids.sorted() {
            let revision = identities[id] ?? ""
            hash.update(data: Data("\(id.utf8.count):\(id)\(revision.utf8.count):\(revision)".utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    private func replayDeepJobs(scope: String, checkpoint: inout ScanCheckpoint, work: inout DeepScanWork, index: inout VideoContentIndex) {
        for record in deepJournal.records() where record.isCurrent(scope: scope, identities: checkpoint.modificationIdentities) {
            if record.state == .checked {
                switch record.lane {
                case "photoExact": checkpoint.fingerprints[record.id] = record.digest
                case "photoVisual":
                    if let photo = record.photo { work.photoFeatures[record.id] = photo }
                    if let reference = record.photoReference { work.photoFeatureReferences = (work.photoFeatureReferences ?? [:]).merging([record.id: reference]) { _, new in new } }
                case "videoExact": index.exact[record.id] = .init(identity: record.identity, value: record.digest); index.deferredExactIDs?.remove(record.id)
                case "videoVisual": index.visual[record.id] = .init(identity: record.identity, value: record.video)
                default: break
                }
            }
            work.states["\(record.lane):\(record.id)"] = record.state
        }
    }

    func scanDeepSegment(retryUnavailable: Bool, progress: @escaping (DeepScanProgress) -> Void) async throws -> DeepScanSegment {
        refreshAccess()
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite), revision = changeToken
        guard PhotoKitReadAccess.permits(authorization) else { throw LibraryError.accessUnavailable }
        let intent = deepIntentGeneration
        progress(.unknown(.preparing))
        var checkpoint = loadCheckpoint()
        var priorByID = Dictionary(checkpoint.items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let assets = accessibleAssets()
        var ids = Set<String>(), changed = Set<String>()
        for offset in 0..<assets.count {
            if offset.isMultiple(of: 50) { try Task.checkCancellation(); await Task.yield() }
            let asset = assets.object(at: offset), id = asset.localIdentifier
            ids.insert(id)
            if checkpoint.needsAnalysis(identifier: id, modificationIdentity: modificationIdentity(asset)) || priorByID[id]?.isFavorite != asset.isFavorite || (asset.mediaType == .video && checkpoint.includesAllVideos != true) {
                changed.insert(id)
                priorByID[id] = classifyMetadata(asset, includeSmallVideos: true)
            }
        }
        checkpoint.items = priorByID.values.filter { ids.contains($0.id) }.sorted { $0.id < $1.id }
        checkpoint.reconcile(currentIdentifiers: ids)
        checkpoint.includesAllVideos = true
        let liveScope = Self.deepScope(authorization: authorization, ids: ids, identities: checkpoint.modificationIdentities)
        var work = checkpoint.deepScan ?? DeepScanWork(version: DeepScanWork.currentVersion, scope: liveScope)
        if work.version != DeepScanWork.currentVersion { work = DeepScanWork(version: DeepScanWork.currentVersion, scope: liveScope) }
        let scopeChanged = work.scope != liveScope
        let safeOldResults = ScanCheckpoint.visibleCandidates(checkpoint.completedCandidates ?? [], identifiers: ids.subtracting(changed))
        func scopeIsCurrent(checkMembership: Bool = false) -> Bool {
            PHPhotoLibrary.authorizationStatus(for: .readWrite) == authorization && changeToken == revision
                && (!checkMembership || authorization != .limited || existingIdentifiers(ids) == ids)
        }
        guard scopeIsCurrent(checkMembership: true) else { throw LibraryError.libraryChanged }
        if scopeChanged, !retryUnavailable {
            let stale = DeepScanWork.reviewRequired
            work.progress = stale
            checkpoint.deepScan = work; checkpoint.completedCandidates = safeOldResults
            try save(checkpoint); updateCommittedDeep(stale)
            return .init(items: safeOldResults, progress: stale)
        }
        if scopeChanged { work.photoSearch = nil; work.videoSearch = nil }
        work.scope = liveScope
        var index = checkpoint.videoContent ?? VideoContentIndex()
        if index.version != VideoContentIndex.algorithm { index = VideoContentIndex() }
        index.migrateVisualAlgorithm()
        replayDeepJobs(scope: liveScope, checkpoint: &checkpoint, work: &work, index: &index)
        work.invalidateLegacyPhotoFeatures()
        if retryUnavailable || work.progress == nil {
            // Persist intent before the first item. No cold launch starts work;
            // this gives the user a resume point even if iOS kills slice one.
            work.progress = .unknown(.running)
            checkpoint.deepScan = work; checkpoint.videoContent = index; checkpoint.completedCandidates = safeOldResults
            try save(checkpoint)
        }

        let raw = checkpoint.items
        let byID = Dictionary(raw.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let videos = raw.filter(\.isVideo)
        let stills = raw.filter { $0.category == .exactDuplicates && checkpoint.modificationIdentities[$0.id] != nil }
        let protection = scanRules.evaluate(candidates: raw.map(\.optimizationCandidate), albumSnapshot: protectionAlbumSnapshot(), manuallyProtectedIDs: scanManualIDs)
        let photoExact = Dictionary(grouping: stills.filter { !$0.isEdited }) { "\($0.pixelWidth)x\($0.pixelHeight)-\($0.estimatedBytes)" }
            .values.filter { $0.count > 1 }.flatMap { $0.map(\.id) }.sorted()
        let videoExact = VideoContentIndex.exactCandidates(videos).map(\.id).filter { checkpoint.modificationIdentities[$0] != nil }
        let videoVisual = protection.unknownBoundary ? [] : VideoContentIndex.deepVisualCandidates(videos.filter { !protection.excludedIDs.contains($0.id) }).map(\.id).filter { checkpoint.modificationIdentities[$0] != nil }
        let photoCandidates = protection.unknownBoundary ? [] : VisionSimilarityAdapter.deepCandidates(stills.filter { !protection.excludedIDs.contains($0.id) }.map(\.optimizationCandidate))
        let photoVisual = photoCandidates.map(\.id)
        work.migratePhotoFeatures(identifiers: photoVisual, identities: checkpoint.modificationIdentities, store: deepFeatureStore)

        for id in photoExact {
            if checkpoint.fingerprints[id] != nil { work.states[DeepScanLane.photoExact.key(id)] = .checked }
            else if checkpoint.excludedExactPhotoIDs?.contains(id) == true { work.states[DeepScanLane.photoExact.key(id)] = .technical }
        }
        for id in videoExact where index.exact[id]?.value != nil { work.states[DeepScanLane.videoExact.key(id)] = .checked }
        for id in videoExact where index.deferredExactIDs?.contains(id) == true && work.states[DeepScanLane.videoExact.key(id)] == nil {
            work.states[DeepScanLane.videoExact.key(id)] = .deferredLarge
        }
        for id in videoVisual where index.visual[id]?.value != nil { work.states[DeepScanLane.videoVisual.key(id)] = .checked }
        let lanes = DeepScanLane.allCases
        let candidates: [DeepScanLane: [String]] = [.photoExact: photoExact, .photoVisual: photoVisual, .videoExact: videoExact, .videoVisual: videoVisual, .largeVideo: videoExact]
        let jobs = Set(lanes.flatMap { lane in candidates[lane, default: []].map(lane.key) })
        if retryUnavailable {
            // Only explicit Start/Resume retries failures; later slices keep them terminal.
            work.resetExplicitRetries(jobs)
        }
        var queues: [DeepScanLane: [String]] = [:]
        for lane in lanes {
            let waiting = candidates[lane, default: []].filter { id in
                lane == .largeVideo ? work.states[lane.key(id)] == .deferredLarge : work.states[lane.key(id)] == nil
            }
            queues[lane] = Array(waiting.prefix(lane.limit))
        }
        let vision = VisionSimilarityAdapter()
        await vision.recordDiagnosticCandidates(photoVisual.count)
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(12))
        var quickVideoBytes = VideoContentIndex.exactByteLimit
        var heavyStarted = false
        var paused = false
        func journalJob(_ lane: DeepScanLane, _ id: String, _ version: String) throws {
            let key = lane.key(id)
            guard let state = work.states[key] else { return } // ordinary budget deferred, no work completed
            let name = lane == .largeVideo ? DeepScanLane.videoExact.rawValue : lane.rawValue
            let proof = state == .checked ? (lane == .photoExact ? checkpoint.fingerprints[id] : index.exact[id]?.value) : nil
            let photo = lane == .photoVisual && state == .checked ? work.photoFeatures[id] : nil
            let video = lane == .videoVisual && state == .checked ? index.visual[id]?.value : nil
            try deepJournal.record(.init(scope: liveScope, lane: name, id: id, identity: version, state: state, digest: proof, photo: photo, video: video,
                                         photoReference: lane == .photoVisual && state == .checked ? work.photoFeatureReferences?[id] : nil))
        }
        let initialComparisonsPending = (work.photoSearch?.remaining ?? photoVisual.count) + (work.videoSearch?.remaining ?? videoVisual.count)
        var initialProgress = work.coverage(jobs: jobs, phase: .running, comparisonPending: initialComparisonsPending)
        initialProgress.explanation = work.explanation(jobs: jobs, excludedExactPhotoIDs: checkpoint.excludedExactPhotoIDs ?? [], comparisonsComplete: false)
        progress(initialProgress)
        do {
            process: while queues.values.contains(where: { !$0.isEmpty }) && (clock.now < deadline || !heavyStarted && queues[.largeVideo]?.isEmpty == false) {
                try Task.checkCancellation()
                let thermal = ProcessInfo.processInfo.thermalState
                if thermal == .serious || thermal == .critical { paused = true; break }
                let nextLane = lanes[work.nextLane(laneCount: lanes.count)]
                guard var queue = queues[nextLane], !queue.isEmpty else { continue }
                if clock.now >= deadline && nextLane != .largeVideo { queues[nextLane] = []; continue }
                let id = queue.removeFirst()
                queues[nextLane] = queue
                if nextLane == .largeVideo { heavyStarted = true }
                if nextLane == .videoExact && quickVideoBytes <= 0 { continue }
                guard scopeIsCurrent(), let version = checkpoint.modificationIdentities[id], let asset = fetch(id), modificationIdentity(asset) == version else { throw LibraryError.libraryChanged }
                let job = nextLane.key(id)
                switch nextLane {
                case .photoExact, .videoExact, .largeVideo:
                    let photo = nextLane == .photoExact, large = nextLane == .largeVideo
                    guard byID[id]?.isEdited == false, !photo || !asset.mediaSubtypes.contains(.photoLive),
                          let resource = Self.singleOriginalResource(for: asset, expected: photo ? .photo : .video) else {
                        work.states[job] = .technical; try journalJob(nextLane, id, version); continue
                    }
                    let cap: Int64 = large ? 2 * 1_024 * 1_024 * 1_024 : photo ? 64 * 1_024 * 1_024 : quickVideoBytes
                    let result = await PhotoKitCallbackBridge.boundedResourceStats(resource, byteLimit: cap, timeout: .seconds(large ? 120 : 8))
                    try Task.checkCancellation()
                    guard scopeIsCurrent(), let current = fetch(id), modificationIdentity(current) == version else { throw LibraryError.libraryChanged }
                    if result.stop == .thermal { paused = true; break process }
                    if nextLane == .videoExact { quickVideoBytes = max(0, quickVideoBytes - result.bytesRead) }
                    if let digest = result.digest {
                        if photo { checkpoint.fingerprints[id] = digest }
                        else { index.exact[id] = .init(identity: version, value: digest); index.deferredExactIDs?.remove(id) }
                        work.states[job] = .checked
                    } else if result.stop == .deadline || result.stop == .byteLimit {
                        if nextLane == .videoExact {
                            if result.stop == .deadline || cap == VideoContentIndex.exactByteLimit { work.states[job] = .deferredLarge }
                        } else { work.states[job] = .technical }
                    } else { work.states[job] = .unreadable }
                case .photoVisual:
                    let result = await vision.deepFeature(identifier: id)
                    try Task.checkCancellation()
                    guard scopeIsCurrent(), let current = fetch(id), modificationIdentity(current) == version else { throw LibraryError.libraryChanged }
                    switch result {
                    case .checked(let feature):
                        let key = DeepPhotoFeatureStore.key(id: id, identity: version)
                        do { try deepFeatureStore.put(feature, key: key); work.photoFeatureReferences?[id] = key; work.states[job] = .checked }
                        catch { work.states[job] = .technical }
                    case .unreadable: work.states[job] = .unreadable
                    case .technical: work.states[job] = .technical
                    }
                case .videoVisual:
                    let result = await VideoSimilarityAdapter.deepFingerprint(identifier: id)
                    try Task.checkCancellation()
                    guard scopeIsCurrent(), let current = fetch(id), modificationIdentity(current) == version else { throw LibraryError.libraryChanged }
                    switch result {
                    case .checked(let descriptor): index.visual[id] = .init(identity: version, value: descriptor); work.states[job] = .checked
                    case .unreadable: work.states[job] = .unreadable
                    case .technical: work.states[job] = .technical
                    }
                }
                try journalJob(nextLane, id, version)
                await Task.yield()
            }
        } catch is CancellationError {
            if work.pause(jobs: jobs, comparisonPending: (work.photoSearch?.remaining ?? photoVisual.count) + (work.videoSearch?.remaining ?? videoVisual.count), scopeIsCurrent: scopeIsCurrent(checkMembership: true), intentIsCurrent: intent == deepIntentGeneration) {
                checkpoint.deepScan = work; checkpoint.videoContent = index; checkpoint.completedCandidates = safeOldResults
                try save(checkpoint); deepJournal.clear(); updateCommittedDeep(work.progress)
            }
            throw CancellationError()
        }
        try Task.checkCancellation()
        guard scopeIsCurrent(checkMembership: true) else { throw LibraryError.libraryChanged }
        let photoGroups = Dictionary(grouping: photoExact.filter { checkpoint.fingerprints[$0] != nil }) { checkpoint.fingerprints[$0]! }.filter { $0.value.count > 1 }
        let exactPhotoIDs = Set(photoGroups.values.flatMap { $0 })
        let searchPhotoIDs = photoVisual.filter { !exactPhotoIDs.contains($0) }
        let exactVideoIDs = Set(index.exactGroups(videos: videos).values.flatMap { $0.map(\.id) })
        let searchVideoIDs = videoVisual.filter { !exactVideoIDs.contains($0) }
        let photoAlgorithm = VisionSimilarityAdapter.globalAlgorithm
        let videoAlgorithm = "video-global-anchor-v2"
        if work.photoSearch?.isCurrent(algorithm: photoAlgorithm, scope: liveScope, ids: searchPhotoIDs) != true {
            work.photoSearch = .init(algorithm: photoAlgorithm, scope: liveScope, orderedIDs: searchPhotoIDs)
        }
        if work.videoSearch?.isCurrent(algorithm: videoAlgorithm, scope: liveScope, ids: searchVideoIDs) != true {
            work.videoSearch = .init(algorithm: videoAlgorithm, scope: liveScope, orderedIDs: searchVideoIDs)
        }
        var comparisons = 0
        let photoReady = Set(searchPhotoIDs.filter { work.states[DeepScanLane.photoVisual.key($0)] == .checked })
        let photoTerminal = Set(searchPhotoIDs.filter { let state = work.states[DeepScanLane.photoVisual.key($0)]; return state == .technical || state == .unreadable })
        do {
          if !paused {
            while comparisons < 64 && clock.now < deadline {
                try Task.checkCancellation()
                guard scopeIsCurrent() else { throw LibraryError.libraryChanged }
                guard let pair = work.photoSearch?.nextPair(ready: photoReady, terminal: photoTerminal) else { break }
                guard let anchorKey = work.photoFeatureReferences?[pair.anchor], let anchor = deepFeatureStore.get(anchorKey) else {
                    work.states[DeepScanLane.photoVisual.key(pair.anchor)] = .technical
                    work.photoFeatureReferences?.removeValue(forKey: pair.anchor); work.photoSearch = nil; break
                }
                guard let candidateKey = work.photoFeatureReferences?[pair.candidate], let candidate = deepFeatureStore.get(candidateKey) else {
                    work.states[DeepScanLane.photoVisual.key(pair.candidate)] = .technical
                    work.photoFeatureReferences?.removeValue(forKey: pair.candidate); work.photoSearch = nil; break
                }
                let match = await vision.compareDeep(anchor: anchor, candidate: candidate)
                try Task.checkCancellation()
                guard scopeIsCurrent() else { throw LibraryError.libraryChanged }
                switch match {
                case .match: work.photoSearch?.record(matches: true)
                case .different: work.photoSearch?.record(matches: false)
                case .invalidAnchor, .invalidCandidate, .degenerate:
                    let invalid = match == .invalidAnchor ? pair.anchor : pair.candidate
                    work.states[DeepScanLane.photoVisual.key(invalid)] = .technical
                    work.photoFeatureReferences?.removeValue(forKey: invalid); work.photoSearch = nil
                }
                comparisons += 1
                if work.photoSearch == nil { break }
                await Task.yield()
            }
            let ready = Set(searchVideoIDs.filter { index.visual[$0]?.value != nil })
            let terminal = Set(searchVideoIDs.filter { let state = work.states[DeepScanLane.videoVisual.key($0)]; return state == .technical || state == .unreadable })
            while comparisons < 128 && clock.now < deadline {
                try Task.checkCancellation()
                guard scopeIsCurrent() else { throw LibraryError.libraryChanged }
                guard let pair = work.videoSearch?.nextPair(ready: ready, terminal: terminal),
                      let anchor = index.visual[pair.anchor]?.value, let candidate = index.visual[pair.candidate]?.value else { break }
                work.videoSearch?.record(matches: candidate.isSimilar(to: anchor))
                comparisons += 1
                await Task.yield()
            }
        }
        } catch is CancellationError {
            let remaining = (work.photoSearch?.remaining ?? searchPhotoIDs.count) + (work.videoSearch?.remaining ?? searchVideoIDs.count)
            if work.pause(jobs: jobs, comparisonPending: remaining, scopeIsCurrent: scopeIsCurrent(checkMembership: true), intentIsCurrent: intent == deepIntentGeneration) {
                checkpoint.deepScan = work; checkpoint.videoContent = index; checkpoint.completedCandidates = safeOldResults
                try save(checkpoint); deepJournal.clear(); updateCommittedDeep(work.progress)
            }
            throw CancellationError()
        }
        let photoClusters = (work.photoSearch?.clusteredIDs ?? []).compactMap { ids -> SimilarityCluster? in
            let members = ids.compactMap { byID[$0]?.optimizationCandidate }
            guard members.count == ids.count else { return nil }
            return .init(id: "visual-" + ids[0], memberIDs: ids, keeper: KeeperPolicy.suggest(members), algorithmVersion: photoAlgorithm, whyGrouped: ["Visual feature match"])
        }
        var photoVisualKeeperWindows: [String: VisionBucketSnapshot] = [:]
        for cluster in photoClusters {
            let versions = Dictionary(uniqueKeysWithValues: cluster.memberIDs.compactMap { id in checkpoint.modificationIdentities[id].map { (id, $0) } })
            photoVisualKeeperWindows["global-" + cluster.id] = .init(algorithm: photoAlgorithm, identities: versions, clusters: [cluster], unavailableIDs: [])
        }
        var videoItems: [LibraryItem] = []
        for (hash, members) in index.exactGroups(videos: videos).sorted(by: { $0.key < $1.key }) {
            let keeper = KeeperPolicy.suggest(members.map(\.optimizationCandidate))?.id ?? members.map(\.id).min()
            videoItems += members.map { $0.regrouped(category: .exactDuplicateVideos, group: "video-exact-" + hash, keeper: $0.id == keeper) }
        }
        work.videoWindows = [:]
        for ids in work.videoSearch?.clusteredIDs ?? [] {
            let members = ids.compactMap { byID[$0] }, keeper = KeeperPolicy.suggest(ids.compactMap { byID[$0]?.optimizationCandidate })?.id ?? ids.min()
            videoItems += members.map { $0.regrouped(category: .similarVideos, group: "video-visual-" + ids[0], keeper: $0.id == keeper) }
            let cluster = SimilarityCluster(id: "video-visual-" + ids[0], memberIDs: ids, keeper: keeper.map { .init(id: $0, reasons: []) }, algorithmVersion: videoAlgorithm, whyGrouped: ["Visual feature match"])
            let versions = Dictionary(uniqueKeysWithValues: ids.compactMap { id in checkpoint.modificationIdentities[id].map { (id, $0) } })
            work.videoWindows?[cluster.id] = .init(algorithm: videoAlgorithm, identities: versions, clusters: [cluster], unavailableIDs: [])
        }
        let groupedVideos = Set(videoItems.map(\.id))
        var output = raw.filter { item in
            item.category == .screenshots || (item.isVideo && !groupedVideos.contains(item.id) && (item.category == .screenRecordings || item.estimatedBytes >= 100 * 1_024 * 1_024))
        } + videoItems
        for key in photoGroups.keys.sorted() {
            output += photoGroups[key, default: []].compactMap { byID[$0]?.regrouped(category: .exactDuplicates, group: "exact-" + key, keeper: false) }
        }
        for cluster in photoClusters.sorted(by: { $0.id < $1.id }) {
            output += cluster.memberIDs.compactMap { byID[$0]?.regrouped(category: .similar, group: cluster.id, keeper: cluster.keeper?.id == $0) }
        }
        // A partially sampled window must not hide a still-valid prior photo group.
        if !protection.unknownBoundary {
            let offered = Set(output.map(\.id))
            let oldGroups = Dictionary(grouping: safeOldResults.filter { $0.category == .similar }) { $0.duplicateGroup ?? $0.id }
            let retained = oldGroups.values.filter { $0.count > 1 && $0.allSatisfy { !offered.contains($0.id) && !protection.excludedIDs.contains($0.id) } }
            output += retained.flatMap { $0 }
        }
        try Task.checkCancellation()
        guard scopeIsCurrent(checkMembership: true) else { throw LibraryError.libraryChanged }
        var summary = work.coverage(jobs: jobs, phase: paused ? .paused : .running)
        let comparisonPending = (work.photoSearch?.remaining ?? searchPhotoIDs.count) + (work.videoSearch?.remaining ?? searchVideoIDs.count)
        summary.comparisonPending = comparisonPending
        summary.pending += comparisonPending
        summary.checked += max(0, searchPhotoIDs.count + searchVideoIDs.count - comparisonPending)
        if summary.pending == 0, work.photoSearch?.complete == true, work.videoSearch?.complete == true, !protection.unknownBoundary {
            summary.phase = .completed
            work.completion = .init(algorithm: DeepScanCompletion.algorithm, extraction: DeepPhotoFeatureStore.extractionVersion, scope: liveScope, jobs: jobs, eligiblePhotos: photoVisual, eligibleVideos: videoVisual)
        } else { work.completion = nil }
        if protection.unknownBoundary { summary.phase = .needsReview; summary.reviewReason = DeepScanWork.reviewReason }
        summary.explanation = work.explanation(jobs: jobs, excludedExactPhotoIDs: checkpoint.excludedExactPhotoIDs ?? [],
                                               comparisonsComplete: summary.phase == .completed && work.photoSearch?.complete == true,
                                               pausedForHeat: paused)
        work.progress = intent == deepIntentGeneration ? summary : nil
        work.photoWindows = photoVisualKeeperWindows
        checkpoint.deepScan = work; checkpoint.videoContent = index; checkpoint.completedCandidates = output
        checkpoint.updatedAt = Date()
        try save(checkpoint)
        deepJournal.clear()
        allVideos = videos; indexedIdentities = checkpoint.modificationIdentities; similarityClusters = photoClusters
        updateCommittedDeep(work.progress)
        if intent != deepIntentGeneration { throw CancellationError() }
        return .init(items: output, progress: summary)
    }

    func scanIncrementally(retryUnavailable: Bool, progress: @escaping (Int, Int) -> Void) async throws -> [LibraryItem] {
        refreshAccess()
        let readAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard PhotoKitReadAccess.permits(readAuthorization) else { throw LibraryError.accessUnavailable }
        completedScanCoverage = nil
        let scanAccess = access
        let scanRevision = changeToken
        var checkpoint = loadCheckpoint()
        let previousCheckpoint = checkpoint
        var itemByID = Dictionary(checkpoint.items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets = accessibleAssets(options: options)
        let total = assets.count
        var currentIDs = Set<String>()
        var metadataFinished = false
        // Keep a paused scan resumable without serializing the entire growing index
        // every 50 assets. Never save intermediate work from an older access scope.
        defer {
            if Task.isCancelled, PHPhotoLibrary.authorizationStatus(for: .readWrite) == readAuthorization, changeToken == scanRevision {
                if !metadataFinished { checkpoint.items = itemByID.values.sorted { $0.id < $1.id } }
                checkpoint.reconcile(currentIdentifiers: existingIdentifiers(checkpoint.analyzedIdentifiers))
                if let completed = checkpoint.completedCandidates {
                    let unchanged = Set(completed.compactMap { item in
                        guard let identity = checkpoint.modificationIdentities[item.id], previousCheckpoint.modificationIdentities[item.id] == identity else { return nil as String? }
                        return item.id
                    })
                    checkpoint.completedCandidates = ScanCheckpoint.visibleCandidates(completed, identifiers: unchanged)
                }
                try? save(checkpoint)
            }
        }
        for index in 0..<total {
            try Task.checkCancellation()
            let asset = assets.object(at: index)
            currentIDs.insert(asset.localIdentifier)
            let identity = modificationIdentity(asset)
            let changed = checkpoint.needsAnalysis(identifier: asset.localIdentifier, modificationIdentity: identity)
            if changed || (asset.mediaType == .video && checkpoint.includesAllVideos != true) || itemByID[asset.localIdentifier]?.isFavorite != asset.isFavorite {
                itemByID[asset.localIdentifier] = classifyMetadata(asset, includeSmallVideos: true)
            }
            if index.isMultiple(of: 50) || index == total - 1 {
                progress(index + 1, total)
                await Task.yield()
            }
        }
        if total == 0 { progress(0, 0) }
        checkpoint.items = itemByID.values.sorted { $0.id < $1.id }
        checkpoint.includesAllVideos = true
        checkpoint.reconcile(currentIdentifiers: currentIDs)
        metadataFinished = true
        if retryUnavailable { checkpoint.unavailableExactIDs = [] }
        // Exact hashing is deliberately lazy and bounded. Metadata groups make unrelated
        // assets ineligible, while the budget prevents one scan from streaming a huge library.
        let hashBudget = 500
        let exactPhotos = checkpoint.items.filter { $0.category == .exactDuplicates }
        let metadataGroups = Dictionary(grouping: exactPhotos) { item in
            "\(item.pixelWidth)x\(item.pixelHeight)-\(item.estimatedBytes)"
        }
        let eligibleExact = metadataGroups.values.filter { $0.count > 1 }.flatMap { $0 }
        var unavailableExactIDs = checkpoint.unavailableExactIDs ?? []
        var excludedExactPhotoIDs = checkpoint.excludedExactPhotoIDs ?? []
        let needsFingerprint = eligibleExact.filter { item in
            checkpoint.modificationIdentities[item.id] != nil && !item.isEdited && checkpoint.fingerprints[item.id] == nil
                && !unavailableExactIDs.contains(item.id) && !excludedExactPhotoIDs.contains(item.id)
        }
        for item in needsFingerprint.sorted(by: { $0.id < $1.id }).prefix(hashBudget) {
            try Task.checkCancellation()
            guard let asset = fetch(item.id) else { unavailableExactIDs.insert(item.id); continue }
            guard !asset.mediaSubtypes.contains(.photoLive), let resource = Self.singleOriginalResource(for: asset, expected: .photo) else {
                excludedExactPhotoIDs.insert(item.id); continue
            }
            if let stats = await PhotoKitCallbackBridge.resourceStats(resource) { checkpoint.fingerprints[asset.localIdentifier] = stats.1 }
            else { unavailableExactIDs.insert(item.id) }
        }
        checkpoint.unavailableExactIDs = unavailableExactIDs
        checkpoint.excludedExactPhotoIDs = excludedExactPhotoIDs
        let raw = checkpoint.items
        // Only reconciled current candidates count; modification identity invalidates old hashes.
        let eligibleExactIDs = Set(eligibleExact.filter { !$0.isEdited }.map(\.id)).subtracting(excludedExactPhotoIDs)
        let coverage = ScanCoverage(metadataReviewedCount: total, accessibleItemCount: total, eligibleExactIDs: eligibleExactIDs, fingerprintedIDs: Set(checkpoint.fingerprints.keys), newHashLimit: hashBudget, recordedAccess: scanAccess, libraryRevision: scanRevision)
        let protection = scanRules.evaluate(candidates: raw.map(\.optimizationCandidate), albumSnapshot: protectionAlbumSnapshot(), manuallyProtectedIDs: scanManualIDs)
        let hashGroups = Dictionary(grouping: raw.filter { eligibleExactIDs.contains($0.id) && checkpoint.fingerprints[$0.id] != nil }) { checkpoint.fingerprints[$0.id]! }.filter { $0.value.count > 1 }
        let exactIDs = Set(hashGroups.values.flatMap { $0.map(\.id) })
        let eligible = raw.filter { $0.category == .exactDuplicates && checkpoint.modificationIdentities[$0.id] != nil && !exactIDs.contains($0.id) && !protection.excludedIDs.contains($0.id) }
        let plan = VisionSimilarityAdapter.refreshPlan(candidates: eligible.map(\.optimizationCandidate), identities: checkpoint.modificationIdentities, deepWindows: protection.unknownBoundary ? [:] : checkpoint.deepScan?.photoWindows ?? [:], retryUnavailable: retryUnavailable)
        let verifiedDeepWindows = plan.windows
        let visual = protection.unknownBoundary ? nil : try await VisionSimilarityAdapter().analyze(plan.candidates, identities: checkpoint.modificationIdentities, cached: checkpoint.visionBuckets ?? [:], retryUnavailable: retryUnavailable)
        let clusters = (visual?.clusters ?? []) + verifiedDeepWindows.flatMap(\.clusters)
        let byID = Dictionary(raw.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let videos = raw.filter(\.isVideo)
        let videoResult = try await videoGroups(videos: videos, checkpoint: checkpoint, retryUnavailable: retryUnavailable)
        checkpoint.videoContent = videoResult.index
        let groupedVideoIDs = Set(videoResult.items.map(\.id))
        var output = raw.filter { $0.category == .screenshots || ($0.isVideo && !groupedVideoIDs.contains($0.id) && ($0.category == .screenRecordings || $0.estimatedBytes >= 100 * 1_024 * 1_024)) }
        output += videoResult.items
        for hash in hashGroups.keys.sorted() {
            let members = hashGroups[hash] ?? []
            for item in members { output.append(item.regrouped(category: .exactDuplicates, group: "exact-" + hash, keeper: false)) }
        }
        for cluster in clusters {
            for id in cluster.memberIDs { if let item = byID[id] { output.append(item.regrouped(category: .similar, group: cluster.id, keeper: cluster.keeper?.id == id)) } }
        }
        try Task.checkCancellation()
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == readAuthorization, changeToken == scanRevision,
              scanAccess != .limited || existingIdentifiers(currentIDs) == currentIDs else { throw LibraryError.libraryChanged }
        checkpoint.completedCandidates = output
        checkpoint.visionBuckets = visual?.buckets
        if let work = checkpoint.deepScan, work.progress != nil {
            let signature = Self.deepScope(authorization: readAuthorization, ids: currentIDs, identities: checkpoint.modificationIdentities)
            if signature != work.scope { updateCommittedDeep(DeepScanWork.reviewRequired) }
            else {
                let context = deepCompletionContext(checkpoint)
                updateCommittedDeep(context.flatMap { work.restoredProgress(scope: signature, jobs: $0.jobs, photos: $0.photos, videos: $0.videos, searchedPhotos: $0.searchedPhotos, searchedVideos: $0.searchedVideos, identities: checkpoint.modificationIdentities, featureAvailable: deepFeatureStore.contains) } ?? DeepScanWork.reviewRequired)
            }
        }
        checkpoint.lastSuccessfulScanAt = Date()
        if checkpoint != previousCheckpoint {
            checkpoint.updatedAt = Date()
            try save(checkpoint)
        }
        lastSuccessfulScanAt = checkpoint.lastSuccessfulScanAt
        completedScanCoverage = coverage
        allVideos = videos
        indexedIdentities = checkpoint.modificationIdentities
        similarityClusters = clusters
        unavailableAssetCount = unavailableExactIDs.intersection(eligibleExactIDs).count
        visualUnavailableCount = (visual?.unavailableIDs.count ?? 0) + videoResult.unavailableVisualCount
        return output
    }

    private func videoGroups(videos: [LibraryItem], checkpoint: ScanCheckpoint, retryUnavailable: Bool) async throws -> (items: [LibraryItem], index: VideoContentIndex, unavailableVisualCount: Int) {
        var index = checkpoint.videoContent ?? VideoContentIndex()
        if index.version != VideoContentIndex.algorithm { index = VideoContentIndex() }
        index.migrateVisualAlgorithm()
        let current = checkpoint.modificationIdentities
        index.exact = index.exact.filter { current[$0.key] == $0.value.identity }
        index.visual = index.visual.filter { current[$0.key] == $0.value.identity }
        var pendingBytes = VideoContentIndex.exactByteLimit
        let exact = VideoContentIndex.exactCandidates(videos)
        let pendingExact = exact.filter { current[$0.id] != nil && index.exact[$0.id] == nil && index.deferredExactIDs?.contains($0.id) != true }
            + (retryUnavailable ? exact.filter { current[$0.id] != nil && index.exact[$0.id].map { $0.value == nil } == true && index.deferredExactIDs?.contains($0.id) != true } : [])
        for item in pendingExact.prefix(VideoContentIndex.exactCountLimit) {
            try Task.checkCancellation()
            guard pendingBytes > 0, let identity = current[item.id] else { break }
            guard let asset = fetch(item.id), let resource = Self.singleOriginalResource(for: asset, expected: .video) else {
                index.exact[item.id] = .init(identity: identity, value: nil); continue
            }
            let cap = pendingBytes
            let result = await PhotoKitCallbackBridge.boundedResourceStats(resource, byteLimit: cap)
            try Task.checkCancellation()
            pendingBytes -= result.bytesRead
            // An incomplete stream never becomes an exact digest. Preserve a pending
            // candidate when this scan's aggregate limit, not an asset failure, stopped it.
            if result.stop == .byteLimit {
                if cap == VideoContentIndex.exactByteLimit { index.deferredExactIDs = (index.deferredExactIDs ?? []).union([item.id]) }
            } else {
                index.exact[item.id] = .init(identity: identity, value: result.digest)
            }
        }

        let exactIDs = Set(index.exactGroups(videos: videos).values.flatMap { $0.map(\.id) })
        let visual = VideoContentIndex.visualCandidates(videos.filter { !exactIDs.contains($0.id) })
        let pendingVisual = visual.filter { current[$0.id] != nil && index.visual[$0.id] == nil }
            + (retryUnavailable ? visual.filter { current[$0.id] != nil && index.visual[$0.id].map { $0.value == nil } == true } : [])
        for item in pendingVisual.prefix(VideoContentIndex.visualCountLimit) {
            try Task.checkCancellation()
            guard let identity = current[item.id] else { continue }
            let result = await VideoSimilarityAdapter.localFingerprint(identifier: item.id)
            try Task.checkCancellation()
            index.visual[item.id] = .init(identity: identity, value: result)
        }
        let unavailable = visual.filter { index.visual[$0.id].map { $0.value == nil } ?? false }.count
        let byID = Dictionary(videos.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let exactIDsNow = Set(index.exactGroups(videos: videos).values.flatMap { $0.map(\.id) })
        let retained = checkpoint.deepScan?.retainedVideoClusters(identities: current, eligibleIDs: Set(byID.keys), exactIDs: exactIDsNow) ?? []
        let retainedIDs = Set(retained.flatMap(\.memberIDs))
        let deepItems = retained.flatMap { cluster in cluster.memberIDs.compactMap { id in
            byID[id]?.regrouped(category: .similarVideos, group: cluster.id, keeper: cluster.keeper?.id == id)
        } }
        return (index.grouped(videos: videos.filter { !retainedIDs.contains($0.id) }) + deepItems, index, unavailable)
    }

    static func isSingleOriginal(resourceTypes: [PHAssetResourceType], expected: PHAssetResourceType) -> Bool {
        resourceTypes == [expected]
    }

    private static func singleOriginalResource(for asset: PHAsset, expected: PHAssetResourceType) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return isSingleOriginal(resourceTypes: resources.map(\.type), expected: expected) ? resources.first : nil
    }

    /// Fresh bounded metadata evidence, never indexed identities or media bytes.
    func validationSnapshot(identifiers: Set<String>) -> LibraryValidationSnapshot? {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite), revision = changeToken
        guard PhotoKitReadAccess.permits(authorization), identifiers == permittedIdentifiers(identifiers) else { return nil }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
        var identities: [String: String] = [:]
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            let resources = PHAssetResource.assetResources(for: asset).map { $0.type.rawValue }.sorted()
            let values = [asset.modificationDate.map { String($0.timeIntervalSince1970) } ?? "nil", String(asset.pixelWidth), String(asset.pixelHeight), String(asset.duration), String(asset.mediaType.rawValue), String(asset.mediaSubtypes.rawValue), String(asset.isFavorite), resources.map(String.init).joined(separator: ",")]
            identities[asset.localIdentifier] = Data(SHA256.hash(data: Data(values.joined(separator: "|").utf8))).base64EncodedString()
        }
        guard authorization == PHPhotoLibrary.authorizationStatus(for: .readWrite), revision == changeToken else { return nil }
        return .init(access: authorization == .authorized ? .full : .limited, revision: revision, identities: identities)
    }

    private func modificationIdentity(_ asset: PHAsset) -> String? {
        asset.modificationDate.map { "\($0.timeIntervalSince1970)-\(asset.pixelWidth)-\(asset.pixelHeight)-\(asset.duration)" }
    }

    private func classifyMetadata(_ asset: PHAsset, includeSmallVideos: Bool = false) -> LibraryItem? {
        let resources = PHAssetResource.assetResources(for: asset)
        // Public PhotoKit exposes no resource byte count without reading the resource.
        // Use a conservative estimate for the review UI and label it as estimated.
        let pixels = Int64(asset.pixelWidth) * Int64(asset.pixelHeight)
        let bytes = asset.mediaType == .video
            ? max(1, Int64(asset.duration * 6_000_000 / 8))
            : max(1, pixels / 4)
        let edited = resources.contains { $0.type == .adjustmentData || $0.type == .adjustmentBasePhoto }
        let category: MediaCategory?
        if asset.mediaType == .image && asset.mediaSubtypes.contains(.photoScreenshot) { category = .screenshots }
        else if asset.mediaType == .video && asset.mediaSubtypes.contains(.videoScreenRecording) { category = .screenRecordings }
        else if asset.mediaType == .video && (includeSmallVideos || bytes >= 100 * 1_024 * 1_024) { category = .largeVideos }
        else if asset.mediaType == .image { category = .exactDuplicates }
        else { category = nil }
        guard let category else { return nil }
        return LibraryItem(id: asset.localIdentifier, category: category, createdAt: asset.creationDate, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, duration: asset.duration, estimatedBytes: bytes, isFavorite: asset.isFavorite, isEdited: edited, isVideo: asset.mediaType == .video, duplicateGroup: nil)
    }

    static func finalizePhotoCandidates(_ items: [LibraryItem], fingerprints: [String: String]) -> CandidateFinalization {
        let hashCounts = Dictionary(grouping: fingerprints.values, by: { $0 }).mapValues(\.count)
        let photos = items.filter { $0.category == .exactDuplicates }.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        var result: [LibraryItem] = []
        var emittedIdentifiers = Set<String>()
        var operationCount = fingerprints.count + items.count
        func appendUnique(_ item: LibraryItem) {
            operationCount += 1
            if emittedIdentifiers.insert(item.id).inserted { result.append(item) }
        }
        for item in items where item.category != .exactDuplicates { appendUnique(item) }
        var priorByBucket: [String: LibraryItem] = [:]
        for item in photos {
            operationCount += 1
            if let hash = fingerprints[item.id], (hashCounts[hash] ?? 0) > 1 { appendUnique(item); continue }
            guard let date = item.createdAt else { continue }
            let bucket = "\(Int(date.timeIntervalSince1970 / 3))-\(item.pixelWidth / 100)x\(item.pixelHeight / 100)"
            operationCount += 1
            if let prior = priorByBucket[bucket] {
                let group = "similar-\(bucket)"
                let keeper = LibraryItem(id: prior.id, category: .similar, createdAt: prior.createdAt, pixelWidth: prior.pixelWidth, pixelHeight: prior.pixelHeight, duration: prior.duration, estimatedBytes: prior.estimatedBytes, isFavorite: prior.isFavorite, isEdited: prior.isEdited, isVideo: false, duplicateGroup: group, isSuggestedKeeper: true)
                appendUnique(keeper)
                appendUnique(LibraryItem(id: item.id, category: .similar, createdAt: item.createdAt, pixelWidth: item.pixelWidth, pixelHeight: item.pixelHeight, duration: item.duration, estimatedBytes: item.estimatedBytes, isFavorite: item.isFavorite, isEdited: item.isEdited, isVideo: false, duplicateGroup: group))
            } else { priorByBucket[bucket] = item }
        }
        return CandidateFinalization(items: result, operationCount: operationCount)
    }

    func thumbnail(identifier: String, targetSize: CGSize) async -> UIImage? {
        guard let asset = fetch(identifier) else { return nil }
        return await PhotoKitCallbackBridge.thumbnail(manager: imageManager, asset: asset, targetSize: targetSize)
    }

    func image(identifier: String) async -> UIImage? {
        guard let asset = fetch(identifier) else { return nil }
        return await PhotoKitCallbackBridge.image(manager: imageManager, asset: asset)
    }

    func playerItem(identifier: String) async -> AVPlayerItem? {
        guard let asset = fetch(identifier) else { return nil }
        return await PhotoKitCallbackBridge.playerItem(manager: imageManager, asset: asset)
    }

    func existingIdentifiers(_ identifiers: Set<String>) -> Set<String> {
        // No permission means unknown, not evidence that these assets were deleted.
        guard !identifiers.isEmpty, PhotoKitReadAccess.isGranted else { return [] }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: Array(permittedIdentifiers(identifiers)), options: nil)
        var found = Set<String>()
        for index in 0..<result.count { found.insert(result.object(at: index).localIdentifier) }
        return found
    }

    func delete(identifiers: Set<String>) async throws {
        #if DEBUG
        if qaIdentifiers != nil { throw DeviceQAReadOnlyScope.Invalid.scope }
        #endif
        guard PhotoKitReadAccess.isGranted else { throw LibraryError.accessUnavailable }
        guard !identifiers.isEmpty else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(identifiers), options: nil)
        guard assets.count == identifiers.count else { throw LibraryError.libraryChanged }
        // Photos executes this block on its own queue. A closure inferred here
        // without @Sendable inherits MainActor and traps on that queue in Swift 6.
        let change: @Sendable () -> Void = { PHAssetChangeRequest.deleteAssets(assets) }
        try await PHPhotoLibrary.shared().performChanges(change)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        enqueueLibraryChange()
    }

    /// PhotoKit invokes its observer on a private queue. Keep this Objective-C entry
    /// point free of actor-isolated reads and hop immediately to the UI actor.
    nonisolated func enqueueLibraryChange() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            refreshAccess()
            changeToken += 1
        }
    }

    private func fetch(_ identifier: String) -> PHAsset? {
        guard !identifier.isEmpty, PhotoKitReadAccess.isGranted, permittedIdentifiers([identifier]).contains(identifier) else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }
    private func loadCheckpoint() -> ScanCheckpoint {
        guard let data = try? Data(contentsOf: checkpointURL), var checkpoint = try? decoder.decode(ScanCheckpoint.self, from: data), checkpoint.schemaVersion == 3 else {
            var checkpoint = ScanCheckpoint(); checkpoint.migratePhotoExactResourcePolicy(); return checkpoint
        }
        checkpoint.migratePhotoExactResourcePolicy()
        #if DEBUG
        if let qaIdentifiers { checkpoint.reconcile(currentIdentifiers: qaIdentifiers) }
        #endif
        return checkpoint
    }
    private func save(_ value: ScanCheckpoint) throws {
        try FileManager.default.createDirectory(at: checkpointURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: checkpointURL, options: [.atomic, .completeFileProtection])
        var cacheFile = checkpointURL
        var properties = URLResourceValues(); properties.isExcludedFromBackup = true
        try? cacheFile.setResourceValues(properties)
    }
    enum LibraryError: Error { case libraryChanged, accessUnavailable }
}

struct StoreProduct: Identifiable, Equatable {
    let id: String
    let displayName: String
    let displayPrice: String
    fileprivate let product: Product
}

/// Counts describe this accessible snapshot, never every photo in the user's account.
struct ScanCoverage: Equatable {
    let metadataReviewedCount: Int
    let accessibleItemCount: Int
    let exactCandidateCount: Int
    let exactCheckedCount: Int
    let newHashLimit: Int
    let recordedAccess: LibraryAccess
    let libraryRevision: Int
    var exactRemainingCount: Int { exactCandidateCount - exactCheckedCount }
    init(metadataReviewedCount: Int, accessibleItemCount: Int, eligibleExactIDs: Set<String>, fingerprintedIDs: Set<String>, newHashLimit: Int = 500, recordedAccess: LibraryAccess = .full, libraryRevision: Int = 0) {
        self.accessibleItemCount = max(0, accessibleItemCount)
        self.metadataReviewedCount = min(max(0, metadataReviewedCount), max(0, accessibleItemCount))
        self.exactCandidateCount = eligibleExactIDs.count
        self.exactCheckedCount = eligibleExactIDs.intersection(fingerprintedIDs).count
        self.newHashLimit = max(0, newHashLimit)
        self.recordedAccess = recordedAccess
        self.libraryRevision = libraryRevision
    }
    func isCurrent(access: LibraryAccess, libraryRevision: Int) -> Bool {
        recordedAccess == access && self.libraryRevision == libraryRevision && (access == .full || access == .limited)
    }
    var metadataSummary: String { L10n.format("Metadata checked: %@ of %@.", metadataReviewedCount.formatted(), L10n.count("%lld accessible items", accessibleItemCount)) }
    var contentSummary: String { L10n.format("Exact duplicate content checks: %@ of %@ fingerprinted; %@ still unverified. Up to %@ new checks per scan. This is not a complete library analysis.", exactCheckedCount.formatted(), L10n.count("%lld metadata-matched photos", exactCandidateCount), exactRemainingCount.formatted(), newHashLimit.formatted()) }
}

enum DeletionGate: Equatable { case allowed, purchaseRequired, unavailable }
enum PaidEntitlement: Equatable { case none, lifetime, legacy(expires: Date) }
struct EntitlementRecord: Equatable {
    let productID: String
    let purchaseDate: Date
    let expirationDate: Date?
    let isRevoked: Bool
}
struct FreeQuota: Codable, Equatable {
    var items: Int
    var bytes: Int64
    var deletionOperationIDs: Set<UUID> = []
    enum CodingKeys: String, CodingKey { case items, bytes, deletionOperationIDs }
    init(items: Int, bytes: Int64, deletionOperationIDs: Set<UUID> = []) { self.items = items; self.bytes = bytes; self.deletionOperationIDs = deletionOperationIDs }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        items = try values.decode(Int.self, forKey: .items); bytes = try values.decode(Int64.self, forKey: .bytes)
        deletionOperationIDs = try values.decodeIfPresent(Set<UUID>.self, forKey: .deletionOperationIDs) ?? []
    }
}
enum QuotaLedgerError: Error, Equatable { case unavailable(OSStatus), corrupt, writeFailed(OSStatus) }

@MainActor protocol QuotaLedger: AnyObject {
    func read() throws -> FreeQuota
    func write(_ quota: FreeQuota) throws
}

@MainActor final class KeychainQuotaLedger: QuotaLedger {
    func read() throws -> FreeQuota {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.clearkeep.free-quota", kSecAttrAccount as String: "ledger", kSecReturnData as String: true]
        var result: CFTypeRef?; let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return FreeQuota(items: 0, bytes: 0) }
        guard status == errSecSuccess, let data = result as? Data else { throw QuotaLedgerError.unavailable(status) }
        guard let quota = try? JSONDecoder().decode(FreeQuota.self, from: data), quota.items >= 0, quota.bytes >= 0 else { throw QuotaLedgerError.corrupt }
        return quota
    }
    func write(_ quota: FreeQuota) throws {
        let data = try JSONEncoder().encode(quota)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.clearkeep.free-quota", kSecAttrAccount as String: "ledger"]
        var status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound { var add = base; add[kSecValueData as String] = data; add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly; status = SecItemAdd(add as CFDictionary, nil) }
        guard status == errSecSuccess else { throw QuotaLedgerError.writeFailed(status) }
    }
}

@MainActor final class DefaultsQuotaLedger: QuotaLedger {
    private let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
    func read() throws -> FreeQuota {
        if let data = defaults.data(forKey: "clearkeep.free.quota.v2") { return try JSONDecoder().decode(FreeQuota.self, from: data) }
        return FreeQuota(items: defaults.integer(forKey: "clearkeep.free.deletedItems"), bytes: (defaults.object(forKey: "clearkeep.free.deletedBytes") as? NSNumber)?.int64Value ?? 0)
    }
    func write(_ quota: FreeQuota) throws {
        defaults.set(try JSONEncoder().encode(quota), forKey: "clearkeep.free.quota.v2")
        // Legacy mirrors remain readable for existing diagnostics; the single envelope is authoritative.
        defaults.set(quota.items, forKey: "clearkeep.free.deletedItems"); defaults.set(quota.bytes, forKey: "clearkeep.free.deletedBytes")
    }
}

@MainActor
final class StoreService: ObservableObject {
    static let defaultLifetimeProductID = "com.upupdays.stillmint"
    // Restore-only: never request or offer the former lifetime product for sale.
    static let legacyLifetimeProductIDs: Set<String> = ["com.clearkeep.lifetime"]
    static let legacyCleanupPassProductID = "com.clearkeep.cleanup_pass_30d"
    static let legacyAnnualProductID = "com.clearkeep.pro.annual"
    enum State: Equatable { case loading, unavailable(String), available, cancelled, failed(String) }
    @Published private(set) var state: State = .loading
    @Published private(set) var products: [StoreProduct] = []
    @Published private(set) var entitlement: PaidEntitlement = .none
    let saleIdentifiers: [String]
    private let ledger: QuotaLedger
    private let liveEntitlements: Bool
    private var quotaAvailable = true
    private var updatesTask: Task<Void, Never>?
    @Published private(set) var operationInProgress = false

    init(defaults: UserDefaults = .standard, initialEntitlement: PaidEntitlement = .none, durableQuota: Bool = true, ledger: QuotaLedger? = nil, liveEntitlements: Bool = true, lifetimeProductID: String? = nil) {
        self.entitlement = initialEntitlement
        self.ledger = ledger ?? (durableQuota ? KeychainQuotaLedger() : DefaultsQuotaLedger(defaults))
        self.liveEntitlements = liveEntitlements
        let configured = lifetimeProductID ?? (Bundle.main.object(forInfoDictionaryKey: "CKLifetimeProductID") as? String)
        let identifier = configured?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.saleIdentifiers = [identifier.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultLifetimeProductID]
        if liveEntitlements {
            updatesTask = Task { [weak self] in
                for await update in Transaction.updates {
                    guard !Task.isCancelled, let self else { return }
                    if case .verified(let transaction) = update { await transaction.finish() }
                    await self.refreshEntitlements()
                }
            }
        }
    }

    deinit { updatesTask?.cancel() }

    func load() async {
        await refreshEntitlements()
        do {
            let loaded = try await Product.products(for: saleIdentifiers)
            products = loaded.filter { saleIdentifiers.contains($0.id) && $0.type == .nonConsumable }.map { StoreProduct(id: $0.id, displayName: $0.displayName, displayPrice: $0.displayPrice, product: $0) }
            state = Self.catalogIsAvailable(loadedProductIDs: products.map(\.id), saleIdentifiers: saleIdentifiers) ? .available : .unavailable(L10n.text("Lifetime Unlock is unavailable. You can still scan and preview."))
        } catch { state = .unavailable(L10n.text("Purchases are unavailable. You can still scan and preview.")) }
    }

    func purchase(_ item: StoreProduct) async {
        guard !operationInProgress, saleIdentifiers == [item.id], item.product.type == .nonConsumable else { return }
        operationInProgress = true
        defer { operationInProgress = false }
        do {
            switch try await item.product.purchase() {
            case .success(let verification):
                guard case .verified(let transaction) = verification else { state = .failed(L10n.text("Purchase could not be verified.")); return }
                await transaction.finish(); await refreshEntitlements(); state = .available
            case .userCancelled: state = .cancelled
            case .pending: state = .failed(L10n.text("Purchase is pending approval."))
            @unknown default: state = .failed(L10n.text("Purchase did not complete."))
            }
        } catch { state = .failed(L10n.text("Purchase did not complete. Your selections are still here.")) }
    }

    func restore() async {
        guard !operationInProgress else { return }
        operationInProgress = true
        defer { operationInProgress = false }
        do { try await AppStore.sync(); await load() } catch { state = .failed(L10n.text("Restore purchases failed.")) }
    }

    func refreshEntitlements(now: Date = Date()) async {
        var records: [EntitlementRecord] = []
        for await verification in Transaction.currentEntitlements {
            guard case .verified(let transaction) = verification else { continue }
            records.append(EntitlementRecord(productID: transaction.productID, purchaseDate: transaction.purchaseDate, expirationDate: transaction.expirationDate, isRevoked: transaction.revocationDate != nil))
        }
        entitlement = Self.resolveEntitlement(records: records, lifetimeProductID: saleIdentifiers[0], now: now)
    }

    static func catalogIsAvailable(loadedProductIDs: [String], saleIdentifiers: [String]) -> Bool {
        saleIdentifiers.count == 1 && Set(loadedProductIDs) == Set(saleIdentifiers)
    }

    static func resolveEntitlement(records: [EntitlementRecord], lifetimeProductID: String = defaultLifetimeProductID, now: Date = Date()) -> PaidEntitlement {
        if records.contains(where: { ($0.productID == lifetimeProductID || legacyLifetimeProductIDs.contains($0.productID)) && !$0.isRevoked }) { return .lifetime }
        let expiries = records.compactMap { record -> Date? in
            guard !record.isRevoked else { return nil }
            if record.productID == legacyCleanupPassProductID {
                return record.expirationDate ?? record.purchaseDate.addingTimeInterval(30 * 24 * 60 * 60)
            }
            if record.productID == legacyAnnualProductID { return record.expirationDate }
            return nil
        }.filter { $0 > now }
        return expiries.max().map(PaidEntitlement.legacy(expires:)) ?? .none
    }

    /// Presentation-only. Match the count rule in deletionGate without changing
    /// the ledger, entitlement, failure latch, or observable state while rendering.
    var remainingFreeDeletionItems: Int? {
        guard quotaAvailable, let quota = try? ledger.read(), (0...100).contains(quota.items) else { return nil }
        return 100 - quota.items
    }

    func deletionGate(itemCount: Int, bytes: Int64, now: Date = Date()) -> DeletionGate {
        switch entitlement {
        case .lifetime: return .allowed
        case .legacy(let expiry) where expiry > now: return .allowed
        case .legacy, .none: break
        }
        // This gate is read while SwiftUI builds the summary. An unreadable ledger
        // blocks deletion, but must not publish another view update from this read.
        guard quotaAvailable, let quota = try? ledger.read() else { return .unavailable }
        let usedItems = quota.items
        // Keep the legacy byte ledger readable, but only confirmed item count gates deletion.
        if usedItems >= 0 && usedItems <= 100 && itemCount >= 0 && itemCount <= 100 - usedItems { return .allowed }
        return state == .available ? .purchaseRequired : .unavailable
    }

    func deletionGateRefreshing(itemCount: Int, bytes: Int64, now: Date = Date()) async -> DeletionGate {
        if liveEntitlements { await refreshEntitlements(now: now) }
        return deletionGate(itemCount: itemCount, bytes: bytes, now: now)
    }
    @discardableResult func recordFreeDeletion(items: Int, bytes: Int64, now: Date = Date()) -> Bool {
        switch entitlement {
        case .lifetime: return true
        case .legacy(let expiry) where expiry > now: return true
        case .legacy: entitlement = .none
        case .none: break
        }
        do { try commitJournalDeletion(operationID: UUID(), items: items, bytes: bytes, consumesFreeAllowance: true); return true }
        catch { quotaAvailable = false; state = .failed(L10n.text("Free allowance could not be saved. Further deletion is disabled.")); return false }
    }
    var usesFreeDeletionAllowance: Bool {
        switch entitlement { case .lifetime: return false; case .legacy(let expiry) where expiry > Date(): return false; default: return true }
    }
    func commitJournalDeletion(operationID: UUID, items: Int, bytes: Int64, consumesFreeAllowance: Bool) throws {
        guard consumesFreeAllowance, items > 0 else { return }
        var current = try ledger.read()
        if current.deletionOperationIDs.contains(operationID) { quotaAvailable = true; return }
        guard current.items >= 0, items <= 100, current.items <= 100 - items, bytes >= 0 else { throw QuotaLedgerError.corrupt }
        current.items += items
        let (sum, overflow) = current.bytes.addingReportingOverflow(bytes); current.bytes = overflow ? Int64.max : sum
        current.deletionOperationIDs.insert(operationID)
        try ledger.write(current)
        quotaAvailable = true
    }
}
