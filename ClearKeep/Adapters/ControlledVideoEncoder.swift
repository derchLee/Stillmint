@preconcurrency import AVFoundation
import CryptoKit
import VideoToolbox

/// One operation owns these readers/writer. All sample processing runs on one
/// detached serial task; the lock is only for cancellation and its watchdog.
final class ControlledVideoEncoder: @unchecked Sendable {
    enum Diagnostic: String, Sendable {
        case sourceRead, sourceFormatChanged, invalidPayloadSize, sampleLimit, invalidObservedRate, bitrateBelowFloor
        case metadataPreservation, audioFormat, audioSampleCount, audioPTS, audioDuration, audioTrimStart, audioTrimEnd, audioPayload, audioPacketCount, outputMetadata, outputPlayability, colorSignalling, sourceProofBinding, writerConfiguration, writerSettingsUnsupported, writerInputUnsupported, readerConfiguration, writerStartFailed, videoAppend, audioAppend, technicalValidation, pictureQuality, audioValidation, complete
    }
    private(set) var diagnostic: Diagnostic = .sourceRead
    struct AudioDifference: Sendable {
        let packet: Int
        let sourcePTS: Double
        let outputPTS: Double
        let sourceDuration: Double
        let outputDuration: Double
        let sourceTrimStart: Double
        let outputTrimStart: Double
        let sourceTrimEnd: Double
        let outputTrimEnd: Double
        let sourceBytes: Int
        let outputBytes: Int
    }
    private(set) var audioDifference: AudioDifference?
    struct MetadataTrack: @unchecked Sendable {
        let track: AVAssetTrack
        let format: CMFormatDescription
        let range: CMTimeRange
        let timeScale: CMTimeScale
        let associations: [String]
    }
    struct Context: @unchecked Sendable {
        let asset: AVAsset
        let video: AVAssetTrack
        let audio: AVAssetTrack?
        let audioFormat: CMFormatDescription?
        let metadata: [MetadataTrack]
        let videoTimeRange: CMTimeRange
        let format: CMFormatDescription
        let width: Int
        let height: Int
        let transform: CGAffineTransform
        let duration: Double
        let color: CompressionColorMetadata?
        let hdr: Bool
        let staticMetadata: [String: Data]
        var videoDuration: Double { videoTimeRange.duration.seconds }
    }
    let context: Context
    let profile: CompressionProfile
    let identity: String?
    let segment: Double
    private let operationTimeLimit: Double?
    private let lock = NSLock()
    private var failure: CompressionFailure?
    private var readers: [AVAssetReader] = []
    private var writer: AVAssetWriter?
    private var lastProgress = Date()
    private var deadline = Date.distantFuture
    private var videoBytes: Int64 = 0
    private var wholeFrames = 0
    private var observedVideoFPS = 0.0
    private var target = 0
    private var outputURL: URL?

    init(context: Context, profile: CompressionProfile, identity: String?, segment: Double, operationTimeLimit: Double? = nil) {
        self.context = context; self.profile = profile; self.identity = identity; self.segment = segment; self.operationTimeLimit = operationTimeLimit
    }
    static func prepare(asset: AVAsset, color: CompressionColorMetadata?) async throws -> Context {
        guard let local = asset as? AVURLAsset, local.url.isFileURL else { throw CompressionFailure.sizeUnavailable }
        let tracks = try await asset.load(.tracks)
        let videos = tracks.filter { $0.mediaType == .video }, audios = tracks.filter { $0.mediaType == .audio }
        guard videos.count == 1, audios.count <= 1, tracks.allSatisfy({ [.video,.audio,.metadata].contains($0.mediaType) }), let video = videos.first else { throw CompressionFailure.unsupportedFormat }
        let formats = try await video.load(.formatDescriptions)
        guard formats.count == 1, let format = formats.first else { throw CompressionFailure.unsupportedFormat }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let width = Int(dimensions.width), height = Int(dimensions.height)
        let duration = try await asset.load(.duration).seconds
        let videoTimeRange = try await video.load(.timeRange)
        guard videoTimeRange.duration.isNumeric, videoTimeRange.duration.seconds.isFinite, videoTimeRange.duration.seconds > 0 else { throw CompressionFailure.unsupportedFormat }
        guard width > 0, height > 0, width <= 4096, height <= 4096, width * height <= 4096 * 2160,
              width % 2 == 0, height % 2 == 0, duration.isFinite, duration > 0, duration <= 1800 else { throw CompressionFailure.unsupportedFormat }
        let segments = try await video.load(.segments)
        for segment in segments where !segment.isEmpty {
            let mapping = segment.timeMapping
            guard mapping.source.duration.isNumeric, mapping.target.duration.isNumeric,
                  abs(mapping.source.duration.seconds - mapping.target.duration.seconds) <= 0.00001 else { throw CompressionFailure.unsupportedFormat }
        }
        let extensions = CMFormatDescriptionGetExtensions(format).map { $0 as NSDictionary } ?? NSDictionary()
        for key in [kCMFormatDescriptionExtension_ContainsAlphaChannel, kCMFormatDescriptionExtension_HasLeftStereoEyeView, kCMFormatDescriptionExtension_HasRightStereoEyeView] {
            if (extensions[key] as? NSNumber)?.boolValue == true { throw CompressionFailure.unsupportedFormat }
        }
        if let aspect = extensions[kCMFormatDescriptionExtension_PixelAspectRatio] as? NSDictionary,
           let horizontal = aspect[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing] as? NSNumber,
           let vertical = aspect[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing] as? NSNumber,
           horizontal.doubleValue != vertical.doubleValue { throw CompressionFailure.unsupportedFormat }
        let aperture = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
        guard abs(aperture.width - Double(width)) < 0.01, abs(aperture.height - Double(height)) < 0.01,
              abs(aperture.minX) < 0.01, abs(aperture.minY) < 0.01 else { throw CompressionFailure.unsupportedFormat }
        let codec = CMFormatDescriptionGetMediaSubType(format)
        let atoms = CMFormatDescriptionGetExtension(format,extensionKey:kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String:Data] ?? [:]
        guard (extensions[kCMFormatDescriptionExtension_FullRangeVideo] as? NSNumber)?.boolValue != true else { throw CompressionFailure.unsupportedFormat }
        let hdr = color?.isHDR == true
        if codec == kCMVideoCodecType_HEVC || codec == kCMVideoCodecType_DolbyVisionHEVC {
            guard let configuration = atoms["hvcC"], Self.supportsHEVCBase(configuration,hdr:hdr) else { throw CompressionFailure.unsupportedFormat }
        }
        if !hdr {
            if let depth = extensions[kCMFormatDescriptionExtension_BitsPerComponent] as? NSNumber, depth.intValue != 8 { throw CompressionFailure.unsupportedFormat }
            if codec == kCMVideoCodecType_HEVC { guard encodedDepth(format) == 8 else { throw CompressionFailure.unsupportedFormat } }
            else if codec == kCMVideoCodecType_H264 { guard let avcc = atoms["avcC"], avcc.count > 1, [66,77,88,100].contains(Int(avcc[1])) else { throw CompressionFailure.unsupportedFormat } }
        }
        if hdr {
            guard let color, [.hlg, .pq].contains(color.dynamicRange),
                  color.primaries == (kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String),
                  color.matrix == (kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String),
                  encodedDepth(format) == 10 else { throw CompressionFailure.colorPreservationFailed }
        }
        guard [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_DolbyVisionHEVC].contains(codec) else { throw CompressionFailure.unsupportedFormat }
        // DV8.4 with independently decodable known HLG base is in scope; unknown
        // dynamic-only interpretations are not inferred from a codec label.
        let dv = atoms["dvcC"] ?? atoms["dvvC"]
        if let dv { guard Self.supportsDolbyVisionHLGBase(dv, color:color) else { throw CompressionFailure.colorPreservationFailed } }
        if codec == kCMVideoCodecType_DolbyVisionHEVC, dv == nil { throw CompressionFailure.colorPreservationFailed }
        var metadata: [String: Data] = [:]
        for key in [kCMFormatDescriptionExtension_MasteringDisplayColorVolume, kCMFormatDescriptionExtension_ContentLightLevelInfo] {
            if let data = extensions[key] as? Data { metadata[key as String] = data }
        }
        var audioFormat: CMFormatDescription?
        if let audio = audios.first {
            let formats = try await audio.load(.formatDescriptions)
            guard formats.count == 1 else { throw CompressionFailure.unsupportedFormat }; audioFormat = formats.first
        }
        for track in tracks where track.mediaType != .metadata {
            guard try await track.load(.availableTrackAssociationTypes).isEmpty else { throw CompressionFailure.metadataPreservationUnsupported }
        }
        var timedMetadata: [MetadataTrack] = []
        for track in tracks where track.mediaType == .metadata {
            let formats = try await track.load(.formatDescriptions)
            guard formats.count == 1, let format = formats.first else { throw CompressionFailure.metadataPreservationUnsupported }
            let associations = try await track.load(.availableTrackAssociationTypes)
            let names = associations.map(\.rawValue).sorted()
            guard supportsMetadata(format, associations:names) else { throw CompressionFailure.metadataPreservationUnsupported }
            for association in associations {
                let targets = try await track.loadAssociatedTracks(ofType:association)
                guard targets.count == 1, targets.first?.trackID == video.trackID else { throw CompressionFailure.metadataPreservationUnsupported }
            }
            let range = try await track.load(.timeRange), scale = try await track.load(.naturalTimeScale)
            guard range.start.isNumeric, range.duration.isNumeric, range.start.seconds >= 0, range.duration.seconds > 0,
                  CMTimeRangeGetEnd(range).seconds <= duration + 1.0/600, scale > 0 else { throw CompressionFailure.metadataPreservationUnsupported }
            timedMetadata.append(.init(track:track,format:format,range:range,timeScale:scale,associations:names))
        }
        guard timedMetadata.count <= 8 else { throw CompressionFailure.metadataPreservationUnsupported }
        return Context(asset: asset, video: video, audio: audios.first, audioFormat:audioFormat, metadata:timedMetadata, videoTimeRange:videoTimeRange, format: format, width: width, height: height,
                       transform: try await video.load(.preferredTransform), duration: duration, color: color, hdr: hdr, staticMetadata: metadata)
    }
    /// Exact ordinary-camera descriptors only. Rendering metadata has its own
    /// narrow case, and its original video association must survive the export.
    static func supportsMetadata(_ format: CMFormatDescription, associations: [String]) -> Bool {
        guard CMFormatDescriptionGetMediaType(format) == kCMMediaType_Metadata,
              CMFormatDescriptionGetMediaSubType(format) == kCMMetadataFormatType_Boxed,
              let ids = CMMetadataFormatDescriptionGetIdentifiers(format) as? [String] else { return false }
        let keys = Set(ids), links = associations.sorted()
        let annotations: [Set<String>] = [
            ["mdta/com.apple.quicktime.video-orientation"],
            ["mdta/com.apple.quicktime.detected-face", "fiel/com.apple.quicktime.detected-face.bounds", "fiel/com.apple.quicktime.detected-face.roll-angle", "fiel/com.apple.quicktime.detected-face.face-id", "fiel/com.apple.quicktime.detected-face.yaw-angle"],
            ["mdta/com.apple.quicktime.live-photo-info"]]
        if annotations.contains(keys) { return links == ["cdep","cdsc"] }
        if keys == ["mdta/com.apple.quicktime.scene-illuminance"] { return links == ["rndr"] }
        return keys == ["mdta/com.apple.quicktime.segment-identifier"] && links.isEmpty
    }
    static func supportsDolbyVisionHLGBase(_ data: Data, color: CompressionColorMetadata?) -> Bool {
        guard data.count >= 5, data[0] == 1, color?.dynamicRange == .hlg else { return false }
        let profile = data[2] >> 1, compatibility = data[4] >> 4
        let basePresent = data[3] & 1 != 0, enhancementPresent = data[3] & 2 != 0
        return profile == 8 && compatibility == 4 && basePresent && !enhancementPresent
    }
    static func supportsHEVCBase(_ configuration: Data,hdr: Bool) -> Bool {
        guard configuration.count >= 23 else { return false }
        let profile = configuration[1] & 31, chroma = configuration[16] & 3
        let lumaDepth = 8 + Int(configuration[17] & 7), chromaDepth = 8 + Int(configuration[18] & 7)
        return (profile == 1 || profile == 2) && (!hdr || profile == 2) && chroma == 1
            && lumaDepth == (hdr ? 10:8) && chromaDepth == lumaDepth
    }
    static func encodedDepth(_ format: CMFormatDescription) -> Int? {
        let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Data]
        guard let data = atoms?["hvcC"], data.count > 18 else { return nil }
        return 8 + Int(data[17] & 7)
    }
    func cancel(_ reason: CompressionFailure = .cancelled) {
        let active: ([AVAssetReader], AVAssetWriter?) = lock.withLock {
            if failure == nil { failure = reason }
            return (readers, writer)
        }
        active.0.forEach { $0.cancelReading() }; active.1?.cancelWriting()
    }
    private func check() throws {
        if let failure = lock.withLock({ failure }) { throw failure }
    }
    private func advance() { lock.withLock { lastProgress = Date() } }
    private func watch(seconds: Double) -> DispatchSourceTimer {
        lock.withLock { deadline = Date().addingTimeInterval(seconds); lastProgress = Date() }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let expired = self.lock.withLock { Date() > self.deadline || Date().timeIntervalSince(self.lastProgress) > 30 }
            if expired { self.cancel(.exportTimedOut) }
        }
        timer.resume(); return timer
    }
    private func reader(asset: AVAsset, track: AVAssetTrack, decoded: Bool, seconds: Double? = nil) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
        try check()
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any]? = decoded ? [kCVPixelBufferPixelFormatTypeKey as String: context.hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] : nil
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { diagnostic = .readerConfiguration; throw CompressionFailure.configurationUnsupported }; reader.add(output)
        if let seconds { reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600_000)) }
        lock.withLock { readers.append(reader) }
        guard reader.startReading() else { diagnostic = .readerConfiguration; try check(); throw CompressionFailure.configurationUnsupported }
        return (reader, output)
    }
    private func finished(_ reader: AVAssetReader) throws {
        defer { lock.withLock { readers.removeAll { $0 === reader } } }
        try check(); guard reader.status == .completed else { throw CompressionFailure.exportFailed }
    }
    private func ensureSpace(_ directory: URL) throws {
        if let capacity = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           capacity < 32 * 1024 * 1024 { throw CompressionFailure.insufficientDiskSpace }
    }
    /// Measures compressed VIDEO payload across the entire source, including for
    /// preview. Audio/container bytes never inflate the target video bitrate.
    private func scan() throws {
        let (scan, output) = try reader(asset: context.asset, track: context.video, decoded: false)
        while let sample = output.copyNextSampleBuffer() {
            try check(); advance()
            let size = CMSampleBufferGetTotalSampleSize(sample)
            if CMSampleBufferGetNumSamples(sample) == 0 {
                guard size == 0, CMSampleBufferGetDuration(sample).isNumeric, CMSampleBufferGetDuration(sample).seconds == 0 else { diagnostic = .sourceFormatChanged; throw CompressionFailure.unsupportedFormat }
                continue // AVAssetReader boundary marker: no encoded frame or duration.
            }
            if let format = CMSampleBufferGetFormatDescription(sample) {
                guard CMFormatDescriptionEqual(format, otherFormatDescription: context.format) else { diagnostic = .sourceFormatChanged; throw CompressionFailure.unsupportedFormat }
            } else {
                // Empty timing samples have no codec format/payload. The track's
                // fixed format still applies; decoded presentation is validated.
                guard size == 0, CMSampleBufferGetPresentationTimeStamp(sample).isNumeric, CMSampleBufferGetPresentationTimeStamp(sample).seconds.isFinite else { diagnostic = .sourceFormatChanged; throw CompressionFailure.unsupportedFormat }
            }
            guard size >= 0, videoBytes <= Int64.max - Int64(size) else { diagnostic = .invalidPayloadSize; throw CompressionFailure.unsupportedFormat }
            videoBytes += Int64(size); wholeFrames += CMSampleBufferGetNumSamples(sample)
            guard wholeFrames <= 120_000 else { diagnostic = .sampleLimit; throw CompressionFailure.unsupportedFormat }
        }
        try finished(scan)
        diagnostic = .invalidObservedRate
        let fps = try Self.videoFrameRate(frames:wholeFrames,videoDuration:context.videoDuration)
        observedVideoFPS = fps
        diagnostic = .bitrateBelowFloor
        target = try Self.targetBitrate(videoPayloadBytes: videoBytes, duration: context.videoDuration, width: context.width, height: context.height, fps: fps, hdr: context.hdr, profile: profile)
    }
    static func videoFrameRate(frames: Int,videoDuration: Double) throws -> Double {
        guard frames > 0, videoDuration.isFinite, videoDuration > 0 else { throw CompressionFailure.unsupportedFormat }
        let fps = Double(frames)/videoDuration
        guard fps.isFinite, fps <= 60.1 else { throw CompressionFailure.unsupportedFormat }
        return fps
    }
    static func targetBitrate(videoPayloadBytes: Int64, duration: Double, width: Int, height: Int, fps: Double, hdr: Bool, profile: CompressionProfile) throws -> Int {
        guard videoPayloadBytes > 0, duration.isFinite, duration > 0, fps.isFinite, fps > 0 else { throw CompressionFailure.unsupportedFormat }
        let source = Double(videoPayloadBytes) * 8 / duration
        let candidate = floor(source * profile.bitrateRatio)
        // Pixel-rate heuristics can reject an ordinary camera source before any
        // quality measurement. The native quality proof authorizes the candidate.
        let floorRate = Double(hdr ? 1_500_000 : 1_000_000)
        guard candidate.isFinite, candidate <= Double(Int32.max), candidate >= floorRate else { throw CompressionFailure.alreadyEfficient }
        return Int(candidate)
    }
    func encode(to url: URL, progress: @escaping @Sendable (Double) -> Void) throws -> CompressionExportedFile {
        let timer = watch(seconds: operationTimeLimit ?? min(7200, max(120, context.duration * 4))); defer { timer.cancel() }
        try scan(); try check(); try ensureSpace(url.deletingLastPathComponent())
        diagnostic = .writerConfiguration
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        lock.withLock { self.writer = writer }; outputURL = url
        var settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: context.width, AVVideoHeightKey: context.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: target,
                AVVideoExpectedSourceFrameRateKey: observedVideoFPS,
                AVVideoProfileLevelKey: context.hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : kVTProfileLevel_HEVC_Main_AutoLevel as String]]
        if let color = context.color, let transfer = color.transfer, let primaries = color.primaries, let matrix = color.matrix {
            settings[AVVideoColorPropertiesKey] = [AVVideoTransferFunctionKey: transfer, AVVideoColorPrimariesKey: primaries, AVVideoYCbCrMatrixKey: matrix]
        }
        diagnostic = .writerSettingsUnsupported
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw CompressionFailure.configurationUnsupported }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings, sourceFormatHint: context.format)
        videoInput.transform = context.transform; videoInput.expectsMediaDataInRealTime = false
        diagnostic = .writerInputUnsupported
        guard writer.canAdd(videoInput) else { throw CompressionFailure.configurationUnsupported }; writer.add(videoInput)
        let (videoReader, videoOutput) = try reader(asset: context.asset, track: context.video, decoded: true, seconds: segment)
        var audioReader: AVAssetReader?, audioOutput: AVAssetReaderTrackOutput?, audioInput: AVAssetWriterInput?
        if let audio = context.audio {
            let pair = try reader(asset: context.asset, track: audio, decoded: false, seconds: segment)
            audioReader = pair.0; audioOutput = pair.1
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint:context.audioFormat)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw CompressionFailure.unsupportedFormat }; writer.add(input); audioInput = input
        }
        var metadataPipes: [(reader:AVAssetReader, output:AVAssetReaderTrackOutput, input:AVAssetWriterInput, done:Bool)] = []
        for metadata in context.metadata {
            diagnostic = .metadataPreservation
            let input = AVAssetWriterInput(mediaType:.metadata,outputSettings:nil,sourceFormatHint:metadata.format)
            input.mediaTimeScale = metadata.timeScale; input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw CompressionFailure.metadataPreservationUnsupported }
            writer.add(input)
            for association in metadata.associations {
                guard input.canAddTrackAssociation(withTrackOf:videoInput,type:association) else { throw CompressionFailure.metadataPreservationUnsupported }
                input.addTrackAssociation(withTrackOf:videoInput,type:association)
            }
            let pair = try reader(asset:context.asset,track:metadata.track,decoded:false,seconds:segment)
            metadataPipes.append((pair.0,pair.1,input,false))
        }
        diagnostic = .writerStartFailed
        guard writer.startWriting() else { throw CompressionFailure.configurationUnsupported }
        writer.startSession(atSourceTime: .zero)
        var videoDone = false, audioDone = audioInput == nil, count = 0
        while !videoDone || !audioDone || metadataPipes.contains(where:{ !$0.done }) {
            try check()
            guard writer.status == .writing else { throw CompressionFailure.exportFailed }
            var advanced = false
            if !videoDone && videoInput.isReadyForMoreMediaData {
                if let sample = videoOutput.copyNextSampleBuffer() {
                    guard let buffer = CMSampleBufferGetImageBuffer(sample), CVPixelBufferGetPixelFormatType(buffer) == (context.hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) else { throw CompressionFailure.colorPreservationFailed }
                    guard Self.bufferColorMatches(buffer,expected:context.color) else { diagnostic = .colorSignalling; throw CompressionFailure.colorPreservationFailed }
                    for (key,value) in context.staticMetadata { CVBufferSetAttachment(buffer, key as CFString, value as CFData, .shouldPropagate) }
                    diagnostic = .videoAppend
                    guard videoInput.append(sample) else { throw CompressionFailure.configurationUnsupported }
                    count += 1; if count % 64 == 0 { try ensureSpace(url.deletingLastPathComponent()) }
                    progress(min(0.90, max(0, CMSampleBufferGetPresentationTimeStamp(sample).seconds / segment * 0.90)))
                } else { try finished(videoReader); videoInput.markAsFinished(); videoDone = true }
                advanced = true
            }
            if !audioDone, let input = audioInput, let output = audioOutput, input.isReadyForMoreMediaData {
                if let sample = try Self.nextMediaSample(output) {
                    diagnostic = .audioAppend
                    guard input.append(sample) else { throw CompressionFailure.unsupportedFormat }
                } else { if let audioReader { try finished(audioReader) }; input.markAsFinished(); audioDone = true }
                advanced = true
            }
            for index in metadataPipes.indices where !metadataPipes[index].done && metadataPipes[index].input.isReadyForMoreMediaData {
                diagnostic = .metadataPreservation
                if let sample = try Self.nextMediaSample(metadataPipes[index].output) {
                    guard metadataPipes[index].input.append(sample) else { throw CompressionFailure.metadataPreservationUnsupported }
                } else {
                    try finished(metadataPipes[index].reader); metadataPipes[index].input.markAsFinished(); metadataPipes[index].done = true
                }
                advanced = true
            }
            if advanced { advance() } else { Thread.sleep(forTimeInterval: 0.002) }
        }
        writer.endSession(atSourceTime: CMTime(seconds: segment, preferredTimescale: 600_000))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        while done.wait(timeout: .now() + 0.05) == .timedOut { try check() }
        try check(); guard writer.status == .completed else { throw CompressionFailure.exportFailed }
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? 0
        guard bytes > 0 else { throw CompressionFailure.invalidOutput }
        return .init(url: url, bytes: bytes)
    }

    func validate(file: CompressionExportedFile) async throws -> CompressionEncodingProof {
        diagnostic = .technicalValidation
        guard outputURL == file.url else { throw CompressionFailure.qualityUnverified }
        let asset = AVURLAsset(url: file.url)
        let color = try await VideoCompressionAdapter.describe(asset).color
        let output = try await Self.prepare(asset: asset, color: color)
        guard output.width == context.width, output.height == context.height,
              Self.sameTransform(output.transform, context.transform),
              CompressionColorMetadata.preservesKnownRange(source: context.color, output: color),
              output.staticMetadata == context.staticMetadata,
              Self.sameKnownColor(context.color,output.color),
              (output.audio != nil) == (context.audio != nil),
              Self.encodedDepth(output.format) == (context.hdr ? 10 : 8) else { throw CompressionFailure.colorPreservationFailed }
        if context.hdr {
            let atoms = CMFormatDescriptionGetExtension(output.format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Data]
            guard let hvcc = atoms?["hvcC"], hvcc.count > 18, hvcc[1] & 31 == 2, hvcc[18] & 7 == 2 else { throw CompressionFailure.colorPreservationFailed }
        }
        return try await Task.detached(priority: .utility) { [self] in try compare(output: output) }.value
    }
    static func bufferColorMatches(_ buffer: CVPixelBuffer,expected: CompressionColorMetadata?) -> Bool {
        guard let expected else { return true }
        for (key,value) in [(kCVImageBufferTransferFunctionKey,expected.transfer),(kCVImageBufferColorPrimariesKey,expected.primaries),(kCVImageBufferYCbCrMatrixKey,expected.matrix)] {
            if let value, CVBufferCopyAttachment(buffer,key,nil) as? String != value { return false }
        }
        return true
    }
    static func sameKnownColor(_ source: CompressionColorMetadata?, _ output: CompressionColorMetadata?) -> Bool {
        guard let source else { return output?.isHDR != true }
        guard let output, source.dynamicRange == output.dynamicRange else { return false }
        return (source.transfer == nil || source.transfer == output.transfer) && (source.primaries == nil || source.primaries == output.primaries) && (source.matrix == nil || source.matrix == output.matrix)
    }
    static func sameTransform(_ a: CGAffineTransform, _ b: CGAffineTransform) -> Bool {
        zip([a.a,a.b,a.c,a.d,a.tx,a.ty],[b.a,b.b,b.c,b.d,b.tx,b.ty]).allSatisfy { abs($0-$1) <= 0.0001 }
    }
    private func compare(output: Context) throws -> CompressionEncodingProof {
        let timer = watch(seconds: 60); defer { timer.cancel() }
        let expectedEnd = min(segment,CMTimeRangeGetEnd(context.videoTimeRange).seconds)
        let actualEnd = min(segment,CMTimeRangeGetEnd(output.videoTimeRange).seconds)
        guard expectedEnd.isFinite, actualEnd.isFinite,
              abs(context.videoTimeRange.start.seconds-output.videoTimeRange.start.seconds) <= 1.0/60000,
              abs(expectedEnd-actualEnd) <= 1.0/60000 else { throw CompressionFailure.qualityUnverified }
        let (sr, so) = try reader(asset: context.asset, track: context.video, decoded: true, seconds: segment)
        let (or, oo) = try reader(asset: output.asset, track: output.video, decoded: true, seconds: segment)
        var source = so.copyNextSampleBuffer(), copy = oo.copyNextSampleBuffer()
        var count = 0, lastPTS = -Double.infinity, quality: [CompressionFrameQuality] = []
        var sourceHash = SHA256(), outputHash = SHA256(), targetIndex = 0
        let positions = [0.05,0.20,0.35,0.50,0.65,0.80,0.95].map { $0 * segment }
        while let a = source, let b = copy {
            try check(); advance()
            let ta = CMSampleBufferGetPresentationTimeStamp(a), tb = CMSampleBufferGetPresentationTimeStamp(b)
            let tick = max(1.0 / Double(max(1,ta.timescale)), 1.0 / 600_000)
            guard ta.isNumeric, tb.isNumeric, ta.seconds.isFinite, tb.seconds.isFinite,
                  ta.seconds > lastPTS, abs(ta.seconds-tb.seconds) <= tick,
                  count < 120_000 else { throw CompressionFailure.qualityUnverified }
            lastPTS = ta.seconds
            let nextSource = so.copyNextSampleBuffer(), nextCopy = oo.copyNextSampleBuffer()
            let endA = nextSource.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? expectedEnd
            let endB = nextCopy.map { CMSampleBufferGetPresentationTimeStamp($0).seconds } ?? actualEnd
            guard endA.isFinite, endB.isFinite, endA > ta.seconds, abs(endA-endB) <= tick else { throw CompressionFailure.qualityUnverified }
            let durationA = CMSampleBufferGetDuration(a), durationB = CMSampleBufferGetDuration(b)
            let da = durationA.isNumeric && durationA.seconds > 0 ? min(durationA.seconds,expectedEnd-ta.seconds) : endA-ta.seconds
            let db = durationB.isNumeric && durationB.seconds > 0 ? min(durationB.seconds,actualEnd-tb.seconds) : endB-tb.seconds
            guard da.isFinite, db.isFinite, da > 0, db > 0, abs(da-db) <= tick else { throw CompressionFailure.qualityUnverified }
            sourceHash.update(data: Data("\(Int64((ta.seconds*600_000).rounded())):\(Int64((endA*600_000).rounded()));".utf8))
            outputHash.update(data: Data("\(Int64((tb.seconds*600_000).rounded())):\(Int64((endB*600_000).rounded()));".utf8))
            let upper = nextSource == nil ? segment : (ta.seconds + endA) / 2
            var selected = false
            while targetIndex < positions.count && positions[targetIndex] <= upper { selected = true; targetIndex += 1 }
            if selected {
                guard let original = CMSampleBufferGetImageBuffer(a), let encoded = CMSampleBufferGetImageBuffer(b) else { throw CompressionFailure.qualityUnverified }
                guard Self.bufferColorMatches(original,expected:context.color), Self.bufferColorMatches(encoded,expected:output.color) else { diagnostic = .colorSignalling; throw CompressionFailure.colorPreservationFailed }
                let metric = try NativeVideoQuality.compare(original, encoded, time: ta.seconds)
                quality.append(metric)
            }
            count += 1; source = nextSource; copy = nextCopy
        }
        guard source == nil, copy == nil, count > 0, targetIndex == positions.count, !quality.isEmpty else { throw CompressionFailure.qualityUnverified }
        try finished(sr); try finished(or)
        diagnostic = .pictureQuality
        guard quality.allSatisfy(\.passes) else { throw CompressionFailure.qualityFailed }
        diagnostic = .audioValidation
        let audioDigest = try compareAudio(output: output)
        diagnostic = .metadataPreservation
        let metadataProof = try metadataDigests(context)
        guard metadataProof == (try metadataDigests(output)) else { throw CompressionFailure.metadataPreservationUnsupported }
        diagnostic = .complete
        let videoDigest = try packetDigest(asset:output.asset,track:output.video)
        return CompressionEncodingProof(sourceVideoBitrate: Double(videoBytes)*8/context.videoDuration, targetVideoBitrate: target,
            requestedRatio: profile.bitrateRatio, width: context.width, height: context.height, bitDepth: context.hdr ? 10 : 8,
            frameCount: count, segmentDuration: segment, sourceModificationIdentity: identity,
            sourceTimingDigest: sourceHash.finalize().map { String(format:"%02x",$0) }.joined(),
            outputTimingDigest: outputHash.finalize().map { String(format:"%02x",$0) }.joined(), audioPayloadDigest: audioDigest, quality: quality, videoSampleDigest:videoDigest, technicalFormatDigest:try Self.technicalDigest(output), metadataTrackDigests:metadataProof)
    }
    private func compareAudio(output: Context) throws -> String? {
        guard let original = context.audio else { guard output.audio == nil else { throw CompressionFailure.qualityUnverified }; return nil }
        guard let encoded = output.audio else { throw CompressionFailure.qualityUnverified }
        let (sr,so) = try reader(asset: context.asset, track: original, decoded: false, seconds: segment)
        let (or,oo) = try reader(asset: output.asset, track: encoded, decoded: false, seconds: segment)
        var sourceCursor = MediaPacketCursor(output:so), outputCursor = MediaPacketCursor(output:oo)
        var source = try sourceCursor.next(), copy = try outputCursor.next(), digest = SHA256(), count = 0
        while let sourcePacket = source, let outputPacket = copy {
            let a = sourcePacket.sample, b = outputPacket.sample
            try check(); advance()
            audioDifference = .init(packet:count,sourcePTS:CMSampleBufferGetPresentationTimeStamp(a).seconds,outputPTS:CMSampleBufferGetPresentationTimeStamp(b).seconds,
                sourceDuration:CMSampleBufferGetDuration(a).seconds,outputDuration:CMSampleBufferGetDuration(b).seconds,
                sourceTrimStart:sourcePacket.trimStart,outputTrimStart:outputPacket.trimStart,
                sourceTrimEnd:sourcePacket.trimEnd,outputTrimEnd:outputPacket.trimEnd,
                sourceBytes:CMSampleBufferGetTotalSampleSize(a),outputBytes:CMSampleBufferGetTotalSampleSize(b))
            diagnostic = .audioFormat
            guard let af = CMSampleBufferGetFormatDescription(a), let bf = CMSampleBufferGetFormatDescription(b), CMFormatDescriptionEqual(af,otherFormatDescription:bf) else { throw CompressionFailure.qualityUnverified }
            diagnostic = .audioSampleCount
            guard CMSampleBufferGetNumSamples(a) == CMSampleBufferGetNumSamples(b) else { throw CompressionFailure.qualityUnverified }
            diagnostic = .audioPTS
            guard abs(CMSampleBufferGetPresentationTimeStamp(a).seconds-CMSampleBufferGetPresentationTimeStamp(b).seconds) <= 1.0/44100 else { throw CompressionFailure.qualityUnverified }
            diagnostic = .audioDuration
            guard abs(CMSampleBufferGetDuration(a).seconds-CMSampleBufferGetDuration(b).seconds) <= 1.0/44100 else { throw CompressionFailure.qualityUnverified }
            diagnostic = .audioTrimStart
            guard abs(sourcePacket.trimStart-outputPacket.trimStart) <= 1.0/44100 else { throw CompressionFailure.qualityUnverified }
            diagnostic = .audioTrimEnd
            guard abs(sourcePacket.trimEnd-outputPacket.trimEnd) <= 1.0/44100 else { throw CompressionFailure.qualityUnverified }
            let originalBytes = try Self.payload(a), copiedBytes = try Self.payload(b)
            diagnostic = .audioPayload
            guard originalBytes == copiedBytes else { throw CompressionFailure.qualityUnverified }
            digest.update(data: Self.packetTiming(b,trimStart:outputPacket.trimStart,trimEnd:outputPacket.trimEnd)); digest.update(data: copiedBytes); count += 1
            guard count <= 2_000_000 else { throw CompressionFailure.unsupportedFormat }
            source = try sourceCursor.next(); copy = try outputCursor.next()
        }
        diagnostic = .audioPacketCount
        guard source == nil, copy == nil, count > 0 else { throw CompressionFailure.qualityUnverified }
        try finished(sr); try finished(or)
        return digest.finalize().map { String(format:"%02x",$0) }.joined()
    }
    private func packetDigest(asset: AVAsset,track: AVAssetTrack) throws -> String {
        let (reader,output) = try self.reader(asset:asset,track:track,decoded:false,seconds:segment)
        var digest = SHA256(), count = 0, cursor = MediaPacketCursor(output:output)
        while let packet = try cursor.next() {
            let sample = packet.sample
            try check(); advance(); count += 1
            guard count <= 2_000_000 else { throw CompressionFailure.qualityUnverified }
            digest.update(data:Self.packetTiming(sample,trimStart:packet.trimStart,trimEnd:packet.trimEnd)); digest.update(data:try Self.payload(sample))
        }
        try finished(reader)
        guard count > 0 else { throw CompressionFailure.qualityUnverified }
        return digest.finalize().map { String(format:"%02x",$0) }.joined()
    }
    private static func packetTiming(_ sample: CMSampleBuffer,trimStart: Double? = nil,trimEnd: Double? = nil) -> Data {
        func time(_ time: CMTime) -> String { time.isNumeric && time.seconds.isFinite ? String(Int64((time.seconds*600_000).rounded())) : "invalid" }
        return Data("\(CMSampleBufferGetNumSamples(sample)):\(time(CMSampleBufferGetPresentationTimeStamp(sample))):\(time(CMSampleBufferGetDecodeTimeStamp(sample))):\(time(CMSampleBufferGetDuration(sample))):\(trimStart ?? trim(sample,key:kCMSampleBufferAttachmentKey_TrimDurationAtStart)):\(trimEnd ?? trim(sample,key:kCMSampleBufferAttachmentKey_TrimDurationAtEnd));".utf8)
    }
    static func verifiesSavedAsset(_ asset: AVAsset, color: CompressionColorMetadata?, proof: CompressionEncodingProof) async -> Bool {
        guard proof.verifiesQuality, let expectedDigest = proof.videoSampleDigest else { return false }
        do {
            let context = try await prepare(asset:asset,color:color)
            guard context.width == proof.width, context.height == proof.height, encodedDepth(context.format) == proof.bitDepth,
                  try matchesTechnicalProof(context,proof:proof),
                  abs(context.duration-proof.segmentDuration) <= 0.25 else { return false }
            let worker = ControlledVideoEncoder(context:context,profile:.balanced,identity:proof.sourceModificationIdentity,segment:proof.segmentDuration)
            return try await Task.detached(priority:.utility) {
                let timer = worker.watch(seconds:60); defer { timer.cancel() }
                guard try worker.packetDigest(asset:context.asset,track:context.video) == expectedDigest else { return false }
                guard let metadata = proof.metadataTrackDigests, try worker.metadataDigests(context) == metadata else { return false }
                if let audio = context.audio { guard let digest = proof.audioPayloadDigest else { return false }; return try worker.packetDigest(asset:asset,track:audio) == digest }
                return proof.audioPayloadDigest == nil
            }.value
        } catch { return false }
    }
    static func matchesTechnicalProof(_ context: Context,proof: CompressionEncodingProof) throws -> Bool {
        guard let digest = proof.technicalFormatDigest else { return false }
        return try technicalDigest(context) == digest
    }
    /// Binds interpretation as well as compressed payload: rotation/crop/range,
    /// codec configuration, static HDR signaling and audio ASBD/layout/cookie.
    static func technicalDigest(_ context: Context) throws -> String {
        let t = context.transform
        let values = [t.a,t.b,t.c,t.d,t.tx,t.ty].map(Double.init)
        guard values.allSatisfy({ $0.isFinite && abs($0) < Double(Int64.max)/10000 }) else { throw CompressionFailure.qualityUnverified }
        let atoms = CMFormatDescriptionGetExtension(context.format,extensionKey:kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String:Data] ?? [:]
        let extensions = CMFormatDescriptionGetExtensions(context.format).map { $0 as NSDictionary } ?? NSDictionary()
        let fields: [String:Any] = ["width":context.width,"height":context.height,"transform":values.map { Int64(($0*10000).rounded()) },
            "codec":CMFormatDescriptionGetMediaSubType(context.format),"hevcConfiguration":atoms["hvcC"]?.base64EncodedString() ?? "absent",
            "rangeFull":(extensions[kCMFormatDescriptionExtension_FullRangeVideo] as? NSNumber)?.boolValue ?? false,
            "colorRange":context.color?.dynamicRange.rawValue ?? "unknown","transfer":context.color?.transfer ?? "absent",
            "primaries":context.color?.primaries ?? "absent","matrix":context.color?.matrix ?? "absent",
            "staticHDR":context.staticMetadata.mapValues { $0.base64EncodedString() },"audio":try audioCanonical(context.audioFormat),
            "metadataFormats":try context.metadata.map { try metadataFormatDigest($0) }.sorted()]
        let data = try JSONSerialization.data(withJSONObject:fields,options:[.sortedKeys])
        return SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }
    /// Sorted format/content multiset: AVFoundation may renumber/reorder tracks.
    /// Long single metadata samples are compared over their effective clip range.
    private func metadataDigests(_ context: Context) throws -> [String] {
        try context.metadata.map { metadata in
            var digest = SHA256()
            let fields:[String:Any] = ["format":try Self.metadataFormatDigest(metadata),
                "start":try Self.metadataTick(metadata.range.start.seconds),
                "end":try Self.metadataTick(min(segment,CMTimeRangeGetEnd(metadata.range).seconds))]
            digest.update(data:try JSONSerialization.data(withJSONObject:fields,options:.sortedKeys))
            let (reader,output) = try self.reader(asset:context.asset,track:metadata.track,decoded:false,seconds:segment)
            var count = 0
            while let sample = try Self.nextMediaSample(output) {
                try check(); advance(); count += CMSampleBufferGetNumSamples(sample)
                guard count <= 120_000, let format = CMSampleBufferGetFormatDescription(sample), CMFormatDescriptionEqual(format,otherFormatDescription:metadata.format) else { throw CompressionFailure.metadataPreservationUnsupported }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample), duration = CMSampleBufferGetDuration(sample)
                let trimStart = Self.trim(sample,key:kCMSampleBufferAttachmentKey_TrimDurationAtStart), trimEnd = Self.trim(sample,key:kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
                guard pts.isNumeric, duration.isNumeric, pts.seconds.isFinite, duration.seconds.isFinite,
                      duration.seconds > 0, trimStart.isFinite, trimEnd.isFinite, trimStart >= 0, trimEnd >= 0 else { throw CompressionFailure.metadataPreservationUnsupported }
                let start = max(0,pts.seconds+trimStart), end = min(segment,pts.seconds+duration.seconds-trimEnd)
                guard end > start else { throw CompressionFailure.metadataPreservationUnsupported }
                func tick(_ value:Double) throws -> Int64 { try Self.metadataTick(value) }
                let dts = CMSampleBufferGetDecodeTimeStamp(sample)
                let decode = dts.isNumeric ? String(try tick(dts.seconds)) : "invalid"
                // MOV writers may move a terminal edit trim from a sample
                // attachment into its stored duration. Compare the same effective
                // track/preview interval rather than that container representation.
                let clippedDuration = min(duration.seconds,min(segment,CMTimeRangeGetEnd(metadata.range).seconds)-pts.seconds)
                let effectiveTrimEnd = max(0,pts.seconds+clippedDuration-end)
                let bytes = try Self.payload(sample)
                digest.update(data:Data("\(CMSampleBufferGetNumSamples(sample)):\(bytes.count):\(try tick(pts.seconds)):\(try tick(clippedDuration)):\(try tick(trimStart)):\(try tick(effectiveTrimEnd)):\(try tick(start)):\(try tick(end)):\(decode);".utf8))
                digest.update(data:bytes)
            }
            try finished(reader)
            guard count > 0 else { throw CompressionFailure.metadataPreservationUnsupported }
            return digest.finalize().map { String(format:"%02x",$0) }.joined()
        }.sorted()
    }
    private static func metadataFormatDigest(_ metadata: MetadataTrack) throws -> String {
        func canonical(_ value: Any) throws -> Any {
            if let data = value as? Data { return ["data":data.base64EncodedString()] }
            if let dictionary = value as? [String:Any] { return try dictionary.mapValues { try canonical($0) } }
            if let array = value as? [Any] { return try array.map { try canonical($0) } }
            if value is String || value is NSNumber { return value }
            throw CompressionFailure.metadataPreservationUnsupported
        }
        let extensions = CMFormatDescriptionGetExtensions(metadata.format) as? [String:Any] ?? [:]
        let fields:[String:Any] = ["format":try canonical(extensions),"subtype":CMFormatDescriptionGetMediaSubType(metadata.format),"associations":metadata.associations]
        let data = try JSONSerialization.data(withJSONObject:fields,options:.sortedKeys)
        guard data.count <= 1_048_576 else { throw CompressionFailure.metadataPreservationUnsupported }
        return SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }
    private static func metadataTick(_ seconds: Double) throws -> Int64 {
        guard seconds.isFinite, abs(seconds) < Double(Int64.max)/600_000 - 1 else { throw CompressionFailure.metadataPreservationUnsupported }
        return Int64((seconds*600_000).rounded())
    }
    private static func audioCanonical(_ format: CMFormatDescription?) throws -> [String:Any] {
        guard let format else { return ["present":false] }
        guard let pointer = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { throw CompressionFailure.qualityUnverified }
        let value = pointer.pointee
        guard value.mSampleRate.isFinite, value.mSampleRate > 0 else { throw CompressionFailure.qualityUnverified }
        var cookieSize = 0, layoutSize = 0
        let cookie = CMAudioFormatDescriptionGetMagicCookie(format,sizeOut:&cookieSize)
        let layout = CMAudioFormatDescriptionGetChannelLayout(format,sizeOut:&layoutSize)
        guard cookieSize >= 0, cookieSize <= 1_048_576, layoutSize >= 0, layoutSize <= 1_048_576,
              cookieSize == 0 || cookie != nil, layoutSize == 0 || layout != nil else { throw CompressionFailure.qualityUnverified }
        return ["present":true,"rate":value.mSampleRate,"format":value.mFormatID,"flags":value.mFormatFlags,
            "bytesPerPacket":value.mBytesPerPacket,"framesPerPacket":value.mFramesPerPacket,"bytesPerFrame":value.mBytesPerFrame,
            "channels":value.mChannelsPerFrame,"bits":value.mBitsPerChannel,
            "cookie":cookie.map { Data(bytes:$0,count:cookieSize).base64EncodedString() } ?? "absent",
            "layout":layout.map { Data(bytes:$0,count:layoutSize).base64EncodedString() } ?? "absent"]
    }
    private struct MediaPacket {
        let sample: CMSampleBuffer
        let trimStart: Double
        let trimEnd: Double
    }
    /// Readers may batch 10 or 50 AAC packets into different CMSampleBuffers.
    /// Normalize one compressed packet at a time, retaining only the current batch.
    private struct MediaPacketCursor {
        let output: AVAssetReaderTrackOutput
        var batch: CMSampleBuffer?
        var index = 0
        mutating func next() throws -> MediaPacket? {
            if batch == nil || index >= CMSampleBufferGetNumSamples(batch!) {
                batch = try ControlledVideoEncoder.nextMediaSample(output); index = 0
            }
            guard let batch else { return nil }
            let count = CMSampleBufferGetNumSamples(batch)
            let batchDuration = CMSampleBufferGetDuration(batch).seconds
            let startTrim = ControlledVideoEncoder.trim(batch,key:kCMSampleBufferAttachmentKey_TrimDurationAtStart)
            let endTrim = ControlledVideoEncoder.trim(batch,key:kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
            guard batchDuration.isFinite, batchDuration > 0, startTrim.isFinite, endTrim.isFinite,
                  startTrim >= 0, endTrim >= 0, startTrim+endTrim <= batchDuration+1e-9 else { throw CompressionFailure.qualityUnverified }
            if count == 1 {
                self.batch = nil
                return .init(sample:batch,trimStart:startTrim,trimEnd:endTrim)
            }
            var sample: CMSampleBuffer?
            guard CMSampleBufferCopySampleBufferForRange(allocator:kCFAllocatorDefault,sampleBuffer:batch,sampleRange:CFRange(location:index,length:1),sampleBufferOut:&sample) == noErr, let sample else { throw CompressionFailure.qualityUnverified }
            index += 1
            let relativeStart = CMSampleBufferGetPresentationTimeStamp(sample).seconds-CMSampleBufferGetPresentationTimeStamp(batch).seconds
            let duration = CMSampleBufferGetDuration(sample).seconds, totalDuration = CMSampleBufferGetDuration(batch).seconds
            guard relativeStart.isFinite, duration.isFinite, duration > 0, totalDuration.isFinite else { throw CompressionFailure.qualityUnverified }
            let start = max(0,min(duration,startTrim-relativeStart))
            let end = max(0,min(duration,endTrim-(totalDuration-relativeStart-duration)))
            return .init(sample:sample,trimStart:start,trimEnd:end)
        }
    }
    private static func nextMediaSample(_ output: AVAssetReaderTrackOutput) throws -> CMSampleBuffer? {
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { return sample }
            guard CMSampleBufferGetTotalSampleSize(sample) == 0, CMSampleBufferGetDuration(sample).isNumeric, CMSampleBufferGetDuration(sample).seconds == 0 else { throw CompressionFailure.unsupportedFormat }
        }
        return nil
    }
    private static func trim(_ sample: CMSampleBuffer,key: CFString) -> Double {
        guard let value = CMGetAttachment(sample,key:key,attachmentModeOut:nil) as? [String:Any] else { return 0 }
        let time = CMTimeMakeFromDictionary(value as CFDictionary)
        return time.isNumeric ? time.seconds : .infinity
    }
    private static func payload(_ sample: CMSampleBuffer) throws -> Data {
        guard let block = CMSampleBufferGetDataBuffer(sample) else {
            guard CMSampleBufferGetTotalSampleSize(sample) == 0 else { throw CompressionFailure.qualityUnverified }; return Data()
        }
        let size = CMBlockBufferGetDataLength(block)
        if size == 0 { return Data() }
        guard size > 0, size <= 16 * 1024 * 1024 else { throw CompressionFailure.qualityUnverified }
        var data = Data(count:size)
        let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:size,destination:$0.baseAddress!) }
        guard status == kCMBlockBufferNoErr else { throw CompressionFailure.qualityUnverified }; return data
    }
}

/// Full-raster nonlinear Y′ samples, not sRGB thumbnails or a perceptual HDR
/// guarantee. SSIM uses explicit 8×8 uniform windows, matching spike calibration.
enum NativeVideoQuality {
    static func compare(_ a: CVPixelBuffer, _ b: CVPixelBuffer, time: Double) throws -> CompressionFrameQuality {
        let format = CVPixelBufferGetPixelFormatType(a), width = CVPixelBufferGetWidth(a), height = CVPixelBufferGetHeight(a)
        guard CVPixelBufferGetPixelFormatType(b) == format, CVPixelBufferGetWidth(b) == width, CVPixelBufferGetHeight(b) == height,
              [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange].contains(format),
              CVPixelBufferGetPlaneCount(a) == 2, CVPixelBufferGetPlaneCount(b) == 2 else { throw CompressionFailure.qualityUnverified }
        let ten = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        CVPixelBufferLockBaseAddress(a,.readOnly); CVPixelBufferLockBaseAddress(b,.readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a,.readOnly); CVPixelBufferUnlockBaseAddress(b,.readOnly) }
        guard let ay = CVPixelBufferGetBaseAddressOfPlane(a,0), let by = CVPixelBufferGetBaseAddressOfPlane(b,0),
              let ac = CVPixelBufferGetBaseAddressOfPlane(a,1), let bc = CVPixelBufferGetBaseAddressOfPlane(b,1) else { throw CompressionFailure.qualityUnverified }
        let asy = CVPixelBufferGetBytesPerRowOfPlane(a,0), bsy = CVPixelBufferGetBytesPerRowOfPlane(b,0)
        let asc = CVPixelBufferGetBytesPerRowOfPlane(a,1), bsc = CVPixelBufferGetBytesPerRowOfPlane(b,1)
        func code(_ base: UnsafeMutableRawPointer, _ stride: Int, _ x: Int, _ y: Int) -> Double {
            ten ? Double(base.assumingMemoryBound(to:UInt16.self)[y*stride/2+x] >> 6) : Double(base.assumingMemoryBound(to:UInt8.self)[y*stride+x])
        }
        let offset = ten ? 64.0 : 16.0, scale = ten ? 876.0 : 219.0
        var error = 0.0, totalA = 0.0, totalB = 0.0, squareA = 0.0, squareB = 0.0, ssim = 0.0, windows = 0, newClipped = 0
        for oy in stride(from:0,to:height,by:8) { for ox in stride(from:0,to:width,by:8) {
            var n = 0.0, x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
            for py in oy..<min(height,oy+8) { for px in ox..<min(width,ox+8) {
                let av = (code(ay,asy,px,py)-offset)/scale, bv = (code(by,bsy,px,py)-offset)/scale
                error += (av-bv)*(av-bv); totalA += av; totalB += bv; squareA += av*av; squareB += bv*bv
                if av > 0.02 && av < 0.98 && (bv <= 0 || bv >= 1) { newClipped += 1 }
                n += 1; x += av; y += bv; xx += av*av; yy += bv*bv; xy += av*bv
            } }
            x /= n; y /= n
            let vx = max(0,xx/n-x*x), vy = max(0,yy/n-y*y), cov = xy/n-x*y
            ssim += ((2*x*y+0.0001)*(2*cov+0.0009))/((x*x+y*y+0.0001)*(vx+vy+0.0009)); windows += 1
        } }
        let n = Double(width*height), varianceA = max(0,squareA/n-pow(totalA/n,2)), varianceB = max(0,squareB/n-pow(totalB/n,2))
        var u = 0.0, v = 0.0
        for y in 0..<(height/2) { for x in stride(from:0,to:width,by:2) {
            u += abs(code(ac,asc,x,y)-code(bc,bsc,x,y)); v += abs(code(ac,asc,x+1,y)-code(bc,bsc,x+1,y))
        } }
        let chromaScale = (ten ? 896.0 : 224.0) * Double(width*height/4)
        let mae = max(u/chromaScale,v/chromaScale)
        guard error.isFinite, ssim.isFinite, mae.isFinite else { throw CompressionFailure.qualityUnverified }
        return .init(presentationSeconds:time,lumaPSNR:error == 0 ? 999 : -10*log10(error/n),lumaSSIM:ssim/Double(windows),chromaMAE:mae,
                     detailPreserved:(varianceA <= 0.0001 || varianceB >= varianceA*0.5) && Double(newClipped)/n <= 0.01)
    }
}
