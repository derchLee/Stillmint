import AVKit
import SwiftUI

struct DeletionRecoverySection: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if model.deletionRecoveryPending {
            Section(L10n.text("Cleanup verification")) {
                Text(L10n.text("A previous cleanup needs verification. No media will be deleted again. Verification is always free.")).font(.subheadline)
                Button {
                    model.retryPendingDeletionVerification()
                } label: {
                    HStack { if model.isVerifyingDeletion { ProgressView() }; Text(model.isVerifyingDeletion ? L10n.text("Verifying…") : L10n.text("Retry cleanup verification")) }.frame(minHeight: 44)
                }.buttonStyle(CKSecondaryButtonStyle()).disabled(model.isVerifyingDeletion || model.isDeleting).accessibilityIdentifier("settings.retryDeletionVerification")
                if model.canCloseUnverifiedDeletion {
                    Text(L10n.text("The result cannot be proven. Closing records it as unverified, changes no allowance and deletes nothing. Confirmed cleanups still count normally.")).font(.subheadline)
                    Button(L10n.text("Close unverified cleanup")) { model.closeUnverifiedDeletion() }
                        .buttonStyle(CKSecondaryButtonStyle()).disabled(model.isVerifyingDeletion || model.isDeleting).accessibilityIdentifier("settings.closeUnverifiedDeletion")
                }
            }
        }
        #if DEBUG
        if let observation = DebugE2EFixture.deletionObservation(model) {
            Section(L10n.text("Fixture observations")) { Text(observation).accessibilityIdentifier("e2e.deletionJournalCounters") }
        }
        #endif
    }
}

/// Read-only inspection from a blocked original check. No keeper or deletion controls.
struct OriginalCleanupGroupView: View {
    @ObservedObject var model: AppModel
    let groupID: String
    private var members: [LibraryItem] { model.libraryItems.filter { $0.duplicateGroup == groupID } }
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("This page is for viewing only. It does not delete videos or change keeper choices."))
                .accessibilityIdentifier("compression.originalGroupReadOnly")
            #if DEBUG
            if let observation = DebugE2EFixture.originalCleanupObservation(model) {
                Text(observation).accessibilityIdentifier("compression.originalCleanupCounters")
            }
            #endif
            ForEach(members) { item in
                VStack(alignment: .leading, spacing: 12) {
                    ComparisonPhoto(model: model, identifier: item.id)
                    Text(L10n.format("%@ × %@ · estimated %@", item.pixelWidth.formatted(), item.pixelHeight.formatted(), ByteCountFormatter.string(fromByteCount: item.estimatedBytes, countStyle: .file)))
                    Text(item.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? L10n.text("Capture date unknown"))
                    if model.keeperID(for: .init(id: groupID, items: members)) == item.id {
                        Label(L10n.text("Current keeper"), systemImage: "shield.checkered")
                    }
                    if item.isVideo { ReadOnlyVideoPreview(model: model, identifier: item.id) }
                }.ckPanel()
            }
        }.padding(16) }.ckScreen().navigationTitle(L10n.text("View similar videos")).navigationBarTitleDisplayMode(.inline)
    }
}

private struct ReadOnlyVideoPreview: View {
    let model: AppModel
    let identifier: String
    @State private var player: AVPlayer?
    var body: some View {
        Group { if let player { VideoPlayer(player: player).frame(height: 220) } }
            .task(id: identifier) { if let item = await model.photoLibrary.playerItem(identifier: identifier) { player = AVPlayer(playerItem: item) } }
            .onDisappear { player?.pause() }
    }
}

struct ComparisonView: View {
    @ObservedObject var model: AppModel
    let firstID: String
    let secondID: String
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 16) {
        Text(L10n.text("Choosing a keeper does not select any photo for deletion.")).font(.subheadline).foregroundStyle(CKColor.secondary)
        ForEach(0..<2, id: \.self) { index in
            let id = index == 0 ? firstID : secondID
            let label = index == 0 ? L10n.text("Photo A") : L10n.text("Photo B")
            VStack(alignment: .leading, spacing: 12) {
            Text(label).font(.headline)
            ComparisonPhoto(model: model, identifier: id)
            if let item = model.item(identifier: id) {
                Text(L10n.format("%@ × %@ · estimated %@", (item.pixelWidth).formatted(), (item.pixelHeight).formatted(), ByteCountFormatter.string(fromByteCount: item.estimatedBytes, countStyle: .file))).font(.subheadline)
                Text(item.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? L10n.text("Capture date unknown")).font(.subheadline)
                if let group = item.duplicateGroup {
                    if model.reviewSession?.keeperOverrides?[group] == id || (model.reviewSession?.keeperOverrides?[group] == nil && item.isSuggestedKeeper) { Label(L10n.text("Current keeper"), systemImage: "shield.checkered").foregroundStyle(CKColor.keep) }
                    Text(model.keeperReason(for: group)).font(.subheadline)
                }
            }
            if let group = model.item(identifier: id)?.duplicateGroup {
                Button(L10n.format("Prefer %@ as keeper", label)) { model.chooseKeeper(id, groupID: group) }.buttonStyle(CKSecondaryButtonStyle()).accessibilityLabel(L10n.format("Prefer %@ as keeper without selecting deletion", label))
            }
            Button(L10n.format("Open %@ full preview", label)) { model.path.append(.preview(id)) }.buttonStyle(CKSecondaryButtonStyle()).accessibilityLabel(L10n.format("Open %@ full-size preview", label))
            }.ckPanel()
        }
    }.padding(16) }.ckScreen().navigationTitle(L10n.text("Compare")).navigationBarTitleDisplayMode(.inline) }
}

private struct ComparisonPhoto: View {
    let model: AppModel
    let identifier: String
    @State private var image: UIImage?
    var body: some View { Group { if let image { Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 360) } else { ProgressView().frame(height: 180) } }.task(id: identifier) { image = await model.photoLibrary.image(identifier: identifier) } }
}

struct ProtectionRulesView: View {
    @ObservedObject var model: AppModel
    var body: some View { List {
        Section(L10n.text("Recent media")) {
            Picker(L10n.text("Protect recent media"), selection: Binding(get: { model.protectionRules.recentDays ?? 0 }, set: { days in var rules = model.protectionRules; rules.recentDays = days == 0 ? nil : days; model.updateProtectionRules(rules) })) {
                Text(L10n.text("Off")).tag(0); Text(L10n.text("Last 7 days")).tag(7); Text(L10n.text("Last 30 days")).tag(30); Text(L10n.text("Last 90 days")).tag(90)
            }
            Text(L10n.text("Media with an unknown capture date stays protected while this rule is on.")).font(.subheadline)
        }
        Section(L10n.text("Protected albums")) {
            if !model.albumSnapshot.fullAccess { Label(L10n.text("Full Photo Access is needed to verify complete album membership."), systemImage: "lock.shield"); Button(L10n.text("Manage Photo Access")) { model.managePhotoAccess() } }
            ForEach(model.albumSnapshot.titlesByAlbumID.keys.sorted(), id: \.self) { id in
                Toggle(model.albumSnapshot.titlesByAlbumID[id] ?? L10n.text("Album"), isOn: Binding(get: { model.protectionRules.protectedAlbumIDs.contains(id) }, set: { protect in var rules = model.protectionRules; if protect { rules.protectedAlbumIDs.insert(id) } else { rules.protectedAlbumIDs.remove(id) }; model.updateProtectionRules(rules) }))
            }
            ForEach(model.protectionRules.protectedAlbumIDs.filter { model.albumSnapshot.titlesByAlbumID[$0] == nil }.sorted(), id: \.self) { id in
                VStack(alignment: .leading) { Text(L10n.text("Protected album unavailable")); Button(L10n.text("Pause this album rule")) { var rules = model.protectionRules; rules.protectedAlbumIDs.remove(id); model.updateProtectionRules(rules) } }
            }
            Text(L10n.text("If an active album rule cannot be verified, cleanup is paused. Changing rules starts a new review with no delete selections.")).font(.subheadline)
        }
    }.ckList().navigationTitle(L10n.text("Protection rules")).navigationBarTitleDisplayMode(.inline) }
}

struct ActivityView: View {
    @ObservedObject var model: AppModel
    @State private var filter = "All"
    @State private var statusFilter = "All"
    @State private var confirmClear = false
    private var entries: [ActivityReceipt] { model.activityEntries.filter { (filter == "All" || $0.kind.rawValue == filter) && (statusFilter == "All" || $0.status.rawValue == statusFilter) } }
    var body: some View { NavigationStack { List {
        Section { Picker(L10n.text("Operation type"), selection: $filter) { Text(L10n.text("All")).tag("All"); Text(L10n.text("Cleanup")).tag("deletion"); Text(L10n.text("Compression")).tag("compression") }.pickerStyle(.menu) }
        Section { Picker(L10n.text("Status"), selection: $statusFilter) { Text(L10n.text("All statuses")).tag("All"); Text(L10n.text("Success")).tag("success"); Text(L10n.text("Partial")).tag("partial"); Text(L10n.text("Cancelled")).tag("cancelled"); Text(L10n.text("Failed")).tag("failed"); Text(L10n.text("Pending verification")).tag("pendingVerification") } }
        if entries.isEmpty { ContentUnavailableView(L10n.text("No matching activity"), systemImage: "clock", description: Text(L10n.text("Confirmed cleanup and compression results appear here. Your media stays in Photos."))) }
        ForEach(entries) { entry in NavigationLink { ActivityDetailView(entry: entry) } label: { VStack(alignment: .leading, spacing: 12) {
            HStack { CKIconBadge(symbol: entry.kind == .deletion ? "checklist" : "video"); Text(entry.kind == .deletion ? L10n.format("Cleanup · %@", entry.status.displayTitle) : L10n.format("Compression · %@", entry.status.displayTitle)).font(.headline) }
            Text(entry.date.formatted()).font(.subheadline).foregroundStyle(CKColor.secondary)
            Text(L10n.format("%@ confirmed · %@ unchanged", (entry.confirmedCount).formatted(), (entry.unchangedCount).formatted())).font(.subheadline)
        }.ckPanel() } }
        Section { Text(L10n.text("History is stored only on this iPhone. Clearing it does not reset allowances, protection or compression proofs.")).font(.subheadline); Button(L10n.text("Clear activity history"), role: .destructive) { confirmClear = true } }
    }.ckList().navigationTitle(L10n.text("Activity")).navigationBarTitleDisplayMode(.inline).confirmationDialog(L10n.text("Clear local activity history?"), isPresented: $confirmClear) { Button(L10n.text("Clear history"), role: .destructive) { model.clearActivity() } } } }
}

struct ActivityDetailView: View {
    let entry: ActivityReceipt
    var body: some View { List {
        LabeledContent(L10n.text("Status"), value: entry.status.displayTitle)
        LabeledContent(L10n.text("Requested"), value: entry.requestedCount.formatted())
        LabeledContent(L10n.text("Confirmed"), value: entry.confirmedCount.formatted())
        LabeledContent(L10n.text("Unchanged"), value: entry.unchangedCount.formatted())
        if let note = entry.verificationNote { Text(L10n.legacyMessage(note)).font(.body) }
        if let bytes = entry.estimatedDeletedSize { LabeledContent(L10n.text("Estimated removed media"), value: size(bytes.bytes)); Text(L10n.text("Items may remain in Recently Deleted. This is not a measurement of device space freed.")).font(.footnote) }
        if let source = entry.sourceSize { LabeledContent(source.provenance == .measured ? L10n.text("Measured source size") : L10n.text("Estimated source size"), value: size(source.bytes)) }
        if let output = entry.outputSize { LabeledContent(L10n.text("Measured output size"), value: size(output.bytes)) }
        if let comparison = entry.comparison { LabeledContent(entry.comparisonLabel, value: size(comparison.bytes)); Text(L10n.text("The original is kept by default. Keeping both can use more storage.")).font(.footnote) }
        if entry.kind == .deletion {
            Text(L10n.text("Recovery: Open Photos › Recently Deleted to recover items Apple still retains.")).accessibilityIdentifier("activity.recoveryInstructions")
        }
    }.ckList().navigationTitle(L10n.text("Operation details")).navigationBarTitleDisplayMode(.inline) }
    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

struct VideoCatalogView: View {
    @ObservedObject var model: AppModel
    @State private var layout: CatalogLayout = .grid
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 16) {
        Text(L10n.text("Your original video is kept. One use is counted only after the full copy is saved and verified."))
        CatalogLayoutControl(layout: $layout, scope: "videoCompression")
        if model.videos.isEmpty { ContentUnavailableView(L10n.text("No authorized videos"), systemImage: "video", description: Text(L10n.text("Scan your library or manage Photo Access."))) }
        LazyVGrid(columns: layout.columns(accessibilitySize: dynamicTypeSize.isAccessibilitySize), alignment: .leading, spacing: 12) {
            ForEach(model.videos) { video in
                Button { model.path.append(.compression(video.id)) } label: {
                    (layout == .grid ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))) {
                        CatalogThumbnail(model: model, item: video).frame(width: layout == .list ? 72 : nil)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(video.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? L10n.text("Video")).font(.headline)
                            Text(L10n.format("%@ sec · estimated %@", (Int(video.duration)).formatted(), ByteCountFormatter.string(fromByteCount: video.estimatedBytes, countStyle: .file))).font(.subheadline).foregroundStyle(CKColor.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(CatalogCardButtonStyle()).ckPanel().accessibilityIdentifier("videos.open.\(video.id)")
            }
        }
    }.padding(16) }.ckScreen().navigationTitle(L10n.text("Video compression")).navigationBarTitleDisplayMode(.inline) }
}

struct CompressionView: View {
    @ObservedObject var model: AppModel
    let identifier: String
    @State private var profile: CompressionProfile = .balanced
    @State private var sample: CompressionSample?
    @State private var originalPlayer: AVPlayer?
    @State private var samplePlayer: AVPlayer?
    @State private var showPurchase = false
    @State private var action: Task<Void, Never>?
    @State private var localMessage: String?
    @State private var cleanupOperationID: UUID?
    private var service: VideoCompressionService { model.compressionService }
    private var operations: [CompressionOperation] { model.compressionOperations.filter { $0.sourceID == identifier } }
    private var cleanupMessage: String? { model.originalCleanupSourceID == identifier ? model.originalCleanupMessage : nil }
    var body: some View { ScrollViewReader { scroll in ScrollView { VStack(alignment: .leading, spacing: 18) {
        Text(L10n.text("Your original video is kept. One use is counted only after the full copy is saved and verified."))
            .font(.body).layoutProbe("compression.retained")
        Text(L10n.text("Copies are saved only when they save at least 5% and 1 MB (1,000,000 bytes). Small videos may not reach this minimum. Free previews do not use an allowance."))
            .font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("compression.minimumSavings")
        Text(L10n.text("All profiles keep the source dimensions and frame rate. Actual file size savings vary."))
            .font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("compression.profilePolicy")
        Text(L10n.text("HDR copies preserve verified 10-bit HLG/PQ base HDR. Dolby Vision dynamic metadata is not guaranteed."))
            .font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("compression.hdrScope")
        if let originalPlayer { CKPanel { VStack(alignment: .leading, spacing: 12) { Text(L10n.text("Original")).font(.headline); VideoPlayer(player: originalPlayer).frame(height: 220) } } }
        DisclosureGroup(L10n.text("Compression quality")) { VStack(alignment: .leading, spacing: 12) {
            Picker(L10n.text("Output quality"), selection: $profile) { ForEach(CompressionProfile.allCases, id: \.self) { Text($0.title).tag($0) } }.disabled(service.isBusy).accessibilityIdentifier("compression.profilePicker")
            Text(profile.detail).font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("compression.profileDetail")
            Text(L10n.text("Picture quality is checked at sampled moments. This cannot guarantee identical appearance throughout the video. Compare the free preview before saving."))
                .font(.footnote).foregroundStyle(CKColor.secondary).accessibilityIdentifier("compression.qualityScope")
        }.padding(.top, 8) }
        if model.hasUnlimitedAccess {
            Text(model.store.entitlement == .lifetime ? L10n.text("You are already unlocked.") : L10n.text("Temporary access is active."))
        } else { Text(service.remainingFreeExports.map { L10n.count("%lld successful free compressions remaining", $0) } ?? L10n.text("Free allowance could not be verified")).accessibilityIdentifier("compression.remainingAllowance") }
        if service.isBusy {
            ProgressView(value: service.progress)
            Text(service.activeOperation?.state.displayTitle ?? L10n.text("Preparing preview"))
            if service.activeOperation == nil || [.preflight, .exporting, .validating].contains(service.activeOperation!.state) {
                Button(L10n.text("Cancel current export")) { action?.cancel(); service.cancel() }.frame(minHeight: 44)
            } else { Text(L10n.text("Finishing saved-copy verification. Your original is kept.")).font(.subheadline) }
        } else {
            Button(L10n.text("Compress and save new copy")) {
                if !model.hasUnlimitedAccess && service.remainingFreeExports == 0 { showPurchase = true }
                else { action = Task { await model.compressVideo(identifier, profile: profile) } }
            }.buttonStyle(PrimaryButtonStyle()).disabled(model.checkingOriginalID != nil).accessibilityIdentifier("compression.save")
            Button(L10n.text("Preview for free")) { action = Task { do { if let sample { service.discardSample(sample) }; let created = try await service.preview(sourceID: identifier, profile: profile); sample = created; samplePlayer = AVPlayer(url: created.url); localMessage = nil } catch { localMessage = error.localizedDescription } } }.buttonStyle(CKSecondaryButtonStyle()).disabled(model.checkingOriginalID != nil).accessibilityIdentifier("compression.preview")
        }
        if let sample, let samplePlayer { CKPanel { VStack(alignment: .leading, spacing: 12) {
            Text(L10n.countAndSize("Compressed sample · %lld seconds · %@ measured", count: Int(sample.duration), size: ByteCountFormatter.string(fromByteCount: sample.bytes, countStyle: .file))).font(.headline)
            VideoPlayer(player: samplePlayer).frame(height: 220)
            Text(L10n.text("Sample size does not measure whole-video savings.")).font(.subheadline)
        } } }
        if let message = localMessage ?? (model.optimizationMessage == model.originalCleanupMessage ? nil : model.optimizationMessage) { Label(message, systemImage: "info.circle").ckPanel().accessibilityIdentifier("compression.message") }
        ForEach(operations) { op in GroupBox { VStack(alignment: .leading, spacing: 10) {
            Text(op.state == .completed ? L10n.text("Saved and verified · Keep both") : L10n.format("Operation · %@", op.state.displayTitle)).font(.headline)
            if op.state == .failed {
                failedSizeSummary(op)
            }
            if op.state == .pendingVerification || op.state == .saving || op.state == .verified { Button(L10n.text("Retry saved-copy verification")) { Task { await model.retryCompression(op.id) } }.frame(minHeight: 44) }
            if let receipt = op.receipt { Text(receipt.potentialSavingsBytes == 0 ? L10n.text("No space savings") : L10n.format("Potential file size difference: %@%@", ByteCountFormatter.string(fromByteCount: receipt.potentialSavingsBytes, countStyle: .file), receipt.sourceBytesAreMeasured ? L10n.text(" (measured)") : L10n.text(" (estimated)"))); Text(L10n.text("Your original is still kept. Device space has not necessarily increased.")).font(.footnote); if receipt.potentialSavingsBytes > 0 { Button {
                    localMessage = nil; cleanupOperationID = op.id
                    action = Task { await model.prepareOriginalCleanup(identifier) }
                } label: {
                    HStack {
                        if model.checkingOriginalID == identifier { ProgressView() }
                        Text(L10n.text(model.checkingOriginalID == identifier ? "Checking the original video and saved copy…" : "Review original for deletion"))
                    }.frame(minHeight: 44)
                }.disabled(model.checkingOriginalID != nil || service.isBusy)
                    .accessibilityIdentifier("compression.reviewOriginal")
                if cleanupOperationID == op.id, let message = cleanupMessage {
                    Text(message).font(.subheadline).accessibilityIdentifier("compression.originalCleanupMessage").id(op.id)
                    #if DEBUG
                    if let observation = DebugE2EFixture.originalCleanupObservation(model) {
                        Text(observation).accessibilityIdentifier("compression.originalCleanupCounters")
                    }
                    #endif
                }
                if cleanupOperationID == op.id, cleanupMessage != nil, model.originalCleanupGroupID != nil {
                    Button(L10n.text("View similar videos")) { model.openOriginalCleanupGroup() }
                        .frame(minHeight: 44).accessibilityIdentifier("compression.originalCleanupGroup")
                } } }
        } } }
    }.padding(16) }.ckScreen().navigationTitle(L10n.text("Compress video")).navigationBarTitleDisplayMode(.inline).sheet(isPresented: $showPurchase) { PurchaseView(store: model.store) }
    .onChange(of: model.originalCleanupMessage) { _, message in
        if message != nil, model.originalCleanupSourceID == identifier, let cleanupOperationID {
            withAnimation { scroll.scrollTo(cleanupOperationID, anchor: .center) }
        }
    }
    .task(id: identifier) { if let item = await model.photoLibrary.playerItem(identifier: identifier) { originalPlayer = AVPlayer(playerItem: item) }; model.refreshCompressionOperations() }
    .onDisappear { originalPlayer?.pause(); samplePlayer?.pause(); if let sample { service.discardSample(sample) }; action?.cancel(); service.cancel() }
    } }
    private func measuredSize(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return L10n.text("Size unavailable") }
        return L10n.format("%@ bytes", bytes.formatted())
    }
    private func failedSizeSummary(_ operation: CompressionOperation) -> some View {
        let sourceBytes = operation.source.flatMap { $0.bytesAreMeasured ? $0.bytes : nil }
        let outputBytes = operation.output?.bytes ?? operation.attemptedOutputBytes
        let savings: String
        if let sourceBytes, sourceBytes > 0, let outputBytes, outputBytes > 0 {
            savings = (Double(sourceBytes - outputBytes) / Double(sourceBytes)).formatted(.percent.precision(.fractionLength(2)))
        } else { savings = L10n.text("Size unavailable") }
        return VStack(alignment: .leading, spacing: 8) {
            Text(L10n.format("Original: %@ · Output: %@ · File size savings: %@", measuredSize(sourceBytes), measuredSize(outputBytes), savings))
                .font(.subheadline).accessibilityIdentifier("compression.failedSizes")
            Text(L10n.text("Your original is still kept. Device space has not necessarily increased.")).font(.footnote)
        }
    }
}
