import Foundation
import CryptoKit

/// Rebuildable derived data only. Bounded file reads and an LRU keep archived
/// observations out of the growing scan-checkpoint JSON and out of bulk memory.
final class DeepPhotoFeatureStore {
    static let extractionVersion = "vision-feature-v2/revision2/pixel-v1"
    static let observationLimit = 64 * 1_024
    static let fileLimit = 96 * 1_024
    private struct Envelope: Codable { let key: String; let feature: DeepPhotoFeature }
    let directory: URL
    let capacity: Int
    private var cached: [String: DeepPhotoFeature] = [:]
    private var order: [String] = []
    var cachedCount: Int { cached.count }

    init(directory: URL, capacity: Int = 48) {
        self.directory = directory; self.capacity = max(1, capacity)
    }
    static func key(id: String, identity: String) -> String {
        let value = "\(extractionVersion)\n\(id.utf8.count):\(id)\(identity.utf8.count):\(identity)"
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func url(_ key: String) -> URL? {
        guard key.count == 64, key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return directory.appendingPathComponent(key + ".json")
    }
    func contains(_ key: String) -> Bool {
        guard let url = url(key), let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return size > 0 && size <= Self.fileLimit
    }
    func put(_ feature: DeepPhotoFeature, key: String) throws {
        guard let url = url(key), Self.valid(feature) else { throw CocoaError(.fileWriteUnknown) }
        let encoded = try JSONEncoder().encode(Envelope(key: key, feature: feature))
        guard encoded.count <= Self.fileLimit else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var properties = URLResourceValues(); properties.isExcludedFromBackup = true
        var local = directory; try local.setResourceValues(properties)
        try encoded.write(to: url, options: [.atomic, .completeFileProtection])
        retain(feature, key: key)
    }
    func get(_ key: String) -> DeepPhotoFeature? {
        if let feature = cached[key] { retain(feature, key: key); return feature }
        guard let url = url(key), contains(key), let data = try? Data(contentsOf: url), data.count <= Self.fileLimit,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.key == key,
              Self.valid(envelope.feature) else { return nil }
        retain(envelope.feature, key: key)
        return envelope.feature
    }
    private static func valid(_ feature: DeepPhotoFeature) -> Bool {
        !feature.observation.isEmpty && feature.observation.count <= observationLimit
            && feature.sourceDigest.count == 32 && feature.pixelDigest?.count == 32
    }
    private func retain(_ feature: DeepPhotoFeature, key: String) {
        order.removeAll { $0 == key }; order.append(key); cached[key] = feature
        while order.count > capacity { cached.removeValue(forKey: order.removeFirst()) }
    }
}
