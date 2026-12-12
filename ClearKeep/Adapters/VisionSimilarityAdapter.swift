import Foundation
import CryptoKit
@preconcurrency import Photos
@preconcurrency import Vision
import CoreML
import ImageIO
import OSLog
@preconcurrency import UIKit

/// Stores decisions only, never a thumbnail or a Vision feature print.
struct VisionBucketSnapshot: Codable, Equatable, Sendable {
    let algorithm: String
    let identities: [String: String]
    let clusters: [SimilarityCluster]
    let unavailableIDs: Set<String>
    var candidateSignature: String? = nil

    func canReuse(algorithm: String, identities: [String: String], retryUnavailable: Bool, candidateSignature: String? = nil) -> Bool {
        self.algorithm == algorithm && self.identities == identities && self.candidateSignature == candidateSignature && (!retryUnavailable || unavailableIDs.isEmpty)
    }
}

/// Local secure-coded Vision observation plus a digest for detecting degenerate
/// comparisons; neither stores the source thumbnail or media bytes.
struct DeepPhotoFeature: Codable, Equatable, Sendable {
    let observation: Data
    let sourceDigest: Data
    var pixelDigest: Data? = nil
}

/// Aggregate-only local troubleshooting. No media identifiers or image data.
struct LocalVisionDiagnostics: Codable, Equatable, Sendable {
    static let enabledKey = "stillmint.localVisionDiagnosticsEnabled"
    static let summaryKey = "stillmint.localVisionDiagnosticsSummary"
    static let generationKey = "stillmint.localVisionDiagnosticsGeneration"
    private var consentGeneration: String? = nil
    private var consentEnabled = false
    enum CodingKeys: String, CodingKey { case version, candidates, comparisonSuccess, comparisonFailure, distanceRanges }
    static func setEnabled(_ enabled: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
        defaults.set(UUID().uuidString, forKey: generationKey)
        defaults.removeObject(forKey: summaryKey)
    }
    private mutating func permitsRecording(_ defaults: UserDefaults) -> Bool {
        let enabled = defaults.bool(forKey: Self.enabledKey)
        let generation = defaults.string(forKey: Self.generationKey)
        if !enabled || !consentEnabled || consentGeneration != generation {
            candidates = 0; comparisonSuccess = 0; comparisonFailure = 0; distanceRanges = [0, 0, 0, 0]
        }
        consentEnabled = enabled; consentGeneration = generation
        if !enabled { defaults.removeObject(forKey: Self.summaryKey) }
        return enabled
    }
    mutating func includeCandidates(_ count: Int, defaults: UserDefaults = .standard) {
        guard permitsRecording(defaults) else { return }
        candidates += count
    }
    var version = "vision-near-anchor-v2/" + VisionSimilarityAdapter.globalAlgorithm + "/" + DeepPhotoFeatureStore.extractionVersion
    var candidates = 0
    var comparisonSuccess = 0
    var comparisonFailure = 0
    var distanceRanges = [0, 0, 0, 0] // 0...0.18, >0.18...0.5, >0.5...1, >1
    mutating func record(distance: Float?, defaults: UserDefaults = .standard) {
        guard permitsRecording(defaults) else { return }
        guard let distance, distance.isFinite, distance >= 0 else { comparisonFailure += 1; return }
        comparisonSuccess += 1
        distanceRanges[distance <= 0.18 ? 0 : distance <= 0.5 ? 1 : distance <= 1 ? 2 : 3] += 1
    }
    mutating func publish(to defaults: UserDefaults = .standard) {
        guard permitsRecording(defaults), let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.summaryKey)
        let ranges = distanceRanges.map(String.init).joined(separator: ",")
        let version = version, candidates = candidates, success = comparisonSuccess, failure = comparisonFailure
        Logger(subsystem: "com.upupdays.stillmint", category: "LocalVisualDiagnostics").info("version=\(version, privacy: .public) candidates=\(candidates) success=\(success) failure=\(failure) distanceRanges=\(ranges, privacy: .public)")
    }
}

actor VisionSimilarityAdapter {
    nonisolated static let deepAlgorithm = "vision-deep-v2"
    nonisolated static let globalAlgorithm = "vision-global-anchor-v3/revision2/0.18"
    private var diagnostics = LocalVisionDiagnostics()
    private var decoded: [Data: VNFeaturePrintObservation] = [:]
    private var decodedOrder: [Data] = []
    private static let logger = Logger(subsystem: "com.upupdays.stillmint", category: "VisionScan")
    enum DeepFeatureResult: Sendable { case checked(DeepPhotoFeature), unreadable, technical }
    struct Result: Sendable {
        let clusters: [SimilarityCluster]
        let unavailableIDs: Set<String>
        let analyzedCount: Int
        let revision: Int
        let buckets: [String: VisionBucketSnapshot]
    }
    /// Version-specific conservative development threshold; real-world dataset
    /// calibration remains a release gate. Never displayed as a confidence score.
    let threshold: Float
    let revision: Int
    init(threshold: Float = 0.18, revision: Int = VNGenerateImageFeaturePrintRequestRevision2) {
        self.threshold = threshold; self.revision = revision
    }

    nonisolated static func deepCandidates(_ candidates: [CKMediaCandidate]) -> [CKMediaCandidate] {
        candidates.filter { ($0.kind == .photo || $0.kind == .similar) && $0.pixelWidth > 0 && $0.pixelHeight > 0 }.sorted { $0.id < $1.id }
    }

    nonisolated static func candidateBuckets(_ candidates: [CKMediaCandidate]) -> [String: [CKMediaCandidate]] {
        let photos = candidates.filter { ($0.kind == .photo || $0.kind == .similar) && $0.createdAt != nil }
        let aspects = Dictionary(grouping: photos) { candidate in
            candidate.pixelHeight > 0 ? Int((Double(candidate.pixelWidth) / Double(candidate.pixelHeight) * 10).rounded()) : 0
        }
        var result: [String: [CKMediaCandidate]] = [:]
        for (aspect, members) in aspects {
            let ordered = members.sorted { a, b in a.createdAt == b.createdAt ? a.id < b.id : a.createdAt! < b.createdAt! }
            var run: [CKMediaCandidate] = []
            func flush() {
                if run.count > 1 { result["\(Int(run[0].createdAt!.timeIntervalSince1970 / 3))-\(aspect)"] = run }
            }
            for item in ordered {
                if let previous = run.last, item.createdAt!.timeIntervalSince(previous.createdAt!) > 3 { flush(); run = [] }
                run.append(item)
            }
            flush()
        }
        return result
    }

    nonisolated static func quickCandidateSignature(_ candidates: [CKMediaCandidate]) -> String {
        var hash = SHA256()
        for item in candidates.sorted(by: { $0.id < $1.id }) {
            hash.update(data: Data("\(item.id.utf8.count):\(item.id)/\(item.createdAt?.timeIntervalSince1970 ?? 0)/\(item.pixelWidth)/\(item.pixelHeight)\n".utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    struct RefreshPlan {
        let windows: [VisionBucketSnapshot]
        let candidates: [CKMediaCandidate]
    }

    nonisolated static func refreshPlan(candidates: [CKMediaCandidate], identities: [String: String], deepWindows: [String: VisionBucketSnapshot], retryUnavailable: Bool) -> RefreshPlan {
        // A grouping conclusion is reusable only if every shard together still
        // covers the complete current bucket. Per-ID feature caches remain intact.
        let global = deepWindows.values.filter { snapshot in
            snapshot.algorithm == globalAlgorithm && (!retryUnavailable || snapshot.unavailableIDs.isEmpty)
                && snapshot.identities.allSatisfy { identities[$0.key] == $0.value }
                && Set(snapshot.identities.keys).isSubset(of: Set(candidates.map(\.id)))
        }
        let globallyReused = Set(global.flatMap { $0.identities.keys })
        let buckets = candidateBuckets(candidates.filter { !globallyReused.contains($0.id) })
        var shards: [String: [VisionBucketSnapshot]] = [:]
        for (key, window) in deepWindows where key.hasPrefix("deep-") {
            let suffix = key.dropFirst(5)
            guard let separator = suffix.lastIndex(of: "-"), Int(suffix[suffix.index(after: separator)...]) != nil else { continue }
            shards[String(suffix[..<separator]), default: []].append(window)
        }
        var windows: [VisionBucketSnapshot] = global
        for key in buckets.keys.sorted() {
            let members = buckets[key, default: []]
            let expected = Dictionary(uniqueKeysWithValues: members.compactMap { item in identities[item.id].map { (item.id, $0) } })
            let cached = shards[key, default: []]
            guard expected.count == members.count, !cached.isEmpty,
                  cached.allSatisfy({ $0.algorithm == deepAlgorithm && (!retryUnavailable || $0.unavailableIDs.isEmpty)
                      && $0.identities.allSatisfy { expected[$0.key] == $0.value } }) else { continue }
            let covered = cached.reduce(into: [String: String]()) { result, window in result.merge(window.identities) { _, latest in latest } }
            guard covered == expected else { continue }
            windows += cached
        }
        let reused = Set(windows.flatMap { $0.identities.keys })
        return RefreshPlan(windows: windows, candidates: candidates.filter { !reused.contains($0.id) })
    }

    func recordDiagnosticCandidates(_ count: Int) { diagnostics.includeCandidates(count); diagnostics.publish() }

    func deepFeature(identifier: String) async -> DeepFeatureResult {
        guard let thumbnail = await Self.localThumbnailData(identifier) else { return .unreadable }
        return archiveDeepFeature(thumbnail)
    }

    func archiveDeepFeature(_ thumbnail: Data) -> DeepFeatureResult {
        do {
            let print = try featurePrint(thumbnail)
            let data = try NSKeyedArchiver.archivedData(withRootObject: print, requiringSecureCoding: true)
            guard data.count <= 64 * 1_024 else {
                Self.logger.error("Feature archive exceeds limit: revision=\(self.revision) bytes=\(data.count)")
                return .technical
            }
            return .checked(.init(observation: data, sourceDigest: Data(SHA256.hash(data: thumbnail)), pixelDigest: try Self.decodedPixelDigest(thumbnail)))
        } catch {
            logFailure(error)
            return .technical
        }
    }

    enum DeepComparison: Equatable, Sendable { case match, different, invalidAnchor, invalidCandidate, degenerate }

    private func deepObservation(_ feature: DeepPhotoFeature) throws -> VNFeaturePrintObservation {
        guard feature.observation.count <= DeepPhotoFeatureStore.observationLimit, feature.pixelDigest != nil else { throw AdapterError.invalidFeaturePrint }
        let key = Data(SHA256.hash(data: feature.observation))
        if let found = decoded[key] {
            decodedOrder.removeAll { $0 == key }; decodedOrder.append(key)
            return found
        }
        guard let print = try NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: feature.observation),
              print.requestRevision == revision,
              Self.validFeatureData(print.data, elementCount: print.elementCount, elementType: print.elementType) else { throw AdapterError.invalidFeaturePrint }
        decoded[key] = print; decodedOrder.append(key)
        while decodedOrder.count > 48 { decoded.removeValue(forKey: decodedOrder.removeFirst()) }
        return print
    }

    func compareDeep(anchor: DeepPhotoFeature, candidate: DeepPhotoFeature) -> DeepComparison {
        var observedDistance: Float?
        defer { diagnostics.record(distance: observedDistance); diagnostics.publish() }
        let a: VNFeaturePrintObservation, b: VNFeaturePrintObservation
        do { a = try deepObservation(anchor) } catch { return .invalidAnchor }
        do { b = try deepObservation(candidate) } catch { return .invalidCandidate }
        var value: Float = 0
        do { try a.computeDistance(&value, to: b) } catch { return .invalidCandidate }
        let samePixels = anchor.sourceDigest == candidate.sourceDigest || anchor.pixelDigest == candidate.pixelDigest
        if !samePixels && (value <= 1e-7 || a.data == b.data) { return .degenerate }
        guard value.isFinite, value >= 0 else { return .invalidCandidate }
        observedDistance = value
        return value <= threshold ? .match : .different
    }

    func deepClusters(_ candidates: [CKMediaCandidate], features: [String: DeepPhotoFeature]) -> [SimilarityCluster] {
        var output: [SimilarityCluster] = []
        var active: [(anchor: VNFeaturePrintObservation, digest: Data, pixels: Data?, members: [CKMediaCandidate])] = []
        func flush(_ members: [CKMediaCandidate]) {
            guard members.count > 1 else { return }
            output.append(.init(id: "visual-\(members[0].id)", memberIDs: members.map(\.id), keeper: KeeperPolicy.suggest(members), algorithmVersion: Self.deepAlgorithm, whyGrouped: ["Close capture time", "Similar proportions", "Visual feature match"]))
        }
        for candidate in candidates {
            guard let feature = features[candidate.id], feature.observation.count <= 64 * 1_024,
                  let print = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: feature.observation),
                  print.requestRevision == revision else { continue }
            var degenerate = false
            var match: Int?
            for index in active.indices.reversed() {
                let sample = active[index]
                var distance: Float = 0
                do { try sample.anchor.computeDistance(&distance, to: print) } catch { continue }
                let sameInput = sample.digest == feature.sourceDigest || (sample.pixels != nil && sample.pixels == feature.pixelDigest)
                if !sameInput && (distance <= 1e-7 || sample.anchor.data == print.data) { degenerate = true; break }
                if distance.isFinite && distance >= 0 && distance <= threshold { match = index; break }
            }
            if degenerate { continue }
            if let match { active[match].members.append(candidate) }
            else {
                if active.count == 8 { flush(active.removeFirst().members) }
                active.append((print, feature.sourceDigest, feature.pixelDigest, [candidate]))
            }
        }
        for group in active { flush(group.members) }
        return output
    }

    func analyze(_ candidates: [CKMediaCandidate], identities: [String: String] = [:], cached: [String: VisionBucketSnapshot] = [:], retryUnavailable: Bool = false, thumbnailData: (@Sendable (String) async -> Data?)? = nil) async throws -> Result {
        diagnostics.includeCandidates(candidates.count)
        defer { diagnostics.publish() }
        let buckets = Self.candidateBuckets(candidates)
        var clusters: [SimilarityCluster] = [], unavailable = Set<String>(), analyzed = 0
        let algorithm = "vision-near-anchor-v2/\(revision)/\(threshold)"
        var snapshots: [String: VisionBucketSnapshot] = [:]
        for key in buckets.keys.sorted() {
            guard let bucket = buckets[key], bucket.count > 1 else { continue }
            try Task.checkCancellation()
            let versions = Dictionary(uniqueKeysWithValues: bucket.compactMap { candidate in identities[candidate.id].map { (candidate.id, $0) } })
            let canCache = versions.count == bucket.count
            let candidateSignature = Self.quickCandidateSignature(bucket)
            if canCache, let snapshot = cached[key], snapshot.canReuse(algorithm: algorithm, identities: versions, retryUnavailable: retryUnavailable, candidateSignature: candidateSignature) {
                clusters += snapshot.clusters
                unavailable.formUnion(snapshot.unavailableIDs)
                snapshots[key] = snapshot
                continue
            }
            var bucketClusters: [SimilarityCluster] = []
            var bucketUnavailable = Set<String>()
            var active: [(anchor: VNFeaturePrintObservation, digest: Data, members: [CKMediaCandidate])] = []
            func flush(_ members: [CKMediaCandidate]) {
                guard members.count > 1 else { return }
                bucketClusters.append(.init(id: "visual-\(members[0].id)", memberIDs: members.map(\.id), keeper: KeeperPolicy.suggest(members), algorithmVersion: "vision-near-anchor-v2", whyGrouped: ["Close capture time", "Similar proportions", "Visual feature match"]))
            }
            // Keep only eight anchor observations, even for a pathological 50k
            // bucket. Every member compares directly with a live group anchor.
            let ordered = bucket.sorted { a,b in a.createdAt == b.createdAt ? a.id < b.id : (a.createdAt ?? .distantPast) < (b.createdAt ?? .distantPast) }
            for candidate in ordered {
                try Task.checkCancellation()
                let thumbnail = if let thumbnailData { await thumbnailData(candidate.id) } else { await Self.localThumbnailData(candidate.id) }
                guard let data = thumbnail else { bucketUnavailable.insert(candidate.id); continue }
                do {
                    let print = try featurePrint(data)
                    let digest = try Self.decodedPixelDigest(data)
                    var match: Int?
                    var degenerateSignal = false
                    for index in active.indices.reversed() {
                        guard active[index].anchor.requestRevision == print.requestRevision,
                              let anchorTime = active[index].members.first?.createdAt, let candidateTime = candidate.createdAt,
                              candidateTime.timeIntervalSince(anchorTime) <= 3 else { continue }
                        var distance: Float = 0
                        do {
                            try active[index].anchor.computeDistance(&distance, to: print)
                            if active[index].digest != digest && (distance <= 1e-7 || active[index].anchor.data == print.data) { diagnostics.record(distance: nil); degenerateSignal = true; break }
                            diagnostics.record(distance: distance)
                            if distance.isFinite && distance >= 0 && distance <= threshold { match = index; break }
                        } catch { diagnostics.record(distance: nil); continue }
                    }
                    if degenerateSignal { bucketUnavailable.insert(candidate.id); continue }
                    if let match { active[match].members.append(candidate) }
                    else {
                        if active.count == 8 { flush(active.removeFirst().members) }
                        active.append((print, digest, [candidate]))
                    }
                    analyzed += 1
                } catch { logFailure(error); bucketUnavailable.insert(candidate.id) }
                await Task.yield()
            }
            for group in active { flush(group.members) }
            clusters += bucketClusters
            unavailable.formUnion(bucketUnavailable)
            if canCache { snapshots[key] = VisionBucketSnapshot(algorithm: algorithm, identities: versions, clusters: bucketClusters, unavailableIDs: bucketUnavailable, candidateSignature: candidateSignature) }
        }
        return .init(clusters: clusters, unavailableIDs: unavailable, analyzedCount: analyzed, revision: revision, buckets: snapshots)
    }
    func featurePrint(_ jpeg: Data) throws -> VNFeaturePrintObservation {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = revision
        request.imageCropAndScaleOption = .scaleFit
        #if targetEnvironment(simulator)
        // Simulator has no Neural Engine. Vision's automatic Espresso backend
        // can fail before inference; use an actually supported CPU per stage.
        for (stage, devices) in try request.supportedComputeStageDevices {
            if let cpu = devices.first(where: { if case .cpu = $0 { return true }; return false }) {
                request.setComputeDevice(cpu, for: stage)
            }
        }
        #endif
        try VNImageRequestHandler(data: jpeg, options: [:]).perform([request])
        guard let observation = request.results?.first else { throw AdapterError.noFeaturePrint }
        guard Self.validFeatureData(observation.data, elementCount: observation.elementCount, elementType: observation.elementType) else {
            Self.logger.error("Invalid feature vector: revision=\(self.revision) type=\(observation.elementType.rawValue) elements=\(observation.elementCount) bytes=\(observation.data.count)")
            throw AdapterError.invalidFeaturePrint
        }
        return observation
    }
    /// Vision supports IEEE Float and Double observations; malformed or degenerate
    /// vectors must still be rejected before they can become grouping evidence.
    nonisolated static func validFeatureData(_ data: Data, elementCount: Int, elementType: VNElementType) -> Bool {
        let stride: Int
        switch elementType {
        case .float: stride = MemoryLayout<Float>.size
        case .double: stride = MemoryLayout<Double>.size
        default: return false
        }
        guard elementCount > 0, data.count % stride == 0, data.count / stride == elementCount else { return false }
        return data.withUnsafeBytes { raw in
            var squaredNorm: Double = 0
            for index in 0..<elementCount {
                let value = elementType == .float
                    ? Double(raw.loadUnaligned(fromByteOffset: index * stride, as: Float.self))
                    : raw.loadUnaligned(fromByteOffset: index * stride, as: Double.self)
                guard value.isFinite else { return false }
                squaredNorm += value * value
            }
            return squaredNorm.isFinite && squaredNorm > 1e-12
        }
    }

    /// Compare the decoded, orientation-normalized thumbnail pixels rather than
    /// JPEG metadata/encoding bytes. This is visual evidence, never exact-original proof.
    nonisolated static func decodedPixelDigest(_ jpeg: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 384
              ] as CFDictionary),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw AdapterError.invalidFeaturePrint
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = context.data else { throw AdapterError.invalidFeaturePrint }
        var width = UInt64(image.width).littleEndian, height = UInt64(image.height).littleEndian
        var digest = SHA256()
        withUnsafeBytes(of: &width) { digest.update(bufferPointer: $0) }
        withUnsafeBytes(of: &height) { digest.update(bufferPointer: $0) }
        digest.update(bufferPointer: UnsafeRawBufferPointer(start: pixels, count: image.width * image.height * 4))
        return Data(digest.finalize())
    }

    private func logFailure(_ error: Error) {
        guard UserDefaults.standard.bool(forKey: LocalVisionDiagnostics.enabledKey) else { return }
        let failure = error as NSError
        Self.logger.error("Feature generation/archive failed: revision=\(self.revision) code=\(failure.code)")
    }

    /// Real-Vision smoke path for deterministic first-party image fixtures.
    func distance(first: Data, second: Data) throws -> Float {
        let a = try featurePrint(first)
        if first == second { return 0 }
        if try Self.decodedPixelDigest(first) == Self.decodedPixelDigest(second) { return 0 }
        let b = try featurePrint(second)
        guard a.data != b.data else { throw AdapterError.degenerateSignal }
        var value: Float = 0; try a.computeDistance(&value, to: b)
        return try Self.checkedDistance(value, identicalInput: false)
    }
    nonisolated static func checkedDistance(_ value: Float, identicalInput: Bool) throws -> Float {
        guard value.isFinite, value >= 0 else { throw AdapterError.invalidFeaturePrint }
        guard identicalInput || value > 1e-7 else { throw AdapterError.degenerateSignal }
        return value
    }
    private static func localThumbnailData(_ identifier: String) async -> Data? {
        guard !identifier.isEmpty, PhotoKitReadAccess.isGranted else { return nil }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else { return nil }
        let bridge = ThumbnailDataBridge()
        return await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            guard bridge.install(continuation) else { return }
            let options = PHImageRequestOptions(); options.isNetworkAccessAllowed = false
            options.deliveryMode = .highQualityFormat; options.resizeMode = .exact
            let requestID = PHImageManager.default().requestImage(for: asset, targetSize: .init(width: 384, height: 384), contentMode: .aspectFit, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                bridge.finish(image?.jpegData(compressionQuality: 0.85))
            }
            bridge.setRequestID(requestID)
          }
        } onCancel: {
            bridge.cancel()
        }
    }
    enum AdapterError: Error, Equatable { case noFeaturePrint, invalidFeaturePrint, degenerateSignal }
}

private final class ThumbnailDataBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data?, Never>?
    private var requestID: PHImageRequestID?
    private var cancelled = false
    func install(_ continuation: CheckedContinuation<Data?, Never>) -> Bool {
        lock.lock(); let cancelled = cancelled; if !cancelled { self.continuation = continuation }; lock.unlock()
        if cancelled { continuation.resume(returning: nil) }
        return !cancelled
    }
    func setRequestID(_ id: PHImageRequestID) {
        lock.lock(); requestID = id; let shouldCancel = cancelled; lock.unlock()
        if shouldCancel { PHImageManager.default().cancelImageRequest(id) }
    }
    func cancel() {
        lock.lock(); cancelled = true; let c = continuation; continuation = nil; let id = requestID; lock.unlock()
        if let id { PHImageManager.default().cancelImageRequest(id) }; c?.resume(returning: nil)
    }
    func finish(_ value: Data?) {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume(returning: value)
    }
}
