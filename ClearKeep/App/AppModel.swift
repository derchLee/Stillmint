import Combine
import CryptoKit
import Foundation
import Photos

enum AppRoute: Hashable {
    case permission, scan, map, summary, purchase, result
    case photoCategories, videoCategories
    case review(MediaCategory), group(String)
    case preview(String)
    case videos, compression(String), compare(String, String), originalGroup(String), protectionRules, activity
}
enum ScanState: Equatable { case idle, running, paused, failed, complete }
enum ResultState: Equatable { case success, partial, cancelled, failed, changedLibrary, noChanges }

struct DeleteOutcome: Equatable {
    var requested = Set<String>()
    var deleted = Set<String>()
    var unchanged = Set<String>()
    var estimatedDeletedBytes: Int64 = 0
}

struct DeletionAllowancePreview: Equatable {
    let ordinaryItemCount: Int
    /// Candidate originals, not a promise of exemption: deletion re-verifies the copy.
    let potentialOriginalCleanupCount: Int
}

@MainActor
final class AppModel: ObservableObject {
    @Published var finishedOnboarding = false
    @Published var path: [AppRoute] = []
    @Published private(set) var scanState: ScanState = .idle
    @Published private(set) var hasCompletedScan = false
    @Published private(set) var lastSuccessfulScanAt: Date?
    @Published private(set) var scanResultsNeedUpdate = false
    @Published private(set) var libraryItems: [LibraryItem] = []
    @Published private(set) var selectedIdentifiers = Set<String>()
    @Published var unlockedIdentifiers = Set<String>() { didSet { refreshEffectiveExclusions() } }
    @Published private(set) var scanAnalyzed = 0
    @Published private(set) var scanTotal = 0
    var scanCoverage: ScanCoverage? { photoLibrary.scanCoverage }
    @Published private(set) var access: LibraryAccess
    @Published var libraryChanged = false
    @Published private(set) var result: ResultState = .cancelled
    @Published private(set) var deleteOutcome = DeleteOutcome()
    @Published private(set) var deleteError: String?
    @Published private(set) var isDeleting = false
    @Published private(set) var deletionRecoveryPending = false
    private let deletionJournalStore: DeletionJournalStoring
    @Published private(set) var isVerifyingDeletion = false
    @Published private(set) var canCloseUnverifiedDeletion = false
    func closeUnverifiedDeletion() {
        guard canCloseUnverifiedDeletion, !isDeleting, !isVerifyingDeletion else { return }
        do {
            for var entry in try deletionJournalStore.load() where entry.phase == .executing {
                // Only an unknown outcome may be closed. A durable confirmation must
                // still settle its original allowance, even after entitlement changes.
                entry.phase = .confirmed; entry.status = .failed
                entry.confirmedDeleted = []; entry.unchanged = []
                entry.closureReason = "Unverified cleanup closed by you. Some media may have been deleted, but the result could not be proven. No deletion was repeated and no allowance was added or reset."
                try deletionJournalStore.save(entry)
                try finishDeletionJournal(entry)
            }
            clearReviewLifecycle(message: L10n.text("The unverified cleanup was closed. Start a fresh review; no deletion choices were carried over."))
            retryPendingDeletionVerification()
        } catch { pauseForDeletionRecovery() }
    }
    func retryPendingDeletionVerification() {
        guard !isDeleting, !isVerifyingDeletion else { return }
        isVerifyingDeletion = true
        defer { isVerifyingDeletion = false }
        do {
            for var entry in try deletionJournalStore.load() where entry.phase != .completed {
                if entry.phase == .prepared {
                    entry.unchanged = entry.requested; entry.status = .cancelled; entry.phase = .confirmed
                    try deletionJournalStore.save(entry)
                } else if entry.phase == .executing {
                    // Even Full-scope absence cannot attribute a deletion to this app:
                    // the process may have stopped before Photos was called.
                    throw DeletionRecoveryError.scopeUnknown
                }
                try finishDeletionJournal(entry)
            }
            deletionRecoveryPending = false
            canCloseUnverifiedDeletion = false
        } catch { pauseForDeletionRecovery() }
    }
    private enum DeletionRecoveryError: Error { case scopeUnknown, historyUnavailable }
    private func pauseForDeletionRecovery() {
        deletionRecoveryPending = true
        canCloseUnverifiedDeletion = ((try? deletionJournalStore.load()) ?? []).contains { $0.phase == .executing }
        optimizationMessage = L10n.text("Cleanup verification is pending. No deletion will be repeated. Retry for free. If the result cannot be proven, you may explicitly close it as unverified without changing your allowance.")
    }
    private func finishDeletionJournal(_ original: DeletionJournalEntry) throws {
        var entry = original
        if !entry.quotaCommitted {
            try store.commitJournalDeletion(operationID: entry.id, items: entry.confirmedDeleted.subtracting(entry.exempt).count, bytes: entry.estimatedBytes, consumesFreeAllowance: entry.consumesFreeAllowance)
            entry.quotaCommitted = true; try deletionJournalStore.save(entry)
        }
        if !entry.activityCommitted {
            guard recordActivity(entry.receipt) else { throw DeletionRecoveryError.historyUnavailable }
            entry.activityCommitted = true; try deletionJournalStore.save(entry)
        }
        if !entry.confirmedDeleted.isEmpty {
            if reviewSession != nil {
                reviewWorkspace.applyDeletion(deleted: entry.confirmedDeleted, unchanged: entry.unchanged)
                reviewSession = reviewWorkspace.active
                persistReview()
                guard reviewCheckpointIsHealthy else { throw DeletionRecoveryError.historyUnavailable }
            } else if let saved = resumeReviewOffer {
                var workspace = saved.resolvedWorkspace
                workspace.applyDeletion(deleted: entry.confirmedDeleted, unchanged: entry.unchanged)
                let projection = workspace.active ?? workspace.sessions.first ?? saved.session
                let updated = ReviewCheckpoint(scopeFingerprint: saved.scopeFingerprint, session: projection, workspace: workspace)
                try reviewCheckpointStore.save(updated); resumeReviewOffer = updated
            }
        }
        entry.phase = .completed; try deletionJournalStore.save(entry)
    }
    @Published private(set) var isRequestingPhotoAccess = false
    @Published private(set) var reviewSession: ReviewSession?
    private var reviewWorkspace = ReviewWorkspace()
    @Published private(set) var preparedDeletion: PreparedDeletion?
    @Published private(set) var resumeReviewOffer: ReviewCheckpoint?
    @Published private(set) var protectedRecords: [ProtectedItemRecord] = []
    @Published var reviewPersistenceMessage: String?
    @Published private(set) var batchSelectionNeedsReview = false
    @Published private(set) var reviewLifecycleMessage: String?
    @Published private(set) var protectionRules = ProtectionRules()
    @Published private(set) var activityEntries: [ActivityReceipt] = []
    @Published var optimizationMessage: String?
    @Published private(set) var originalCleanupSourceID: String?
    @Published private(set) var originalCleanupMessage: String?
    @Published private(set) var originalCleanupGroupID: String?
    @Published private(set) var checkingOriginalID: String?
    @Published private(set) var compressionOperations: [CompressionOperation] = []
    @Published private(set) var cachedVideos: [LibraryItem] = []
    @Published private(set) var cleanupExemptions = Set<String>()
    let archiveAllowance: ArchiveAllowance
    let compressionService: VideoCompressionService
    private let rulesStore: FileProtectionRulesStore
    private let activityStore: ActivityStoring
    private let albumSnapshotProvider: () -> AlbumSnapshot
    private var rulesAreHealthy = true
    private var historyIsHealthy = true
    private var cachedAlbums = AlbumSnapshot(fullAccess: false)
    private var evaluatedProtection = ProtectionEvaluation(excludedIDs: [], reasonCodes: [:], unknownBoundary: false, cutoff: nil)
    private var hasInitializedProtection = false
    private(set) var effectiveExcludedIDs = Set<String>()
    let photoLibrary: PhotoLibraryServing
    let store: StoreService
    let reviewCheckpointStore: ReviewCheckpointStoring
    let protectedItemStore: ProtectedItemStoring
    private var scanTask: Task<Void, Never>?
    @Published private(set) var deepScanProgress: DeepScanProgress?
    private var deepScanTask: Task<Void, Never>?
    private var deepScanRun: UUID?
    private var hasReadDeepScanCheckpoint = false
    var isDeepScanActivityInProgress: Bool { deepScanTask != nil || deepScanProgress?.phase == .preparing }
    var canPrepareDeepScan: Bool { access.permitsReading && photoSceneIsActive && !isScanning && !isDeepScanActivityInProgress && !isDeleting }
    private var automaticPhotoRefresh = false
    private var pendingPhotoRefresh = false
    private var photoSceneIsActive = false
    private var cancellables = Set<AnyCancellable>()
    private var reviewCheckpointIsHealthy = true
    private var protectedStoreIsHealthy = true

    init(deletionJournalStore: DeletionJournalStoring = FileDeletionJournalStore(), photoLibrary: PhotoLibraryServing? = nil, store: StoreService = StoreService(), reviewCheckpointStore: ReviewCheckpointStoring = FileReviewCheckpointStore(), protectedItemStore: ProtectedItemStoring = FileProtectedItemStore(), rulesStore: FileProtectionRulesStore? = nil, activityStore: ActivityStoring? = nil, albumSnapshotProvider: @escaping () -> AlbumSnapshot = PhotoAlbumAdapter.snapshot, compressionService: VideoCompressionService? = nil, archiveAllowance: ArchiveAllowance? = nil) {
        self.deletionJournalStore = deletionJournalStore
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.rulesStore = rulesStore ?? FileProtectionRulesStore(url: support.appendingPathComponent("clearkeep-rules-v1.json"))
        self.activityStore = activityStore ?? FileActivityStore(url: support.appendingPathComponent("clearkeep-history-v1.json"))
        self.albumSnapshotProvider = albumSnapshotProvider
        self.compressionService = compressionService ?? VideoCompressionService()
        self.archiveAllowance = archiveAllowance ?? ArchiveAllowance()
        self.photoLibrary = photoLibrary ?? PhotoLibraryService()
        self.store = store
        self.reviewCheckpointStore = reviewCheckpointStore
        self.protectedItemStore = protectedItemStore
        self.access = self.photoLibrary.access
        do { protectionRules = try self.rulesStore.load() } catch { rulesAreHealthy = false; optimizationMessage = L10n.text("Protection rules could not be loaded. Cleanup is paused to keep your media safe.") }
        do { activityEntries = try self.activityStore.load() } catch { historyIsHealthy = false; optimizationMessage = L10n.text("Activity could not be read. Clear the unreadable history explicitly before new operations.") }
        do { try self.compressionService.recoverInterruptedExports() } catch { optimizationMessage = L10n.text("Interrupted compression records could not be recovered safely.") }
        refreshCompressionOperations()
        replayCompressionActivity()
        self.archiveAllowance.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        self.compressionService.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        store.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        do { resumeReviewOffer = try reviewCheckpointStore.load() }
        catch { reviewCheckpointIsHealthy = false; resumeReviewOffer = nil; selectedIdentifiers.removeAll(); reviewPersistenceMessage = L10n.text("Review progress couldn’t be restored. Deletion is disabled until a new review starts.") }
        do { protectedRecords = try protectedItemStore.records() }
        catch { protectedStoreIsHealthy = false; protectedRecords = []; selectedIdentifiers.removeAll(); reviewPersistenceMessage = L10n.text("Protected items couldn’t be loaded. Deletion is disabled to keep them safe.") }
        if access == .denied { clearReviewLifecycle(message: L10n.text("Photo access is off, so saved review progress was cleared.")) }
        refreshProtection()
        retryPendingDeletionVerification()
        if let observable = self.photoLibrary as? PhotoLibraryService {
            observable.$access.sink { [weak self] in self?.handleAccessChange($0) }.store(in: &cancellables)
            observable.$changeToken.dropFirst().sink { [weak self] _ in
                guard let self else { return }
                self.scanResultsNeedUpdate = self.hasCompletedScan
                if self.deepScanProgress != nil {
                    self.deepScanRun = nil
                    self.deepScanTask?.cancel()
                    self.deepScanProgress = .unknown(.needsReview)
                }
                if self.automaticPhotoRefresh {
                    if self.photoSceneIsActive { self.refreshPhotoLibrary() }
                    else { self.pendingPhotoRefresh = true }
                }
                else { self.refreshProtection() }
            }.store(in: &cancellables)
        }
    }

    deinit { scanTask?.cancel(); deepScanTask?.cancel() }

    func requestPhotoAccess() async {
        guard !isRequestingPhotoAccess else { return }
        isRequestingPhotoAccess = true
        defer { isRequestingPhotoAccess = false }
        handleAccessChange(await photoLibrary.requestAccess())
    }
    func managePhotoAccess() { photoLibrary.manageAccess() }

    /// The OS owns the saved permission choice. Returning to this screen never requests it again.
    func beginPhotoReview() async {
        photoLibrary.refreshAccess()
        handleAccessChange(photoLibrary.access)
        if access == .notDetermined { await requestPhotoAccess() }
        refreshPhotoLibrary()
    }

    func refreshPhotoLibrary() {
        automaticPhotoRefresh = true
        photoSceneIsActive = true
        photoLibrary.refreshAccess()
        handleAccessChange(photoLibrary.access)
        guard access.permitsReading, !isRequestingPhotoAccess else { return }
        if isDeepScanActivityInProgress {
            pruneInaccessibleResults()
            pendingPhotoRefresh = true
            return
        }
        if isDeleting { pendingPhotoRefresh = true; return }
        if !isScanning { pendingPhotoRefresh = false }
        if !hasCompletedScan, !isScanning, let saved = photoLibrary.restoreCompletedScan() {
            libraryItems = saved
            hasCompletedScan = true
            lastSuccessfulScanAt = photoLibrary.lastSuccessfulScanAt
            scanResultsNeedUpdate = true
        }
        if !hasReadDeepScanCheckpoint {
            hasReadDeepScanCheckpoint = true
            if var saved = photoLibrary.deepScanProgress {
                if saved.phase == .running || saved.phase == .preparing { saved.phase = .paused }
                deepScanProgress = saved
            }
        }
        pruneInaccessibleResults()
        if !finishedOnboarding { path.removeAll(); finishedOnboarding = true }
        startScan(retryUnavailable: false)
    }

    func suspendPhotoRefresh(inBackground: Bool) {
        photoSceneIsActive = false
        if isDeepScanActivityInProgress { pauseDeepScan() }
        if inBackground, isScanning {
            pendingPhotoRefresh = true
            pauseScan()
        }
    }

    private func pruneInaccessibleResults() {
        let currentIDs = Set(libraryItems.map(\.id)).union(cachedVideos.map(\.id))
        let existing = photoLibrary.existingIdentifiers(currentIDs)
        let removed = currentIDs.subtracting(existing)
        if !removed.isEmpty {
            libraryItems = ScanCheckpoint.visibleCandidates(libraryItems, identifiers: existing)
            cachedVideos.removeAll { !existing.contains($0.id) }
            // A pushed detail can retain an already loaded image or player in @State.
            // Removing its row is not enough once its Photos access is withdrawn.
            if let inaccessibleRoute = path.firstIndex(where: { route in
                switch route {
                case .preview(let id), .compression(let id): removed.contains(id)
                case .compare(let first, let second): removed.contains(first) || removed.contains(second)
                default: false
                }
            }) { path.removeSubrange(inaccessibleRoute...) }
            unlockedIdentifiers.subtract(removed)
            let previouslyVisibleCandidates = Set(libraryItems.map(\.id)).union(cachedVideos.map(\.id))
            if !selectedIdentifiers.intersection(currentIDs).isSubset(of: previouslyVisibleCandidates) {
                discardStalePhotoReview()
            }
        }
        refreshProtection()
    }

    func startScan(retryUnavailable: Bool = true) {
        guard scanTask == nil, access.permitsReading, !isDeepScanActivityInProgress, !isDeleting else { return }
        refreshProtection()
        photoLibrary.setScanProtection(rules: protectionRules, manuallyProtectedIDs: userSkippedIDs)
        scanState = .running
        scanResultsNeedUpdate = hasCompletedScan
        let scanAccess = access
        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                let items = try await photoLibrary.scanIncrementally(retryUnavailable: retryUnavailable) { [weak self] analyzed, total in
                    self?.scanAnalyzed = analyzed; self?.scanTotal = total
                }
                try Task.checkCancellation()
                guard access.permitsReading, access == scanAccess, photoLibrary.access == scanAccess else { throw CancellationError() }
                // A current review can include a small verified-compression original
                // that is intentionally not offered by the normal review categories.
                let offeredIDs = Set(items.map(\.id))
                let sessionIDs = Set(allReviewSessions.flatMap { $0.candidates.map(\.id) })
                let sessionVideos = photoLibrary.allVideos.filter { sessionIDs.contains($0.id) && !offeredIDs.contains($0.id) }
                libraryItems = items + sessionVideos
                hasCompletedScan = true
                refreshProtection()
                if automaticPhotoRefresh && !isDeleting { reconcileReviewWithCurrentItems() }
                lastSuccessfulScanAt = photoLibrary.lastSuccessfulScanAt ?? Date()
                scanResultsNeedUpdate = false
                scanState = .complete
            } catch is CancellationError { scanState = access.permitsReading ? .paused : .idle }
            catch PhotoLibraryService.LibraryError.libraryChanged {
                scanState = .failed
                pendingPhotoRefresh = automaticPhotoRefresh
            }
            catch { scanState = .failed }
            scanTask = nil
            runPendingPhotoRefresh()
        }
    }

    private func runPendingPhotoRefresh() {
        guard pendingPhotoRefresh, photoSceneIsActive, scanTask == nil, !isDeleting, !isDeepScanActivityInProgress else { return }
        pendingPhotoRefresh = false
        refreshPhotoLibrary()
    }

    private func discardStalePhotoReview() {
        clearReviewLifecycle(message: L10n.text("Your photo library changed. Start a fresh review; no deletion choices were carried over."))
        if !path.contains(.result), path.contains(where: {
            switch $0 { case .review, .summary, .purchase, .preview, .compare: true; default: false }
        }) { path.removeAll() }
    }

    func pauseScan() { guard scanTask != nil else { return }; scanTask?.cancel() }
    var isScanning: Bool { scanTask != nil }
    func prepareDeepScan() {
        guard canPrepareDeepScan else { return }
        var progress = deepScanProgress ?? .unknown(.preparing)
        progress.phase = .preparing
        deepScanProgress = progress
    }
    func startDeepScan() {
        guard deepScanProgress?.phase == .preparing else { return }
        runDeepScan(retryUnavailable: true)
    }
    func resumeDeepScan() {
        guard deepScanProgress?.phase == .paused else { return }
        runDeepScan(retryUnavailable: true)
    }
    func pauseDeepScan() {
        guard isDeepScanActivityInProgress else { return }
        deepScanRun = nil
        deepScanProgress?.phase = .paused
        deepScanTask?.cancel()
        runPendingPhotoRefresh()
    }
    func cancelDeepScan() {
        deepScanRun = nil
        deepScanProgress = nil
        hasReadDeepScanCheckpoint = true
        deepScanTask?.cancel()
        photoLibrary.cancelDeepScanCheckpoint()
        runPendingPhotoRefresh()
    }
    private func runDeepScan(retryUnavailable: Bool) {
        guard access.permitsReading, photoLibrary.access == access, photoSceneIsActive,
              !isDeleting, scanTask == nil, deepScanTask == nil else { return }
        let run = UUID(), scope = access
        deepScanRun = run
        deepScanProgress?.phase = .running
        photoLibrary.setScanProtection(rules: protectionRules, manuallyProtectedIDs: userSkippedIDs)
        deepScanTask = Task { [weak self] in
            guard let self else { return }
            defer { objectWillChange.send(); deepScanTask = nil; runPendingPhotoRefresh() }
            var retry = retryUnavailable
            do {
                while !Task.isCancelled, deepScanRun == run, photoSceneIsActive, access == scope {
                    let segment = try await photoLibrary.scanDeepSegment(retryUnavailable: retry) { [weak self] progress in
                        guard let self, deepScanRun == run, access == scope, photoLibrary.access == scope else { return }
                        // Engine preparation belongs to the already confirmed run,
                        // not the UI's pre-confirmation Start state.
                        var presented = progress
                        if presented.phase == .preparing { presented.phase = .running }
                        deepScanProgress = presented
                    }
                    retry = false
                    try Task.checkCancellation()
                    guard deepScanRun == run, access == scope, photoLibrary.access == scope else { return }
                    if segment.progress.phase == .running || segment.progress.phase == .paused || segment.progress.phase == .completed {
                        publishDeepScanItems(segment.items)
                    }
                    deepScanProgress = segment.progress
                    guard segment.progress.phase == .running else { return }
                    await Task.yield()
                }
            } catch {
                guard deepScanRun == run, access == scope else { return }
                deepScanProgress?.phase = error is CancellationError ? .paused : .needsReview
            }
        }
    }
    private var allReviewSessions: [ReviewSession] {
        reviewWorkspace.sessions.isEmpty ? resumeReviewOffer?.resolvedWorkspace.sessions ?? [] : reviewWorkspace.sessions
    }
    private func publishDeepScanItems(_ items: [LibraryItem]) {
        let offered = Set(items.map(\.id))
        let sessions = allReviewSessions
        let sessionIDs = Set(sessions.flatMap { $0.candidates.map(\.id) })
        libraryItems = items + photoLibrary.allVideos.filter { sessionIDs.contains($0.id) && !offered.contains($0.id) }
        hasCompletedScan = true
        refreshProtection()
        if !sessions.isEmpty { reconcileReviewWithCurrentItems() }
    }

    var unavailableAssetCount: Int { photoLibrary.unavailableAssetCount }
    var visualUnavailableCount: Int { photoLibrary.visualUnavailableCount }

    func items(in category: MediaCategory) -> [LibraryItem] {
        protectionUnknown ? [] : candidates(in: category).filter { !effectiveExcludedIDs.contains($0.id) }
    }
    private func candidates(in category: MediaCategory) -> [LibraryItem] {
        guard category == .largeVideos || category == .screenRecordings else {
            return libraryItems.filter { category == .recommended || $0.category == category }
        }
        // The scan emits a single canonical row per ID. Grouped clips can also
        // appear on their original browse route without duplicating stored assets.
        let legacyIDs = Set(cachedVideos.filter { video in
            category == .screenRecordings ? video.category == .screenRecordings :
                video.category == .largeVideos && video.estimatedBytes >= 100 * 1_024 * 1_024
        }.map(\.id))
        return libraryItems.filter { $0.category == category || ($0.isVideo && legacyIDs.contains($0.id)) }
    }
    func item(identifier: String) -> LibraryItem? { libraryItems.first { $0.id == identifier } ?? cachedVideos.first { $0.id == identifier } }
    func canMarkForDeletion(identifier: String) -> Bool {
        guard !isDeleting, !protectionUnknown, let item = item(identifier: identifier),
              reviewWorkspace.sessions.contains(where: { $0.candidates.contains(where: { $0.id == identifier }) }),
              !effectiveExcludedIDs.contains(identifier), !item.isProtected || unlockedIdentifiers.contains(identifier) else { return false }
        if let groupID = item.duplicateGroup {
            let members = libraryItems.filter { $0.duplicateGroup == groupID }
            guard members.count > 1, preferredKeeper(in: .init(id: groupID, items: members)) != identifier else { return false }
        }
        return true
    }
    func toggle(identifier: String) {
        if selectedIdentifiers.contains(identifier) { setDecision(.undecided, for: identifier) }
        else if canMarkForDeletion(identifier: identifier) { setDecision(.delete, for: identifier) }
    }
    func keep(identifier: String) { setDecision(.keepForNow, for: identifier) }
    func decision(for identifier: String) -> ReviewDecision {
        reviewWorkspace.sessions.compactMap { $0.decisions[identifier] }.first ?? .undecided
    }
    func candidateCount(in category: MediaCategory) -> Int {
        let values = usesGroupedReview(category) ? candidates(in: category) : items(in: category)
        if !usesGroupedReview(category) { return Set(values.map(\.id)).count }
        return Dictionary(grouping: values) { $0.duplicateGroup ?? $0.id }.reduce(0) { count, entry in
            count + max(0, entry.value.count - 1)
        }
    }
    func pendingCount(in category: MediaCategory) -> Int { selectedIdentifiers.intersection(Set(candidates(in: category).map(\.id))).count }
    func pendingCount(in group: SimilarityGroup) -> Int { selectedIdentifiers.intersection(Set(group.items.map(\.id))).count }

    var userSkippedIDs: Set<String> { Set(protectedRecords.filter { $0.reasons.contains(.userSkipped) }.map(\.id)) }
    var albumSnapshot: AlbumSnapshot { cachedAlbums }
    var protectionEvaluation: ProtectionEvaluation { evaluatedProtection }
    var protectionUnknown: Bool { !rulesAreHealthy || protectionEvaluation.unknownBoundary }
    func refreshProtection() {
        let previous = evaluatedProtection
        let previousAlbums = cachedAlbums
        cachedAlbums = access.permitsReading ? albumSnapshotProvider() : AlbumSnapshot(fullAccess: false)
        libraryItems = photoLibrary.refreshedProtectionItems(libraryItems)
        let knownIDs = Set(libraryItems.map(\.id))
        cachedVideos = access.permitsReading ? photoLibrary.refreshedProtectionItems(photoLibrary.allVideos.isEmpty ? libraryItems.filter(\.isVideo) : photoLibrary.allVideos) : []
        let videos = cachedVideos.filter { !knownIDs.contains($0.id) }
        evaluatedProtection = protectionRules.evaluate(candidates: (libraryItems + videos).map(\.optimizationCandidate), albumSnapshot: cachedAlbums, resolvedCutoff: reviewSession?.resolvedRecentCutoff ?? resumeReviewOffer?.session.resolvedRecentCutoff, manuallyProtectedIDs: userSkippedIDs)
        refreshEffectiveExclusions()
        let changedAlbums = protectionRules.protectedAlbumIDs.contains { previousAlbums.membersByAlbumID[$0] != cachedAlbums.membersByAlbumID[$0] }
        if let active = compressionService.activeOperation, compressionService.isBusy, protectionUnknown || effectiveExcludedIDs.contains(active.sourceID) { compressionService.cancel() }
        let activeProtectionChanged = reviewSession != nil && previous.reasonCodes != evaluatedProtection.reasonCodes
        let savedBoundaryChanged = (reviewSession != nil || resumeReviewOffer != nil) && (previous.unknownBoundary != evaluatedProtection.unknownBoundary || changedAlbums)
        if hasInitializedProtection && (activeProtectionChanged || savedBoundaryChanged) {
            clearReviewLifecycle(message: L10n.text("Protection changed. Start a fresh review; no deletion choices were carried over."))
            cleanupExemptions.removeAll()
        }
        hasInitializedProtection = true
    }
    private func refreshEffectiveExclusions() {
        effectiveExcludedIDs = Set(evaluatedProtection.reasonCodes.compactMap { id, reasons in
            !reasons.isDisjoint(with: ["album", "recent", "userSkipped"]) || !unlockedIdentifiers.contains(id) ? id : nil
        }).union(userSkippedIDs)
    }
    var recommendations: [RecommendationOpportunity] {
        let items = libraryItems.filter { !$0.isVideo || !usesGroupedReview($0.category) }
        return RecommendationPolicy.rank(candidates: items.map(\.optimizationCandidate), excludedIDs: effectiveExcludedIDs, unknownBoundary: protectionUnknown)
    }
    private var currentProtectionFingerprint: String {
        var components = [String(protectionRules.recentDays ?? 0)]
        for id in protectionRules.protectedAlbumIDs.sorted() { components.append(id); components.append((cachedAlbums.membersByAlbumID[id] ?? []).sorted().joined(separator: "|")) }
        return Data(SHA256.hash(data: Data(components.joined(separator: "\n").utf8))).base64EncodedString()
    }
    var videos: [LibraryItem] { cachedVideos }
    func beginRecommendedReview() {
        guard reviewSession == nil, !protectionUnknown else { return }
        let ids = recommendations.flatMap(\.candidateIDs)
        let byID = Dictionary(uniqueKeysWithValues: libraryItems.map { ($0.id, $0) })
        let snapshots = ids.compactMap { byID[$0] }.map { ReviewCandidateSnapshot(id: $0.id, groupID: $0.duplicateGroup, estimatedBytes: $0.estimatedBytes) }
        guard !snapshots.isEmpty else { return }
        reviewSession = ReviewSession(category: .recommended, candidates: snapshots)
        reviewSession?.resolvedRecentCutoff = evaluatedProtection.cutoff
        reviewSession?.protectionFingerprint = currentProtectionFingerprint
        selectedIdentifiers.removeAll(); persistReview()
        path.append(.review(.recommended))
    }
    func updateProtectionRules(_ value: ProtectionRules) {
        do { try rulesStore.save(value); protectionRules = value; rulesAreHealthy = true; refreshProtection(); cleanupExemptions.removeAll(); selectedIdentifiers.removeAll(); clearReviewLifecycle(message: L10n.text("Protection rules changed. Start a new review to use the updated rules.")) }
        catch { rulesAreHealthy = false; optimizationMessage = L10n.text("Protection rules could not be saved. Cleanup is paused.") }
    }
    private func usesGroupedReview(_ category: MediaCategory) -> Bool {
        category == .exactDuplicates || category == .similar || category == .exactDuplicateVideos || category == .similarVideos
    }
    private func isBulkProtected(_ item: LibraryItem) -> Bool {
        item.isProtected || evaluatedProtection.excludedIDs.contains(item.id) || effectiveExcludedIDs.contains(item.id)
    }
    private var canActOnGroups: Bool {
        access.permitsReading && photoLibrary.access == access && hasCompletedScan &&
            (scanState == .complete || scanState == .idle) && !isScanning && !isDeepScanActivityInProgress && !isDeleting && !deletionRecoveryPending &&
            !libraryChanged && reviewCheckpointIsHealthy && protectedStoreIsHealthy && !protectionUnknown
    }
    private func eligibleOrdinaryBatch(for category: MediaCategory, session: ReviewSession) -> Set<String>? {
        guard canActOnGroups, session.category == category, category == .screenshots || category == .screenRecordings else { return nil }
        let batch = Set(ReviewBatcher.currentBatch(for: session, excludedIDs: effectiveExcludedIDs).candidateIDs)
        let current = candidates(in: category).filter { batch.contains($0.id) }
        guard current.count == batch.count, Set(current.map(\.id)) == batch else { return nil }
        return Set(current.filter { !isBulkProtected($0) }.map(\.id))
    }
    func canSelectEligibleItemsInCurrentBatch(for category: MediaCategory) -> Bool {
        guard let session = reviewSession, let ids = eligibleOrdinaryBatch(for: category, session: session) else { return false }
        return ids.contains { session.decisions[$0] != .delete || !selectedIdentifiers.contains($0) }
    }
    func eligibleBatchSelectionCount(for category: MediaCategory) -> Int? {
        guard let session = reviewSession else { return nil }
        if category == .screenshots || category == .screenRecordings {
            return eligibleOrdinaryBatch(for: category, session: session)?.count
        }
        guard session.category == category, category == .exactDuplicates || category == .exactDuplicateVideos else { return nil }
        return bulkSelection(for: session, groupIDs: batchGroupIDs(for: session))?.eligible.count
    }
    func eligibleGroupSelectionCount(in group: SimilarityGroup) -> Int? {
        guard let session = reviewSession else { return nil }
        return bulkSelection(for: session, groupIDs: [group.id])?.eligible.count
    }
    func selectEligibleItemsInCurrentBatch(for category: MediaCategory) {
        guard let previous = reviewSession, let eligible = eligibleOrdinaryBatch(for: category, session: previous) else { return }
        refreshProtection()
        guard var session = reviewSession, session == previous,
              eligible.contains(where: { session.decisions[$0] != .delete || !selectedIdentifiers.contains($0) }) else { return }
        guard eligibleOrdinaryBatch(for: category, session: session) == eligible,
              photoLibrary.existingIdentifiers(eligible) == eligible else { batchSelectionNeedsReview = true; return }
        if batchSelectionNeedsReview { batchSelectionNeedsReview = false }
        for id in eligible { session.decisions[id] = .delete }
        selectedIdentifiers.formUnion(eligible)
        reviewSession = session
        persistReview()
    }
    private func intactGroups(for session: ReviewSession, ids: Set<String>) -> [String: [LibraryItem]] {
        let snapshots = Dictionary(grouping: session.candidates.filter { $0.groupID.map(ids.contains) == true }) { $0.groupID ?? "" }
        let current = Dictionary(grouping: libraryItems.filter { $0.category == session.category && $0.duplicateGroup.map(ids.contains) == true }) { $0.duplicateGroup ?? "" }
        return current.filter { id, members in
            let memberIDs = Set(members.map(\.id))
            return members.count >= 2 && memberIDs.count == members.count && Set(snapshots[id, default: []].map(\.id)) == memberIDs
        }
    }
    func reviewGroup(id: String) -> SimilarityGroup? {
        guard let session = reviewSession, usesGroupedReview(session.category),
              let items = intactGroups(for: session, ids: [id])[id] else { return nil }
        return SimilarityGroup(id: id, items: items)
    }
    private func batchGroupIDs(for session: ReviewSession) -> Set<String> {
        let currentIDs = Set(ReviewBatcher.currentBatch(for: session, excludedIDs: effectiveExcludedIDs).candidateIDs)
        return Set(session.candidates.compactMap { currentIDs.contains($0.id) ? $0.groupID : nil })
    }
    func keeperID(for group: SimilarityGroup) -> String? {
        preferredKeeper(in: reviewGroup(id: group.id) ?? group)
    }
    private func preferredKeeper(in group: SimilarityGroup) -> String? {
        let members = group.items
        let ids = Set(members.map(\.id))
        if let preferred = reviewWorkspace.sessions.compactMap({ $0.keeperOverrides?[group.id] }).first, ids.contains(preferred) { return preferred }
        if let protected = members.filter({ isBulkProtected($0) }).min(by: { $0.id < $1.id }) { return protected.id }
        if let clusterKeeper = photoLibrary.similarityClusters.first(where: { $0.id == group.id })?.keeper?.id, ids.contains(clusterKeeper) { return clusterKeeper }
        if let suggested = members.first(where: \.isSuggestedKeeper) { return suggested.id }
        // Stable tie-break, not an inferred quality winner.
        guard members.count > 1, let category = members.first?.category, usesGroupedReview(category) else { return nil }
        return members.min(by: { ($0.createdAt ?? .distantFuture, $0.id) < ($1.createdAt ?? .distantFuture, $1.id) })?.id
    }
    func canChooseKeeper(_ id: String, groupID: String) -> Bool {
        canActOnGroups && reviewGroup(id: groupID)?.items.contains(where: { $0.id == id }) == true
    }
    func chooseKeeper(_ id: String, groupID: String) {
        refreshProtection()
        guard canChooseKeeper(id, groupID: groupID), let group = reviewGroup(id: groupID), var session = reviewSession else { return }
        let ids = Set(group.items.map(\.id))
        guard photoLibrary.existingIdentifiers(ids) == ids else { return }
        session.keeperOverrides = session.keeperOverrides ?? [:]
        session.keeperOverrides?[groupID] = id
        if session.bulkRetainedKeepers?[groupID] != nil { session.bulkRetainedKeepers?[groupID] = id }
        session.decisions[id] = .keepForNow
        selectedIdentifiers.remove(id)
        reviewSession = session
        persistReview()
    }
    private func bulkSelection(for session: ReviewSession, groupIDs: Set<String>) -> (keepers: [String: String], retained: Set<String>, eligible: Set<String>, allIDs: Set<String>)? {
        guard canActOnGroups, usesGroupedReview(session.category), !groupIDs.isEmpty else { return nil }
        let groups = intactGroups(for: session, ids: groupIDs)
        guard groups.count == groupIDs.count else { return nil }
        let batch = Set(ReviewBatcher.currentBatch(for: session, excludedIDs: effectiveExcludedIDs).candidateIDs)
        var keepers: [String: String] = [:], retained = Set<String>(), eligible = Set<String>(), allIDs = Set<String>()
        for (groupID, members) in groups {
            // An invalid saved override must not silently choose another keeper.
            if let override = session.keeperOverrides?[groupID], !members.contains(where: { $0.id == override }) { return nil }
            guard let keeper = preferredKeeper(in: SimilarityGroup(id: groupID, items: members)) else { return nil }
            keepers[groupID] = keeper
            for item in members {
                allIDs.insert(item.id)
                if item.id == keeper || isBulkProtected(item) { retained.insert(item.id) }
                else if batch.contains(item.id) { eligible.insert(item.id) }
            }
        }
        return (keepers, retained, eligible, allIDs)
    }
    func canSelectOtherItems(in group: SimilarityGroup) -> Bool {
        guard let session = reviewSession else { return false }
        return bulkSelection(for: session, groupIDs: [group.id])?.eligible.isEmpty == false
    }
    var canSelectOtherItemsInCurrentBatch: Bool {
        guard let session = reviewSession, session.category == .exactDuplicates || session.category == .exactDuplicateVideos else { return false }
        return bulkSelection(for: session, groupIDs: batchGroupIDs(for: session))?.eligible.isEmpty == false
    }
    func selectOtherItems(in group: SimilarityGroup) { selectOtherItems(groupIDs: [group.id]) }
    func selectOtherItemsInCurrentBatch() { selectOtherItems(groupIDs: nil) }
    private func selectOtherItems(groupIDs: Set<String>?) {
        guard let previous = reviewSession, groupIDs != nil || previous.category == .exactDuplicates || previous.category == .exactDuplicateVideos,
              let original = bulkSelection(for: previous, groupIDs: groupIDs ?? batchGroupIDs(for: previous)) else { return }
        refreshProtection()
        guard var session = reviewSession, session == previous else { return }
        guard let plan = bulkSelection(for: session, groupIDs: groupIDs ?? batchGroupIDs(for: session)),
              plan.keepers == original.keepers, plan.retained == original.retained, plan.eligible == original.eligible, plan.allIDs == original.allIDs,
              !plan.eligible.isEmpty,
              photoLibrary.existingIdentifiers(plan.allIDs) == plan.allIDs else { batchSelectionNeedsReview = true; return }
        if batchSelectionNeedsReview { batchSelectionNeedsReview = false }
        let originalSession = session
        session.bulkRetainedKeepers = (session.bulkRetainedKeepers ?? [:]).merging(plan.keepers) { _, latest in latest }
        for id in plan.retained { if session.decisions[id] == .delete { session.decisions[id] = nil } }
        for id in plan.eligible { session.decisions[id] = .delete }
        let newSelection = selectedIdentifiers.subtracting(plan.retained).union(plan.eligible)
        guard session != originalSession || newSelection != selectedIdentifiers else { return }
        selectedIdentifiers = newSelection
        reviewSession = session
        persistReview()
    }
    func keeperReason(for groupID: String) -> String {
        if reviewSession?.keeperOverrides?[groupID] != nil { return L10n.text("Your preferred keeper.") }
        if let group = reviewGroup(id: groupID), let id = preferredKeeper(in: group),
           let keeper = group.items.first(where: { $0.id == id }) {
            if isBulkProtected(keeper) { return L10n.text("This item is already protected.") }
            if keeper.category == .exactDuplicates || keeper.category == .exactDuplicateVideos {
                return L10n.text("Items in each group have matching file content. Review the suggested copy before choosing what to delete.")
            }
            let pixels = Double(keeper.pixelWidth) * Double(keeper.pixelHeight)
            if keeper.isVideo && group.items.contains(where: { Double($0.pixelWidth) * Double($0.pixelHeight) < pixels }) {
                return L10n.text("Higher resolution")
            }
        }
        let reasons = photoLibrary.similarityClusters.first(where: { $0.id == groupID })?.keeper?.reasons ?? []
        return reasons.isEmpty ? L10n.text("No reliable quality preference. Compare before deciding.") : reasons.map { $0 == .higherResolution ? L10n.text("Higher resolution") : $0 == .sharper ? L10n.text("Sharper image") : $0 == .favorite ? L10n.text("You favorited this photo") : L10n.text("You edited this photo") }.joined(separator: " · ")
    }
    func clearActivity() {
        do {
            for op in try compressionService.uncommittedCompletedOperations() { try compressionService.acknowledgeActivity(operationID: op.id) }
            for var entry in try deletionJournalStore.load() where entry.phase == .confirmed {
                if !entry.quotaCommitted {
                    try store.commitJournalDeletion(operationID: entry.id, items: entry.confirmedDeleted.subtracting(entry.exempt).count, bytes: entry.estimatedBytes, consumesFreeAllowance: entry.consumesFreeAllowance)
                    entry.quotaCommitted = true
                }
                entry.activityCommitted = true; entry.phase = .completed; try deletionJournalStore.save(entry)
            }
            try activityStore.clear(); activityEntries = []; historyIsHealthy = true
        } catch { optimizationMessage = L10n.text("Activity could not be cleared safely. Please try again.") }
    }
    @discardableResult private func recordActivity(_ receipt: ActivityReceipt) -> Bool {
        do { try activityStore.upsert(receipt); activityEntries = try activityStore.load(); historyIsHealthy = true; return true }
        catch { historyIsHealthy = false; optimizationMessage = L10n.text("Your result is shown, but Activity could not be saved. Further operations are paused until history is repaired."); return false }
    }
    private func replayCompressionActivity() {
        guard historyIsHealthy else { return }
        do { for op in try compressionService.uncommittedCompletedOperations() { recordCompressionActivity(op); if !historyIsHealthy { break } }; refreshCompressionOperations() }
        catch { optimizationMessage = L10n.text("Completed compression results could not be restored to Activity. Your saved copies and originals are unchanged.") }
    }
    var hasUnlimitedAccess: Bool {
        switch store.entitlement { case .lifetime: true; case .legacy(let expiry): expiry > Date(); case .none: false }
    }
    func refreshCompressionOperations() { do { compressionOperations = try compressionService.history(); cleanupExemptions = Set(compressionOperations.filter { $0.state == .completed }.map(\.sourceID)) } catch { cleanupExemptions.removeAll(); optimizationMessage = L10n.text("Compression records could not be read safely.") } }
    func compressVideo(_ id: String, profile: CompressionProfile) async {
        guard historyIsHealthy else { optimizationMessage = L10n.text("Activity must be readable before starting a new operation."); return }
        await store.refreshEntitlements()
        refreshProtection()
        do {
            let op = try await compressionService.compress(sourceID: id, profile: profile, isLifetime: hasUnlimitedAccess, protectionAllowsExport: !protectionUnknown && !effectiveExcludedIDs.contains(id))
            recordCompressionActivity(op); refreshCompressionOperations()
        } catch {
            optimizationMessage = error.localizedDescription
            refreshCompressionOperations()
            if let op = compressionService.activeOperation { recordCompressionActivity(op) }
        }
    }
    func retryCompression(_ id: UUID) async {
        do { let op = try await compressionService.retryVerification(operationID: id, isLifetime: hasUnlimitedAccess); recordCompressionActivity(op); refreshCompressionOperations() }
        catch { optimizationMessage = error.localizedDescription }
    }
    private func recordCompressionActivity(_ op: CompressionOperation) {
        let status: ActivityStatus = op.state == .completed ? .success : op.state == .cancelled ? .cancelled : op.state == .pendingVerification || op.state == .saving ? .pendingVerification : .failed
        var receipt = ActivityReceipt(operationID: op.id, kind: .compression, status: status, requestedCount: 1, confirmedCount: op.state == .completed ? 1 : 0, sourceSize: op.source.map { .init(bytes: $0.bytes, provenance: $0.bytesAreMeasured ? .measured : .estimated) }, outputSize: op.output.map { .init(bytes: $0.bytes, provenance: .measured) })
        receipt.date = op.createdAt
        if recordActivity(receipt), op.state == .completed {
            do { try compressionService.acknowledgeActivity(operationID: op.id) }
            catch { optimizationMessage = L10n.text("The compression result is in Activity; its delivery acknowledgement will be retried on restart.") }
        }
    }
    /// Checks a saved copy and prepares the existing confirmation flow. Never deletes media.
    func prepareOriginalCleanup(_ sourceID: String) async {
        guard checkingOriginalID == nil else { return }
        checkingOriginalID = sourceID; originalCleanupSourceID = sourceID
        originalCleanupMessage = nil; originalCleanupGroupID = nil; optimizationMessage = nil
        defer { checkingOriginalID = nil }
        func blocked(_ message: String) { originalCleanupMessage = message; optimizationMessage = message }
        refreshProtection()
        guard !protectionUnknown, !effectiveExcludedIDs.contains(sourceID), let video = item(identifier: sourceID), !video.isProtected else { blocked(L10n.text("This original is protected or unavailable.")); return }
        let originalIdentity = photoLibrary.validationSnapshot(identifiers: [sourceID])
        do {
            guard let proof = try await compressionService.cleanupProof(sourceID: sourceID, protected: false) else { blocked(L10n.text("The saved copy could not be verified. Original cleanup allowance is unavailable.")); return }
            try Task.checkCancellation()
            guard try compressionService.history().contains(where: { $0.id == proof.operationID && $0.sourceID == sourceID && $0.outputID == proof.outputID && $0.state == .completed && $0.quotaCommitted }) else { blocked(L10n.text("The saved copy could not be verified. Original cleanup allowance is unavailable.")); return }
            refreshProtection()
            guard !protectionUnknown, !effectiveExcludedIDs.contains(sourceID), let current = item(identifier: sourceID), !current.isProtected,
                  let originalIdentity, originalIdentity == photoLibrary.validationSnapshot(identifiers: [sourceID]),
                  photoLibrary.existingIdentifiers([sourceID]).contains(sourceID) else { blocked(L10n.text("Protection or access changed. Review the original again.")); return }
            if let groupID = current.duplicateGroup {
                let members = libraryItems.filter { $0.duplicateGroup == groupID }
                guard members.count > 1 else { blocked(L10n.text("Your library changed. Review again before deleting.")); return }
                if preferredKeeper(in: .init(id: groupID, items: members)) == sourceID {
                    originalCleanupGroupID = groupID
                    blocked(L10n.text("This original video is currently kept and will not be added to pending deletion.") + "\n" + L10n.text("The compressed copy is verified. Both videos will be kept. Compare the similar videos before deciding which one to keep."))
                    return
                }
            }
            guard !isScanning, !isDeepScanActivityInProgress, !isDeleting, !deletionRecoveryPending, !libraryChanged else { blocked(L10n.text("Original review is unavailable while the library is updating. Try again when it finishes.")); return }
            guard reviewCheckpointIsHealthy, protectedStoreIsHealthy else { blocked(reviewPersistenceMessage ?? L10n.text("Review progress couldn’t be saved. Deletion is disabled.")); return }
            guard reviewSession != nil || resumeReviewOffer == nil else { blocked(L10n.text("Resume your saved choices before starting another review.")); return }
            // No suspension below: rollback only this synchronous staging attempt.
            let previousWorkspace = reviewWorkspace
            let previousSession = reviewSession
            let previousOffer = resumeReviewOffer
            let previousPlan = preparedDeletion
            let previousExemptions = cleanupExemptions
            let addedVideo = !libraryItems.contains(where: { $0.id == sourceID })
            if addedVideo { libraryItems.append(video) }
            if let session = reviewWorkspace.sessions.first(where: { $0.candidates.contains(where: { $0.id == sourceID }) }) {
                reviewWorkspace.activeCategory = session.category; reviewSession = reviewWorkspace.active
            } else {
                beginReview(category: .recommended)
                if reviewSession?.candidates.contains(where: { $0.id == sourceID }) != true {
                    reviewSession?.candidates.append(.init(id: sourceID, groupID: current.duplicateGroup, estimatedBytes: current.estimatedBytes))
                    persistReview()
                }
            }
            guard reviewCheckpointIsHealthy, requestSingleDeletion(identifier: sourceID) else {
                let failure = reviewPersistenceMessage ?? reviewLifecycleMessage ?? L10n.text("The original could not be prepared for review. Your choices are unchanged. Review the library and try again.")
                reviewWorkspace = previousWorkspace; reviewSession = previousSession; resumeReviewOffer = previousOffer
                preparedDeletion = previousPlan; cleanupExemptions = previousExemptions
                if addedVideo { libraryItems.removeAll { $0.id == sourceID } }
                rebuildReviewSelection()
                if reviewSession != nil { persistReview() }
                else {
                    do { if let previousOffer { try reviewCheckpointStore.save(previousOffer) } else { try reviewCheckpointStore.clear() } }
                    catch { reviewCheckpointIsHealthy = false; selectedIdentifiers.removeAll() }
                }
                blocked(failure); return
            }
            cleanupExemptions.insert(sourceID)
        } catch is CancellationError { blocked(L10n.text("Original check cancelled. Your choices are unchanged.")) }
        catch { blocked(error.localizedDescription) }
    }
    func openOriginalCleanupGroup() {
        guard let groupID = originalCleanupGroupID,
              libraryItems.filter({ $0.duplicateGroup == groupID }).count > 1 else { return }
        path.append(.originalGroup(groupID))
    }
    func beginReview(category: MediaCategory) {
        guard !protectionUnknown else { optimizationMessage = L10n.text("Protection rules must be verified before starting a new batch."); return }
        guard reviewSession != nil || resumeReviewOffer == nil else {
            reviewLifecycleMessage = L10n.text("Resume your saved choices before starting another review."); return
        }
        batchSelectionNeedsReview = false
        libraryChanged = false
        let reviewItems = candidates(in: category)
        let validation = photoLibrary.validationSnapshot(identifiers: validationIDs(for: Set(reviewItems.map(\.id))))
        var session = ReviewSession(category: category, candidates: reviewItems.map {
            .init(id: $0.id, groupID: $0.duplicateGroup, estimatedBytes: $0.estimatedBytes,
                  identity: validation?.identities[$0.id], groupIdentity: $0.duplicateGroup.flatMap { groupSignature($0, validation: validation) })
        })
        session.resolvedRecentCutoff = evaluatedProtection.cutoff
        session.protectionFingerprint = currentProtectionFingerprint
        let identityChanged = reviewWorkspace.activate(session)
        reviewSession = reviewWorkspace.active
        reviewCheckpointIsHealthy = true
        rebuildReviewSelection()
        persistReview()
        if identityChanged { reviewLifecycleMessage = L10n.text("Your photo library changed. The saved review was updated to include only items that are still available.") }
    }
    var currentReviewBatch: ReviewBatch? { reviewSession.map { ReviewBatcher.currentBatch(for: $0, excludedIDs: effectiveExcludedIDs) } }
    func setBatchSize(_ size: Int) { guard [20, 50, 100].contains(size), reviewSession != nil else { return }; reviewSession?.batchSize = size; reviewSession?.cursor = 0; persistReview() }
    func setDecision(_ decision: ReviewDecision, for id: String) { guard reviewSession?.candidates.contains(where: { $0.id == id }) == true else { return }; reviewSession?.decisions[id] = decision; persistReview() }
    func completeCurrentBatch() { guard var session = reviewSession else { return }; for id in currentReviewBatch?.candidateIDs ?? [] where session.decisions[id] == nil || session.decisions[id] == .undecided { session.decisions[id] = .keepForNow }; session.cursor = 0; reviewSession = session; persistReview(); if reviewIsComplete { clearReviewLifecycle() } }
    func resumeReview() {
        guard let checkpoint = resumeReviewOffer else { return }
        refreshProtection()
        guard resumeReviewOffer != nil else { return }
        guard !protectionUnknown, access.permitsReading else {
            clearReviewLifecycle(message: L10n.text("Protection rules could not be verified. Start a new review after resolving them.")); return
        }
        var workspace = checkpoint.resolvedWorkspace
        guard Set(workspace.sessions.map(\.category)).count == workspace.sessions.count else {
            clearReviewLifecycle(message: L10n.text("Review progress couldn’t be restored. Deletion is disabled until a new review starts.")); return
        }
        let currentScope = access == .limited ? "limited" : "full"
        let originalIDs = Set(workspace.sessions.flatMap { $0.candidates.map(\.id) })
        let existing = photoLibrary.existingIdentifiers(originalIDs)
        let conflict = workspace.normalize()
        let freshChoices = photoLibrary.validationSnapshot(identifiers: validationIDs(for: workspace.pending))
        let staleChoices = Set(workspace.sessions.flatMap(\.candidates).filter { workspace.pending.contains($0.id) && !choiceIsCurrent($0, validation: freshChoices) }.map(\.id))
        for index in workspace.sessions.indices {
            for id in staleChoices where workspace.sessions[index].decisions[id] == .delete { workspace.sessions[index].decisions[id] = .undecided }
        }
        if !staleChoices.isEmpty { workspace.revision += 1 }
        for index in workspace.sessions.indices {
            workspace.sessions[index].candidates.removeAll { !existing.contains($0.id) }
            workspace.sessions[index].decisions = workspace.sessions[index].decisions.filter { existing.contains($0.key) && ($0.value != .delete || !effectiveExcludedIDs.contains($0.key)) }
            workspace.sessions[index].unlockedIDs.subtract(effectiveExcludedIDs)
            let session = workspace.sessions[index]
            let legacyUnverified = session.protectionFingerprint == nil && (!protectionRules.protectedAlbumIDs.isEmpty || protectionRules.recentDays != nil)
            if checkpoint.scopeFingerprint != currentScope || legacyUnverified || session.protectionFingerprint != nil && session.protectionFingerprint != currentProtectionFingerprint {
                workspace.sessions[index].decisions = session.decisions.filter { $0.value != .delete }
                workspace.sessions[index].unlockedIDs.removeAll()
                workspace.sessions[index].protectionFingerprint = currentProtectionFingerprint
            }
        }
        workspace.sessions.removeAll { $0.candidates.isEmpty }
        guard !workspace.sessions.isEmpty else { clearReviewLifecycle(message: L10n.text("Your photo library changed, and none of the saved review items are still available.")); return }
        if workspace.active == nil { workspace.activeCategory = workspace.sessions.first?.category }
        reviewWorkspace = workspace
        reviewSession = workspace.active
        unlockedIdentifiers = Set(workspace.sessions.flatMap(\.unlockedIDs))
        rebuildReviewSelection()
        persistReview()
        if originalIDs != existing || checkpoint.scopeFingerprint != currentScope || conflict || !staleChoices.isEmpty {
            reviewLifecycleMessage = L10n.text("Your photo library changed. The saved review was updated to include only items that are still available.")
        }
        if let session = reviewSession { path.append(.review(session.category)) }
    }
    func dismissReviewLifecycleMessage() { reviewLifecycleMessage = nil }
    func startOverReview() { clearReviewLifecycle() }
    func flushReviewCheckpoint() { persistReview() }
    private func rebuildReviewSelection() {
        selectedIdentifiers = reviewWorkspace.pending.subtracting(effectiveExcludedIDs)
    }
    private func persistReview() {
        guard var session = reviewSession else { return }
        session.unlockedIDs = unlockedIdentifiers.intersection(Set(session.candidates.map(\.id)))
        let newlyMarked = Set(session.decisions.compactMap { id, value in value == .delete && !reviewWorkspace.pending.contains(id) ? id : nil })
        if !newlyMarked.isEmpty {
            let validation = photoLibrary.validationSnapshot(identifiers: validationIDs(for: newlyMarked))
            for index in session.candidates.indices where newlyMarked.contains(session.candidates[index].id) {
                let candidate = session.candidates[index]
                if let validation, validation.access == access,
                   let identity = validation.identities[candidate.id], candidate.identity == nil || candidate.identity == identity,
                   candidate.groupIdentity == nil || candidate.groupID.flatMap({ groupSignature($0, validation: validation) }) == candidate.groupIdentity {
                    session.candidates[index].identity = identity
                    session.candidates[index].groupIdentity = candidate.groupID.flatMap { groupSignature($0, validation: validation) }
                } else {
                    session.decisions[candidate.id] = .undecided
                    reviewLifecycleMessage = L10n.text("Your photo library changed. The saved review was updated to include only items that are still available.")
                }
            }
        }
        reviewWorkspace.record(session)
        reviewSession = reviewWorkspace.active
        rebuildReviewSelection()
        do {
            let value = ReviewCheckpoint(scopeFingerprint: access == .limited ? "limited" : "full", session: reviewSession ?? session, workspace: reviewWorkspace)
            try reviewCheckpointStore.save(value)
            resumeReviewOffer = value; reviewCheckpointIsHealthy = true
            if protectedStoreIsHealthy { reviewPersistenceMessage = nil }
        } catch {
            reviewCheckpointIsHealthy = false; selectedIdentifiers.removeAll()
            reviewPersistenceMessage = L10n.text("Review progress couldn’t be saved. Deletion is disabled.")
        }
    }
    func skipAndProtect(identifier: String) {
        let now = Date(); let record = ProtectedItemRecord(id: identifier, reasons: [.userSkipped], createdAt: now, lastSeenAt: now)
        do { try protectedItemStore.upsert(record); protectedRecords = try protectedItemStore.records(); refreshProtection(); selectedIdentifiers.remove(identifier); setDecision(.skip, for: identifier); reviewPersistenceMessage = nil }
        catch { reviewPersistenceMessage = L10n.text("Protection couldn’t be saved. This item was not skipped.") }
    }
    func removeUserProtection(identifier: String) {
        do { try protectedItemStore.removeUserSkipped(id: identifier); protectedRecords = try protectedItemStore.records(); refreshProtection(); reviewSession?.decisions[identifier] = .undecided; selectedIdentifiers.remove(identifier); persistReview() }
        catch { reviewPersistenceMessage = L10n.text("Protection couldn’t be removed.") }
    }

    var selectedItems: [LibraryItem] { libraryItems.filter { selectedIdentifiers.contains($0.id) && !effectiveExcludedIDs.contains($0.id) } }
    var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.estimatedBytes } }
    func validateSelection() -> Bool {
        let existing = photoLibrary.existingIdentifiers(selectedIdentifiers)
        libraryChanged = existing != selectedIdentifiers
        if libraryChanged { reconcileReviewWithCurrentItems() }
        return !libraryChanged
    }

    var deletionPlanIdentifiers: Set<String> { operationIdentifiers() ?? [] }
    /// Current results may retire one group without discarding other reviewed choices.
    private func reconcileReviewWithCurrentItems() {
        guard reviewSession != nil else { return }
        let current = Dictionary(libraryItems.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let ids = Set(reviewWorkspace.sessions.flatMap { $0.candidates.map(\.id) })
        let validation = photoLibrary.validationSnapshot(identifiers: validationIDs(for: ids))
        let previous = reviewWorkspace
        for index in reviewWorkspace.sessions.indices {
            reviewWorkspace.sessions[index].candidates.removeAll { current[$0.id] == nil }
            let available = Set(reviewWorkspace.sessions[index].candidates.map(\.id))
            reviewWorkspace.sessions[index].decisions = reviewWorkspace.sessions[index].decisions.filter { available.contains($0.key) }
            for position in reviewWorkspace.sessions[index].candidates.indices {
                let candidate = reviewWorkspace.sessions[index].candidates[position]
                guard let item = current[candidate.id] else { continue }
                let regrouped = candidate.groupID != item.duplicateGroup
                // Keep asset-level intent across regrouping, but never rebase an old delete onto new evidence.
                if reviewWorkspace.sessions[index].decisions[candidate.id] == .delete,
                   regrouped || !choiceIsCurrent(candidate, validation: validation) {
                    reviewWorkspace.sessions[index].decisions[candidate.id] = .undecided
                }
                reviewWorkspace.sessions[index].candidates[position] = .init(
                    id: item.id, groupID: item.duplicateGroup, estimatedBytes: item.estimatedBytes,
                    identity: validation?.identities[item.id],
                    groupIdentity: item.duplicateGroup.flatMap { groupSignature($0, validation: validation) })
            }
        }
        if previous != reviewWorkspace {
            reviewWorkspace.revision += 1
            _ = reviewWorkspace.normalize()
            reviewSession = reviewWorkspace.active
            rebuildReviewSelection(); persistReview()
            reviewLifecycleMessage = L10n.text("Your photo library changed. The saved review was updated to include only items that are still available.")
        }
    }
    private func rebaseGroupsAfterConfirmedDeletion(_ plan: PreparedDeletion) {
        let surviving = plan.groupMembers.values.reduce(into: Set<String>()) { $0.formUnion($1) }.intersection(Set(libraryItems.map(\.id)))
        guard let validation = photoLibrary.validationSnapshot(identifiers: surviving),
              surviving.allSatisfy({ validation.identities[$0] == plan.validation.identities[$0] }) else { return }
        for index in reviewWorkspace.sessions.indices {
            for position in reviewWorkspace.sessions[index].candidates.indices {
                let candidate = reviewWorkspace.sessions[index].candidates[position]
                if let group = candidate.groupID, plan.groupMembers[group] != nil {
                    reviewWorkspace.sessions[index].candidates[position].groupIdentity = groupSignature(group, validation: validation)
                }
            }
        }
    }
    private func validationIDs(for ids: Set<String>) -> Set<String> {
        let groups = Set(libraryItems.compactMap { ids.contains($0.id) ? $0.duplicateGroup : nil })
        return ids.union(libraryItems.filter { $0.duplicateGroup.map(groups.contains) == true }.map(\.id))
    }
    private func groupSignature(_ group: String, validation: LibraryValidationSnapshot?) -> String? {
        let ids = libraryItems.filter { $0.duplicateGroup == group }.map(\.id).sorted()
        guard ids.count >= 2, let validation, ids.allSatisfy({ validation.identities[$0] != nil }) else { return nil }
        let values = ids.map { "\($0):\(validation.identities[$0]!)" }.joined(separator: "\n")
        return Data(SHA256.hash(data: Data(values.utf8))).base64EncodedString()
    }
    private func choiceIsCurrent(_ candidate: ReviewCandidateSnapshot, validation: LibraryValidationSnapshot?) -> Bool {
        guard let validation, validation.access == access, let identity = candidate.identity,
              validation.identities[candidate.id] == identity else { return false }
        if let group = candidate.groupID {
            guard let signature = candidate.groupIdentity, groupSignature(group, validation: validation) == signature else { return false }
        }
        return true
    }
    private func groupEvidence(for selection: Set<String>) -> (keepers: [String: String], members: [String: Set<String>])? {
        let groupIDs = Set(libraryItems.compactMap { selection.contains($0.id) ? $0.duplicateGroup : nil })
        var keepers: [String: String] = [:], groups: [String: Set<String>] = [:]
        for groupID in groupIDs {
            let members = libraryItems.filter { $0.duplicateGroup == groupID }
            let ids = Set(members.map(\.id))
            guard members.count >= 2, ids.count == members.count,
                  let keeper = preferredKeeper(in: .init(id: groupID, items: members)), !selection.contains(keeper) else { return nil }
            for session in reviewWorkspace.sessions {
                if let override = session.keeperOverrides?[groupID], override != keeper { return nil }
                if let retained = session.bulkRetainedKeepers?[groupID], retained != keeper { return nil }
                for candidate in session.candidates where selection.contains(candidate.id) && candidate.groupID == groupID {
                    guard ids.contains(candidate.id) else { return nil }
                }
            }
            keepers[groupID] = keeper; groups[groupID] = ids
        }
        for id in selection {
            guard let item = item(identifier: id) else { return nil }
            for session in reviewWorkspace.sessions {
                if let snapshot = session.candidates.first(where: { $0.id == id }), snapshot.groupID != item.duplicateGroup { return nil }
            }
        }
        return (keepers, groups)
    }
    private func liveDeletionPlan() -> Set<String>? {
        guard reviewCheckpointIsHealthy, protectedStoreIsHealthy, !protectionUnknown else { return nil }
        let explicit = reviewWorkspace.pending
        guard explicit.isDisjoint(with: effectiveExcludedIDs), let evidence = groupEvidence(for: explicit) else { return nil }
        let required = explicit.union(evidence.keepers.values)
        guard photoLibrary.existingIdentifiers(required) == required else { return nil }
        return explicit
    }
    private func preparedIsCurrent(_ plan: PreparedDeletion, fresh: Bool) -> Bool {
        guard reviewCheckpointIsHealthy, protectedStoreIsHealthy, !protectionUnknown,
              access == plan.validation.access, photoLibrary.access == access,
              reviewWorkspace.revision == plan.workspaceRevision,
              currentProtectionFingerprint == plan.protectionFingerprint,
              plan.identifiers.isSubset(of: reviewWorkspace.pending), plan.identifiers.isDisjoint(with: effectiveExcludedIDs),
              let evidence = groupEvidence(for: plan.identifiers), evidence.keepers == plan.groupKeepers, evidence.members == plan.groupMembers else { return false }
        if case .allPending = plan.scope, plan.identifiers != reviewWorkspace.pending { return false }
        if fresh {
            let allIDs = plan.identifiers.union(plan.groupMembers.values.reduce(into: Set<String>()) { $0.formUnion($1) })
            guard photoLibrary.validationSnapshot(identifiers: allIDs) == plan.validation else { return false }
        }
        return true
    }
    private func operationIdentifiers() -> Set<String>? {
        if let preparedDeletion { return preparedIsCurrent(preparedDeletion, fresh: false) ? preparedDeletion.identifiers : nil }
        return liveDeletionPlan()
    }
    @discardableResult func prepareDeletion(scope: DeletionScope) -> Bool {
        guard !isScanning, !isDeepScanActivityInProgress, !isDeleting, !deletionRecoveryPending, !libraryChanged else { return false }
        refreshProtection()
        let pending = reviewWorkspace.pending
        guard reviewCheckpointIsHealthy, protectedStoreIsHealthy, !protectionUnknown, !pending.isEmpty else { preparedDeletion = nil; return false }
        let requested: Set<String>
        switch scope { case .allPending: requested = pending; case .subset(let ids): requested = ids }
        guard !requested.isEmpty, requested.isSubset(of: pending), requested.isDisjoint(with: effectiveExcludedIDs), let evidence = groupEvidence(for: requested) else { preparedDeletion = nil; return false }
        let required = requested.union(evidence.members.values.reduce(into: Set<String>()) { $0.formUnion($1) })
        guard let validation = photoLibrary.validationSnapshot(identifiers: required), validation.access == access,
              Set(validation.identities.keys) == required else { preparedDeletion = nil; return false }
        guard reviewWorkspace.sessions.flatMap(\.candidates).filter({ requested.contains($0.id) }).allSatisfy({ choiceIsCurrent($0, validation: validation) }) else {
            preparedDeletion = nil
            reviewLifecycleMessage = L10n.text("Your photo library changed. The saved review was updated to include only items that are still available.")
            return false
        }
        let sizes = Dictionary(uniqueKeysWithValues: libraryItems.filter { requested.contains($0.id) }.map { ($0.id, $0.estimatedBytes) })
        guard Set(sizes.keys) == requested else { preparedDeletion = nil; return false }
        preparedDeletion = .init(scope: scope, identifiers: requested, estimatedBytes: sizes.values.reduce(0, +), bytesByID: sizes,
            groupKeepers: evidence.keepers, groupMembers: evidence.members, validation: validation,
            workspaceRevision: reviewWorkspace.revision, protectionFingerprint: currentProtectionFingerprint)
        return true
    }
    func clearPreparedDeletion() { if !isDeleting { preparedDeletion = nil } }
    /// Reappearing confirmation views may restore only their original frozen plan.
    @discardableResult func restorePreparedDeletion(_ plan: PreparedDeletion) -> Bool {
        if isDeleting { return preparedDeletion == plan }
        preparedDeletion = plan
        return !isScanning && !isDeepScanActivityInProgress && !deletionRecoveryPending && !libraryChanged && preparedIsCurrent(plan, fresh: true)
    }
    @discardableResult func requestSingleDeletion(identifier: String) -> Bool {
        guard canMarkForDeletion(identifier: identifier) else { return false }
        let previousDecision = decision(for: identifier)
        let addedIntent = !selectedIdentifiers.contains(identifier)
        if addedIntent { setDecision(.delete, for: identifier) }
        guard prepareDeletion(scope: .subset([identifier])) else {
            if addedIntent { setDecision(previousDecision, for: identifier) }
            return false
        }
        path.append(.summary); return true
    }

    private var potentialCompressionSources: Set<String> { Set(compressionOperations.filter { $0.state == .completed }.map(\.sourceID)) }
    var deletionAllowancePreview: DeletionAllowancePreview? {
        guard !isScanning, !isDeepScanActivityInProgress, reviewCheckpointIsHealthy, protectedStoreIsHealthy,
              !protectionUnknown, historyIsHealthy, !deletionRecoveryPending, let plan = operationIdentifiers() else { return nil }
        let potential = plan.intersection(potentialCompressionSources)
        return .init(ordinaryItemCount: plan.subtracting(potential).count, potentialOriginalCleanupCount: potential.count)
    }
    var deletionGate: DeletionGate {
        guard !isScanning, !isDeepScanActivityInProgress, reviewCheckpointIsHealthy, protectedStoreIsHealthy, !protectionUnknown, historyIsHealthy, !deletionRecoveryPending else { return .unavailable }
        guard let plan = operationIdentifiers() else { return .unavailable }
        let bytes = libraryItems.filter { plan.contains($0.id) }.reduce(0) { $0 + $1.estimatedBytes }
        return store.deletionGate(itemCount: plan.subtracting(potentialCompressionSources).count, bytes: bytes)
    }

    func deleteSelected() async {
        guard !isScanning, !isDeepScanActivityInProgress, !isDeleting, !deletionRecoveryPending else { return }
        if preparedDeletion == nil, !prepareDeletion(scope: .allPending) { result = selectedIdentifiers.isEmpty ? .noChanges : .changedLibrary; return }
        guard let plan = preparedDeletion else { result = .noChanges; return }
        refreshProtection()
        isDeleting = true
        defer { isDeleting = false; preparedDeletion = nil; runPendingPhotoRefresh() }
        guard reviewCheckpointIsHealthy, protectedStoreIsHealthy, !protectionUnknown, historyIsHealthy,
              preparedIsCurrent(plan, fresh: true) else { libraryChanged = true; result = .changedLibrary; return }
        let snapshot = plan.identifiers
        let byteByID = plan.bytesByID
        let plannedBytes = byteByID.values.reduce(0, +)
        var verifiedExemptions = Set<String>()
        for id in snapshot.intersection(potentialCompressionSources) {
            if (try? await compressionService.cleanupProof(sourceID: id, protected: effectiveExcludedIDs.contains(id))) != nil { verifiedExemptions.insert(id) }
        }
        cleanupExemptions = verifiedExemptions
        refreshProtection()
        guard preparedIsCurrent(plan, fresh: true) else { result = .changedLibrary; return }
        guard await store.deletionGateRefreshing(itemCount: snapshot.subtracting(verifiedExemptions).count, bytes: plannedBytes) == .allowed else { optimizationMessage = L10n.text("This selection needs ordinary deletion allowance because a compressed copy could not be verified, or your free allowance is exhausted."); return }
        refreshProtection()
        guard !isScanning, !isDeepScanActivityInProgress, preparedIsCurrent(plan, fresh: true) else { result = .changedLibrary; return }
        var journal = DeletionJournalEntry(requested: snapshot, exempt: verifiedExemptions, bytesByID: byteByID, consumesFreeAllowance: store.usesFreeDeletionAllowance)
        do {
            try deletionJournalStore.save(journal)
            journal.phase = .executing; try deletionJournalStore.save(journal)
        } catch { pauseForDeletionRecovery(); result = .noChanges; return }
        var deletionError: Error?
        do { try await photoLibrary.delete(identifiers: snapshot); deleteError = nil }
        catch { deletionError = error; deleteError = error.localizedDescription }
        let remaining = photoLibrary.existingIdentifiers(snapshot)
        let deleted = snapshot.subtracting(remaining)
        // A successful live Photos completion confirms this exact request. After an
        // error or relaunch, even Full-scope absence cannot establish attribution.
        guard deleted.isEmpty || deletionError == nil else {
            pauseForDeletionRecovery(); result = .changedLibrary; return
        }
        deleteOutcome = DeleteOutcome(requested: snapshot, deleted: deleted, unchanged: remaining, estimatedDeletedBytes: deleted.reduce(0) { $0 + (byteByID[$1] ?? 0) })
        if !deleted.isEmpty {
            libraryItems.removeAll { deleted.contains($0.id) }
            cachedVideos.removeAll { deleted.contains($0.id) }
            reviewWorkspace.applyDeletion(deleted: deleted, unchanged: remaining)
            rebaseGroupsAfterConfirmedDeletion(plan)
            reviewSession = reviewWorkspace.active
            rebuildReviewSelection()
            if reviewIsComplete { clearReviewLifecycle() } else { persistReview() }
        }
        if deleted.count == snapshot.count { result = .success }
        else if !deleted.isEmpty { result = .partial }
        else if let error = deletionError as NSError? {
            if error.domain == PHPhotosErrorDomain && error.code == 3072 { result = .cancelled }
            else if deletionError is PhotoLibraryService.LibraryError { result = .changedLibrary }
            else { result = .failed }
        } else { result = .noChanges }
        let status: ActivityStatus = result == .success ? .success : result == .partial ? .partial : result == .cancelled ? .cancelled : .failed
        journal.confirmedDeleted = deleted; journal.unchanged = remaining; journal.status = status; journal.phase = .confirmed
        do { try deletionJournalStore.save(journal); try finishDeletionJournal(journal) }
        catch { pauseForDeletionRecovery() }
    }

    func finishResult() {
        if reviewIsComplete { clearReviewLifecycle() }
        path.removeAll()
        libraryChanged = false
    }

    func reviewUnchangedItems() {
        libraryChanged = false
        let unchanged = deleteOutcome.unchanged.intersection(reviewWorkspace.pending)
        preparedDeletion = nil
        path = !unchanged.isEmpty && prepareDeletion(scope: .subset(unchanged)) ? [.summary] : []
    }

    private var reviewIsComplete: Bool { !reviewWorkspace.sessions.isEmpty && reviewWorkspace.isComplete }

    private func handleAccessChange(_ newAccess: LibraryAccess) {
        guard access != newAccess else { return }
        let hadDeepScan = deepScanProgress != nil
        access = newAccess
        deepScanRun = nil
        deepScanTask?.cancel()
        deepScanProgress = newAccess.permitsReading && hadDeepScan
            ? .init(phase: .needsReview, checked: 0, pending: 0, unreadable: 0, technical: 0, totalKnown: false) : nil
        if !newAccess.permitsReading {
            pauseScan()
            pendingPhotoRefresh = false
            hasCompletedScan = false
            lastSuccessfulScanAt = nil
            scanResultsNeedUpdate = false
            libraryItems = []
            cachedVideos = []
            scanState = .idle
            if finishedOnboarding { path.removeAll(); finishedOnboarding = false }
        }
        if newAccess.permitsReading { pruneInaccessibleResults() }
        else { refreshProtection() }
        if reviewSession != nil || resumeReviewOffer != nil { clearReviewLifecycle(message: L10n.text("Photo access changed. Start a new review with the current scope.")) }
        if newAccess == .denied { clearReviewLifecycle(message: L10n.text("Photo access is off, so saved review progress was cleared.")) }
    }

    private func clearReviewLifecycle(message: String? = nil) {
        batchSelectionNeedsReview = false
        reviewSession = nil
        reviewWorkspace = ReviewWorkspace()
        preparedDeletion = nil
        resumeReviewOffer = nil
        selectedIdentifiers.removeAll()
        unlockedIdentifiers.removeAll()
        do { try reviewCheckpointStore.clear(); reviewCheckpointIsHealthy = true }
        catch { reviewCheckpointIsHealthy = false; reviewPersistenceMessage = L10n.text("Saved review progress couldn’t be cleared. Deletion is disabled.") }
        reviewLifecycleMessage = message
    }
}
