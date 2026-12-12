@preconcurrency import AVFoundation
import AudioToolbox
import CryptoKit
import Photos
import UIKit
import VideoToolbox
import XCTest
@testable import ClearKeep

@MainActor
final class CompressionAdapterTests: XCTestCase {
    func testSourceAwareBitrateProfilesUseMeasuredVideoPayloadAndQualityFloor() throws {
        for (profile,ratio) in [(CompressionProfile.smaller,0.7),(.balanced,0.8),(.higherQuality,0.9)] {
            XCTAssertEqual(profile.bitrateRatio,ratio)
            XCTAssertEqual(try ControlledVideoEncoder.targetBitrate(videoPayloadBytes:10_000_000,duration:8,width:640,height:360,fps:30,hdr:true,profile:profile),Int(10_000_000*ratio))
        }
        XCTAssertThrowsError(try ControlledVideoEncoder.targetBitrate(videoPayloadBytes:100_000,duration:8,width:640,height:360,fps:30,hdr:true,profile:.balanced)) { XCTAssertEqual($0 as? CompressionFailure,.alreadyEfficient) }
    }

    func testOrdinaryCameraCandidateUsesAbsoluteFloorAndMeasuredQualityRatherThanPixelHeuristic() throws {
        // An ordinary 1080p30 HLG source was incorrectly rejected by 0.14 bpp.
        XCTAssertEqual(try ControlledVideoEncoder.targetBitrate(videoPayloadBytes:18_333_760,duration:511.0/30,width:1920,height:1080,fps:30,hdr:true,profile:.balanced),6_888_614)
        XCTAssertThrowsError(try ControlledVideoEncoder.targetBitrate(videoPayloadBytes:1_000_000,duration:8,width:3840,height:2160,fps:60,hdr:true,profile:.balanced)) { XCTAssertEqual($0 as? CompressionFailure,.alreadyEfficient) }
    }

    func testKnownCameraMetadataRoundTripsFiveTracksPreviewFullAndRejectsMissingOrChangedProof() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Metadata-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let base = root.appendingPathComponent("base.mov"), sourceURL = root.appendingPathComponent("metadata.mov")
        try await Self.bSpikeGenerate(base,range:"HLG")
        try await Self.addSyntheticCameraMetadata(base,to:sourceURL)
        let original = try Data(contentsOf:sourceURL)
        let adapter = VideoCompressionAdapter(directory:root.appendingPathComponent("exports"),assetResolver:{ _ in AVURLAsset(url:sourceURL) })
        for seconds: Double? in [2,nil] {
            let source = try await adapter.inspect(sourceID:"synthetic-camera")
            let context = try await ControlledVideoEncoder.prepare(asset:AVURLAsset(url:sourceURL),color:source.color)
            XCTAssertEqual(context.metadata.count,5)
            let file = try await adapter.export(sourceID:"synthetic-camera",profile:.balanced,sampleDuration:seconds,operationID:UUID(),progress:{_ in})
            let validated = try await adapter.validate(file:file,source:source,expectedDuration:seconds ?? source.duration)
            let proof = try XCTUnwrap(validated.encodingProof)
            XCTAssertEqual(proof.metadataTrackDigests?.count,5)
            let output = AVURLAsset(url:file.url)
            let verifies = await ControlledVideoEncoder.verifiesSavedAsset(output,color:validated.color,proof:proof)
            XCTAssertTrue(verifies)
            var changed = proof; changed.metadataTrackDigests?.removeLast()
            let dropped = await ControlledVideoEncoder.verifiesSavedAsset(output,color:validated.color,proof:changed)
            XCTAssertFalse(dropped,"Multiplicity matters even for identical descriptor formats")
            changed = proof; changed.metadataTrackDigests?[0] = String(repeating:"0",count:64)
            let mutated = await ControlledVideoEncoder.verifiesSavedAsset(output,color:validated.color,proof:changed)
            XCTAssertFalse(mutated)
            changed = proof; changed.metadataTrackDigests = nil
            XCTAssertFalse(changed.verifiesQuality)
            let legacyData = try JSONSerialization.jsonObject(with:JSONEncoder().encode(changed)) as! [String:Any]
            let legacy = try JSONDecoder().decode(CompressionEncodingProof.self,from:JSONSerialization.data(withJSONObject:legacyData))
            XCTAssertNil(legacy.metadataTrackDigests); XCTAssertFalse(legacy.verifiesQuality)
            for variant in ["reorder","drop","association","payload","time","format"] {
                let rewritten = root.appendingPathComponent("rewrite-\(seconds ?? 8)-\(variant).mov")
                try await Self.addSyntheticCameraMetadata(file.url,to:rewritten,variant:variant)
                let result = await ControlledVideoEncoder.verifiesSavedAsset(AVURLAsset(url:rewritten),color:validated.color,proof:proof)
                XCTAssertEqual(result,variant == "reorder","Read the actual rewritten asset: \(variant)")
            }
        }
        XCTAssertEqual(try Data(contentsOf:sourceURL),original)
        let unknown = root.appendingPathComponent("unknown.mov")
        try await Self.addSyntheticCameraMetadata(base,to:unknown,unknown:true)
        let description = try await VideoCompressionAdapter.describe(AVURLAsset(url:unknown))
        do { _ = try await ControlledVideoEncoder.prepare(asset:AVURLAsset(url:unknown),color:description.color); XCTFail("Unknown render metadata must fail closed") }
        catch { XCTAssertEqual(error as? CompressionFailure,.metadataPreservationUnsupported) }
    }

    private static func addSyntheticCameraMetadata(_ source: URL,to destination: URL,unknown: Bool = false,variant: String = "original") async throws {
        let asset = AVURLAsset(url:source), writer = try AVAssetWriter(outputURL:destination,fileType:.mov)
        let track = try await asset.loadTracks(withMediaType:.video)[0], format = try await track.load(.formatDescriptions)[0]
        let video = AVAssetWriterInput(mediaType:.video,outputSettings:nil,sourceFormatHint:format)
        writer.add(video)
        let reader = try AVAssetReader(asset:asset), output = AVAssetReaderTrackOutput(track:track,outputSettings:nil)
        reader.add(output)
        let duration = try await asset.load(.duration).seconds
        var inputs:[AVAssetWriterInput] = [], adaptors:[AVAssetWriterInputMetadataAdaptor] = [], originalIndices:[Int] = []
        let ids = ["mdta/com.apple.quicktime.video-orientation","mdta/com.apple.quicktime.scene-illuminance","mdta/com.apple.quicktime.segment-identifier","mdta/com.apple.quicktime.segment-identifier","mdta/com.apple.quicktime.segment-identifier"]
        let order = variant == "reorder" ? Array(ids.indices.reversed()) : Array(ids.indices)
        for index in order where !(variant == "drop" && index == 4) {
            let identifier = unknown && index == 1 ? "mdta/example.unsupported-render" : ids[index]
            let specifications = [[kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:identifier,
                                   kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:(variant == "format" && index == 4 ? kCMMetadataBaseDataType_UTF8 : kCMMetadataBaseDataType_RawData) as String]]
            var description:CMMetadataFormatDescription?
            XCTAssertEqual(CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator:kCFAllocatorDefault,metadataType:kCMMetadataFormatType_Boxed,metadataSpecifications:specifications as CFArray,formatDescriptionOut:&description),noErr)
            let input = AVAssetWriterInput(mediaType:.metadata,outputSettings:nil,sourceFormatHint:try XCTUnwrap(description))
            input.mediaTimeScale = 600; writer.add(input)
            let links = index == 0 ? ["cdsc","cdep"] : index == 1 && variant != "association" ? ["rndr"] : []
            for link in links {
                XCTAssertTrue(input.canAddTrackAssociation(withTrackOf:video,type:link)); input.addTrackAssociation(withTrackOf:video,type:link)
            }
            inputs.append(input); adaptors.append(AVAssetWriterInputMetadataAdaptor(assetWriterInput:input)); originalIndices.append(index)
        }
        XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime:.zero); XCTAssertTrue(reader.startReading())
        // Five public synthetic fields, each with one long sample. Preview must
        // preserve its bytes while clipping the effective eight-second interval.
        for position in inputs.indices {
            let index = originalIndices[position]
            while !inputs[position].isReadyForMoreMediaData { try await Task.sleep(for:.milliseconds(1)) }
            let item = AVMutableMetadataItem(); item.identifier = AVMetadataIdentifier(rawValue:unknown && index == 1 ? "mdta/example.unsupported-render" : ids[index])
            item.dataType = (variant == "format" && index == 4 ? kCMMetadataBaseDataType_UTF8 : kCMMetadataBaseDataType_RawData) as String
            let value = variant == "payload" && index == 4 ? "mutated-public-field" : "synthetic-\(index)"
            item.value = variant == "format" && index == 4 ? value as NSString : Data(value.utf8) as NSData
            let metadataDuration = variant == "time" && index == 4 ? duration-0.5 : duration
            XCTAssertTrue(adaptors[position].append(AVTimedMetadataGroup(items:[item],timeRange:CMTimeRange(start:.zero,duration:CMTime(seconds:metadataDuration,preferredTimescale:600)))))
            inputs[position].markAsFinished()
        }
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) == 0 { continue }
            while !video.isReadyForMoreMediaData { try await Task.sleep(for:.milliseconds(1)) }
            XCTAssertTrue(video.append(sample))
        }
        XCTAssertEqual(reader.status,.completed); video.markAsFinished(); writer.endSession(atSourceTime:CMTime(seconds:duration,preferredTimescale:600))
        await writer.finishWriting(); XCTAssertEqual(writer.status,.completed)
    }

    func testHDRColorProofRejectsChangedOrMissingOutputAndLegacyRecordsRemainReadable() throws {
        let hlg = CompressionColorMetadata(dynamicRange: .hlg, transfer: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String, primaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String, matrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String)
        XCTAssertTrue(hlg.isPreserved(in: hlg))
        XCTAssertFalse(hlg.isPreserved(in: nil))
        XCTAssertFalse(CompressionColorMetadata.preservesKnownRange(source: nil, output: hlg), "Legacy unknown proof must not authorize an HDR cleanup copy")
        XCTAssertTrue(CompressionColorMetadata.preservesKnownRange(source: nil, output: nil))
        var changed = hlg; changed.dynamicRange = .sdr
        XCTAssertFalse(hlg.isPreserved(in: changed))
        changed = hlg; changed.matrix = nil
        XCTAssertFalse(hlg.isPreserved(in: changed))
        changed = hlg; changed.transfer = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
        XCTAssertFalse(hlg.isPreserved(in: changed))
        let expected = CompressionValidatedOutput(bytes: 3, duration: 1, hasAudio: true, displayWidth: 64, displayHeight: 48, color: hlg)
        var actual = CompressionSource(duration: 1, bytes: 3, bytesAreMeasured: true, hasAudio: true, displayWidth: 64, displayHeight: 48, color: hlg)
        XCTAssertTrue(CompressionPhotoLibraryAdapter.matchesVerifiedDescription(actual, expected: expected))
        actual.color = changed
        XCTAssertFalse(CompressionPhotoLibraryAdapter.matchesVerifiedDescription(actual, expected: expected), "Photos-save verification uses the same color proof before allowance or cleanup eligibility")
        let old = Data(#"{"bytes":3,"duration":1,"hasAudio":true,"displayWidth":64,"displayHeight":48}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(CompressionValidatedOutput.self, from: old).color)
        let oldSource = Data(#"{"bytes":3,"bytesAreMeasured":true,"duration":1,"hasAudio":true,"displayWidth":64,"displayHeight":48}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(CompressionSource.self, from: oldSource).color)
    }

    func testAssetContainerProbeFailureAndHDRToSDRValidationFailBeforeSave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ColorValidation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("source.mov")
        try await Self.makeVideo(url: url, portrait: false)
        let original = try Data(contentsOf: url)
        let adapter = VideoCompressionAdapter(directory: folder.appendingPathComponent("exports"), assetResolver: { _ in AVURLAsset(url: url) })
        var source = try await adapter.inspect(sourceID: "fixture")
        do { _ = try await adapter.export(sourceID: "fixture", profile: .balanced, sampleDuration: nil, operationID: UUID(), progress: { _ in }); XCTFail("Tiny efficient source must fail explicitly") }
        catch { XCTAssertEqual(error as? CompressionFailure, .insufficientSavings) }
        source.color = .init(dynamicRange: .hlg, transfer: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String, primaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String, matrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020 as String)
        do { _ = try await adapter.validate(file: .init(url: url, bytes: source.bytes), source: source, expectedDuration: source.duration); XCTFail("An SDR output cannot pass an HDR source proof") }
        catch { XCTAssertEqual(error as? CompressionFailure, .colorPreservationFailed) }
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testTinyHDRDoesNotBypassBitrateEligibilityOrMeasuredSavings() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TinyHDR-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true); defer { try? FileManager.default.removeItem(at:folder) }
        let url = folder.appendingPathComponent("source.mov"); try await Self.makeHDRVideo(url:url)
        let original = try Data(contentsOf:url)
        let adapter = VideoCompressionAdapter(directory:folder.appendingPathComponent("exports"),assetResolver:{ _ in AVURLAsset(url:url) })
        let source = try await adapter.inspect(sourceID:"tiny-hdr")
        XCTAssertEqual(source.color?.dynamicRange,.hlg); XCTAssertTrue(source.hasAudio)
        for seconds: Double? in [0.5,nil] {
            let id = UUID()
            do { _ = try await adapter.export(sourceID:"tiny-hdr",profile:.balanced,sampleDuration:seconds,operationID:id,progress:{ _ in }); XCTFail("An efficient tiny HDR source cannot bypass quality/savings eligibility") }
            catch { XCTAssertEqual(error as? CompressionFailure,seconds == nil ? .insufficientSavings:.alreadyEfficient) }
            try adapter.cleanup(operationID:id)
        }
        XCTAssertEqual(try Data(contentsOf:url),original)
    }

    func testRealStaticDetailedVideosMatchButDifferentScenesAndFlatFramesDoNot() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StaticVideoFixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("a.mov"), b = folder.appendingPathComponent("b.mov")
        let different = folder.appendingPathComponent("different.mov"), flat = folder.appendingPathComponent("flat.mov")
        try await Self.makeVideo(url: a, portrait: false, staticPattern: 1)
        try await Self.makeVideo(url: b, portrait: false, colorOffset: 3, staticPattern: 1)
        try await Self.makeVideo(url: different, portrait: false, staticPattern: 2)
        try await Self.makeVideo(url: flat, portrait: false, staticPattern: 3)
        let first = try await VideoSimilarityAdapter.fingerprint(asset: AVURLAsset(url: a))
        let copy = try await VideoSimilarityAdapter.fingerprint(asset: AVURLAsset(url: b))
        let other = try await VideoSimilarityAdapter.fingerprint(asset: AVURLAsset(url: different))
        XCTAssertTrue(first.isSimilar(to: copy), "Spatially detailed still shots remain visual candidates without requiring motion")
        XCTAssertFalse(first.isSimilar(to: other))
        do { _ = try await VideoSimilarityAdapter.fingerprint(asset: AVURLAsset(url: flat)); XCTFail("Uninformative flat clips must remain rejected") }
        catch { XCTAssertEqual(error as? CompressionFailure, .invalidOutput) }
    }

    func testQAOriginalByteProofAllowsOnlyKnownSameKindNameAndCompleteMatchingBytes() {
        let photoNames: Set<String> = ["run-photo-0.png", "run-photo-1.png"]
        let digest = Data(SHA256.hash(data: Data([1, 2, 3]))).base64EncodedString()
        let valid = { (name: String, type: PHAssetResourceType, eof: Bool, expected: String?, actual: String?, bytes: Int64?, expectedBytes: Int64) in
            DeviceQAOriginalByteProof.matches(resourceCount: 1, resourceName: name, knownSameKindNames: photoNames, resourceType: type, expectedType: .photo, completeEOF: eof, expectedBytes: expectedBytes, actualBytes: bytes, expectedDigest: expected, actualDigest: actual)
        }
        XCTAssertTrue(valid("run-photo-1.png", .photo, true, digest, digest, 3, 3), "A canonical name belonging to the other byte-identical asset in this run is permitted only with full proof")
        XCTAssertFalse(valid("other-run-photo-1.png", .photo, true, digest, digest, 3, 3))
        XCTAssertFalse(valid("run-video-0.mov", .photo, true, digest, digest, 3, 3))
        XCTAssertFalse(valid("run-photo-0.png", .video, true, digest, digest, 3, 3))
        XCTAssertFalse(valid("run-photo-0.png", .photo, false, digest, digest, 3, 3))
        XCTAssertFalse(valid("run-photo-0.png", .photo, true, nil, digest, 3, 3))
        XCTAssertFalse(valid("run-photo-0.png", .photo, true, digest, nil, 3, 3))
        XCTAssertFalse(valid("run-photo-0.png", .photo, true, "", "", 3, 3))
        XCTAssertFalse(valid("run-photo-0.png", .photo, true, digest, digest, 0, 0))
        XCTAssertFalse(valid("run-photo-0.png", .photo, true, digest, digest, 2, 3))
        XCTAssertFalse(valid("run-photo-0.png", .photo, true, digest, Data(SHA256.hash(data: Data([9]))).base64EncodedString(), 3, 3))
        XCTAssertFalse(DeviceQAOriginalByteProof.matches(resourceCount: 2, resourceName: "run-photo-0.png", knownSameKindNames: photoNames, resourceType: .photo, expectedType: .photo, completeEOF: true, expectedBytes: 3, actualBytes: 3, expectedDigest: digest, actualDigest: digest))
    }

    func testVideoMatchingRequiresEveryInformativeFrameInOrderAndCompatibleTrackShape() throws {
        let frames = try (0..<5).map { try XCTUnwrap(VideoVisualFingerprint.frame(Self.fingerprintPixels(phase: $0))) }
        let near = try (0..<5).map { try XCTUnwrap(VideoVisualFingerprint.frame(Self.fingerprintPixels(phase: $0, offset: 3))) }
        let original = VideoVisualFingerprint(duration: 12, aspect: 4.0 / 3.0, audioTrackCount: 1, frames: frames)
        XCTAssertTrue(original.isSimilar(to: .init(duration: 12.05, aspect: 4.0 / 3.0, audioTrackCount: 1, frames: near)))
        XCTAssertFalse(original.isSimilar(to: .init(duration: 12, aspect: 4.0 / 3.0, audioTrackCount: 1, frames: frames.reversed())))
        XCTAssertFalse(original.isSimilar(to: .init(duration: 12, aspect: 4.0 / 3.0, audioTrackCount: 0, frames: frames)))
        XCTAssertFalse(original.isSimilar(to: .init(duration: 12, aspect: 16.0 / 9.0, audioTrackCount: 1, frames: frames)))
        XCTAssertFalse(original.isSimilar(to: .init(duration: 13, aspect: 4.0 / 3.0, audioTrackCount: 1, frames: frames)))
        XCTAssertFalse(original.isSimilar(to: .init(duration: 12, aspect: 4.0 / 3.0, audioTrackCount: 1, frames: Array(repeating: frames[0], count: 5))))
        XCTAssertNil(VideoVisualFingerprint.frame(Array(repeating: 127, count: 12 * 12 * 4)))
    }

    func testVideoIndexPrefersExactGroupsAndNeverUsesMetadataAsContentEvidence() throws {
        let item = { (id: String) in
            LibraryItem(id: id, category: .largeVideos, createdAt: nil, pixelWidth: 640, pixelHeight: 480, duration: 12, estimatedBytes: 30, isFavorite: false, isEdited: false, isVideo: true, duplicateGroup: nil)
        }
        let frames = try (0..<5).map { try XCTUnwrap(VideoVisualFingerprint.frame(Self.fingerprintPixels(phase: $0))) }
        let descriptor = VideoVisualFingerprint(duration: 12, aspect: 4.0 / 3.0, audioTrackCount: 1, frames: frames)
        var index = VideoContentIndex()
        for id in ["X", "Y"] { index.exact[id] = .init(identity: "stable", value: "hash") }
        for id in ["X", "Y", "A", "B"] { index.visual[id] = .init(identity: "stable", value: descriptor) }
        let grouped = index.grouped(videos: ["X", "Y", "A", "B", "not-inspected"].map(item))
        XCTAssertEqual(Set(grouped.filter { $0.category == .exactDuplicateVideos }.map(\.id)), ["X", "Y"])
        XCTAssertEqual(Set(grouped.filter { $0.category == .similarVideos }.map(\.id)), ["A", "B"])
        XCTAssertEqual(Set(grouped.map(\.id)).count, grouped.count)
        XCTAssertEqual(Set(grouped.filter(\.isSuggestedKeeper).map(\.id)), ["A", "X"])
        var checkpoint = ScanCheckpoint()
        checkpoint.videoContent = index
        checkpoint.analyzedIdentifiers = ["A", "B", "X", "Y"]
        checkpoint.modificationIdentities = ["A": "stable", "B": "stable", "X": "stable", "Y": "stable"]
        XCTAssertTrue(checkpoint.needsAnalysis(identifier: "A", modificationIdentity: "edited"))
        checkpoint.reconcile(currentIdentifiers: ["A", "B", "X"])
        XCTAssertNil(checkpoint.videoContent?.visual["A"])
        XCTAssertNil(checkpoint.videoContent?.exact["Y"])
        XCTAssertEqual(checkpoint.videoContent?.visual["B"]?.value, descriptor)
    }

    func testVideoSamplingUsesRealTemporalFramesAndRejectsDifferentClipWithSameMetadata() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("a.mov")
        let copy = folder.appendingPathComponent("another-encode.mov")
        let reversed = folder.appendingPathComponent("reversed.mov")
        try await Self.makeVideo(url: source, portrait: false)
        try await Self.makeVideo(url: copy, portrait: false, colorOffset: 3)
        try await Self.makeVideo(url: reversed, portrait: false, reverseFrames: true)
        let a = try await VideoSimilarityAdapter.fingerprint(asset: AVURLAsset(url: source))
        let b = try await VideoSimilarityAdapter.fingerprint(asset: AVURLAsset(url: copy))
        let c = try await VideoSimilarityAdapter.fingerprint(asset: AVURLAsset(url: reversed))
        XCTAssertEqual(a.frames.count, 5)
        XCTAssertTrue(a.isSimilar(to: b), "Minor encoding/color changes should preserve the temporal match")
        XCTAssertFalse(a.isSimilar(to: c), "Identical metadata and palette are not enough")
    }

    func testUpgradingExactPolicyRemovesLegacyPhotoGroupsButPreservesOtherContentAndProtections() throws {
        let photo = LibraryItem(id: "old-primary-only", category: .exactDuplicates, createdAt: nil, pixelWidth: 640, pixelHeight: 480, duration: 0, estimatedBytes: 30, isFavorite: true, isEdited: false, isVideo: false, duplicateGroup: "old-exact")
        let video = LibraryItem(id: "already-hashed-video", category: .exactDuplicateVideos, createdAt: nil, pixelWidth: 640, pixelHeight: 480, duration: 12, estimatedBytes: 30, isFavorite: true, isEdited: false, isVideo: true, duplicateGroup: "video-exact")
        var checkpoint = ScanCheckpoint()
        checkpoint.fingerprints = [photo.id: "old-primary-only"]
        checkpoint.completedCandidates = [photo, video]
        checkpoint.items = [photo, video]
        checkpoint.videoContent = VideoContentIndex(exact: [video.id: .init(identity: "stable", value: "video-content")])
        checkpoint = try JSONDecoder().decode(ScanCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        checkpoint.migratePhotoExactResourcePolicy()
        XCTAssertTrue(checkpoint.fingerprints.isEmpty)
        XCTAssertEqual(checkpoint.completedCandidates, [video])
        XCTAssertEqual(checkpoint.items, [photo, video])
        XCTAssertEqual(checkpoint.videoContent?.exact[video.id]?.value, "video-content")
        checkpoint.fingerprints[photo.id] = "verified-after-migration"
        checkpoint.migratePhotoExactResourcePolicy()
        XCTAssertEqual(checkpoint.fingerprints.count, 1)

        XCTAssertTrue(PhotoLibraryService.isSingleOriginal(resourceTypes: [.photo], expected: .photo))
        XCTAssertFalse(PhotoLibraryService.isSingleOriginal(resourceTypes: [.photo, .pairedVideo], expected: .photo))
        XCTAssertFalse(PhotoLibraryService.isSingleOriginal(resourceTypes: [.photo, .adjustmentData], expected: .photo))
        XCTAssertFalse(PhotoLibraryService.isSingleOriginal(resourceTypes: [.video, .fullSizeVideo], expected: .video))
    }

    func testStaleOrMissingGroupMemberInvalidatesEntireGroupBeforeBulkDecision() {
        let original = LibraryItem(id: "edited-after-scan", category: .exactDuplicates, createdAt: nil, pixelWidth: 640, pixelHeight: 480, duration: 0, estimatedBytes: 30, isFavorite: true, isEdited: false, isVideo: false, duplicateGroup: "exact-group")
        let copy = LibraryItem(id: "another-copy", category: .exactDuplicates, createdAt: nil, pixelWidth: 640, pixelHeight: 480, duration: 0, estimatedBytes: 30, isFavorite: false, isEdited: false, isVideo: false, duplicateGroup: "exact-group")
        let screenshot = LibraryItem(id: "unrelated", category: .screenshots, createdAt: nil, pixelWidth: 640, pixelHeight: 480, duration: 0, estimatedBytes: 30, isFavorite: false, isEdited: false, isVideo: false, duplicateGroup: nil)
        let input = [original, copy, screenshot]
        XCTAssertEqual(PhotoMetadataReadAdapter.refresh(input, authorization: .limited) { input }, input)
        XCTAssertEqual(PhotoMetadataReadAdapter.refresh(input, authorization: .limited, staleGroupedIDs: [original.id]) { input }, [screenshot])
        XCTAssertEqual(PhotoMetadataReadAdapter.refresh(input, authorization: .limited) { [copy, screenshot] }, [screenshot])
    }

    private static func fingerprintPixels(phase: Int, offset: Int = 0) -> [UInt8] {
        (0..<(12 * 12)).flatMap { pixel -> [UInt8] in
            let x = pixel % 12, y = pixel / 12
            let v = (x * 9 + y * 7 + phase * 43) % 245
            return [UInt8(v + offset), UInt8((v + x * 11) % 250 + offset), UInt8((v + y * 17) % 247 + offset), 255]
        }
    }

    /// Physical QA opt-in only. Adds at most four new app-created assets;
    /// it never enumerates, previews, changes, or deletes preexisting media.
    func testDeviceQAReadOnlyWhitelistedPhotoAndVideoDeepScan() async throws {
        #if DEBUG && !targetEnvironment(simulator)
        let process = ProcessInfo.processInfo, args = process.arguments
        let index = args.firstIndex(of: "--e2e-session-id")
        let session = index.flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        guard args.contains("--clearkeep-e2e"), DeviceQAReadOnlyScope.authorized(bundleID: Bundle.main.bundleIdentifier, flag: process.environment["CK_DEVICE_QA"], physical: true, hostSession: session) else {
            throw XCTSkip("Explicit isolated non-destructive physical QA host required")
        }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("deviceqa-p0-readonly-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var localRoot = root; try localRoot.setResourceValues(values)
        let manifestURL = root.appendingPathComponent("created-manifest.json")
        var manifest: DeviceQAReadOnlyManifest
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            manifest = try JSONDecoder().decode(DeviceQAReadOnlyManifest.self, from: Data(contentsOf: manifestURL))
            guard manifest.schema == 1, manifest.ready, manifest.entries.count == 4 else {
                throw DeviceQAError.incompleteImportRequiresReview // Never re-import after interruption.
            }
        } else {
            guard process.environment["CK_DEVICE_QA_REUSE_ONLY"] != "1" else {
                XCTFail("Reuse-only QA requires the existing verified manifest; no Photos request or media creation is allowed.")
                return
            }
            manifest = DeviceQAReadOnlyManifest()
            // Reserve this run before its first write. A crash between Photos
            // creation and manifest commit cannot cause a second batch on retry.
            try manifest.save(to: manifestURL)
            let authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard authorization == .authorized || authorization == .limited else { throw DeviceQAError.photosPermissionNotGranted }
            let png = try XCTUnwrap(Self.deviceQAImagePNG())
            let video = root.appendingPathComponent("generated-source.mov")
            try await Self.makeVideo(url: video, portrait: false)
            for slot in 0..<4 {
                let isVideo = slot >= 2
                let name = "Stillmint-P0-ReadOnly-\(manifest.run)-\(slot).\(isVideo ? "mov" : "png")"
                let created = DeviceQACreatedIdentifier()
                let write: @Sendable () -> Void = {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions(); options.originalFilename = name
                    if isVideo { request.addResource(with: .video, fileURL: video, options: options) }
                    else { request.addResource(with: .photo, data: png, options: options) }
                    created.set(request.placeholderForCreatedAsset?.localIdentifier)
                }
                try await PHPhotoLibrary.shared().performChanges(write)
                let id = try XCTUnwrap(created.read())
                guard !id.isEmpty else { throw DeviceQAError.fixtureNotVerified }
                manifest.entries.append(.init(id: id, name: name, video: isVideo))
                try manifest.save(to: manifestURL)
            }
            manifest.ready = true
            try manifest.save(to: manifestURL)
        }
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else { throw DeviceQAError.photosPermissionNotGranted }
        let ids = Set(manifest.entries.map(\.id))
        guard ids.count == 4 else { throw DeviceQAError.fixtureNotVerified }
        let photoSource = try XCTUnwrap(Self.deviceQAImagePNG())
        let originalVideo = root.appendingPathComponent("generated-source.mov")
        guard let sourceSize = try? originalVideo.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              sourceSize > 0, sourceSize < 64 * 1_024 * 1_024 else { throw DeviceQAError.fixtureNotVerified }
        let videoSource = try Data(contentsOf: originalVideo)
        for entry in manifest.entries {
            guard entry.name.hasPrefix("Stillmint-P0-ReadOnly-\(manifest.run)-"), !entry.id.isEmpty else { throw DeviceQAError.fixtureNotVerified }
            let matching = PHAsset.fetchAssets(withLocalIdentifiers: [entry.id], options: nil)
            guard matching.count == 1, let asset = matching.firstObject, asset.localIdentifier == entry.id,
                  asset.mediaType == (entry.video ? .video : .image), asset.pixelWidth == 64,
                  asset.pixelHeight == (entry.video ? 48 : 64) else { throw DeviceQAError.fixtureNotVerified }
            let resources = PHAssetResource.assetResources(for: asset)
            guard resources.count == 1, let resource = resources.first,
                  resource.type == (entry.video ? .video : .photo) else { throw DeviceQAError.fixtureNotVerified }
            let knownNames = Set(manifest.entries.filter { $0.video == entry.video }.map(\.name))
            let source = entry.video ? videoSource : photoSource
            let stats = await PhotoKitCallbackBridge.resourceStats(resource)
            // PhotoKit may expose the known original name of another identical
            // resource in this run. Never accept a name without full byte proof.
            guard DeviceQAOriginalByteProof.matches(resourceCount: resources.count, resourceName: resource.originalFilename, knownSameKindNames: knownNames,
                resourceType: resource.type, expectedType: entry.video ? .video : .photo, completeEOF: stats != nil,
                expectedBytes: Int64(source.count), actualBytes: stats?.0,
                expectedDigest: Data(SHA256.hash(data: source)).base64EncodedString(), actualDigest: stats?.1) else { throw DeviceQAError.fixtureNotVerified }
        }
        let checkpoint = root.appendingPathComponent("scan/metadata.json")
        let service = try PhotoLibraryService(qaReadOnlyIdentifiers: ids, checkpointURL: checkpoint)
        let quick = try await service.scanIncrementally(retryUnavailable: false) { _, _ in }
        XCTAssertEqual(service.scanCoverage?.accessibleItemCount, 4)
        XCTAssertTrue(Set(quick.map(\.id)).isSubset(of: ids))
        XCTAssertTrue(Set(service.allVideos.map(\.id)) == Set(manifest.entries.filter(\.video).map(\.id)))
        var latest: DeepScanSegment?
        for _ in 0..<8 {
            let result = try await service.scanDeepSegment(retryUnavailable: false) { _ in }
            latest = result
            XCTAssertTrue(Set(result.items.map(\.id)).isSubset(of: ids))
            if result.progress.phase != .running { break }
        }
        let checked = try XCTUnwrap(latest)
        XCTAssertEqual(checked.progress.phase, .completed)
        XCTAssertGreaterThan(checked.progress.checked, 0)
        XCTAssertEqual(checked.progress.pending, 0)
        XCTAssertEqual(checked.progress.unreadable, 0)
        XCTAssertEqual(checked.progress.technical, 0)
        let finalIDs = Set(checked.items.map(\.id))
        XCTAssertTrue(finalIDs == ids, "All four byte-verified QA fixtures must remain in their exact groups")
        XCTAssertTrue(Set(checked.items.filter { $0.category == .exactDuplicates }.map(\.id)) == Set(manifest.entries.filter { !$0.video }.map(\.id)))
        XCTAssertTrue(Set(checked.items.filter { $0.category == .exactDuplicateVideos }.map(\.id)) == Set(manifest.entries.filter(\.video).map(\.id)))
        XCTAssertEqual(Set(checked.items.filter { $0.category == .exactDuplicates }.compactMap(\.duplicateGroup)).count, 1)
        XCTAssertEqual(Set(checked.items.filter { $0.category == .exactDuplicateVideos }.compactMap(\.duplicateGroup)).count, 1)
        XCTAssertTrue(service.existingIdentifiers(ids) == ids)
        XCTAssertTrue(service.existingIdentifiers(["not-in-this-run"]).isEmpty)
        let foreignImage = await service.image(identifier: "not-in-this-run")
        XCTAssertNil(foreignImage)
        service.cancelDeepScanCheckpoint()
        XCTAssertNil(service.deepScanProgress)
        let restored = try PhotoLibraryService(qaReadOnlyIdentifiers: ids, checkpointURL: checkpoint)
        let restoredItems = restored.restoreCompletedScan() ?? []
        XCTAssertFalse(restoredItems.isEmpty)
        XCTAssertTrue(Set(restoredItems.map(\.id)) == finalIDs, "Restore must preserve the exact verified final snapshot, not merely an empty subset")
        XCTAssertNil(restored.deepScanProgress)
        XCTAssertTrue(restored.existingIdentifiers(ids) == ids)
        // No delete function is invoked, not even with an empty identifier set.
        let evidence = XCTAttachment(string: "Read-only native PhotoKit: 2 newly created photos and 2 videos; quick scope=4; deep successful checks=\(checked.progress.checked); cancel/restore retained all four. No preexisting ID enumerated; no deletion requested. Fixtures retained in QA manifest.")
        evidence.name = "Device QA whitelisted read-only result"; evidence.lifetime = .keepAlways; add(evidence)
        #else
        throw XCTSkip("Explicit physical QA only; no assets created on normal simulator runs")
        #endif
    }

    /// Diagnostics only: no authorization prompt, media import, scan, cache save,
    /// edit, or delete. Reports booleans and metadata of the same four QA IDs.
    func testDeviceQAReadOnlyExistingManifestDiagnostics() async throws {
        #if DEBUG && !targetEnvironment(simulator)
        let process = ProcessInfo.processInfo, args = process.arguments
        let index = args.firstIndex(of: "--e2e-session-id")
        let session = index.flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        guard args.contains("--clearkeep-e2e"), DeviceQAReadOnlyScope.authorized(bundleID: Bundle.main.bundleIdentifier, flag: process.environment["CK_DEVICE_QA"], physical: true, hostSession: session) else {
            throw XCTSkip("Explicit isolated read-only physical QA host required")
        }
        let manifestURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("deviceqa-p0-readonly-v1/created-manifest.json")
        // Deliberately no createDirectory/save/import/recovery fallback.
        let manifest = try JSONDecoder().decode(DeviceQAReadOnlyManifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.schema == 1, manifest.ready, manifest.entries.count == 4,
              Set(manifest.entries.map(\.id)).count == 4,
              manifest.entries.allSatisfy({ !$0.id.isEmpty && $0.name.hasPrefix("Stillmint-P0-ReadOnly-\(manifest.run)-") }) else {
            throw DeviceQAError.incompleteImportRequiresReview
        }
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let canRead = authorization == .authorized || authorization == .limited
        var report: [String: Any] = ["permissionRaw": authorization.rawValue, "permissionAllowsRead": canRead,
                                     "manifestReady": true, "manifestSlots": 4]
        if canRead {
            // Reconstruct the exact original first-party image in memory only.
            // The original generated video is read, never regenerated or saved.
            let photoSource = Self.deviceQAImagePNG()
            let originalVideoURL = manifestURL.deletingLastPathComponent().appendingPathComponent("generated-source.mov")
            let sourceSize = try? originalVideoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let videoSource: Data? = if let sourceSize, sourceSize > 0, sourceSize < 64 * 1_024 * 1_024 {
                try? Data(contentsOf: originalVideoURL)
            } else { nil }
            var rows: [[String: Any]] = []
            for (slot, entry) in manifest.entries.enumerated() {
                let matches = PHAsset.fetchAssets(withLocalIdentifiers: [entry.id], options: nil)
                var row: [String: Any] = ["slot": slot, "matchCount": matches.count, "expectedVideo": entry.video]
                guard let asset = matches.firstObject else { rows.append(row); continue }
                let resources = PHAssetResource.assetResources(for: asset)
                row["identifierMatches"] = asset.localIdentifier == entry.id
                row["mediaTypeRaw"] = asset.mediaType.rawValue
                row["mediaTypeMatches"] = asset.mediaType == (entry.video ? .video : .image)
                row["pixelWidth"] = asset.pixelWidth
                row["pixelHeight"] = asset.pixelHeight
                row["dimensionsMatch"] = asset.pixelWidth == 64 && asset.pixelHeight == (entry.video ? 48 : 64)
                row["resourceCount"] = resources.count
                row["resourceNameMatches"] = resources.contains { $0.originalFilename == entry.name }
                let allowedNames = Set(manifest.entries.filter { $0.video == entry.video }.map(\.name))
                row["resourceNameMatchesKnownRunSameKind"] = resources.count == 1 && resources.allSatisfy { allowedNames.contains($0.originalFilename) }
                let source = entry.video ? videoSource : photoSource
                row["expectedSourceAvailable"] = source?.isEmpty == false
                row["expectedSourceBytes"] = source?.count ?? 0
                if resources.count == 1, let resource = resources.first,
                   resource.type == (entry.video ? .video : .photo), let source, !source.isEmpty {
                    let stats = await PhotoKitCallbackBridge.resourceStats(resource)
                    row["resourceEOFCompleted"] = stats != nil
                    row["resourceBytes"] = stats?.0 ?? 0
                    row["resourceByteCountMatchesSource"] = stats?.0 == Int64(source.count)
                    row["resourceSHA256MatchesSource"] = stats?.1 == Data(SHA256.hash(data: source)).base64EncodedString()
                } else {
                    row["resourceEOFCompleted"] = false
                    row["resourceSHA256MatchesSource"] = false
                }
                rows.append(row)
            }
            report["slots"] = rows
        }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        // Output excludes IDs, UUIDs, filenames, dates, images and private data.
        print("QA_READ_ONLY_EXISTING_DIAGNOSTIC \(text)")
        let evidence = XCTAttachment(string: text)
        evidence.name = "Read-only existing QA slot diagnostics"; evidence.lifetime = .keepAlways; add(evidence)
        XCTAssertTrue(canRead, "Existing QA manifest cannot be inspected without current Photos read permission")
        #else
        throw XCTSkip("Explicit physical QA diagnostics only")
        #endif
    }

    func testDeviceQARealDeletionOfSingleAppCreatedSyntheticImage() async throws {
        #if DEBUG && !targetEnvironment(simulator)
        let process = ProcessInfo.processInfo
        guard Bundle.main.bundleIdentifier == "com.upupdays.stillmint.deviceqa",
              process.environment["STILLMINT_QA_REAL_PHOTOS_DELETE"] == "1",
              process.arguments.contains("--clearkeep-e2e"),
              let sessionFlag = process.arguments.firstIndex(of: "--e2e-session-id"),
              process.arguments.indices.contains(sessionFlag + 1),
              process.arguments[sessionFlag + 1] == "deviceqa-real-delete-host" else {
            throw XCTSkip("Explicit isolated physical QA host required; never delete from a normal or live app")
        }
        print("DEVICE_QA_PERMISSION_START isolated QA Photos permission request")
        let authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else {
            throw DeviceQAError.photosPermissionNotGranted
        }
        let side = 64
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            UIColor.white.setFill()
            context.fill(CGRect(x: 12, y: 12, width: 16, height: 28))
        }
        let png = try XCTUnwrap(image.pngData())
        let name = "Stillmint-DeviceQA-\(UUID().uuidString).png"
        let created = DeviceQACreatedIdentifier()
        let create: @Sendable () -> Void = {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = name
            request.addResource(with: .photo, data: png, options: options)
            created.set(request.placeholderForCreatedAsset?.localIdentifier)
        }
        try await PHPhotoLibrary.shared().performChanges(create)
        let identifier = try XCTUnwrap(created.read())
        guard !identifier.isEmpty else { throw DeviceQAError.fixtureNotVerified }
        let matching = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
        guard matching.count == 1, let asset = matching.firstObject,
              asset.localIdentifier == identifier, asset.mediaType == .image,
              asset.pixelWidth == side, asset.pixelHeight == side,
              PHAssetResource.assetResources(for: asset).contains(where: { $0.originalFilename == name }) else {
            throw DeviceQAError.fixtureNotVerified
        }
        let service = PhotoLibraryService()
        let singleton: Set<String> = [identifier]
        guard service.existingIdentifiers(singleton) == singleton else { throw DeviceQAError.fixtureNotVerified }
        print("DEVICE_QA_DELETE_VERIFIED one new synthetic 64x64 PNG; awaiting native deletion confirmation")
        try await service.delete(identifiers: singleton)
        XCTAssertTrue(service.existingIdentifiers(singleton).isEmpty, "Only the verified synthetic fixture must disappear from the active library")
        print("DEVICE_QA_DELETE_CONFIRMED synthetic singleton no longer in active library")
        #else
        throw XCTSkip("Explicit physical-device QA only")
        #endif
    }

    func testRealPhotosSavePersistsPlaceholderBeforeResourceAndRefetchesPlayableNewAsset() async throws {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        print("PHOTOS_AUTH_DIAGNOSTIC mainBundle=\(Bundle.main.bundleIdentifier ?? "nil") testBundle=\(Bundle(for: Self.self).bundleIdentifier ?? "nil") statusRaw=\(authorization.rawValue) statusType=\(String(reflecting: type(of: authorization)))")
        guard authorization == .authorized else {
            throw XCTSkip("Requires a dedicated simulator with Full Photos access granted to the test host. No permission prompt is requested by this test.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CompressionPhotosFixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("generated.mov")
        try await Self.makeVideo(url: url, portrait: false)
        let descriptor = try await VideoCompressionAdapter.describe(AVURLAsset(url: url))
        let expected = CompressionValidatedOutput(bytes: descriptor.bytes, duration: descriptor.duration, hasAudio: descriptor.hasAudio, displayWidth: descriptor.displayWidth, displayHeight: descriptor.displayHeight)
        let store = FileCompressionOperationStore(directory: folder.appendingPathComponent("mapping"))
        var operation = CompressionOperation(sourceID: "generated-test-source", profile: .balanced)
        operation.state = .saving
        let pending = operation
        try store.save(pending)
        let library = CompressionPhotoLibraryAdapter()
        let outputID = try await library.save(file: url) { placeholder in
            var durable = pending; durable.outputID = placeholder
            try store.save(durable)
        }
        XCTAssertEqual(try store.load(id: operation.id)?.outputID, outputID)
        let valid = try await library.verify(outputID: outputID, expected: expected)
        XCTAssertTrue(valid)
        XCTAssertNotNil(library.identity(sourceID: outputID))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        // Deliberately retain only this generated fixture in the dedicated simulator;
        // the test never requests deletion permission or touches pre-existing media.
    }
    func testTinyAudioAndPortraitSourcesRefuseWithoutChangingOriginal() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TinySDR-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true); defer { try? FileManager.default.removeItem(at:folder) }
        for audio in [true,false] {
            let url = folder.appendingPathComponent(audio ? "audio.mov":"portrait.mov")
            try await Self.makeVideo(url:url,portrait:!audio,audio:audio)
            let original = try Data(contentsOf:url)
            let adapter = VideoCompressionAdapter(directory:folder.appendingPathComponent("exports"),assetResolver:{ _ in AVURLAsset(url:url) })
            let source = try await adapter.inspect(sourceID:"tiny-sdr"); XCTAssertEqual(source.hasAudio,audio)
            if !audio { XCTAssertGreaterThan(source.displayHeight,source.displayWidth) }
            let id = UUID()
            do { _ = try await adapter.export(sourceID:"tiny-sdr",profile:.smaller,sampleDuration:audio ? nil:source.duration,operationID:id,progress:{ _ in }); XCTFail("Efficient tiny source must refuse honestly") }
            catch { XCTAssertEqual(error as? CompressionFailure,audio ? .insufficientSavings:.alreadyEfficient) }
            try adapter.cleanup(operationID:id); XCTAssertEqual(try Data(contentsOf:url),original)
        }
    }

    func testRealValidatorRejectsWrongDurationWithoutRemovingSource() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CompressionFixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceURL = folder.appendingPathComponent("original.mov")
        try await Self.makeVideo(url: sourceURL, portrait: false)
        let adapter = VideoCompressionAdapter(directory: folder.appendingPathComponent("exports"), assetResolver: { _ in AVURLAsset(url: sourceURL) })
        let source = try await adapter.inspect(sourceID: "fixture")
        let file = CompressionExportedFile(url: sourceURL, bytes: source.bytes)
        do { _ = try await adapter.validate(file: file, source: source, expectedDuration: 100); XCTFail("Wrong duration must fail validation") }
        catch { XCTAssertEqual(error as? CompressionFailure, .invalidOutput) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    /// Same renderer as the original first-party fixture, in memory only.
    private static func deviceQAImagePNG() -> Data? {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            UIColor.white.setFill(); context.fill(CGRect(x: 8, y: 12, width: 16, height: 32))
        }.pngData()
    }

    /// First-party generated moving colour frames, with no external fixture licence dependency.
    private static func makeHDRVideo(url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
            AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String],
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw XCTSkip("HEVC Main10/HLG encoding settings are not available on this runtime")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000])
        writer.add(input); writer.add(audio)
        guard writer.startWriting() else { try Self.throwHDRWriterFailure(writer.error); throw CompressionFailure.exportFailed }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            var attempts = 0
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { try Self.throwHDRWriterFailure(writer.error); throw CompressionFailure.exportFailed }
                attempts += 1; guard attempts < 1_000 else { throw CompressionFailure.exportFailed }
                try await Task.sleep(for: .milliseconds(2))
            }
            var value: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attributes, &value) == kCVReturnSuccess,
                  let pixel = value else { throw CompressionFailure.invalidOutput }
            CVPixelBufferLockBaseAddress(pixel, [])
            for plane in 0..<2 {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane) else { throw CompressionFailure.invalidOutput }
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane) / MemoryLayout<UInt16>.stride
                let rows = CVPixelBufferGetHeightOfPlane(pixel, plane)
                let samples = base.assumingMemoryBound(to: UInt16.self)
                for y in 0..<rows { for x in 0..<64 {
                    samples[y * stride + x] = plane == 0 ? UInt16(64 + (x * 7 + y * 3 + frame * 2) % 800) << 6 : UInt16(512) << 6
                } }
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            guard adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else {
                try Self.throwHDRWriterFailure(writer.error); throw CompressionFailure.exportFailed
            }
        }
        input.markAsFinished()
        try await Self.appendTestAudio(to: audio)
        await writer.finishWriting()
        guard writer.status == .completed else { try Self.throwHDRWriterFailure(writer.error); throw CompressionFailure.exportFailed }
    }

    private static func throwHDRWriterFailure(_ error: Error?) throws {
        guard let error = error as NSError? else { throw CompressionFailure.exportFailed }
        #if targetEnvironment(simulator)
        if error.domain == AVFoundationErrorDomain && [AVError.Code.encoderNotFound.rawValue, AVError.Code.encoderTemporarilyUnavailable.rawValue,
            AVError.Code.operationNotSupportedForAsset.rawValue, AVError.Code.operationNotSupportedForPreset.rawValue].contains(error.code) {
            throw XCTSkip("Simulator HEVC Main10 encoder is unavailable (\(error.domain), \(error.code)); HDR export is not verified")
        }
        #endif
        throw error
    }

    private static func makeVideo(url: URL, portrait: Bool, audio: Bool = false, colorOffset: Int = 0, reverseFrames: Bool = false, staticPattern: Int? = nil) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48])
        if portrait { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48])
        writer.add(input)
        let audioInput = audio ? AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]) : nil
        if let audioInput { writer.add(audioInput) }
        guard writer.startWriting() else { throw CompressionFailure.exportFailed }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            var attempts = 0
            while !input.isReadyForMoreMediaData {
                attempts += 1
                guard attempts < 1_000, writer.status == .writing else { throw CompressionFailure.exportFailed }
                try await Task.sleep(for: .milliseconds(2))
            }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_32BGRA, nil, &pixel) == kCVReturnSuccess, let pixel else { throw CompressionFailure.exportFailed }
            CVPixelBufferLockBaseAddress(pixel, [])
            if let base = CVPixelBufferGetBaseAddress(pixel) {
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRow(pixel)
                for y in 0..<48 { for x in 0..<64 {
                    let offset = y * stride + x * 4
                    let sourceFrame = staticPattern != nil ? 0 : (reverseFrames ? 29 - frame : frame)
                    let px = staticPattern == 2 ? 63 - x : x, py = staticPattern == 2 ? 47 - y : y
                    bytes[offset] = staticPattern == 3 ? 127 : UInt8(min(255, (px * 3 + sourceFrame * 4) % 255 + colorOffset))
                    bytes[offset + 1] = staticPattern == 3 ? 127 : UInt8(min(255, (py * 4 + sourceFrame * 2) % 255 + colorOffset))
                    bytes[offset + 2] = staticPattern == 3 ? 127 : UInt8(sourceFrame * 7 + colorOffset); bytes[offset + 3] = 255
                } }
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            guard adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else { throw CompressionFailure.exportFailed }
        }
        input.markAsFinished()
        if let audioInput {
            try await Self.appendTestAudio(to: audioInput)
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw CompressionFailure.exportFailed }
    }

    private static func appendTestAudio(to audioInput: AVAssetWriterInput, seconds: Int = 1) async throws {
            let frames = 44_100 * seconds
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true), let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { throw CompressionFailure.exportFailed }
            pcm.frameLength = AVAudioFrameCount(frames)
            if let samples = pcm.int16ChannelData?.pointee { for i in 0..<frames { samples[i] = Int16(sin(Double(i) * 2 * .pi * 440 / 44_100) * 1_000) } }
            var description: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description) == noErr, let description else { throw CompressionFailure.exportFailed }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44_100), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: description, sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr, let sample,
                  CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList) == noErr else { throw CompressionFailure.exportFailed }
            CMSampleBufferSetDataReady(sample)
            var attempts = 0
            while !audioInput.isReadyForMoreMediaData { attempts += 1; guard attempts < 1_000 else { throw CompressionFailure.exportFailed }; try await Task.sleep(for: .milliseconds(2)) }
            guard audioInput.append(sample) else { throw CompressionFailure.exportFailed }
            audioInput.markAsFinished()
    }
}

/// Test fixture identity requires independently known run/kind names AND the
/// entire current trusted source bytes. Never a substitute for created-ID checks.
private enum DeviceQAOriginalByteProof {
    static func matches(resourceCount: Int, resourceName: String, knownSameKindNames: Set<String>, resourceType: PHAssetResourceType, expectedType: PHAssetResourceType,
                        completeEOF: Bool, expectedBytes: Int64, actualBytes: Int64?, expectedDigest: String?, actualDigest: String?) -> Bool {
        guard resourceCount == 1, knownSameKindNames.contains(resourceName), resourceType == expectedType,
              completeEOF, expectedBytes > 0, actualBytes == expectedBytes,
              let expectedDigest, let digest = Data(base64Encoded: expectedDigest), digest.count == 32 else { return false }
        return actualDigest == expectedDigest
    }
}

#if DEBUG && !targetEnvironment(simulator)
private enum DeviceQAError: Error { case photosPermissionNotGranted, fixtureNotVerified, incompleteImportRequiresReview }
private struct DeviceQAReadOnlyManifest: Codable {
    struct Entry: Codable { let id: String; let name: String; let video: Bool }
    var schema = 1
    var run = UUID().uuidString
    var ready = false
    var entries: [Entry] = []
    func save(to url: URL) throws { try JSONEncoder().encode(self).write(to: url, options: [.atomic, .completeFileProtection]) }
}
private final class DeviceQACreatedIdentifier: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ identifier: String?) { lock.withLock { value = identifier } }
    func read() -> String? { lock.withLock { value } }
}
#endif


// B capability probe: first-party temporary media only, no PhotoKit calls.
extension CompressionAdapterTests {
    func testNativeQualityUsesWorstChromaChannelAndAllowsExactFlatFrames() throws {
        func pixel(luma:Int = 512,u:Int = 512,v:Int = 512) throws -> CVPixelBuffer {
            var created:CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault,64,48,kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,nil,&created),kCVReturnSuccess)
            let value = try XCTUnwrap(created); CVPixelBufferLockBaseAddress(value,[]); defer { CVPixelBufferUnlockBaseAddress(value,[]) }
            for plane in 0..<2 {
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(value,plane)).assumingMemoryBound(to:UInt16.self)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(value,plane)/2
                for y in 0..<CVPixelBufferGetHeightOfPlane(value,plane) { for x in 0..<64 { base[y*stride+x] = UInt16(plane == 0 ? luma:(x%2 == 0 ? u:v)) << 6 } }
            }; return value
        }
        let original = try pixel(), equal = try pixel(), singleChromaDamage = try pixel(u:528), black = try pixel(luma:64)
        XCTAssertTrue(try NativeVideoQuality.compare(original,equal,time:0).passes)
        let chroma = try NativeVideoQuality.compare(original,singleChromaDamage,time:0)
        XCTAssertGreaterThan(chroma.chromaMAE,0.01); XCTAssertFalse(chroma.passes,"A U-only error must not be averaged away by an unchanged V channel")
        XCTAssertFalse(try NativeVideoQuality.compare(original,black,time:0).passes)
        let hlg = CompressionColorMetadata(dynamicRange:.hlg,transfer:nil,primaries:nil,matrix:nil)
        XCTAssertTrue(ControlledVideoEncoder.supportsDolbyVisionHLGBase(Data([1,0,16,1,64]),color:hlg))
        XCTAssertFalse(ControlledVideoEncoder.supportsDolbyVisionHLGBase(Data([1,0,16,3,64]),color:hlg))
        XCTAssertFalse(ControlledVideoEncoder.supportsDolbyVisionHLGBase(Data([1,0,10,1,0]),color:hlg))
        XCTAssertFalse(ControlledVideoEncoder.supportsDolbyVisionHLGBase(Data([1]),color:hlg))
    }

    func testVideoRateUsesVideoTrackDurationInsteadOfAssetOffsetOrAudioTail() throws {
        let videoDuration = 8.0, assetDuration = 10.0
        XCTAssertEqual(try ControlledVideoEncoder.videoFrameRate(frames:240,videoDuration:videoDuration),30)
        XCTAssertEqual(try ControlledVideoEncoder.targetBitrate(videoPayloadBytes:10_000_000,duration:videoDuration,width:640,height:360,fps:30,hdr:true,profile:.balanced),8_000_000)
        XCTAssertEqual(try ControlledVideoEncoder.targetBitrate(videoPayloadBytes:10_000_000,duration:assetDuration,width:640,height:360,fps:24,hdr:true,profile:.balanced),6_400_000,"The old asset denominator would incorrectly strengthen .8 to .64 of video rate")
        XCTAssertThrowsError(try ControlledVideoEncoder.videoFrameRate(frames:600,videoDuration:videoDuration)) { XCTAssertEqual($0 as? CompressionFailure,.unsupportedFormat) }
        XCTAssertEqual(try ControlledVideoEncoder.videoFrameRate(frames:600,videoDuration:assetDuration),60,"The old denominator could conceal an actual75fps source")
        for duration in [0.0,-1,.infinity,.nan] { XCTAssertThrowsError(try ControlledVideoEncoder.videoFrameRate(frames:240,videoDuration:duration)) }
    }

    func testHEVCSourceEligibilityRejectsChromaConversionAndUnsupportedProfiles() {
        func configuration(profile:UInt8 = 2,chroma:UInt8 = 1,luma:UInt8 = 2,chromaDepth:UInt8 = 2) -> Data {
            var data = Data(repeating:0,count:23); data[0] = 1; data[1] = profile; data[16] = chroma; data[17] = luma; data[18] = chromaDepth; return data
        }
        XCTAssertTrue(ControlledVideoEncoder.supportsHEVCBase(configuration(),hdr:true))
        XCTAssertTrue(ControlledVideoEncoder.supportsHEVCBase(configuration(profile:1,luma:0,chromaDepth:0),hdr:false))
        for chroma:UInt8 in [0,2,3] { XCTAssertFalse(ControlledVideoEncoder.supportsHEVCBase(configuration(chroma:chroma),hdr:true)) }
        XCTAssertFalse(ControlledVideoEncoder.supportsHEVCBase(configuration(profile:4),hdr:true))
        XCTAssertFalse(ControlledVideoEncoder.supportsHEVCBase(configuration(chromaDepth:4),hdr:true))
        XCTAssertFalse(ControlledVideoEncoder.supportsHEVCBase(configuration(luma:4,chromaDepth:4),hdr:true))
        XCTAssertFalse(ControlledVideoEncoder.supportsHEVCBase(configuration(),hdr:false),"An SDR10 source cannot silently become SDR8")
        XCTAssertFalse(ControlledVideoEncoder.supportsHEVCBase(Data(repeating:0,count:19),hdr:true))
    }

    func testStageBWriterSettingDiagnostics() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSettings-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true); defer { try? FileManager.default.removeItem(at:root) }
        for variant in 0..<4 {
            var settings = Self.bSpikeSettings(range:"SDR",rate:7_000_000)
            if variant & 1 != 0 { settings[AVVideoAllowWideColorKey] = true }
            if variant & 2 != 0 { var compression = settings[AVVideoCompressionPropertiesKey] as! [String:Any]; compression[AVVideoExpectedSourceFrameRateKey] = 30.0; settings[AVVideoCompressionPropertiesKey] = compression }
            let writer = try AVAssetWriter(outputURL:root.appendingPathComponent("settings\(variant).mov"),fileType:.mov)
            print("B_SETTINGS variant=\(variant) canApply=\(writer.canApply(outputSettings:settings,forMediaType:.video))")
        }
    }

    func testStageBProfilesDoNotPromiseFixedResolution() {
        for profile in CompressionProfile.allCases {
            XCTAssertFalse(profile.detail.contains("720"))
            XCTAssertFalse(profile.detail.contains("1080"))
        }
    }

    func testStageBActualQualityRefusalNeverSavesOrConsumesAndBalancedCanSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BService-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true); defer { try? FileManager.default.removeItem(at:root) }
        let url = root.appendingPathComponent("source.mov"); try await Self.bSpikeGenerate(url,range:"HLG")
        let original = try Data(contentsOf:url), library = BCountingCompressionLibrary(), quota = MemoryCompressionQuotaLedger(), store = MemoryCompressionOperationStore()
        let directory = root.appendingPathComponent("exports")
        let exporter = VideoCompressionAdapter(directory:directory,assetResolver:{ _ in AVURLAsset(url:url) })
        let service = VideoCompressionService(exporter:exporter,library:library,operations:store,quota:quota)
        do { _ = try await service.compress(sourceID:"fixture",profile:.smaller,isLifetime:false,protectionAllowsExport:true); XCTFail("The measured HLG .7 quality regression must refuse") }
        catch { XCTAssertEqual(error as? CompressionFailure,.qualityFailed) }
        XCTAssertEqual(library.saves,0); XCTAssertEqual(try quota.read().consumedCount,0)
        let failed = try XCTUnwrap(try store.all().first); XCTAssertEqual(failed.state,.failed); XCTAssertGreaterThan(failed.attemptedOutputBytes ?? 0,0)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent(failed.id.uuidString).path))
        let saved = try await service.compress(sourceID:"fixture",profile:.balanced,isLifetime:false,protectionAllowsExport:true)
        XCTAssertEqual(saved.state,.completed); XCTAssertEqual(saved.algorithmVersion,2); XCTAssertTrue(saved.output?.encodingProof?.verifiesQuality == true)
        XCTAssertEqual(library.saves,1); XCTAssertEqual(library.verifications,1); XCTAssertEqual(try quota.read().consumedCount,1)
        XCTAssertEqual(try Data(contentsOf:url),original)
    }

    func testStageBRealWorkerCancellationAndWatchdogAreBounded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BDeadline-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true); defer { try? FileManager.default.removeItem(at:root) }
        let url = root.appendingPathComponent("source.mov"); try await Self.bSpikeGenerate(url,range:"HLG")
        let original = try Data(contentsOf:url), asset = AVURLAsset(url:url)
        let description = try await VideoCompressionAdapter.describe(asset), context = try await ControlledVideoEncoder.prepare(asset:asset,color:description.color)
        for timeout in [false,true] {
            let worker = ControlledVideoEncoder(context:context,profile:.balanced,identity:nil,segment:8,operationTimeLimit:timeout ? 0.05:nil)
            let output = root.appendingPathComponent(timeout ? "timeout.mov":"cancelled.mov")
            let started = Date()
            let task = Task.detached { try worker.encode(to:output,progress:{ _ in }) }
            if !timeout { try await Task.sleep(for:.milliseconds(100)); worker.cancel() }
            do { _ = try await task.value; XCTFail("Cancellation/deadline must stop the real encoder") }
            catch { XCTAssertEqual(error as? CompressionFailure,timeout ? .exportTimedOut:.cancelled) }
            XCTAssertLessThan(Date().timeIntervalSince(started),10)
        }
        XCTAssertEqual(try Data(contentsOf:url),original)
    }

    func testStageBHLGFullErrorDiagnostic() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BHLGFull-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true); defer { try? FileManager.default.removeItem(at:root) }
        let url = root.appendingPathComponent("source.mov")
        let adapter = VideoCompressionAdapter(directory:root.appendingPathComponent("exports"),assetResolver:{ _ in AVURLAsset(url:url) })
        var phase = "generate"
        do {
            print("B_HLG_STAGE generate begin")
            try await Self.bSpikeGenerate(url,range:"HLG",portrait:true,audio:true,vfr:true)
            phase = "inspect"; print("B_HLG_STAGE inspect begin")
            let source = try await adapter.inspect(sourceID:"hlg-full")
            phase = "export"; print("B_HLG_STAGE export begin")
            let id = UUID()
            let file = try await adapter.export(sourceID:"hlg-full",profile:.balanced,sampleDuration:nil,operationID:id,progress:{ _ in })
            phase = "validate"; print("B_HLG_STAGE validate begin bytes=\(file.bytes)")
            let output = try await adapter.validate(file:file,source:source,expectedDuration:source.duration)
            let proof = try XCTUnwrap(output.encodingProof)
            let attachment = XCTAttachment(data:try JSONEncoder().encode(output),uniformTypeIdentifier:"public.json"); attachment.name="B-production-HLG-full-diagnostic.json"; attachment.lifetime = .keepAlways; add(attachment)
            phase = "verifySavedResource"; print("B_HLG_STAGE verifySavedResource begin")
            let verified = await ControlledVideoEncoder.verifiesSavedAsset(AVURLAsset(url:file.url),color:output.color,proof:proof)
            XCTAssertTrue(verified)
            let metadata = try await ControlledVideoEncoder.prepare(asset:AVURLAsset(url:file.url),color:output.color)
            func changed(transform:CGAffineTransform? = nil,staticHDR:[String:Data]? = nil,audioFormat:CMFormatDescription? = nil) -> ControlledVideoEncoder.Context {
                .init(asset:metadata.asset,video:metadata.video,audio:metadata.audio,audioFormat:audioFormat ?? metadata.audioFormat,metadata:metadata.metadata,videoTimeRange:metadata.videoTimeRange,format:metadata.format,width:metadata.width,height:metadata.height,transform:transform ?? metadata.transform,duration:metadata.duration,color:metadata.color,hdr:metadata.hdr,staticMetadata:staticHDR ?? metadata.staticMetadata)
            }
            XCTAssertFalse(try ControlledVideoEncoder.matchesTechnicalProof(changed(transform:metadata.transform.concatenating(CGAffineTransform(rotationAngle:.pi))),proof:proof))
            XCTAssertFalse(try ControlledVideoEncoder.matchesTechnicalProof(changed(staticHDR:[kCMFormatDescriptionExtension_MasteringDisplayColorVolume as String:Data(repeating:1,count:24)]),proof:proof))
            let otherAudio = try XCTUnwrap(AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:48_000,channels:1,interleaved:true))
            XCTAssertFalse(try ControlledVideoEncoder.matchesTechnicalProof(changed(audioFormat:otherAudio.formatDescription),proof:proof))
            if let audioFormat = metadata.audioFormat, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat) {
                var description = asbd.pointee, cookieSize = 0
                if let cookie = CMAudioFormatDescriptionGetMagicCookie(audioFormat,sizeOut:&cookieSize), cookieSize > 0 {
                    var altered = Data(bytes:cookie,count:cookieSize); altered[altered.count-1] ^= 1
                    var newFormat:CMAudioFormatDescription?
                    let status = altered.withUnsafeBytes { CMAudioFormatDescriptionCreate(allocator:kCFAllocatorDefault,asbd:&description,layoutSize:0,layout:nil,magicCookieSize:altered.count,magicCookie:$0.baseAddress,extensions:nil,formatDescriptionOut:&newFormat) }
                    if status == noErr, let newFormat { XCTAssertFalse(try ControlledVideoEncoder.matchesTechnicalProof(changed(audioFormat:newFormat),proof:proof)) }
                    else { XCTAssertNotEqual(status,noErr,"Invalid modified codec cookie is refused before proof") }
                }
            }
            phase = "done"; print("B_HLG_STAGE done frames=\(proof.frameCount) minPSNR=\(proof.quality.map(\.lumaPSNR).min() ?? 0)")
            try adapter.cleanup(operationID:id)
        } catch {
            let ns = error as NSError
            print("B_HLG_AUDIO_DIFF \(String(describing:adapter.audioDifference))")
            print("B_HLG_ERROR phase=\(phase) internal=\(adapter.exportDiagnostic?.rawValue ?? "none") type=\(String(reflecting:type(of:error))) domain=\(ns.domain) code=\(ns.code)")
            throw error
        }
    }

    func testStageBProductionAdapterPreservesNativeSDRHDRPreviewFullVFRPortraitAndAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BProduction-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        var evidence: [CompressionValidatedOutput] = []
        for range in ["SDR","HLG","PQ"] {
            let url = root.appendingPathComponent(range+".mov")
            try await Self.bSpikeGenerate(url,range:range,portrait:range == "HLG",audio:range == "HLG",vfr:range == "HLG")
            let original = try Data(contentsOf:url)
            let adapter = VideoCompressionAdapter(directory:root.appendingPathComponent("exports"),assetResolver:{ _ in AVURLAsset(url:url) })
            var targets: [Int] = []
            for seconds: Double? in [2,nil] {
                let source = try await adapter.inspect(sourceID:range)
                let track = try await AVURLAsset(url:url).loadTracks(withMediaType:.video)[0]
                let format = try await track.load(.formatDescriptions)[0]
                let aperture = CMVideoFormatDescriptionGetCleanAperture(format,originIsAtTopLeft:true)
                let segments = try await track.load(.segments)
                print("B_PROD_SOURCE range=\(range) duration=\(source.duration) aperture=\(aperture) mappings=\(segments.map { [$0.timeMapping.source.duration.seconds,$0.timeMapping.target.duration.seconds] })")
                let context = try await ControlledVideoEncoder.prepare(asset:AVURLAsset(url:url),color:source.color)
                print("B_PROD_PREPARED \(context.width)x\(context.height)")
                if let audio = context.audio { let audioRange = try await audio.load(.timeRange); XCTAssertEqual(audioRange.duration.seconds,8,accuracy:0.03) }
                let diagnosticReader = try AVAssetReader(asset:context.asset), diagnosticOutput = AVAssetReaderTrackOutput(track:context.video,outputSettings:nil)
                diagnosticReader.add(diagnosticOutput); XCTAssertTrue(diagnosticReader.startReading())
                var diagnosticCount = 0, zeros = 0, changes = 0, missingFormats = 0
                while let sample = diagnosticOutput.copyNextSampleBuffer() {
                    diagnosticCount += CMSampleBufferGetNumSamples(sample)
                    if CMSampleBufferGetFormatDescription(sample) == nil { missingFormats += 1 }
                    if CMSampleBufferGetTotalSampleSize(sample) == 0 { zeros += 1; print("B_EMPTY count=\(CMSampleBufferGetNumSamples(sample)) pts=\(CMSampleBufferGetPresentationTimeStamp(sample)) duration=\(CMSampleBufferGetDuration(sample))") }
                    if let f = CMSampleBufferGetFormatDescription(sample), !CMFormatDescriptionEqual(f,otherFormatDescription:context.format) {
                        changes += 1
                        if changes == 1 { print("B_FORMAT_DIFF track=\(String(describing:CMFormatDescriptionGetExtensions(context.format))) packet=\(String(describing:CMFormatDescriptionGetExtensions(f)))") }
                    }
                }
                if range == "SDR" { XCTAssertGreaterThan(zeros,0) }; XCTAssertEqual(changes,0)
                print("B_SCAN_DIAG count=\(diagnosticCount) zeros=\(zeros) missingFormats=\(missingFormats) changes=\(changes) status=\(diagnosticReader.status.rawValue)")
                let id = UUID()
                let file: CompressionExportedFile
                do { file = try await adapter.export(sourceID:range,profile:.balanced,sampleDuration:seconds,operationID:id,progress:{ _ in }) }
                catch { print("B_PROD_FAILURE stage=\(adapter.exportDiagnostic?.rawValue ?? "prepare")"); throw error }
                let validated = try await adapter.validate(file:file,source:source,expectedDuration:seconds ?? source.duration)
                let proof = try XCTUnwrap(validated.encodingProof)
                let checkpoint = XCTAttachment(data:try JSONEncoder().encode(validated),uniformTypeIdentifier:"public.json")
                checkpoint.name = "B-production-"+range+"-"+String(seconds ?? 8)+".json"; checkpoint.lifetime = .keepAlways; add(checkpoint)
                print("B_PROD_OUTPUT range=\(range) seconds=\(seconds ?? 8) bytes=\(validated.bytes) target=\(proof.targetVideoBitrate) frames=\(proof.frameCount) minPSNR=\(proof.quality.map(\.lumaPSNR).min() ?? 0) minSSIM=\(proof.quality.map(\.lumaSSIM).min() ?? 0) maxChroma=\(proof.quality.map(\.chromaMAE).max() ?? 0)")
                let verified = await ControlledVideoEncoder.verifiesSavedAsset(AVURLAsset(url:file.url),color:validated.color,proof:proof)
                XCTAssertTrue(verified,"Saved-resource verifier binds exact encoded payload/timing proof without Photos writes")
                var tampered = proof; tampered.videoSampleDigest = "wrong"
                let rejectsTampered = await ControlledVideoEncoder.verifiesSavedAsset(AVURLAsset(url:file.url),color:validated.color,proof:tampered)
                XCTAssertFalse(rejectsTampered)
                if seconds == nil, range != "PQ" {
                    await bProductionColourAttach(url,name:range+"-production-source")
                    await bProductionColourAttach(file.url,name:range+"-production-copy")
                }
                XCTAssertTrue(proof.verifiesQuality); XCTAssertEqual(proof.quality.count,7)
                XCTAssertEqual(proof.width,640); XCTAssertEqual(proof.height,360); XCTAssertEqual(proof.bitDepth,range == "SDR" ? 8:10)
                XCTAssertEqual(validated.hasAudio,range == "HLG")
                XCTAssertEqual(proof.sourceTimingDigest,proof.outputTimingDigest)
                if range == "HLG" { XCTAssertNotNil(proof.audioPayloadDigest); XCTAssertGreaterThan(validated.displayHeight,validated.displayWidth) }
                targets.append(proof.targetVideoBitrate); evidence.append(validated)
                if seconds == nil {
                    XCTAssertGreaterThanOrEqual(source.bytes-file.bytes,1_000_000)
                    XCTAssertGreaterThanOrEqual(Double(source.bytes-file.bytes)/Double(source.bytes),0.05)
                }
                try adapter.cleanup(operationID:id)
            }
            XCTAssertEqual(targets[0],targets[1],"Preview and full derive one whole-source recipe")
            XCTAssertEqual(try Data(contentsOf:url),original)
        }
        let attachment = XCTAttachment(data:try JSONEncoder().encode(evidence),uniformTypeIdentifier:"public.json")
        attachment.name="B-production-adapter-evidence.json"; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testStageBRealControlledHEVCBitrateSpike() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSpike-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var evidence: [[String: Any]] = []
        for range in ["SDR", "HLG", "PQ"] {
            let source = root.appendingPathComponent(range + "-source.mov")
            try await Self.bSpikeGenerate(source, range: range)
            let scan = try await Self.bSpikeRead(source, range: range)
            XCTAssertEqual(scan.frames, 240)
            let sourceBytes = try Data(contentsOf: source).count
            try bSpikeAttach(scan.references[3], name: range + "-source")
            var measured: [Int] = []
            for ratio in [0.7, 0.8, 0.9] {
                let output = root.appendingPathComponent(range + String(ratio) + ".mov")
                let target = Int(Double(scan.bytes * 8) / 8 * ratio)
                try await Self.bSpikeTranscode(source, to: output, range: range, target: target)
                let result = try await Self.bSpikeRead(output, range: range)
                XCTAssertEqual(result.frames, scan.frames)
                let formats = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)[0].load(.formatDescriptions)
                let atoms = CMFormatDescriptionGetExtension(formats[0], extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Data]
                let hvcc = try XCTUnwrap(atoms?["hvcC"])
                XCTAssertGreaterThan(hvcc.count, 18)
                let depth = 8 + Int(hvcc[17] & 7)
                XCTAssertEqual(depth, range == "SDR" ? 8 : 10)
                if ratio == 0.8 { try bSpikeAttach(result.references[3], name: range + "-balanced-copy") }
                let bytes = try Data(contentsOf: output).count; measured.append(bytes)
                let asset = AVURLAsset(url: output)
                let description = try await VideoCompressionAdapter.describe(asset)
                XCTAssertEqual(description.color?.dynamicRange, range == "SDR" ? .sdr : range == "HLG" ? .hlg : .pq)
                let ssim = zip(scan.references, result.references).map { Self.bSpikeSSIM($0, $1) }
                let chroma = zip(scan.chroma, result.chroma).map { a,b in zip(a,b).reduce(0.0) { $0 + abs($1.0 - $1.1) } / Double(a.count) }
                let psnr = zip(scan.references, result.references).map { a, b in
                    let mse = zip(a,b).reduce(0.0) { $0 + pow($1.0 - $1.1, 2) } / Double(a.count)
                    return mse == 0 ? 999 : -10 * log10(mse)
                }
                print("B_SPIKE range=\(range) ratio=\(ratio) target=\(target) sourceFile=\(sourceBytes) outputFile=\(bytes) sourceVideo=\(scan.bytes) outputVideo=\(result.bytes) frames=\(result.frames) native=\(result.pixelFormat) PSNR=\(psnr) SSIM=\(ssim) chromaMAE=\(chroma)")
                evidence.append(["range":range,"ratio":ratio,"targetBitsPerSecond":target,"sourceFileBytes":sourceBytes,"outputFileBytes":bytes,"sourceVideoPayloadBytes":scan.bytes,"outputVideoPayloadBytes":result.bytes,"frames":result.frames,"encodedLumaDepth":depth,"decodedPixelFormat":result.pixelFormat,"PSNR":psnr,"SSIM":ssim,"chromaMAE":chroma])
                XCTAssertEqual(result.pixelFormat, range == "SDR" ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            }
            XCTAssertLessThan(measured[0], measured[2], "HEVC bitrate setting must produce a real rate response")
            let checkpoint = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted,.sortedKeys]), uniformTypeIdentifier: "public.json")
            checkpoint.name = "B-spike-" + range + "-checkpoint.json"; checkpoint.lifetime = .keepAlways; add(checkpoint)
        }
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted,.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "B-spike-eight-second-native-quality.json"; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func bProductionColourAttach(_ url: URL,name: String) async {
        do {
            let generator = AVAssetImageGenerator(asset:AVURLAsset(url:url)); generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            let frame = try await generator.image(at:CMTime(seconds:4,preferredTimescale:600))
            let attachment = XCTAttachment(image:UIImage(cgImage:frame.image)); attachment.name = name+"-display-preview-not-HDR-display-proof"; attachment.lifetime = .keepAlways; add(attachment)
        } catch {
            let attachment = XCTAttachment(string:"Display preview unavailable on this workstation; native YUV/metadata quality checks are separate.")
            attachment.name = name+"-display-unavailable"; attachment.lifetime = .keepAlways; add(attachment)
        }
    }

    private func bSpikeAttach(_ values: [Double], name: String) throws {
        let bytes = Data(values.map { UInt8(min(255,max(0,$0*255))) })
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let image = try XCTUnwrap(CGImage(width:640,height:360,bitsPerComponent:8,bitsPerPixel:8,bytesPerRow:640,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGBitmapInfo(rawValue:0),provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
        let attachment = XCTAttachment(image: UIImage(cgImage: image)); attachment.name = name + "-native-nonlinear-luma-grayscale-not-HDR-display"; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testStageBRealSevereDamageFailsAndFlatFramesRemainValid() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BDamage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for flat in [false,true] {
            let source = root.appendingPathComponent(flat ? "flat.mov" : "texture.mov"), output = root.appendingPathComponent(flat ? "flat-copy.mov" : "damaged.mov")
            try await Self.bSpikeGenerate(source, range:"HLG", flat:flat)
            let before = try await Self.bSpikeRead(source, range:"HLG")
            try await Self.bSpikeTranscode(source, to:output, range:"HLG", target:flat ? 1_500_000 : 200_000)
            let after = try await Self.bSpikeRead(output, range:"HLG")
            let psnr = zip(before.references,after.references).map { a,b in let mse = zip(a,b).reduce(0.0) { $0 + pow($1.0-$1.1,2) }/Double(a.count); return mse == 0 ? 999 : -10*log10(mse) }
            let ssim = zip(before.references,after.references).map { Self.bSpikeSSIM($0,$1) }
            let passes = zip(psnr,ssim).allSatisfy { $0 >= 40 && $1 >= 0.98 }
            XCTAssertEqual(passes,flat)
            let data = try JSONSerialization.data(withJSONObject:["flat":flat,"target":flat ? 1_500_000 : 200_000,"PSNR":psnr,"SSIM":ssim,"passes":passes],options:[.prettyPrinted,.sortedKeys])
            let attachment = XCTAttachment(data:data,uniformTypeIdentifier:"public.json"); attachment.name = flat ? "B-flat-positive.json" : "B-real-severe-damage-negative.json"; attachment.lifetime = .keepAlways; add(attachment)
            try bSpikeAttach(before.references[3],name:flat ? "flat-source" : "damage-source")
            try bSpikeAttach(after.references[3],name:flat ? "flat-copy" : "damaged-copy")
            print("B_DAMAGE flat=\(flat) PSNR=\(psnr) SSIM=\(ssim) passes=\(passes)")
        }
    }

    private static func bSpikeSettings(range: String, rate: Int) -> [String: Any] {
        var settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 640, AVVideoHeightKey: 360,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: rate, AVVideoProfileLevelKey: range == "SDR" ? kVTProfileLevel_HEVC_Main_AutoLevel as String : kVTProfileLevel_HEVC_Main10_AutoLevel as String]]
        settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: range == "SDR" ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: range == "SDR" ? AVVideoTransferFunction_ITU_R_709_2 : range == "HLG" ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ,
            AVVideoYCbCrMatrixKey: range == "SDR" ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_2020]
        return settings
    }
    private static func bSpikeGenerate(_ url: URL, range: String, flat: Bool = false, portrait: Bool = false, audio: Bool = false, vfr: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: bSpikeSettings(range: range, rate: 16_000_000))
        if portrait { input.transform = CGAffineTransform(rotationAngle:.pi/2) }
        writer.add(input)
        let audioInput = audio ? AVAssetWriterInput(mediaType:.audio,outputSettings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:44_100,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:64_000]) : nil
        if let audioInput { writer.add(audioInput) }
        let format = range == "SDR" ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: format])
        guard writer.startWriting() else { throw writer.error ?? CompressionFailure.exportFailed }; writer.startSession(atSourceTime: .zero)
        let fixtureDeadline = Date().addingTimeInterval(60)
        let audioTask = Task { @MainActor in if let audioInput { try await appendTestAudio(to:audioInput,seconds:8) } }
        defer { audioTask.cancel() }
        for frame in 0..<240 {
            while !input.isReadyForMoreMediaData { guard Date() < fixtureDeadline else { writer.cancelWriting(); throw CompressionFailure.exportTimedOut }; guard writer.status == .writing else { throw writer.error ?? CompressionFailure.exportFailed }; try await Task.sleep(for: .milliseconds(2)) }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, format, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pixel) == 0, let pixel else { throw CompressionFailure.invalidOutput }
            CVPixelBufferLockBaseAddress(pixel, [])
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane)!
                let rows = CVPixelBufferGetHeightOfPlane(pixel, plane), stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane)
                for y in 0..<rows { for x in 0..<640 {
                    // Gradient, moving fine texture, blocks and text-like sharp strokes.
                    let noise = ((x &* 73856093) ^ (y &* 19349663) ^ (frame &* 83492791)) & 255
                    let pattern = y < 120 ? (x + frame * 3) % 640 * 800 / 640 : y < 240 ? (noise * 3 + (x + y + frame) % 100) : ((x / 5 + y / 7 + frame / 3) % 2 == 0 ? 120 : 730)
                    let code = flat ? 512 : plane == 0 ? 64 + min(850, pattern) : 450 + ((x / 16 + y / 12 + frame) % 120)
                    if range == "SDR" { base.assumingMemoryBound(to: UInt8.self)[y * stride + x] = UInt8(code / 4) }
                    else { base.assumingMemoryBound(to: UInt16.self)[y * stride / 2 + x] = UInt16(code) << 6 }
                } }
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            let pts = vfr ? CMTime(value:Int64(frame/2*8+(frame%2 == 1 ? 5:0)),timescale:120) : CMTime(value:Int64(frame),timescale:30)
            guard adaptor.append(pixel, withPresentationTime:pts) else { throw writer.error ?? CompressionFailure.exportFailed }
        }
        input.markAsFinished(); try await audioTask.value; writer.endSession(atSourceTime:CMTime(seconds:8,preferredTimescale:600)); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CompressionFailure.exportFailed }
    }
    private static func bSpikeTranscode(_ source: URL, to url: URL, range: String, target: Int) async throws {
        let asset = AVURLAsset(url: source), track = try await asset.loadTracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let format = range == "SDR" ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format]); reader.add(output)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: bSpikeSettings(range: range, rate: target)); writer.add(input)
        guard writer.startWriting(), reader.startReading() else { throw writer.error ?? reader.error ?? CompressionFailure.exportFailed }; writer.startSession(atSourceTime: .zero)
        while let sample = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData { guard writer.status == .writing else { throw writer.error ?? CompressionFailure.exportFailed }; try await Task.sleep(for: .milliseconds(2)) }
            guard input.append(sample) else { throw writer.error ?? CompressionFailure.exportFailed }
        }
        guard reader.status == .completed else { throw reader.error ?? CompressionFailure.exportFailed }
        input.markAsFinished(); await writer.finishWriting(); guard writer.status == .completed else { throw writer.error ?? CompressionFailure.exportFailed }
    }
    private static func bSpikeRead(_ url: URL, range: String) async throws -> (bytes: Int, frames: Int, pixelFormat: OSType, references: [[Double]], chroma: [[Double]]) {
        let asset = AVURLAsset(url: url), track = try await asset.loadTracks(withMediaType: .video)[0]
        let compressed = try AVAssetReader(asset: asset), data = AVAssetReaderTrackOutput(track: track, outputSettings: nil); compressed.add(data)
        guard compressed.startReading() else { throw CompressionFailure.exportFailed }; var bytes = 0
        while let sample = data.copyNextSampleBuffer() { bytes += CMSampleBufferGetTotalSampleSize(sample) }
        let reader = try AVAssetReader(asset: asset)
        let requested = range == "SDR" ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: requested]); reader.add(output)
        guard reader.startReading() else { throw CompressionFailure.exportFailed }
        var frames = 0, format: OSType = 0, references: [[Double]] = [], chroma: [[Double]] = []
        while let sample = output.copyNextSampleBuffer() {
            let pixel = CMSampleBufferGetImageBuffer(sample)!; format = CVPixelBufferGetPixelFormatType(pixel)
            if [12,48,84,120,156,192,228].contains(frames) {
                CVPixelBufferLockBaseAddress(pixel, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
                let base = CVPixelBufferGetBaseAddressOfPlane(pixel,0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pixel,0)
                var values: [Double] = []; values.reserveCapacity(640*360)
                for y in 0..<360 { for x in 0..<640 {
                    let value = range == "SDR" ? Int(base.assumingMemoryBound(to: UInt8.self)[y*stride+x])*4 : Int(base.assumingMemoryBound(to: UInt16.self)[y*stride/2+x] >> 6)
                    values.append(Double(value-64)/876)
                } }; references.append(values)
                let cbase = CVPixelBufferGetBaseAddressOfPlane(pixel,1)!, cstride = CVPixelBufferGetBytesPerRowOfPlane(pixel,1)
                var c: [Double] = []
                for y in 0..<180 { for x in 0..<640 {
                    let value = range == "SDR" ? Int(cbase.assumingMemoryBound(to: UInt8.self)[y*cstride+x])*4 : Int(cbase.assumingMemoryBound(to: UInt16.self)[y*cstride/2+x] >> 6)
                    c.append(Double(value-512)/896)
                } }; chroma.append(c)
            }
            frames += 1
        }
        guard reader.status == .completed else { throw reader.error ?? CompressionFailure.exportFailed }
        return (bytes, frames, format, references, chroma)
    }
    // Consistent windowed equivalent: non-overlapping 8×8 uniform-weight SSIM.
    private static func bSpikeSSIM(_ a: [Double], _ b: [Double]) -> Double {
        var sum = 0.0, windows = 0
        for oy in stride(from: 0, to: 360, by: 8) { for ox in stride(from: 0, to: 640, by: 8) {
            var n = 0.0, x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
            for iy in oy..<min(360,oy+8) { for ix in ox..<min(640,ox+8) {
                let av = a[iy*640+ix], bv = b[iy*640+ix]; n += 1; x += av; y += bv; xx += av*av; yy += bv*bv; xy += av*bv
            } }
            x /= n; y /= n
            let vx = max(0,xx/n-x*x), vy = max(0,yy/n-y*y), cov = xy/n-x*y
            sum += ((2*x*y+0.0001)*(2*cov+0.0009))/((x*x+y*y+0.0001)*(vx+vy+0.0009)); windows += 1
        } }
        return sum/Double(windows)
    }

}

@MainActor private final class BCountingCompressionLibrary: CompressionPhotoLibraryWriting {
    var saves = 0
    var verifications = 0
    func save(file:URL,recordPlaceholder:@escaping @Sendable (String)throws->Void) async throws -> String {
        saves += 1; try recordPlaceholder("generated-mock-output"); return "generated-mock-output"
    }
    func verify(outputID:String,expected:CompressionValidatedOutput) async throws -> Bool { verifications += 1; return expected.encodingProof?.verifiesQuality == true }
    func exists(sourceID:String) -> Bool { true }
}
