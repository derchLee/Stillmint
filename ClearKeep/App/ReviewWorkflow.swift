import Foundation

enum ReviewDecision: String, Codable, Equatable { case undecided, keepForNow, delete, skip }

struct ReviewCandidateSnapshot: Codable, Equatable, Hashable {
    let id: String
    let groupID: String?
    let estimatedBytes: Int64
    var identity: String? = nil
    var groupIdentity: String? = nil
}

struct ReviewSession: Codable, Equatable {
    let category: MediaCategory
    var candidates: [ReviewCandidateSnapshot]
    var batchSize = 20
    var cursor = 0
    var decisions: [String: ReviewDecision] = [:]
    var unlockedIDs = Set<String>()
    var keeperOverrides: [String: String]? = nil
    var bulkRetainedKeepers: [String: String]? = nil
    var resolvedRecentCutoff: Date? = nil
    var protectionFingerprint: String? = nil

    mutating func applyDeletion(deleted: Set<String>, unchanged: Set<String>) {
        candidates.removeAll { deleted.contains($0.id) }
        for id in deleted { decisions.removeValue(forKey: id); unlockedIDs.remove(id) }
        for id in unchanged { decisions[id] = .delete }
        cursor = 0
    }
}

struct ReviewBatch: Equatable {
    let candidateIDs: [String]
    let number: Int
    let totalBatches: Int
    let completedCount: Int
}

struct DeletionPlan: Equatable { let identifiers: Set<String> }

enum ReviewBatcher {
    static func currentBatch(for session: ReviewSession, excludedIDs: Set<String> = []) -> ReviewBatch {
        let unresolved = session.candidates.filter { candidate in
            !excludedIDs.contains(candidate.id) && (session.decisions[candidate.id] ?? .undecided) != .keepForNow
        }
        let batches = buildBatches(unresolved, target: session.batchSize)
        let index = min(session.cursor, max(0, batches.count - 1))
        return ReviewBatch(candidateIDs: batches.isEmpty ? [] : batches[index].map(\.id), number: batches.isEmpty ? 0 : index + 1, totalBatches: batches.count, completedCount: session.candidates.count - unresolved.count)
    }

    static func deletionPlan(for session: ReviewSession, excludedIDs: Set<String> = []) -> DeletionPlan {
        let visible = Set(currentBatch(for: session, excludedIDs: excludedIDs).candidateIDs)
        return DeletionPlan(identifiers: Set(session.decisions.compactMap { id, decision in decision == .delete && visible.contains(id) && !excludedIDs.contains(id) ? id : nil }))
    }

    private static func buildBatches(_ candidates: [ReviewCandidateSnapshot], target: Int) -> [[ReviewCandidateSnapshot]] {
        guard target > 0 else { return [] }
        var units: [[ReviewCandidateSnapshot]] = []
        var seenGroups = Set<String>()
        let grouped = Dictionary(grouping: candidates.compactMap { item in item.groupID.map { ($0, item) } }, by: { $0.0 })
        for item in candidates {
            guard let group = item.groupID else { units.append([item]); continue }
            guard seenGroups.insert(group).inserted else { continue }
            units.append(grouped[group, default: []].map { $0.1 })
        }
        var batches: [[ReviewCandidateSnapshot]] = [], current: [ReviewCandidateSnapshot] = []
        for unit in units {
            if !current.isEmpty && current.count + unit.count > target { batches.append(current); current = [] }
            current.append(contentsOf: unit)
            if current.count >= target { batches.append(current); current = [] }
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }
}

enum DeletionScope: Equatable { case allPending, subset(Set<String>) }

struct PreparedDeletion: Equatable {
    let scope: DeletionScope
    let identifiers: Set<String>
    let estimatedBytes: Int64
    let bytesByID: [String: Int64]
    let groupKeepers: [String: String]
    let groupMembers: [String: Set<String>]
    let validation: LibraryValidationSnapshot
    let workspaceRevision: Int
    let protectionFingerprint: String
}

/// Category routes share asset decisions; a route never owns a second deletion intent.
struct ReviewWorkspace: Codable, Equatable {
    var sessions: [ReviewSession] = []
    var activeCategory: MediaCategory?
    var revision = 0

    var active: ReviewSession? { sessions.first { $0.category == activeCategory } }
    var pending: Set<String> {
        Set(sessions.flatMap { session in session.candidates.compactMap { session.decisions[$0.id] == .delete ? $0.id : nil } })
    }
    var isComplete: Bool { sessions.allSatisfy { session in session.candidates.allSatisfy { [.keepForNow, .skip].contains(session.decisions[$0.id] ?? .undecided) } } }

    @discardableResult mutating func activate(_ session: ReviewSession) -> Bool {
        let pendingBefore = pending
        let stale = Set(session.candidates.filter { incoming in
            pendingBefore.contains(incoming.id) && sessions.flatMap(\.candidates).contains { previous in
                previous.id == incoming.id && (previous.identity == nil || incoming.identity == nil || previous.identity != incoming.identity || previous.groupID != incoming.groupID || previous.groupIdentity != incoming.groupIdentity)
            }
        }.map(\.id))
        if !stale.isEmpty {
            for index in sessions.indices {
                for id in stale where sessions[index].decisions[id] == .delete { sessions[index].decisions[id] = .undecided }
            }
            revision += 1
        }
        if let index = sessions.firstIndex(where: { $0.category == session.category }) {
            var refreshed = sessions[index]
            refreshed.candidates = session.candidates
            let current = Set(session.candidates.map(\.id))
            refreshed.decisions = refreshed.decisions.filter { current.contains($0.key) }
            if refreshed != sessions[index] { sessions[index] = refreshed; revision += 1 }
        } else {
            var inherited = session
            for other in sessions {
                for item in inherited.candidates {
                    if let decision = other.decisions[item.id] { inherited.decisions[item.id] = decision }
                }
                inherited.keeperOverrides = (inherited.keeperOverrides ?? [:]).merging(other.keeperOverrides ?? [:]) { current, _ in current }
                inherited.bulkRetainedKeepers = (inherited.bulkRetainedKeepers ?? [:]).merging(other.bulkRetainedKeepers ?? [:]) { current, _ in current }
            }
            sessions.append(inherited); revision += 1
        }
        activeCategory = session.category
        return !stale.isEmpty
    }

    mutating func record(_ session: ReviewSession) {
        let previous = sessions.first { $0.category == session.category }
        guard previous != session else { activeCategory = session.category; return }
        let changed = Set((previous?.decisions.keys.map { $0 } ?? []) + Array(session.decisions.keys)).filter { previous?.decisions[$0] != session.decisions[$0] }
        sessions.removeAll { $0.category == session.category }; sessions.append(session)
        for index in sessions.indices {
            let membership = Set(sessions[index].candidates.map(\.id))
            for id in changed where membership.contains(id) {
                sessions[index].decisions[id] = session.decisions[id] ?? .undecided
                if let source = session.candidates.first(where: { $0.id == id }), let target = sessions[index].candidates.firstIndex(where: { $0.id == id }) {
                    sessions[index].candidates[target].identity = source.identity
                    sessions[index].candidates[target].groupIdentity = source.groupIdentity
                }
            }
            for (group, keeper) in session.keeperOverrides ?? [:] where previous?.keeperOverrides?[group] != keeper {
                sessions[index].keeperOverrides = (sessions[index].keeperOverrides ?? [:]).merging([group: keeper]) { _, latest in latest }
                if sessions[index].bulkRetainedKeepers?[group] != nil { sessions[index].bulkRetainedKeepers?[group] = keeper }
                if membership.contains(keeper) { sessions[index].decisions[keeper] = .keepForNow }
            }
            for (group, keeper) in session.bulkRetainedKeepers ?? [:] where previous?.bulkRetainedKeepers?[group] != keeper {
                sessions[index].bulkRetainedKeepers = (sessions[index].bulkRetainedKeepers ?? [:]).merging([group: keeper]) { _, latest in latest }
                if membership.contains(keeper), sessions[index].decisions[keeper] == .delete { sessions[index].decisions[keeper] = .undecided }
            }
            sessions[index].decisions = sessions[index].decisions.filter { membership.contains($0.key) }
        }
        activeCategory = session.category; revision += 1
    }

    /// Legacy or damaged overlapping drafts never resurrect a conflicting delete.
    @discardableResult mutating func normalize() -> Bool {
        var decisions: [String: ReviewDecision] = [:], conflict = false
        func rank(_ value: ReviewDecision) -> Int { switch value { case .delete: 0; case .undecided: 1; case .keepForNow: 2; case .skip: 3 } }
        for session in sessions {
            let ids = Set(session.candidates.map(\.id))
            for (id, decision) in session.decisions where ids.contains(id) {
                if let old = decisions[id], old != decision { conflict = true; decisions[id] = rank(old) >= rank(decision) ? old : decision }
                else { decisions[id] = decision }
            }
        }
        for index in sessions.indices {
            for item in sessions[index].candidates { sessions[index].decisions[item.id] = decisions[item.id] }
        }
        let keeperPairs = sessions.flatMap { Array(($0.keeperOverrides ?? [:]).map { ($0.key, $0.value) }) + Array(($0.bulkRetainedKeepers ?? [:]).map { ($0.key, $0.value) }) }
        let conflictingGroups = Set(Dictionary(grouping: keeperPairs, by: { $0.0 }).filter { Set($0.value.map { $0.1 }).count > 1 }.keys)
        if !conflictingGroups.isEmpty {
            conflict = true
            for index in sessions.indices {
                for candidate in sessions[index].candidates where candidate.groupID.map(conflictingGroups.contains) == true { sessions[index].decisions[candidate.id] = .keepForNow }
                for group in conflictingGroups { sessions[index].keeperOverrides?.removeValue(forKey: group); sessions[index].bulkRetainedKeepers?.removeValue(forKey: group) }
            }
        }
        if conflict { revision += 1 }
        return conflict
    }

    mutating func applyDeletion(deleted: Set<String>, unchanged: Set<String>) {
        guard !deleted.isDisjoint(with: Set(sessions.flatMap { $0.candidates.map(\.id) })) else { return }
        for index in sessions.indices {
            let ids = Set(sessions[index].candidates.map(\.id))
            sessions[index].applyDeletion(deleted: deleted, unchanged: unchanged.intersection(ids))
        }
        revision += 1
    }
}

struct ReviewCheckpoint: Codable, Equatable {
    let schemaVersion: Int
    let scopeFingerprint: String
    var session: ReviewSession
    var updatedAt: Date
    var workspace: ReviewWorkspace?
    var resolvedWorkspace: ReviewWorkspace { workspace ?? ReviewWorkspace(sessions: [session], activeCategory: session.category) }
    init(scopeFingerprint: String, session: ReviewSession, updatedAt: Date = .now, workspace: ReviewWorkspace? = nil) { schemaVersion = workspace == nil ? 1 : 2; self.scopeFingerprint = scopeFingerprint; self.session = session; self.updatedAt = updatedAt; self.workspace = workspace }
}

enum ReviewCheckpointError: Error { case corrupt, unsupportedVersion }
protocol ReviewCheckpointStoring: AnyObject {
    var resumeOffer: ReviewCheckpoint? { get }
    func load() throws -> ReviewCheckpoint?
    func save(_ checkpoint: ReviewCheckpoint) throws
    func clear() throws
}

final class FileReviewCheckpointStore: ReviewCheckpointStoring {
    private let url: URL
    private(set) var resumeOffer: ReviewCheckpoint?
    init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("clearkeep-review-v1.json")
        resumeOffer = try? load()
    }
    func load() throws -> ReviewCheckpoint? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let decoded = try JSONDecoder().decode(ReviewCheckpoint.self, from: Data(contentsOf: url))
            guard decoded.schemaVersion == 1 || decoded.schemaVersion == 2 && decoded.workspace != nil else { throw ReviewCheckpointError.unsupportedVersion }
            resumeOffer = decoded; return decoded
        } catch let error as ReviewCheckpointError { resumeOffer = nil; throw error }
        catch { resumeOffer = nil; throw ReviewCheckpointError.corrupt }
    }
    func save(_ checkpoint: ReviewCheckpoint) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(checkpoint).write(to: url, options: [.atomic, .completeFileProtection])
        resumeOffer = checkpoint
    }
    func clear() throws { if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }; resumeOffer = nil }
}

final class InMemoryReviewCheckpointStore: ReviewCheckpointStoring {
    private var data: Data?
    private(set) var resumeOffer: ReviewCheckpoint?
    init(rawData: Data? = nil) { data = rawData }
    func load() throws -> ReviewCheckpoint? {
        guard let data else { return nil }
        guard let value = try? JSONDecoder().decode(ReviewCheckpoint.self, from: data) else { resumeOffer = nil; throw ReviewCheckpointError.corrupt }
        guard value.schemaVersion == 1 || value.schemaVersion == 2 && value.workspace != nil else { resumeOffer = nil; throw ReviewCheckpointError.unsupportedVersion }
        resumeOffer = value; return value
    }
    func save(_ checkpoint: ReviewCheckpoint) throws { data = try JSONEncoder().encode(checkpoint); resumeOffer = checkpoint }
    func clear() throws { data = nil; resumeOffer = nil }
}

enum ProtectionReason: String, Codable, Hashable { case systemFavorite, edited, userSkipped }
struct ProtectedItemRecord: Codable, Equatable, Identifiable {
    let id: String
    var reasons: Set<ProtectionReason>
    let createdAt: Date
    var lastSeenAt: Date
}
protocol ProtectedItemStoring: AnyObject {
    func records() throws -> [ProtectedItemRecord]
    func upsert(_ record: ProtectedItemRecord) throws
    func removeUserSkipped(id: String) throws
    func reconcile(existingIDs: Set<String>) throws
}
enum ProtectionPolicy {
    static func isProtected(systemReasons: Set<ProtectionReason>, persistentReasons: Set<ProtectionReason>) -> Bool { !systemReasons.union(persistentReasons).isEmpty }
}

private struct ProtectedItemsEnvelope: Codable {
    let schemaVersion: Int
    var records: [ProtectedItemRecord]
}

enum ProtectedItemStoreError: Error { case corrupt, unsupportedVersion }

final class FileProtectedItemStore: ProtectedItemStoring {
    private let url: URL
    init(url: URL? = nil) { self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("clearkeep-protected-v1.json") }
    func records() throws -> [ProtectedItemRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let envelope = try JSONDecoder().decode(ProtectedItemsEnvelope.self, from: Data(contentsOf: url))
            guard envelope.schemaVersion == 1 else { throw ProtectedItemStoreError.unsupportedVersion }
            return envelope.records
        } catch let error as ProtectedItemStoreError { throw error }
        catch { throw ProtectedItemStoreError.corrupt }
    }
    func upsert(_ record: ProtectedItemRecord) throws { var values = try records(); values.removeAll { $0.id == record.id }; values.append(record); try persist(values) }
    func removeUserSkipped(id: String) throws { var values = try records(); if let index = values.firstIndex(where: { $0.id == id }) { values[index].reasons.remove(.userSkipped); if values[index].reasons.isEmpty { values.remove(at: index) } }; try persist(values) }
    func reconcile(existingIDs: Set<String>) throws { try persist(try records().filter { existingIDs.contains($0.id) }) }
    private func persist(_ values: [ProtectedItemRecord]) throws { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true); try JSONEncoder().encode(ProtectedItemsEnvelope(schemaVersion: 1, records: values)).write(to: url, options: [.atomic, .completeFileProtection]) }
}

final class InMemoryProtectedItemStore: ProtectedItemStoring {
    var values: [ProtectedItemRecord] = []
    func records() throws -> [ProtectedItemRecord] { values }
    func upsert(_ record: ProtectedItemRecord) throws { values.removeAll { $0.id == record.id }; values.append(record) }
    func removeUserSkipped(id: String) throws { if let index = values.firstIndex(where: { $0.id == id }) { values[index].reasons.remove(.userSkipped); if values[index].reasons.isEmpty { values.remove(at: index) } } }
    func reconcile(existingIDs: Set<String>) throws { values.removeAll { !existingIDs.contains($0.id) } }
}
