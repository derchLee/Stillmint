#if DEBUG
import Foundation
import SwiftUI

/// Explicit UI test layout only; normal Debug and all Release launches are unchanged.
struct DebugE2ELayoutModifier: ViewModifier {
    private var enabled: Bool {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--clearkeep-e2e") && args.contains("--e2e-accessibility-dark")
    }
    func body(content: Content) -> some View {
        if enabled {
            content.frame(width: 375)
                .overlay(alignment: .topTrailing) { DebugE2ELayoutObservation().allowsHitTesting(false) }
                .environment(\.dynamicTypeSize, .accessibility5)
                .preferredColorScheme(.dark)
                .frame(maxWidth: .infinity)
        } else { content }
    }
}

private struct DebugE2ELayoutObservation: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        GeometryReader { proxy in
            Text("width=\(Int(proxy.size.width)); type=\(String(describing: typeSize)); scheme=\(String(describing: scheme))")
                .font(.system(size: 8)).dynamicTypeSize(.xSmall)
                .accessibilityIdentifier("e2e.layoutMode")
        }.frame(height: 12)
    }
}

/// Explicit, sandbox-isolated platform boundaries. All review/quota/safety logic remains production.
@MainActor enum DebugE2EFixture {
    static func makeModelIfRequested() -> AppModel? {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--clearkeep-e2e"), let index = args.firstIndex(of: "--e2e-session-id"), args.indices.contains(index + 1) else { return nil }
        let session = args[index + 1]
        guard !session.isEmpty, session.count <= 80, session.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ClearKeep-E2E", isDirectory: true).appendingPathComponent(session, isDirectory: true)
        let suite = "ClearKeep.E2E." + session
        let defaults = UserDefaults(suiteName: suite)!
        if args.contains("--e2e-reset") {
            // Exact validated fixture child only; never removes production stores or Keychain.
            if FileManager.default.fileExists(atPath: root.path) { try? FileManager.default.removeItem(at: root) }
            defaults.removePersistentDomain(forName: suite)
            if args.contains("--e2e-delete-99") { defaults.set(99, forKey: "clearkeep.free.deletedItems") }
            if args.contains("--e2e-delete-100") { defaults.set(100, forKey: "clearkeep.free.deletedItems") }
            if args.contains("--e2e-compress-9") { defaults.set(9, forKey: "compressionSeed") }
            if args.contains("--e2e-compress-10") { defaults.set(10, forKey: "compressionSeed") }
            if args.contains("--e2e-quota-unavailable") { defaults.set(Data([0xff]), forKey: "clearkeep.free.quota.v2") }
        }
        let library = DebugFixtureLibrary()
        library.persistence = defaults
        library.deepScanFixtureEnabled = args.contains("--e2e-deep-scan") || args.contains("--e2e-deep-completed")
        library.deepScanComparisonFixture = args.contains("--e2e-deep-comparison")
        library.addItemOnRescan = args.contains("--e2e-scan-new-item")
        if args.contains("--e2e-deep-completed"), args.contains("--e2e-reset") {
            let completed = DeepScanProgress(phase: .completed, checked: 4, pending: 0, unreadable: 0, technical: 0, totalKnown: true)
            defaults.set(try? JSONEncoder().encode(completed), forKey: "deepScanFixtureProgress")
        }
        if args.contains("--e2e-deep-legacy-completed") {
            library.deepScanFixtureEnabled = true
            defaults.set(try? JSONEncoder().encode(DeepScanWork.reviewRequired), forKey: "deepScanFixtureProgress")
        }
        library.successfulDeletion = !args.contains("--e2e-delete-cancel")
        if args.contains("--e2e-welcome") { library.access = .notDetermined }
        if args.contains("--e2e-limited") { library.access = .limited }
        if args.contains("--e2e-groups") {
            let groups: [(MediaCategory, String, Bool)] = [(.exactDuplicates, "qa-exact-photo", false),
                (.similar, "qa-similar-photo", false), (.exactDuplicateVideos, "qa-exact-video", true),
                (.similarVideos, "qa-similar-video", true)]
            library.items = groups.flatMap { category, group, video in
                ["a", "b"].enumerated().map { index, member in
                    LibraryItem(id: "\(group)-\(member)", category: category,
                        createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                        pixelWidth: 1920, pixelHeight: 1080, duration: video ? 180 : 0,
                        estimatedBytes: video ? 140_000_000 : 2_000_000, isFavorite: false,
                        isEdited: false, isVideo: video, duplicateGroup: group, isSuggestedKeeper: index == 0)
                }
            }
        }
        if args.contains("--e2e-candidate-workspace") {
            library.items.removeAll { $0.category == .similar }
            library.items += ["a", "b", "c", "d", "e"].enumerated().map { index, suffix in
                LibraryItem(id: "candidate-\(suffix)", category: .similar,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                    pixelWidth: 1200, pixelHeight: 900, duration: 0, estimatedBytes: 1_000_000,
                    isFavorite: false, isEdited: false, isVideo: false,
                    duplicateGroup: "qa-candidate-group", isSuggestedKeeper: index == 0)
            }
        }
        if args.contains("--e2e-many") {
            let template = library.items.first { $0.id == "screen" }!
            for index in 3...105 { library.items.append(.init(id: "screen-\(index)", category: .screenshots, createdAt: template.createdAt, pixelWidth: template.pixelWidth, pixelHeight: template.pixelHeight, duration: 0, estimatedBytes: template.estimatedBytes, isFavorite: false, isEdited: false, isVideo: false, duplicateGroup: nil)) }
        }
        if args.contains("--e2e-original-cleanup-kept-source"), let video = library.items.first(where: { $0.id == "video" }) {
            library.items.removeAll { $0.id == "video" }
            library.items.append(video.regrouped(category: .similarVideos, group: "original-review-pair", keeper: true))
            library.items.append(LibraryItem(id: "old-video-copy", category: .similarVideos, createdAt: .distantPast,
                pixelWidth: 1920, pixelHeight: 1080, duration: 180, estimatedBytes: 20_000_000,
                isFavorite: false, isEdited: false, isVideo: true, duplicateGroup: "original-review-pair", isSuggestedKeeper: false))
        }
        let compressionOperations = FileCompressionOperationStore(directory: root.appendingPathComponent("compression"))
        if args.contains("--e2e-original-cleanup-kept-source"), args.contains("--e2e-reset") {
            // Metadata-only receipt. No export, Photos save, or quota commit is invoked.
            var completed = CompressionOperation(sourceID: "video", profile: .balanced)
            completed.state = .completed; completed.quotaCommitted = true; completed.activityCommitted = true
            completed.source = .init(duration: 180, bytes: 850_000_000, bytesAreMeasured: true, hasAudio: false, displayWidth: 1920, displayHeight: 1080)
            completed.output = .init(bytes: 20_000_000, duration: 180, hasAudio: false, displayWidth: 1920, displayHeight: 1080)
            completed.outputID = "verified-copy-fixture"
            defaults.set(["verified-copy-fixture"], forKey: "savedVideoIDs")
            do { try compressionOperations.save(completed) } catch { preconditionFailure("Could not seed isolated original-review fixture") }
        }
        let compressionRefusals: [(String, CompressionFailure)] = [
            ("--e2e-already-efficient", .alreadyEfficient),
            ("--e2e-quality-failed", .qualityFailed),
            ("--e2e-quality-unverified", .qualityUnverified),
            ("--e2e-export-timed-out", .exportTimedOut)
        ]
        let compressionRefusal = compressionRefusals.first { args.contains($0.0) }?.1
        let service = VideoCompressionService(exporter: E2EVideoExporter(fail: args.contains("--e2e-export-fail"), insufficientSavings: args.contains("--e2e-insufficient-savings"), refusal: compressionRefusal), library: E2EVideoLibrary(defaults: defaults), operations: compressionOperations, quota: E2ECompressionQuota(defaults: defaults))
        let deletionJournal = FileDeletionJournalStore(url: root.appendingPathComponent("deletion-journal.json"))
        if args.contains("--e2e-reset"), args.contains("--e2e-unverified-cleanup") {
            var entry = DeletionJournalEntry(requested: ["unverified-missing-fixture"], exempt: [], bytesByID: [:], consumesFreeAllowance: true)
            entry.phase = .executing
            do { try deletionJournal.save(entry) } catch { preconditionFailure("Could not seed isolated cleanup fixture") }
        }
        let model = AppModel(deletionJournalStore: deletionJournal, photoLibrary: library, store: StoreService(defaults: defaults, durableQuota: false, liveEntitlements: false), reviewCheckpointStore: FileReviewCheckpointStore(url: root.appendingPathComponent("review.json")), protectedItemStore: FileProtectedItemStore(url: root.appendingPathComponent("protected.json")), rulesStore: FileProtectionRulesStore(url: root.appendingPathComponent("rules.json")), activityStore: FileActivityStore(url: root.appendingPathComponent("activity.json")), albumSnapshotProvider: { .init(fullAccess: true, membersByAlbumID: ["family": ["screen"]], titlesByAlbumID: ["family": "Family"]) }, compressionService: service, archiveAllowance: ArchiveAllowance(ledger: InMemoryArchiveQuotaLedger(), history: ArchiveHistoryStore(archivesDirectory: root.appendingPathComponent("Archives"), supportDirectory: root.appendingPathComponent("ArchiveHistory"))))
        model.finishedOnboarding = !args.contains("--e2e-welcome")
        if library.deepScanFixtureEnabled { model.refreshPhotoLibrary() }
        else if model.finishedOnboarding { model.startScan() }
        return model
    }
    static func originalCleanupObservation(_ model: AppModel) -> String? {
        guard ProcessInfo.processInfo.arguments.contains("--clearkeep-e2e"),
              ProcessInfo.processInfo.arguments.contains("--e2e-original-cleanup-kept-source"),
              let library = model.photoLibrary as? DebugFixtureLibrary else { return nil }
        return "Pending: \(model.selectedIdentifiers.count) · Delete calls: \(library.persistence?.integer(forKey: "deleteCallCount") ?? 0)"
    }
    static func candidateDeletionObservation(_ model: AppModel) -> String? {
        guard ProcessInfo.processInfo.arguments.contains("--clearkeep-e2e"),
              ProcessInfo.processInfo.arguments.contains("--e2e-candidate-workspace"),
              let library = model.photoLibrary as? DebugFixtureLibrary else { return nil }
        return "Delete calls: \(library.persistence?.integer(forKey: "deleteCallCount") ?? 0)"
    }
    static func deletionObservation(_ model: AppModel) -> String? {
        guard ProcessInfo.processInfo.arguments.contains("--clearkeep-e2e"), ProcessInfo.processInfo.arguments.contains("--e2e-unverified-cleanup"), let library = model.photoLibrary as? DebugFixtureLibrary, let defaults = library.persistence else { return nil }
        let items = (try? DefaultsQuotaLedger(defaults).read().items).map(String.init) ?? "unavailable"
        return "Used items: \(items) · Delete calls: \(defaults.integer(forKey: "deleteCallCount")) · Pending: \(model.deletionRecoveryPending ? "yes" : "no")"
    }
}

@MainActor private final class E2ECompressionQuota: CompressionQuotaLedger {
    let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }
    func read() throws -> CompressionQuotaSnapshot {
        var ids = Set((defaults.stringArray(forKey: "compressionIDs") ?? []).compactMap(UUID.init(uuidString:)))
        for index in 0..<defaults.integer(forKey: "compressionSeed") { ids.insert(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!) }
        return .init(consumedOperationIDs: ids)
    }
    func commit(operationID: UUID) throws { var value = try read(); value.consumedOperationIDs.insert(operationID); defaults.set(value.consumedOperationIDs.map(\.uuidString), forKey: "compressionIDs") }
}

@MainActor private final class E2EVideoExporter: VideoCompressionExporting {
    let fail: Bool
    let insufficientSavings: Bool
    let refusal: CompressionFailure?
    init(fail: Bool, insufficientSavings: Bool, refusal: CompressionFailure? = nil) { self.fail = fail; self.insufficientSavings = insufficientSavings; self.refusal = refusal }
    func inspect(sourceID: String) async throws -> CompressionSource { .init(duration: 1, bytes: insufficientSavings ? 30_000_000 : 3_000_000, bytesAreMeasured: true, hasAudio: false, displayWidth: 160, displayHeight: 90) }
    func availableTemporaryBytes() throws -> Int64 { 1_000_000_000 }
    func export(sourceID: String, profile: CompressionProfile, sampleDuration: Double?, operationID: UUID, progress: @escaping @Sendable (Double) -> Void) async throws -> CompressionExportedFile {
        if let refusal { throw refusal }
        if fail { throw CompressionFailure.exportFailed }
        let url = try await DebugLayoutVideo.url(); progress(1)
        return .init(url: url, bytes: insufficientSavings ? 29_970_000 : Int64((try Data(contentsOf: url)).count))
    }
    func validate(file: CompressionExportedFile, source: CompressionSource, expectedDuration: Double) async throws -> CompressionValidatedOutput { .init(bytes: file.bytes, duration: expectedDuration, hasAudio: false, displayWidth: 160, displayHeight: 90) }
    func cleanup(operationID: UUID) throws {}
}

@MainActor private final class E2EVideoLibrary: CompressionPhotoLibraryWriting {
    let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }
    func save(file: URL, recordPlaceholder: @escaping @Sendable (String) throws -> Void) async throws -> String {
        let id = UUID().uuidString; try recordPlaceholder(id)
        var ids = defaults.stringArray(forKey: "savedVideoIDs") ?? []; ids.append(id); defaults.set(ids, forKey: "savedVideoIDs"); return id
    }
    func verify(outputID: String, expected: CompressionValidatedOutput) async throws -> Bool { defaults.stringArray(forKey: "savedVideoIDs")?.contains(outputID) == true }
    func exists(sourceID: String) -> Bool { sourceID == "video" || sourceID == "recording" || defaults.stringArray(forKey: "savedVideoIDs")?.contains(sourceID) == true }
}
#endif
