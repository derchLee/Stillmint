import Foundation
import UIKit

struct ArchiveDateQuery: Codable, Equatable, Sendable {
    let startInclusive: Date
    let endExclusive: Date
    let timeZoneID: String
    init(start: Date, end: Date, calendar: Calendar = .current) throws {
        let first = calendar.startOfDay(for: start), last = calendar.startOfDay(for: end)
        guard first <= last, let exclusive = calendar.date(byAdding: .day, value: 1, to: last) else { throw ArchiveFailure.invalidRange }
        startInclusive = first; endExclusive = exclusive; timeZoneID = calendar.timeZone.identifier
    }
    func contains(_ date: Date) -> Bool { date >= startInclusive && date < endExclusive }
}
enum ArchiveMediaKind: String, Codable, Sendable { case photo, video, livePhoto }
enum ArchiveAccessScope: String, Codable, Sendable { case full, limited, denied }
struct ArchiveCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let createdAt: Date
    let kind: ArchiveMediaKind
    let estimatedBytes: Int64
}
struct ArchiveListing: Sendable {
    let query: ArchiveDateQuery
    let candidates: [ArchiveCandidate]
    let undatedCount: Int
    let accessScope: ArchiveAccessScope
    let libraryRevision: String
}
struct ArchiveSelectionSession: Sendable {
    let listing: ArchiveListing
    var selectedIDs: Set<String>
    init(listing: ArchiveListing) { self.listing = listing; selectedIDs = Set(listing.candidates.map(\.id)) }
    var selectedCandidates: [ArchiveCandidate] { listing.candidates.filter { selectedIDs.contains($0.id) } }
    var estimatedBytes: Int64 { selectedCandidates.reduce(0) { $0.addingClamped($1.estimatedBytes) } }
}
struct ArchiveResourcePlan: Sendable {
    let assetID: String
    let ordinal: Int
    let resourceIndex: Int
    let role: Int
    let originalFilename: String
    let uti: String
    let entryPath: String
}
struct ArchivePlan: Sendable {
    let session: ArchiveSelectionSession
    let resources: [ArchiveResourcePlan]
    let fingerprints: [String: String]
}
struct ArchiveStagedResource: Sendable { let bytes: Int64; let sha256: String }
struct ArchiveManifestEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String { entryPath }
    let item: Int
    let role: Int
    let originalFilename: String
    let uti: String
    let entryPath: String
    let bytes: Int64
    let sha256: String
    let createdAt: Date
    let pairingGroup: String
}
struct ArchiveManifest: Codable, Sendable {
    let policyVersion: Int
    let query: ArchiveDateQuery
    let entries: [ArchiveManifestEntry]
}
struct ArchiveResult: Codable, Identifiable, Sendable {
    let id: UUID
    let fileName: String
    let itemCount: Int
    let resourceCount: Int
    let actualBytes: Int64
    let createdAt: Date
    let manifestDigest: String
    let archiveSHA256: String
    let entries: [ArchiveManifestEntry]
    var consumesFreeAllowance: Bool? = nil
}
enum ArchiveStage: String, Sendable { case preparing, reading, writing, verifying }
struct ArchiveProgress: Sendable {
    let stage: ArchiveStage
    let completedResources: Int
    let totalResources: Int
    let completedBytes: Int64
}
enum ArchiveFailure: Error, Equatable, Sendable {
    case purchaseRequired, quotaUnavailable
    case invalidRange, noSelection, noAccess, permissionChanged, sourceChanged, insufficientSpace, cancelled, backgroundExpired, invalidPath, writeFailure, verificationFailed
    case resourceUnavailable(Int)
}
@MainActor protocol ArchiveSource: AnyObject {
    func list(_ query: ArchiveDateQuery) async throws -> ArchiveListing
    func plan(_ session: ArchiveSelectionSession) async throws -> ArchivePlan
    func stage(_ resource: ArchiveResourcePlan, to url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> ArchiveStagedResource
    func validate(_ plan: ArchivePlan) async throws
    func thumbnail(id: String, size: CGSize) async -> UIImage?
    func requestAccess() async
    func manageAccess()
}
extension Int64 {
    func addingClamped(_ other: Int64) -> Int64 { let (sum, overflow) = addingReportingOverflow(other); return overflow ? .max : sum }
}
