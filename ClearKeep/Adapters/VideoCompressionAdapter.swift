@preconcurrency import AVFoundation
@preconcurrency import Photos
import UIKit

private final class CompressionAssetBox: @unchecked Sendable {
    let asset: AVAsset
    init(_ asset: AVAsset) { self.asset = asset }
}
/// Local PhotoKit access only; no download is triggered by compression.
private enum CompressionPlatformBridge {
    static func asset(sourceID: String) async throws -> CompressionAssetBox {
        guard !sourceID.isEmpty, PhotoKitReadAccess.isGranted else { throw CompressionFailure.unavailableSource }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [sourceID], options: nil).firstObject, asset.mediaType == .video else { throw CompressionFailure.unavailableSource }
        let result: CompressionAssetBox? = await withCheckedContinuation { continuation in
            let box = OneShotContinuationBox<CompressionAssetBox?>(continuation)
            let options = PHVideoRequestOptions(); options.isNetworkAccessAllowed = false; options.version = .current
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { value, _, _ in
                box.resume(returning: value.map(CompressionAssetBox.init))
            }
        }
        guard let result else { throw CompressionFailure.unavailableSource }
        return result
    }

}

/// Small, local-only descriptors of five corresponding moments. Equal audio-track
/// counts are required, but this never claims the audio or entire clips are equal.
struct VideoVisualFingerprint: Codable, Equatable, Sendable {
    static let side = 12
    static let samplePositions = [0.10, 0.30, 0.50, 0.70, 0.90]
    private static let colorCount = 27
    private static let edgeCount = 2 * side * (side - 1)
    let duration: Double
    let aspect: Double
    let audioTrackCount: Int
    let frames: [Data]

    static func frame(_ rgba: [UInt8]) -> Data? {
        guard rgba.count == side * side * 4 else { return nil }
        var colors = [Int](repeating: 0, count: colorCount)
        var luma = [Int](); luma.reserveCapacity(side * side)
        for pixel in 0..<(side * side) {
            let i = pixel * 4, x = pixel % side, y = pixel / side
            let cell = (y / 4 * 3 + x / 4) * 3
            for component in 0..<3 { colors[cell + component] += Int(rgba[i + component]) }
            luma.append((77 * Int(rgba[i]) + 150 * Int(rgba[i + 1]) + 29 * Int(rgba[i + 2])) / 256)
        }
        guard let high = luma.max(), let low = luma.min(), high - low >= 24 else { return nil }
        // Keep coarse, quantized color regions and directional contrasts only;
        // the decoded frame and its original pixels are never written to the index.
        var edges = [UInt8](); edges.reserveCapacity(edgeCount)
        func encodeEdge(_ delta: Int) -> UInt8 { delta >= 12 ? 1 : delta <= -12 ? 2 : 0 }
        for i in luma.indices {
            if i % side > 0 { edges.append(encodeEdge(luma[i] - luma[i - 1])) }
            if i >= side { edges.append(encodeEdge(luma[i] - luma[i - side])) }
        }
        guard edges.filter({ $0 != 0 }).count >= 12 else { return nil }
        return Data(colors.map { UInt8(min(31, ($0 / 16 + 4) / 8)) } + edges)
    }

    static func compatible(duration: Double, aspect: Double, otherDuration: Double, otherAspect: Double) -> Bool {
        guard duration.isFinite, otherDuration.isFinite, aspect.isFinite, otherAspect.isFinite,
              duration >= 0.5, otherDuration >= 0.5, aspect > 0, otherAspect > 0 else { return false }
        return abs(duration - otherDuration) <= min(0.35, max(0.11, min(duration, otherDuration) * 0.015))
            && abs(aspect - otherAspect) / max(aspect, otherAspect) <= 0.02
    }

    private static func differences(_ a: Data, _ b: Data) -> (average: Double, changedShare: Double, edgeShare: Double) {
        guard a.count == colorCount + edgeCount, b.count == a.count else { return (.infinity, 1, 1) }
        var sum = 0, changed = 0, crossed = 0, opposite = 0
        for (i, pair) in zip(a, b).enumerated() {
            let (x, y) = pair
            if i < colorCount {
                let delta = 8 * abs(Int(x) - Int(y)); sum += delta
                if delta >= 32 { changed += 1 }
            } else if x != y {
                crossed += 1
                if x != 0 && y != 0 { opposite += 1 }
            }
        }
        return (Double(sum) / Double(colorCount), Double(changed) / Double(colorCount), Double(crossed + opposite) / Double(edgeCount))
    }

    private var hasSpatialDetail: Bool {
        frames.count == Self.samplePositions.count && frames.allSatisfy { frame in
            frame.count == Self.colorCount + Self.edgeCount
                && frame.prefix(Self.colorCount).allSatisfy { $0 <= 31 }
                && frame.dropFirst(Self.colorCount).allSatisfy { $0 <= 2 }
                && frame.dropFirst(Self.colorCount).filter { $0 != 0 }.count >= 12
        }
    }

    func isSimilar(to other: Self) -> Bool {
        guard audioTrackCount == other.audioTrackCount, hasSpatialDetail, other.hasSpatialDetail,
              Self.compatible(duration: duration, aspect: aspect, otherDuration: other.duration, otherAspect: other.aspect) else { return false }
        return zip(frames, other.frames).allSatisfy {
            let delta = Self.differences($0, $1)
            return delta.average <= 8 && delta.changedShare <= 0.04 && delta.edgeShare <= 0.14
        }
    }
}

enum VideoSimilarityAdapter {
    enum DeepFingerprintResult: Sendable { case checked(VideoVisualFingerprint), unreadable, technical }

    static func localFingerprint(identifier: String) async -> VideoVisualFingerprint? {
        guard let access = try? await CompressionPlatformBridge.asset(sourceID: identifier) else { return nil }
        return try? await fingerprint(asset: access.asset)
    }

    static func deepFingerprint(identifier: String) async -> DeepFingerprintResult {
        guard let asset = try? await CompressionPlatformBridge.asset(sourceID: identifier) else { return .unreadable }
        do { return .checked(try await fingerprint(asset: asset.asset)) }
        catch { return .technical }
    }

    static func fingerprint(asset: AVAsset) async throws -> VideoVisualFingerprint {
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration >= 0.5, videoTracks.count == 1, let track = videoTracks.first else { throw CompressionFailure.invalidOutput }
        let dimensions = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let display = CGRect(origin: .zero, size: dimensions).applying(transform)
        let aspect = abs(display.width / display.height)
        guard aspect.isFinite, aspect > 0 else { throw CompressionFailure.invalidOutput }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var frames: [Data] = []
        for position in VideoVisualFingerprint.samplePositions {
            try Task.checkCancellation()
            let time = CMTime(seconds: duration * position, preferredTimescale: 600)
            let result = try await generator.image(at: time)
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { throw CompressionFailure.invalidOutput }
            let side = VideoVisualFingerprint.side
            guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { throw CompressionFailure.invalidOutput }
            context.interpolationQuality = .medium
            context.draw(result.image, in: CGRect(x: 0, y: 0, width: side, height: side))
            guard let data = context.data,
                  let frame = VideoVisualFingerprint.frame(Array(UnsafeRawBufferPointer(start: data, count: side * side * 4))) else { throw CompressionFailure.invalidOutput }
            frames.append(frame)
        }
        return .init(duration: duration, aspect: aspect, audioTrackCount: audioTracks.count, frames: frames)
    }
}

@MainActor
final class VideoCompressionAdapter: VideoCompressionExporting {
    var algorithmVersion: Int { 2 }
    typealias AssetResolver = @MainActor (String) async throws -> AVAsset
    private let resolve: AssetResolver
    private let directory: URL
    private var prepared: (id: String, asset: AVAsset, identity: String?)?
    private(set) var audioDifference: ControlledVideoEncoder.AudioDifference?
    private(set) var exportDiagnostic: ControlledVideoEncoder.Diagnostic?
    private var activeEncoder: ControlledVideoEncoder?
    private var completedEncoder: (url: URL, encoder: ControlledVideoEncoder)?

    init(directory: URL? = nil, assetResolver: AssetResolver? = nil) {
        self.directory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("ClearKeepCompression", isDirectory: true)
        self.resolve = assetResolver ?? { id in try await CompressionPlatformBridge.asset(sourceID: id).asset }

    }

    func inspect(sourceID: String) async throws -> CompressionSource {
        let initialIdentity = CompressionPhotoLibraryAdapter.currentIdentity(sourceID: sourceID)
        let asset = try await resolve(sourceID)
        try Task.checkCancellation()
        var source = try await Self.describe(asset)
        source.modificationIdentity = CompressionPhotoLibraryAdapter.currentIdentity(sourceID: sourceID)
        guard initialIdentity == source.modificationIdentity else { throw CompressionFailure.sourceChanged }
        prepared = (sourceID, asset, source.modificationIdentity)
        return source
    }

    func availableTemporaryBytes() throws -> Int64 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage { return capacity }
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let value = attributes[.systemFreeSize] as? NSNumber else { throw CompressionFailure.insufficientDiskSpace }
        return value.int64Value
    }

    func export(sourceID: String, profile: CompressionProfile, sampleDuration: Double?, operationID: UUID, progress: @escaping @Sendable (Double) -> Void) async throws -> CompressionExportedFile {
        let asset: AVAsset
        if let cached = prepared, cached.id == sourceID { asset = cached.asset } else { asset = try await resolve(sourceID) }
        try Task.checkCancellation()
        let source = try await Self.describe(asset)
        if sampleDuration == nil, source.bytesAreMeasured, source.bytes < 1_000_000 { throw CompressionFailure.insufficientSavings }
        if let cached = prepared, cached.id == sourceID,
           CompressionPhotoLibraryAdapter.currentIdentity(sourceID: sourceID) != cached.identity { throw CompressionFailure.sourceChanged }
        let context = try await ControlledVideoEncoder.prepare(asset: asset, color: source.color)
        let seconds = min(source.duration, sampleDuration.map { min(10,$0) } ?? source.duration)
        let worker = ControlledVideoEncoder(context: context, profile: profile, identity: prepared?.identity, segment: seconds)
        let folder = directory.appendingPathComponent(operationID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("compressed.mov")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        activeEncoder = worker; completedEncoder = nil
        let background = UIApplication.shared.beginBackgroundTask(withName: "ClearKeep video export") { worker.cancel() }
        defer {
            activeEncoder = nil
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        do {
            let file = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) { try worker.encode(to:url,progress:progress) }.value
            } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            completedEncoder = (url,worker)
            return file
        } catch { exportDiagnostic = worker.diagnostic; worker.cancel(); throw error }
    }

    func validate(file: CompressionExportedFile, source: CompressionSource, expectedDuration: Double) async throws -> CompressionValidatedOutput {
        exportDiagnostic = .outputMetadata
        let asset = AVURLAsset(url: file.url)
        let output = try await Self.describe(asset)
        exportDiagnostic = .outputPlayability
        guard file.bytes > 0, try await asset.load(.isPlayable), output.duration.isFinite,
              abs(output.duration - expectedDuration) <= 0.25,
              output.hasAudio == source.hasAudio,
              Self.sameDisplayAspect(width: output.displayWidth, height: output.displayHeight, source: source) else { throw CompressionFailure.invalidOutput }
        exportDiagnostic = .colorSignalling
        guard CompressionColorMetadata.preservesKnownRange(source: source.color, output: output.color) else { throw CompressionFailure.colorPreservationFailed }
        guard output.bytesAreMeasured, output.bytes > 0 else { throw CompressionFailure.sizeUnavailable }
        guard output.bytes == file.bytes else { throw CompressionFailure.invalidOutput }
        exportDiagnostic = .sourceProofBinding
        guard let completed = completedEncoder, completed.url == file.url,
              completed.encoder.identity == source.modificationIdentity,
              abs(completed.encoder.segment - expectedDuration) <= 0.00001 else { throw CompressionFailure.qualityUnverified }
        activeEncoder = completed.encoder
        let background = UIApplication.shared.beginBackgroundTask(withName:"ClearKeep quality verification") { completed.encoder.cancel() }
        defer { audioDifference = completed.encoder.audioDifference; exportDiagnostic = completed.encoder.diagnostic; activeEncoder = nil; if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        let proof = try await withTaskCancellationHandler {
            try await completed.encoder.validate(file:file)
        } onCancel: { completed.encoder.cancel() }
        try Task.checkCancellation()
        guard proof.verifiesQuality else { throw CompressionFailure.qualityUnverified }
        if let cached = prepared, CompressionPhotoLibraryAdapter.currentIdentity(sourceID: cached.id) != cached.identity { throw CompressionFailure.sourceChanged }
        return CompressionValidatedOutput(bytes: output.bytes, duration: output.duration, hasAudio: output.hasAudio, displayWidth: output.displayWidth, displayHeight: output.displayHeight, color: output.color, encodingProof:proof)
    }

    func cleanup(operationID: UUID) throws {
        let folder = directory.appendingPathComponent(operationID.uuidString, isDirectory: true)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        prepared = nil; completedEncoder = nil
    }
    func cancelCurrentExport() { activeEncoder?.cancel() }

    static func describe(_ asset: AVAsset) async throws -> CompressionSource {
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard videoTracks.count == 1 else { throw CompressionFailure.unsupportedFormat }
        guard duration.isFinite, duration > 0, let track = videoTracks.first else { throw CompressionFailure.invalidOutput }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let display = CGRect(origin: .zero, size: size).applying(transform)
        guard abs(display.width) > 0, abs(display.height) > 0 else { throw CompressionFailure.invalidOutput }
        let hasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        var measured: Int64?
        if let local = asset as? AVURLAsset, local.url.isFileURL { measured = (try? local.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) }
        let estimated = min(Double(Int64.max - 1_024), duration * 1_000_000)
        let formats = try await track.load(.formatDescriptions)
        let hdr = try await track.load(.mediaCharacteristics).contains(.containsHDRVideo)
        let colors = formats.map { Self.colorMetadata(format: $0, containsHDR: hdr) }
        let color = colors.first ?? CompressionColorMetadata(dynamicRange: hdr ? .unknownHDR : .sdr, transfer: nil, primaries: nil, matrix: nil)
        guard !colors.contains(where: { $0 != color }) else { throw CompressionFailure.colorPreservationFailed }
        return CompressionSource(duration: duration, bytes: measured ?? Int64(estimated), bytesAreMeasured: measured != nil, hasAudio: hasAudio, displayWidth: abs(display.width), displayHeight: abs(display.height), color: color)
    }
    static func sameDisplayAspect(width: Double, height: Double, source: CompressionSource) -> Bool {
        guard height > 0, source.displayHeight > 0 else { return false }
        return abs(width / height - source.displayWidth / source.displayHeight) <= 0.02
    }
    static func colorMetadata(format: CMFormatDescription, containsHDR: Bool) -> CompressionColorMetadata {
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        let primaries = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
        let matrix = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
        let range: CompressionColorMetadata.DynamicRange
        if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { range = .hlg }
        else if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { range = .pq }
        else { range = containsHDR ? .unknownHDR : .sdr }
        return .init(dynamicRange: range, transfer: transfer, primaries: primaries, matrix: matrix)
    }
}

private final class CompressionSaveState: @unchecked Sendable {
    private let lock = NSLock()
    private var outputID: String?
    private var error: Error?
    func record(id: String?, error: Error? = nil) { lock.withLock { outputID = id; self.error = error } }
    func result(success: Bool) -> Result<String, Error> {
        lock.withLock {
            if let error { return .failure(error) }
            guard success, let outputID else { return .failure(CompressionFailure.saveFailed) }
            return .success(outputID)
        }
    }
}

private enum CompressionSaveBridge {
    static func save(file: URL, recordPlaceholder: @escaping @Sendable (String) throws -> Void) async throws -> String {
        guard PhotoKitReadAccess.isGranted else { throw CompressionFailure.saveFailed }
        let result: Result<String, Error> = await withCheckedContinuation { continuation in
            let box = OneShotContinuationBox<Result<String, Error>>(continuation)
            let state = CompressionSaveState()
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                guard let id = request.placeholderForCreatedAsset?.localIdentifier else { state.record(id: nil, error: CompressionFailure.saveFailed); return }
                do {
                    // Register the video resource only after its placeholder mapping is durable.
                    // An empty creation request cannot commit a valid video when persistence fails.
                    try recordPlaceholder(id)
                    request.addResource(with: .video, fileURL: file, options: nil)
                    state.record(id: id)
                }
                catch { state.record(id: id, error: CompressionFailure.saveIntentFailed) }
            }, completionHandler: { success, _ in box.resume(returning: state.result(success: success)) })
        }
        return try result.get()
    }
}

@MainActor
final class CompressionPhotoLibraryAdapter: CompressionPhotoLibraryWriting {
    var requiresModificationIdentity: Bool { true }
    func identity(sourceID: String) -> String? { Self.currentIdentity(sourceID: sourceID) }
    func absenceIsConfirmed(outputID: String) -> Bool {
        guard !outputID.isEmpty, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return false }
        let absent = PHAsset.fetchAssets(withLocalIdentifiers: [outputID], options: nil).firstObject == nil
        return absent && PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
    }
    static func currentIdentity(sourceID: String) -> String? {
        guard !sourceID.isEmpty, PhotoKitReadAccess.isGranted else { return nil }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [sourceID], options: nil).firstObject, asset.mediaType == .video else { return nil }
        return "\(asset.modificationDate?.timeIntervalSince1970 ?? 0)|\(asset.creationDate?.timeIntervalSince1970 ?? 0)|\(asset.pixelWidth)|\(asset.pixelHeight)|\(asset.duration)"
    }
    func save(file: URL, recordPlaceholder: @escaping @Sendable (String) throws -> Void) async throws -> String {
        try await CompressionSaveBridge.save(file: file, recordPlaceholder: recordPlaceholder)
    }
    func exists(sourceID: String) -> Bool {
        guard !sourceID.isEmpty, PhotoKitReadAccess.isGranted else { return false }
        return PHAsset.fetchAssets(withLocalIdentifiers: [sourceID], options: nil).firstObject?.mediaType == .video
    }
    func verify(outputID: String, expected: CompressionValidatedOutput) async throws -> Bool {
        guard !outputID.isEmpty, PhotoKitReadAccess.isGranted else { return false }
        let initialIdentity = identity(sourceID: outputID)
        guard let photos = PHAsset.fetchAssets(withLocalIdentifiers: [outputID], options: nil).firstObject, photos.mediaType == .video,
              abs(photos.duration - expected.duration) <= 0.25 else { return false }
        guard let asset = try? await CompressionPlatformBridge.asset(sourceID: outputID).asset,
              let actual = try? await VideoCompressionAdapter.describe(asset),
              (try? await asset.load(.isPlayable)) == true else { return false }
        guard initialIdentity != nil, initialIdentity == identity(sourceID:outputID), Self.matchesVerifiedDescription(actual,expected:expected) else { return false }
        if let proof = expected.encodingProof {
            guard await ControlledVideoEncoder.verifiesSavedAsset(asset,color:actual.color,proof:proof) else { return false }
        }
        return initialIdentity == identity(sourceID:outputID)
    }
    static func matchesVerifiedDescription(_ actual: CompressionSource, expected: CompressionValidatedOutput) -> Bool {
        abs(actual.duration - expected.duration) <= 0.25 && actual.hasAudio == expected.hasAudio
            && actual.displayHeight > 0 && expected.displayHeight > 0
            && abs(actual.displayWidth / actual.displayHeight - expected.displayWidth / expected.displayHeight) <= 0.02
            && CompressionColorMetadata.preservesKnownRange(source: expected.color, output: actual.color)
    }
}
