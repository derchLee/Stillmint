import Foundation
import CryptoKit

enum ArchiveFileSafety {
    static func safeFilename(_ value: String) throws -> String {
        var clean = value.precomposedStringWithCanonicalMapping.unicodeScalars.map { scalar -> String in
            if scalar.value < 32 || scalar.value == 127 || "/\\:".unicodeScalars.contains(scalar) { return "_" }
            return String(scalar)
        }.joined().replacingOccurrences(of: "..", with: "__")
        while clean.utf8.count > 180 { clean.removeLast() }
        guard !clean.isEmpty, clean != ".", clean != ".." else { throw ArchiveFailure.invalidPath }
        if clean.first == "." { clean = "_" + clean }
        return clean
    }
    static func validEntry(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("/") && !value.contains("\\") && !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) && value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    static func directory(_ url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw ArchiveFailure.invalidPath }
        } else {
            let parent = url.deletingLastPathComponent()
            if parent.path != url.path { try directory(parent) }
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
        }
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else { throw ArchiveFailure.invalidPath }
    }
    static func regularFile(_ url: URL, inside directory: URL) throws {
        guard url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else { throw ArchiveFailure.invalidPath }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw ArchiveFailure.invalidPath }
    }
    static func checkSpace(at url: URL, additional: Int64 = 0) throws {
        let values = try FileManager.default.attributesOfFileSystem(forPath: url.path)
        let available = (values[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard available > additional.addingClamped(64 * 1024 * 1024) else { throw ArchiveFailure.insufficientSpace }
    }
    static func fileDigest(_ url: URL, checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty { try checkCancellation(); hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }
    static func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
