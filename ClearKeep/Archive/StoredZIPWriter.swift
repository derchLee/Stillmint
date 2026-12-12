import Foundation
import CryptoKit
import ZIPFoundation

/// One writer per job, used only on its background queue. Cancellation is thread safe.
final class ArchiveCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var expired = false
    func cancel(expired: Bool = false) { lock.lock(); stopped = true; self.expired = expired; lock.unlock() }
    func check() throws {
        lock.lock(); let stopped = stopped, expired = expired; lock.unlock()
        if stopped { throw expired ? ArchiveFailure.backgroundExpired : ArchiveFailure.cancelled }
    }
}
final class StoredZIPWriter: @unchecked Sendable {
    private let archive: Archive
    let url: URL
    private let cancellation: ArchiveCancellation
    init(url: URL, cancellation: ArchiveCancellation) throws {
        self.url = url; self.cancellation = cancellation
        archive = try Archive(url: url, accessMode: .create)
    }
    func addStoredFile(path: String, source: URL, size: Int64) throws {
        try cancellation.check()
        guard ArchiveFileSafety.validEntry(path), size >= 0, archive[path] == nil else { throw ArchiveFailure.invalidPath }
        let handle = try FileHandle(forReadingFrom: source); defer { try? handle.close() }
        try archive.addEntry(with: path, type: .file, uncompressedSize: size, compressionMethod: .none, bufferSize: 256 * 1024) { [cancellation] position, count in
            try cancellation.check()
            try ArchiveFileSafety.checkSpace(at: source.deletingLastPathComponent())
            try handle.seek(toOffset: UInt64(position))
            let data = try handle.read(upToCount: count) ?? Data()
            guard data.count == count else { throw ArchiveFailure.writeFailure }
            return data
        }
    }
    func verifyEntry(path: String, bytes: Int64, sha256: String) throws {
        try cancellation.check()
        guard let entry = archive[path], entry.type == .file, entry.uncompressedSize == UInt64(bytes), entry.compressedSize == UInt64(bytes), !entry.isCompressed else { throw ArchiveFailure.verificationFailed }
        var hash = SHA256(), count: Int64 = 0
        let crc = try archive.extract(entry, bufferSize: 256 * 1024, skipCRC32: false) { [cancellation] chunk in
            try cancellation.check(); hash.update(data: chunk); count += Int64(chunk.count)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard crc == entry.checksum, count == bytes, digest == sha256 else { throw ArchiveFailure.verificationFailed }
    }
    func verify(_ entries: [ArchiveManifestEntry], manifestData: Data) throws {
        guard Array(archive).count == entries.count + 1 else { throw ArchiveFailure.verificationFailed }
        for entry in entries { try verifyEntry(path: entry.entryPath, bytes: entry.bytes, sha256: entry.sha256) }
        try verifyEntry(path: "manifest.json", bytes: Int64(manifestData.count), sha256: ArchiveFileSafety.digest(manifestData))
    }
}
