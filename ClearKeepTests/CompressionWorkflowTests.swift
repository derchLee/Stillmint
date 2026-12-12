import XCTest
@testable import ClearKeep

@MainActor
final class CompressionWorkflowTests: XCTestCase {
    func testMinimumSavingsRejectsLowBenefitAndUnknownMeasurementsBeforePhotosAndQuota() async throws {
        for (source, output, measured, expected) in [
            (20_000_000 as Int64, 19_000_001 as Int64, true, "insufficientSavings"),
            (40_000_000, 39_000_000, true, "insufficientSavings"),
            (40_000_000, 40_000_001, true, "insufficientSavings"),
            (900_000, 100_000, true, "insufficientSavings"),
            (20_000_000, 10_000_000, false, "sizeUnavailable"),
            (18_781_245, 18_757_515, true, "insufficientSavings"),
            (43_916_544, 43_872_986, true, "insufficientSavings")
        ] {
            let h = CompressionHarness()
            h.exporter.source.bytes = source; h.exporter.source.bytesAreMeasured = measured
            h.exporter.outputBytes = output
            if source == 18_781_245 || source == 43_916_544 {
                h.exporter.source.duration = source == 18_781_245 ? 17.0333 : 39.8667
                h.exporter.source.displayWidth = 1080; h.exporter.source.displayHeight = 1920
                h.exporter.source.color = .init(dynamicRange: .hlg, transfer: "HLG", primaries: "BT.2020", matrix: "BT.2020")
                XCTAssertEqual(source - output, source == 18_781_245 ? 23_730 : 43_558)
            }
            do {
                _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
                XCTFail("Low or unmeasured benefit must be rejected")
            } catch { XCTAssertEqual((error as? CompressionFailure)?.rawValue, expected) }
            XCTAssertEqual(h.library.saveCount, 0)
            XCTAssertEqual(try h.quota.read().consumedCount, 0)
            XCTAssertFalse(h.service.isBusy)
            XCTAssertEqual(h.service.activeOperation?.state, .failed)
            XCTAssertEqual(h.exporter.cleaned.count, 1)
            XCTAssertFalse(try h.operations.all().contains { [.saving, .pendingVerification, .verified].contains($0.state) })
        }
    }

    func testMinimumSavingsAcceptsExactFivePercentAndOneMillionBytes() async throws {
        let h = CompressionHarness(); h.exporter.source.bytes = 20_000_000; h.exporter.outputBytes = 19_000_000
        let job = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertEqual(job.state, .completed); XCTAssertEqual(h.library.saveCount, 1)
        XCTAssertEqual(try h.quota.read().consumedCount, 1)
    }

    func testPreviewIsAtMostTenSecondsAndNeverSavesOrConsumesQuota() async throws {
        let harness = CompressionHarness()
        let sample = try await harness.service.preview(sourceID: "source", profile: .balanced)
        XCTAssertEqual(sample.duration, 10)
        XCTAssertEqual(harness.exporter.sampleDurations, [10])
        XCTAssertEqual(harness.library.saveCount, 0)
        XCTAssertEqual(try harness.quota.read().consumedCount, 0)
    }

    func testVerifiedSaveConsumesOneIndependentExportAndKeepsBoth() async throws {
        let h = CompressionHarness()
        let operation = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertEqual(operation.state, .completed)
        XCTAssertEqual(operation.outputID, "output")
        XCTAssertEqual(try h.quota.read().consumedCount, 1)
        XCTAssertEqual(h.library.saveCount, 1)
        XCTAssertTrue(operation.keepsOriginal)
        XCTAssertEqual(operation.receipt?.potentialSavingsBytes, 5_000_000)
    }

    func testPendingVerificationRetryNeverResavesAndChargesOnlyOnce() async throws {
        let h = CompressionHarness(); h.library.verified = false
        let pending = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertEqual(pending.state, .pendingVerification)
        XCTAssertEqual(try h.quota.read().consumedCount, 0)
        h.library.verified = true
        let done = try await h.service.retryVerification(operationID: pending.id, isLifetime: false)
        _ = try await h.service.retryVerification(operationID: pending.id, isLifetime: false)
        XCTAssertEqual(done.state, .completed)
        XCTAssertEqual(h.library.saveCount, 1)
        XCTAssertEqual(try h.quota.read().consumedCount, 1)
    }

    func testUnresolvedSavedOutputBlocksAnotherExportWithoutConsumingAllowance() async throws {
        let h = CompressionHarness(); h.library.verified = false
        _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        do { _ = try await h.service.compress(sourceID: "another-source", profile: .balanced, isLifetime: false, protectionAllowsExport: true); XCTFail("Unresolved save must block another export") }
        catch { }
        XCTAssertEqual(h.library.saveCount, 1)
        XCTAssertEqual(try h.quota.read().consumedCount, 0)
    }

    func testCleanupProofRejectsSourceOrOutputThatChangedAfterVerification() async throws {
        let h = CompressionHarness(); h.library.requiresModificationIdentity = true
        h.exporter.source.modificationIdentity = "source-v1"
        _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        h.library.identities["source"] = "source-v2"
        let sourceChanged = try await h.service.cleanupProof(sourceID: "source", protected: false)
        XCTAssertNil(sourceChanged)
        h.library.identities["source"] = "source-v1"; h.library.identities["output"] = "output-v2"
        let outputChanged = try await h.service.cleanupProof(sourceID: "source", protected: false)
        XCTAssertNil(outputChanged)
    }

    func testCleanupProofRechecksIdentityAfterAsyncVerification() async throws {
        let h = CompressionHarness(); h.library.requiresModificationIdentity = true
        h.exporter.source.modificationIdentity = "source-v1"
        _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        h.library.onVerify = { h.library.identities["source"] = "source-v2" }
        let proof = try await h.service.cleanupProof(sourceID: "source", protected: false)
        XCTAssertNil(proof)
    }

    func testPlaceholderPersistenceFailureLeavesAmbiguousSaveAndBlocksNewExport() async throws {
        let h = CompressionHarness(); h.operations.failPlaceholderPersistence = true
        do { _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true); XCTFail("Expected durable mapping failure") }
        catch { }
        XCTAssertEqual(h.service.activeOperation?.state, .pendingVerification)
        XCTAssertEqual(try h.quota.read().consumedCount, 0)
        do { _ = try await h.service.compress(sourceID: "another-source", profile: .balanced, isLifetime: false, protectionAllowsExport: true); XCTFail("Ambiguous save must block new export") }
        catch { }
        XCTAssertEqual(h.library.saveCount, 1)
    }

    func testExplicitFailureBeforeVideoResourceRegistrationAllowsNewJobWithoutQuotaUse() async throws {
        let h = CompressionHarness(); h.library.saveFailure = .saveIntentFailed
        do { _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true); XCTFail("Expected pre-resource intent failure") }
        catch { }
        XCTAssertEqual(h.service.activeOperation?.state, .failed)
        XCTAssertEqual(try h.quota.read().consumedCount, 0)
        h.library.saveFailure = nil
        let next = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertEqual(next.state, .completed)
        XCTAssertEqual(try h.quota.read().consumedCount, 1)
    }

    func testSourceIdentityChangedAfterQualityValidationStopsBeforePhotosAndQuota() async throws {
        let h = CompressionHarness()
        h.library.requiresModificationIdentity = true
        h.exporter.source.modificationIdentity = "source-v1"
        h.exporter.onValidation = { h.library.identities["source"] = "source-v2" }
        do { _ = try await h.service.compress(sourceID:"source",profile:.balanced,isLifetime:false,protectionAllowsExport:true); XCTFail("Changed source must not authorize a stale copy") }
        catch { XCTAssertEqual(error as? CompressionFailure,.sourceChanged) }
        XCTAssertEqual(h.library.saveCount,0); XCTAssertEqual(try h.quota.read().consumedCount,0)
        XCTAssertEqual(try h.operations.all().first?.state,.failed)
        XCTAssertGreaterThan(try h.operations.all().first?.attemptedOutputBytes ?? 0,0)
    }

    func testFailureCancellationAndSaveFailureNeverConsume() async throws {
        for failure in [CompressionFailure.exportFailed, .cancelled, .saveFailed, .invalidOutput, .alreadyEfficient, .qualityFailed, .qualityUnverified, .exportTimedOut] {
            let h = CompressionHarness()
            if failure == .saveFailed { h.library.saveFailure = failure }
            else if [.invalidOutput,.qualityFailed,.qualityUnverified].contains(failure) { h.exporter.validationFailure = failure }
            else { h.exporter.exportFailure = failure }
            do { _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true); XCTFail("Expected failure") }
            catch { }
            XCTAssertEqual(try h.quota.read().consumedCount, 0)
            if failure != .saveFailed { XCTAssertEqual(h.library.saveCount,0) }
            XCTAssertEqual(h.exporter.cleaned.count, 1)
        }
    }

    func testTwentiethAllowedTwentyFirstBlockedButPreviewRemainsFree() async throws {
        let h = CompressionHarness()
        h.quota.snapshot = CompressionQuotaSnapshot(consumedOperationIDs: Set((0..<19).map { _ in UUID() }))
        _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        do { _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true); XCTFail("Expected allowance exhausted") }
        catch { XCTAssertEqual(error as? CompressionFailure, .purchaseRequired) }
        _ = try await h.service.preview(sourceID: "source", profile: .balanced)
        XCTAssertEqual(try h.quota.read().consumedCount, 20)
        XCTAssertEqual(h.library.saveCount, 1)
    }

    func testLifetimeDoesNotResetConsumedFreeCountAndDistinctJobsCountSeparately() async throws {
        let h = CompressionHarness()
        _ = try await h.service.compress(sourceID: "source", profile: .smaller, isLifetime: false, protectionAllowsExport: true)
        _ = try await h.service.compress(sourceID: "source", profile: .higherQuality, isLifetime: false, protectionAllowsExport: true)
        _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: true, protectionAllowsExport: true)
        XCTAssertEqual(try h.quota.read().consumedCount, 2)
    }

    func testDiskSpaceFailsBeforeExportWithoutCommercialSizeOrDurationLimit() async throws {
        let h = CompressionHarness(); h.exporter.availableBytes = 1
        do { _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true); XCTFail("Expected low space") }
        catch { XCTAssertEqual(error as? CompressionFailure, .insufficientDiskSpace) }
        XCTAssertEqual(h.exporter.exports, 0)
        h.exporter.availableBytes = Int64.max
        h.exporter.source.duration = 20_000
        h.exporter.source.bytes = 40_000_000_000
        _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertEqual(h.exporter.exports, 1)
    }

    func testProtectionBlocksFullExportButAllowsPreviewAndProofRequiresAccessibleOutput() async throws {
        let h = CompressionHarness()
        do { _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: false); XCTFail("Expected protected") }
        catch { XCTAssertEqual(error as? CompressionFailure, .protectedSource) }
        _ = try await h.service.preview(sourceID: "source", profile: .balanced)
        _ = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        let valid = try await h.service.cleanupProof(sourceID: "source", protected: false)
        XCTAssertNotNil(valid)
        let protected = try await h.service.cleanupProof(sourceID: "source", protected: true)
        XCTAssertNil(protected)
        h.library.verified = false
        let absent = try await h.service.cleanupProof(sourceID: "source", protected: false)
        XCTAssertNil(absent)
    }

    func testSuccessfulReceiptHasNoAssetIdentifiersAndLegacyNoSavingsRemainsClamped() async throws {
        let h = CompressionHarness()
        let op = try await h.service.compress(sourceID: "sensitive-source-id", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertEqual(op.receipt?.potentialSavingsBytes, 5_000_000)
        let legacy = CompressionReceipt(operationID: UUID(), date: Date(), sourceBytes: 1_000, sourceBytesAreMeasured: true, outputBytes: 2_000)
        XCTAssertEqual(legacy.potentialSavingsBytes, 0, "Legacy receipts remain readable without rewriting history")
        let data = try JSONEncoder().encode(try XCTUnwrap(op.receipt))
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("sensitive-source-id")); XCTAssertFalse(json.contains("output" + "ID"))
    }

    func testUnknownSaveStateAfterCrashNeverExportsOrSavesAgain() async throws {
        let h = CompressionHarness()
        var op = CompressionOperation(sourceID: "source", profile: .balanced)
        op.state = .saving
        try h.operations.save(op)
        let pending = try await h.service.retryVerification(operationID: op.id, isLifetime: false)
        XCTAssertEqual(pending.state, .pendingVerification)
        XCTAssertEqual(h.exporter.exports, 0); XCTAssertEqual(h.library.saveCount, 0)
        XCTAssertEqual(try h.quota.read().consumedCount, 0)
    }

    func testFullScopeConfirmedMissingPendingOutputResolvesFailedAndAllowsNewJob() async throws {
        let h = CompressionHarness(); h.library.verified = false
        let pending = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        h.library.confirmedMissing = true
        let failed = try await h.service.retryVerification(operationID: pending.id, isLifetime: false)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(try h.quota.read().consumedCount, 0)
        h.library.verified = true; h.library.confirmedMissing = false
        let newJob = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertNotEqual(newJob.id, pending.id)
        XCTAssertEqual(newJob.state, .completed)
        XCTAssertEqual(h.library.saveCount, 2)
        XCTAssertEqual(try h.quota.read().consumedCount, 1)
    }

    func testCompletedReceiptOutboxReplaysUntilAcknowledgedWithoutSavingOrChargingAgain() async throws {
        let h = CompressionHarness()
        let job = try await h.service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        let relaunched = VideoCompressionService(exporter: h.exporter, library: h.library, operations: h.operations, quota: h.quota)
        XCTAssertEqual(try relaunched.uncommittedCompletedOperations().map(\.id), [job.id])
        XCTAssertEqual(try relaunched.uncommittedCompletedOperations().map(\.id), [job.id])
        try relaunched.acknowledgeActivity(operationID: job.id)
        try relaunched.acknowledgeActivity(operationID: job.id)
        XCTAssertTrue(try relaunched.uncommittedCompletedOperations().isEmpty)
        XCTAssertEqual(try h.operations.load(id: job.id)?.activityCommitted, true)
        _ = try await relaunched.retryVerification(operationID: job.id, isLifetime: false)
        XCTAssertEqual(h.library.saveCount, 1)
        XCTAssertEqual(try h.quota.read().consumedCount, 1)
    }

    func testFileStoreAcceptsV2PreflightBeforeExportProofExists() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var job = CompressionOperation(sourceID: "source", profile: .balanced); job.algorithmVersion = 2
        let store = FileCompressionOperationStore(directory: directory)
        XCTAssertNoThrow(try store.save(job))
        XCTAssertEqual(try store.load(id: job.id), job)
    }

    func testFileStoreV2WorkflowCompletesAndReopensReceiptWithoutAnotherSaveOrCharge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let exporter = FakeCompressionExporter(); exporter.algorithmVersion = 2; exporter.encodingProof = validV2Proof()
        let library = FakeCompressionLibrary(); let quota = MemoryCompressionQuotaLedger()
        let store = FileCompressionOperationStore(directory: directory)
        let service = VideoCompressionService(exporter: exporter, library: library, operations: store, quota: quota)
        let job = try await service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
        XCTAssertEqual(job.algorithmVersion, 2); XCTAssertEqual(job.state, .completed)
        let reopened = FileCompressionOperationStore(directory: directory)
        XCTAssertEqual(try reopened.load(id: job.id), job)
        let relaunched = VideoCompressionService(exporter: exporter, library: library, operations: reopened, quota: quota)
        XCTAssertEqual(try relaunched.uncommittedCompletedOperations().map(\.id), [job.id])
        _ = try await relaunched.retryVerification(operationID: job.id, isLifetime: false)
        try relaunched.acknowledgeActivity(operationID: job.id)
        try relaunched.acknowledgeActivity(operationID: job.id)
        XCTAssertTrue(try relaunched.uncommittedCompletedOperations().isEmpty)
        XCTAssertEqual(library.saveCount, 1); XCTAssertEqual(exporter.exports, 1)
        XCTAssertEqual(try quota.read().consumedCount, 1)
    }

    func testFileStorePendingV1AndV2RecoverWithoutSavingAgainOrUpgradingLegacyProof() async throws {
        for version in [1, 2] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let exporter = FakeCompressionExporter(); exporter.algorithmVersion = version
            exporter.encodingProof = version == 2 ? validV2Proof() : nil
            let library = FakeCompressionLibrary(); library.verified = false
            let quota = MemoryCompressionQuotaLedger()
            let service = VideoCompressionService(exporter: exporter, library: library, operations: FileCompressionOperationStore(directory: directory), quota: quota)
            let pending = try await service.compress(sourceID: "source", profile: .balanced, isLifetime: false, protectionAllowsExport: true)
            XCTAssertEqual(pending.state, .pendingVerification)
            XCTAssertEqual(try quota.read().consumedCount, 0)
            let reopened = FileCompressionOperationStore(directory: directory)
            XCTAssertEqual(try reopened.load(id: pending.id), pending)
            library.verified = true
            let relaunched = VideoCompressionService(exporter: exporter, library: library, operations: reopened, quota: quota)
            let completed = try await relaunched.retryVerification(operationID: pending.id, isLifetime: false)
            _ = try await relaunched.retryVerification(operationID: pending.id, isLifetime: false)
            XCTAssertEqual(completed.algorithmVersion, version); XCTAssertEqual(completed.state, .completed)
            XCTAssertEqual(completed.output?.encodingProof, exporter.encodingProof)
            XCTAssertEqual(library.saveCount, 1); XCTAssertEqual(exporter.exports, 1)
            XCTAssertEqual(try quota.read().consumedCount, 1)
        }
    }

    func testFileStoreKnownVersionsPreserveLegacyAndRejectUnknownWithoutChangingBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileCompressionOperationStore(directory: directory)
        let legacy = CompressionOperation(sourceID: "legacy", profile: .balanced)
        try store.save(legacy)
        let url = directory.appendingPathComponent("operations.json")
        let original = try Data(contentsOf: url)
        XCTAssertEqual(try FileCompressionOperationStore(directory: directory).load(id: legacy.id), legacy)
        XCTAssertEqual(try Data(contentsOf: url), original, "Read must never migrate legacy records")
        for version in [-1, 0, 3, 999] {
            var unsupported = legacy; unsupported.id = UUID(); unsupported.algorithmVersion = version
            XCTAssertThrowsError(try store.save(unsupported))
            XCTAssertEqual(try Data(contentsOf: url), original)
            var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            var values = try XCTUnwrap(envelope["operations"] as? [[String: Any]])
            values[0]["algorithmVersion"] = version; envelope["operations"] = values
            let unknown = try JSONSerialization.data(withJSONObject: envelope)
            try unknown.write(to: url)
            XCTAssertThrowsError(try store.all()); XCTAssertThrowsError(try store.save(legacy))
            XCTAssertEqual(try Data(contentsOf: url), unknown)
            try original.write(to: url)
        }
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        envelope["version"] = 2
        let unknownSchema = try JSONSerialization.data(withJSONObject: envelope)
        try unknownSchema.write(to: url)
        XCTAssertThrowsError(try store.all()); XCTAssertThrowsError(try store.save(legacy))
        XCTAssertEqual(try Data(contentsOf: url), unknownSchema)
        try original.write(to: url)
        var current = CompressionOperation(sourceID: "current", profile: .balanced); current.algorithmVersion = 2
        try store.save(current) // Preflight has no proof before export.
        XCTAssertEqual(try store.load(id: legacy.id), legacy)
        XCTAssertNil(try store.load(id: legacy.id)?.output?.encodingProof)
        XCTAssertEqual(try store.load(id: current.id), current)
    }

    func testFileStoreV2RequiresProofOnlyAfterValidationAndRejectsInvalidMappings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileCompressionOperationStore(directory: directory)
        var job = CompressionOperation(sourceID: "source", profile: .balanced); job.algorithmVersion = 2
        for state in [CompressionOperationState.preflight, .exporting, .validating, .failed, .cancelled, .interrupted] {
            job.state = state; try store.save(job)
        }
        for state in [CompressionOperationState.readyToSave, .saving, .pendingVerification, .verified, .completed] {
            job.state = state
            XCTAssertThrowsError(try store.save(job), "Missing proof for \(state)")
            job.output = CompressionValidatedOutput(bytes: 5_000_000, duration: 60, hasAudio: true, displayWidth: 1920, displayHeight: 1080, encodingProof: validV2Proof())
            try store.save(job)
            let url = directory.appendingPathComponent("operations.json")
            let validBytes = try Data(contentsOf: url)
            var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: validBytes) as? [String: Any])
            var values = try XCTUnwrap(envelope["operations"] as? [[String: Any]])
            var output = try XCTUnwrap(values[0]["output"] as? [String: Any])
            output.removeValue(forKey: "encodingProof"); values[0]["output"] = output; envelope["operations"] = values
            let missingProof = try JSONSerialization.data(withJSONObject: envelope)
            try missingProof.write(to: url)
            XCTAssertThrowsError(try FileCompressionOperationStore(directory: directory).all())
            XCTAssertEqual(try Data(contentsOf: url), missingProof)
            try validBytes.write(to: url)
            var invalid = job; invalid.output?.encodingProof?.metadataTrackDigests = nil
            XCTAssertThrowsError(try store.save(invalid))
            invalid = job; invalid.output?.encodingProof = nil
            XCTAssertThrowsError(try store.save(invalid))
            job.output = nil
        }
        job.state = .preflight; job.sourceID = ""
        XCTAssertThrowsError(try store.save(job))
        job.sourceID = "source"; job.outputID = "source"
        XCTAssertThrowsError(try store.save(job))
    }

    private func validV2Proof() -> CompressionEncodingProof {
        CompressionEncodingProof(sourceVideoBitrate: 1_000_000, targetVideoBitrate: 800_000, requestedRatio: 0.8, width: 1920, height: 1080, bitDepth: 8, frameCount: 1800, segmentDuration: 60, sourceTimingDigest: "timing", outputTimingDigest: "timing", quality: [.init(presentationSeconds: 0, lumaPSNR: 99, lumaSSIM: 1, chromaMAE: 0, detailPreserved: true)], videoSampleDigest: "samples", technicalFormatDigest: "format", metadataTrackDigests: [])
    }

    func testOperationAndQuotaStoresRejectCorruptionAndReplayIsIdempotent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = FileCompressionOperationStore(directory: directory)
        let op = CompressionOperation(sourceID: "s", profile: .balanced)
        try store.save(op); XCTAssertEqual(try store.load(id: op.id)?.id, op.id)
        try Data("broken".utf8).write(to: directory.appendingPathComponent("operations.json"))
        XCTAssertThrowsError(try store.all())
        let q = MemoryCompressionQuotaLedger()
        try q.commit(operationID: op.id); try q.commit(operationID: op.id)
        XCTAssertEqual(try q.read().consumedCount, 1)
    }
}

@MainActor private final class CompressionHarness {
    let exporter = FakeCompressionExporter()
    let library = FakeCompressionLibrary()
    let operations = MemoryCompressionOperationStore()
    let quota = MemoryCompressionQuotaLedger()
    lazy var service = VideoCompressionService(exporter: exporter, library: library, operations: operations, quota: quota)
}

final class MemoryCompressionOperationStore: CompressionOperationStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: CompressionOperation] = [:]
    var failPlaceholderPersistence = false
    func all() throws -> [CompressionOperation] { lock.withLock { Array(values.values) } }
    func load(id: UUID) throws -> CompressionOperation? { lock.withLock { values[id] } }
    func save(_ operation: CompressionOperation) throws {
        try lock.withLock {
            if failPlaceholderPersistence && operation.state == .saving && operation.outputID != nil { throw CompressionFailure.persistence }
            values[operation.id] = operation
        }
    }
}
@MainActor final class MemoryCompressionQuotaLedger: CompressionQuotaLedger {
    var snapshot = CompressionQuotaSnapshot()
    func read() throws -> CompressionQuotaSnapshot { snapshot }
    func commit(operationID: UUID) throws { snapshot.consumedOperationIDs.insert(operationID) }
}

@MainActor private final class FakeCompressionExporter: VideoCompressionExporting {
    var algorithmVersion = 1
    var encodingProof: CompressionEncodingProof?
    var source = CompressionSource(duration: 60, bytes: 10_000_000, bytesAreMeasured: true, hasAudio: true, displayWidth: 1920, displayHeight: 1080)
    var availableBytes: Int64 = Int64.max
    var outputBytes: Int64 = 5_000_000
    var exportFailure: CompressionFailure?
    var validationFailure: CompressionFailure?
    var onValidation: (() -> Void)?
    var exports = 0
    var sampleDurations: [Double] = []
    var cleaned: [UUID] = []
    func inspect(sourceID: String) async throws -> CompressionSource { source }
    func availableTemporaryBytes() throws -> Int64 { availableBytes }
    func export(sourceID: String, profile: CompressionProfile, sampleDuration: Double?, operationID: UUID, progress: @escaping @Sendable (Double) -> Void) async throws -> CompressionExportedFile {
        exports += 1
        if let sampleDuration { sampleDurations.append(sampleDuration) }
        if let exportFailure { throw exportFailure }
        return CompressionExportedFile(url: URL(fileURLWithPath: "/tmp/" + operationID.uuidString + ".mp4"), bytes: outputBytes)
    }
    func validate(file: CompressionExportedFile, source: CompressionSource, expectedDuration: Double) async throws -> CompressionValidatedOutput {
        if let validationFailure { throw validationFailure }; onValidation?()
        return CompressionValidatedOutput(bytes: file.bytes, duration: expectedDuration, hasAudio: source.hasAudio, displayWidth: source.displayWidth, displayHeight: source.displayHeight, color: source.color, encodingProof: encodingProof)
    }
    func cleanup(operationID: UUID) throws { cleaned.append(operationID) }
}

@MainActor private final class FakeCompressionLibrary: CompressionPhotoLibraryWriting {
    var saveCount = 0
    var verified = true
    var confirmedMissing = false
    var saveFailure: CompressionFailure?
    var requiresModificationIdentity = false
    var identities = ["source": "source-v1", "output": "output-v1"]
    var onVerify: (() -> Void)?
    func identity(sourceID: String) -> String? { identities[sourceID] }
    func absenceIsConfirmed(outputID: String) -> Bool { confirmedMissing }
    func save(file: URL, recordPlaceholder: @escaping @Sendable (String) throws -> Void) async throws -> String {
        saveCount += 1
        if let saveFailure { throw saveFailure }
        try recordPlaceholder("output")
        return "output"
    }
    func verify(outputID: String, expected: CompressionValidatedOutput) async throws -> Bool { onVerify?(); return verified }
    func exists(sourceID: String) -> Bool { true }
}
