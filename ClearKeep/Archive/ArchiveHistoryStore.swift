import Foundation
import Security
import Combine

@MainActor final class ArchiveHistoryStore {
    let archivesDirectory: URL
    let supportDirectory: URL
    init(archivesDirectory: URL? = nil, supportDirectory: URL? = nil) {
        self.archivesDirectory = archivesDirectory?.standardizedFileURL ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath().appendingPathComponent("Archives", isDirectory: true)
        self.supportDirectory = supportDirectory?.standardizedFileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].resolvingSymlinksInPath().appendingPathComponent("ArchiveHistory", isDirectory: true)
    }
    func recoverAbandonedJobs() throws {
        try ArchiveFileSafety.directory(supportDirectory)
        let jobs = supportDirectory.appendingPathComponent("Jobs", isDirectory: true)
        try ArchiveFileSafety.directory(jobs)
        for child in try FileManager.default.contentsOfDirectory(at: jobs, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            guard UUID(uuidString: child.lastPathComponent) != nil else { continue }
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let marker = child.appendingPathComponent("owned-v1")
            guard (try? ArchiveFileSafety.regularFile(marker, inside: child)) != nil,
                  (try? String(contentsOf: marker, encoding: .utf8)) == "StillmintArchiveJob-v1" else { continue }
            try FileManager.default.removeItem(at: child)
        }
    }
    private var receipt: URL { supportDirectory.appendingPathComponent("publication-receipt-v1.json") }
    func preparePublication(_ result: ArchiveResult) throws {
        try ArchiveFileSafety.directory(supportDirectory)
        try ArchiveFileSafety.encoder().encode(result).write(to: receipt, options: .atomic)
    }
    func finishPublication() throws {
        if FileManager.default.fileExists(atPath: receipt.path) { try FileManager.default.removeItem(at: receipt) }
    }
    func recoverPublication() throws {
        guard FileManager.default.fileExists(atPath: receipt.path) else { return }
        try ArchiveFileSafety.regularFile(receipt, inside: supportDirectory)
        let result = try ArchiveFileSafety.decoder().decode(ArchiveResult.self, from: Data(contentsOf: receipt))
        let destination = archivesDirectory.appendingPathComponent(try ArchiveFileSafety.safeFilename(result.fileName))
        if FileManager.default.fileExists(atPath: destination.path) {
            let url = try availableURL(for: result)
            guard try ArchiveFileSafety.fileDigest(url) == result.archiveSHA256 else { throw ArchiveFailure.verificationFailed }
            if !(try list()).contains(where: { $0.id == result.id }) { try append(result) }
        }
        try finishPublication()
    }
    private var index: URL { supportDirectory.appendingPathComponent("verified-v1.json") }
    func list() throws -> [ArchiveResult] {
        try ArchiveFileSafety.directory(supportDirectory)
        guard FileManager.default.fileExists(atPath: index.path) else { return [] }
        try ArchiveFileSafety.regularFile(index, inside: supportDirectory)
        return try ArchiveFileSafety.decoder().decode([ArchiveResult].self, from: Data(contentsOf: index))
    }
    func append(_ result: ArchiveResult) throws {
        var results = try list(); results.insert(result, at: 0)
        try ArchiveFileSafety.encoder().encode(results).write(to: index, options: .atomic)
    }
    func availableURL(for result: ArchiveResult) throws -> URL {
        guard try ArchiveFileSafety.safeFilename(result.fileName) == result.fileName, result.fileName.hasSuffix(".zip") else { throw ArchiveFailure.invalidPath }
        try ArchiveFileSafety.directory(archivesDirectory)
        let url = archivesDirectory.appendingPathComponent(result.fileName)
        try ArchiveFileSafety.regularFile(url, inside: archivesDirectory)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == result.actualBytes else { throw ArchiveFailure.verificationFailed }
        return url
    }
}

// A successful ZIP consumes one operation, independent of its contents or Files copies.
// This Keychain ledger survives history clearing, file moves and app upgrades.
struct ArchiveQuotaSnapshot: Codable, Equatable {
    var operationIDs: Set<UUID> = []
    var consumedCount: Int { operationIDs.count }
}
@MainActor protocol ArchiveQuotaLedger: AnyObject {
    func read() throws -> ArchiveQuotaSnapshot
    func commit(_ id: UUID) throws
}
@MainActor final class InMemoryArchiveQuotaLedger: ArchiveQuotaLedger {
    var snapshot = ArchiveQuotaSnapshot()
    func read() throws -> ArchiveQuotaSnapshot { snapshot }
    func commit(_ id: UUID) throws {
        if snapshot.operationIDs.contains(id) { return }
        guard snapshot.consumedCount < 5 else { throw ArchiveFailure.purchaseRequired }
        snapshot.operationIDs.insert(id)
    }
}
@MainActor final class KeychainArchiveQuotaLedger: ArchiveQuotaLedger {
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.clearkeep.archive-quota", kSecAttrAccount as String: "successful-free-operations-v1"] }
    func read() throws -> ArchiveQuotaSnapshot {
        var request = query; request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return .init() }
        guard status == errSecSuccess, let data = result as? Data,
              let value = try? JSONDecoder().decode(ArchiveQuotaSnapshot.self, from: data), value.consumedCount <= 5 else { throw ArchiveFailure.quotaUnavailable }
        return value
    }
    func commit(_ id: UUID) throws {
        var value = try read()
        if value.operationIDs.contains(id) { return }
        guard value.consumedCount < 5 else { throw ArchiveFailure.purchaseRequired }
        value.operationIDs.insert(id)
        let data = try JSONEncoder().encode(value)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query; item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ArchiveFailure.quotaUnavailable }
    }
}

@MainActor final class ArchiveAllowance: ObservableObject {
    let ledger: any ArchiveQuotaLedger
    let history: ArchiveHistoryStore
    @Published private(set) var remaining: Int?
    init(ledger: any ArchiveQuotaLedger = KeychainArchiveQuotaLedger(), history: ArchiveHistoryStore = .init()) {
        self.ledger = ledger; self.history = history
    }
    /// The published history is also the durable commit receipt. Legacy records
    /// have no flag; only new successful free ZIPs are settled, even if moved later.
    func reconcile() throws {
        try history.recoverPublication()
        for result in try history.list() where result.consumesFreeAllowance == true { try ledger.commit(result.id) }
    }
    func refresh() {
        do { try reconcile(); remaining = max(0, 5 - (try ledger.read()).consumedCount) }
        catch { remaining = nil }
    }
    func requireAvailable() throws {
        do { try reconcile(); guard try ledger.read().consumedCount < 5 else { throw ArchiveFailure.purchaseRequired } }
        catch let failure as ArchiveFailure { throw failure }
        catch { throw ArchiveFailure.quotaUnavailable }
    }
    func settle(_ result: ArchiveResult) {
        // A failed commit leaves the visible, fully verified ZIP and receipt intact.
        // The next gate must reconcile it before allowing a new operation.
        refresh()
    }
}
