import SwiftUI
import CryptoKit
import Combine

@MainActor final class DateArchiveModel: ObservableObject {
    @Published var startDate: Date { didSet {
        let adjusted = calendar.startOfDay(for: endDate) < calendar.startOfDay(for: startDate)
        if adjusted { endDate = startDate }
        datesChanged()
        if adjusted { message = L10n.text("End date moved to match the start date.") }
    } }
    @Published var endDate: Date { didSet {
        if calendar.startOfDay(for: endDate) < calendar.startOfDay(for: startDate) { endDate = startDate }
        datesChanged()
    } }
    @Published private(set) var session: ArchiveSelectionSession?
    @Published private(set) var isQuerying = false
    @Published private(set) var isBusy = false
    @Published private(set) var isDirty = false
    @Published private(set) var progress: ArchiveProgress?
    @Published var message: String?
    @Published var result: ArchiveResult?
    @Published private(set) var unavailableItemOrdinal: Int?
    @Published private(set) var history: [ArchiveResult] = []
    let allowance: ArchiveAllowance
    let isUnlimited: () -> Bool
    let source: any ArchiveSource
    let historyStore: ArchiveHistoryStore
    private let coordinator: ArchiveCoordinator
    private let calendar: Calendar
    private var allowanceObservation: AnyCancellable?
    private var generation = UUID()
    private var queryTask: Task<Void, Never>?
    private var jobTask: Task<Void, Never>?

    init(source: any ArchiveSource, history: ArchiveHistoryStore = .init(), calendar: Calendar = .current, allowance: ArchiveAllowance? = nil, isUnlimited: @escaping () -> Bool = { false }) {
        self.source = source; historyStore = allowance?.history ?? history; self.calendar = calendar
        self.allowance = allowance ?? ArchiveAllowance(ledger: InMemoryArchiveQuotaLedger(), history: history); self.isUnlimited = isUnlimited
        let today = Date(); endDate = today
        startDate = calendar.date(from: calendar.dateComponents([.year, .month], from: today)) ?? today
        coordinator = ArchiveCoordinator(source: source, history: historyStore)
        self.allowance.refresh()
        allowanceObservation = self.allowance.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        refreshHistory()
    }
    var isSyntheticFixture: Bool {
        #if DEBUG
        source is DateArchiveFixtureSource
        #else
        false
        #endif
    }
    var selectedCount: Int { session?.selectedIDs.count ?? 0 }
    var totalCount: Int { session?.listing.candidates.count ?? 0 }
    var canGenerate: Bool { (isUnlimited() || allowance.remaining.map { $0 > 0 } == true) && session != nil && !isDirty && !isBusy && !isQuerying && selectedCount > 0 }
    var validDates: Bool { (try? ArchiveDateQuery(start: startDate, end: endDate, calendar: calendar)) != nil }
    var selectionText: String { String(format: L10n.text("%lld of %lld selected"), Int64(selectedCount), Int64(totalCount)) }
    var estimatedText: String { String(format: L10n.text("Estimated: %@"), ByteCountFormatter.string(fromByteCount: session?.estimatedBytes ?? 0, countStyle: .file)) }
    private func datesChanged() {
        guard !isBusy else { return }
        generation = UUID(); queryTask?.cancel(); isQuerying = false
        isDirty = session != nil; message = nil
    }
    func query() {
        guard !isBusy else { return }
        guard let query = try? ArchiveDateQuery(start: startDate, end: endDate, calendar: calendar) else { message = L10n.text("Choose an end date on or after the start date."); return }
        queryTask?.cancel(); let token = UUID(); generation = token
        isQuerying = true; message = nil
        queryTask = Task { [weak self] in
            guard let self else { return }
            do {
                let listing = try await source.list(query)
                guard generation == token, !Task.isCancelled else { return }
                let previous = session
                let changed = previous != nil && previous?.listing.query != query
                var refreshed = ArchiveSelectionSession(listing: listing)
                if let previous, previous.listing.query == listing.query, previous.listing.libraryRevision == listing.libraryRevision {
                    refreshed.selectedIDs = previous.selectedIDs.intersection(Set(listing.candidates.map(\.id)))
                }
                session = refreshed; isDirty = false; unavailableItemOrdinal = nil
                if changed { message = L10n.text("Date range updated. All items in this range are selected again.") }
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                isDirty = session != nil
                message = Self.errorText(error)
            }
            if generation == token { isQuerying = false }
        }
    }
    func toggle(_ id: String) {
        guard !isBusy, !isDirty, session?.listing.candidates.contains(where: { $0.id == id }) == true else { return }
        if session?.selectedIDs.contains(id) == true { session?.selectedIDs.remove(id) }
        else { session?.selectedIDs.insert(id) }
    }
    func selectAll(_ selected: Bool) {
        guard !isBusy, !isDirty, let listing = session?.listing else { return }
        session?.selectedIDs = selected ? Set(listing.candidates.map(\.id)) : []
    }
    func generate() {
        guard canGenerate, let frozen = session else { return }
        isBusy = true; message = nil; result = nil; unavailableItemOrdinal = nil
        progress = .init(stage: .preparing, completedResources: 0, totalResources: 0, completedBytes: 0)
        jobTask = Task { [weak self] in
            guard let self else { return }
            defer {
                isBusy = false; progress = nil
            }
            do {
                result = try await coordinator.generate(frozen, allowance: allowance, consumesFreeAllowance: !isUnlimited()) { [weak self] in self?.progress = $0 }
                refreshHistory()
                if allowance.remaining == nil { message = L10n.text("Your ZIP was saved. Its free allowance record could not be verified. Open this page again to retry before creating another ZIP.") }
            } catch {
                if case .resourceUnavailable(let ordinal) = error as? ArchiveFailure { unavailableItemOrdinal = ordinal }
                if let failure = error as? ArchiveFailure, [.sourceChanged, .permissionChanged, .noAccess].contains(failure) { isDirty = true }
                message = Self.errorText(error)
            }
        }
    }
    func isAffected(_ item: ArchiveCandidate) -> Bool {
        guard let index = session?.listing.candidates.firstIndex(where: { $0.id == item.id }) else { return false }
        return unavailableItemOrdinal == index + 1
    }
    func cancel() { coordinator.cancel(backgroundExpired: false); jobTask?.cancel() }
    func refreshHistory() {
        do { history = try historyStore.list() }
        catch { message = L10n.text("Archive history could not be read. Completed ZIP files remain in Files.") }
    }
    func fileURL(_ result: ArchiveResult) -> URL? {
        do { return try historyStore.availableURL(for: result) }
        catch { message = L10n.text("This ZIP is no longer available here. It may have been moved or deleted in Files. Generate it again if needed."); return nil }
    }
    static func errorText(_ error: Error) -> String {
        if error is CancellationError { return L10n.text("Cancelled. Your original photos and videos are unchanged.") }
        switch error as? ArchiveFailure {
        case .purchaseRequired: return L10n.text("Your 5 free ZIP archives have been used. Lifetime unlocks unlimited archives.")
        case .quotaUnavailable: return L10n.text("Free archive allowance could not be verified. No new ZIP was started. Reopen this page to retry.")
        case .invalidRange: return L10n.text("Choose an end date on or after the start date.")
        case .noSelection: return L10n.text("Select at least one item to create a ZIP.")
        case .noAccess, .permissionChanged: return L10n.text("Photo access changed or is unavailable. Manage access, then query this range again.")
        case .sourceChanged: return L10n.text("The photo library changed. Query this range again before creating a ZIP.")
        case .resourceUnavailable(let item): return String(format: L10n.text("Item %lld: the complete original is unavailable on this iPhone. No ZIP was created. Unselect this item, or download its original in Photos and retry."), Int64(item))
        case .insufficientSpace: return L10n.text("Not enough storage. No ZIP was created. Your originals are unchanged. Free some space and retry.")
        case .cancelled: return L10n.text("Cancelled. Your original photos and videos are unchanged.")
        case .backgroundExpired: return L10n.text("Background time expired. No ZIP was created. Keep Stillmint open and retry.")
        case .invalidPath, .writeFailure, .verificationFailed, .none: return L10n.text("The archive could not be completed and verified. Your originals are unchanged. Check storage and retry.")
        }
    }
}

/// Deliberate synthetic UI-test boundary. Never fetches or writes Photos.
#if DEBUG
@MainActor final class DateArchiveFixtureSource: ArchiveSource {
    let date: Date
    init() { date = Calendar.current.startOfDay(for: Date()) }
    func list(_ query: ArchiveDateQuery) async throws -> ArchiveListing {
        let candidates = (1...3).map { ArchiveCandidate(id: "archive-fixture-\($0)", createdAt: date, kind: $0 == 2 ? .video : ($0 == 3 ? .livePhoto : .photo), estimatedBytes: 128) }.filter { query.contains($0.createdAt) }
        return .init(query: query, candidates: candidates, undatedCount: 1, accessScope: .limited, libraryRevision: "synthetic-archive-v1")
    }
    func plan(_ session: ArchiveSelectionSession) async throws -> ArchivePlan {
        let resources = session.selectedCandidates.flatMap { item in
            let ordinal = (session.listing.candidates.firstIndex(where: { $0.id == item.id }) ?? 0) + 1
            return (item.kind == .livePhoto ? ["HEIC", "MOV"] : [item.kind == .video ? "MOV" : "HEIC"]).enumerated().map { index, ext in
                ArchiveResourcePlan(assetID: item.id, ordinal: ordinal, resourceIndex: index, role: ext == "MOV" ? 9 : 1, originalFilename: "Synthetic.\(ext)", uti: ext == "MOV" ? "com.apple.quicktime-movie" : "public.heic", entryPath: "item-\(ordinal)/\(index + 1)-Synthetic.\(ext)")
            }
        }
        return .init(session: session, resources: resources, fingerprints: [:])
    }
    func stage(_ resource: ArchiveResourcePlan, to url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> ArchiveStagedResource {
        try Task.checkCancellation()
        if ProcessInfo.processInfo.arguments.contains("--e2e-date-archive-missing"), resource.ordinal == 2 { throw ArchiveFailure.resourceUnavailable(2) }
        let data = Data("Synthetic archive test bytes: \(resource.assetID):\(resource.resourceIndex)".utf8)
        try data.write(to: url); progress(Int64(data.count))
        return .init(bytes: Int64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
    func validate(_ plan: ArchivePlan) async throws { try Task.checkCancellation() }
    func thumbnail(id: String, size: CGSize) async -> UIImage? { UIImage(systemName: id.hasSuffix("2") ? "video.fill" : "photo.fill") }
    func requestAccess() async {}
    func manageAccess() {}
}
#endif
