import AVKit
import SwiftUI

struct StorageMapNavigation: View {
    @ObservedObject var model: AppModel
    var body: some View { NavigationStack(path: $model.path) {
        StorageMapView(model: model).navigationDestination(for: AppRoute.self) { route in
            switch route {
            case .photoCategories: CategoryCatalogView(model: model, videos: false)
            case .videoCategories: CategoryCatalogView(model: model, videos: true)
            case .review(let category): ReviewView(model: model, category: category)
            case .group(let id): GroupCandidateView(model: model, groupID: id)
            case .originalGroup(let id): OriginalCleanupGroupView(model: model, groupID: id)
            case .preview(let identifier): PreviewView(model: model, identifier: identifier)
            case .summary: SummaryView(model: model)
            case .result: ResultView(model: model)
            case .videos: VideoCatalogView(model: model)
            case .compression(let id): CompressionView(model: model, identifier: id)
            case .compare(let first, let second): ComparisonView(model: model, firstID: first, secondID: second)
            case .protectionRules: ProtectionRulesView(model: model)
            case .activity: ActivityView(model: model)
            case .purchase: PurchaseView(store: model.store)
            default: EmptyView()
            }
        }
    } }
}

struct StorageMapView: View {
    @ObservedObject var model: AppModel
    @State private var showsDeepScan = false
    private var hasPhotoAccess: Bool { model.access.permitsReading }
    private var visibleIDs: Set<String> { Set(model.libraryItems.filter { !model.effectiveExcludedIDs.contains($0.id) }.map(\.id)) }

    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("Organize photos and videos")).font(.title2.bold())
                Text(L10n.text("Find duplicates and make smaller videos. You choose what to remove."))
                    .foregroundStyle(CKColor.secondary)
            }.layoutProbe("storageMap.overview")
            if let message = model.optimizationMessage { Label(message, systemImage: "exclamationmark.triangle").font(.subheadline) }
            if model.protectionUnknown { Label(L10n.text("Protection rules cannot be fully checked. Manage rules in Settings before cleanup."), systemImage: "lock.shield").font(.subheadline) }
            if model.libraryChanged { Label(L10n.text("Your library changed. Review again before deleting."), systemImage: "exclamationmark.triangle").font(.subheadline) }
            DeletionRecoverySection(model: model)

            scanStatus

            VStack(spacing: 0) {
                taskRow(title: "Organize photos", detail: "Duplicates, similar photos, screenshots", symbol: "photo.on.rectangle", id: "storageMap.photos") { model.path.append(.photoCategories) }
                Divider()
                taskRow(title: "Organize videos", detail: "Duplicates, similar videos, recordings, large videos", symbol: "video", id: "storageMap.videos") { model.path.append(.videoCategories) }
                Divider()
                taskRow(title: "Compress videos", detail: "Save a smaller copy. Keep the original.", symbol: "arrow.down.right.and.arrow.up.left", id: "storageMap.compression") { model.path.append(.videos) }
            }
            Divider()

            NavigationLink { DateArchiveView(library: model.photoLibrary, allowance: model.archiveAllowance, isUnlimited: { model.hasUnlimitedAccess }, store: model.store) } label: {
                Label(L10n.text("Archive by date"), systemImage: "doc.zipper")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }.accessibilityIdentifier("storageMap.dateArchive")

            if !model.selectedIdentifiers.isEmpty { ReviewSelectionPanel(model: model).ckPanel() }
            AllowanceSummaryView(model: model)
            if model.access == .limited {
                Button(L10n.text("Limited Access · Manage Access")) { model.managePhotoAccess() }
                    .font(.subheadline).frame(minHeight: 44)
            }
            if hasPhotoAccess {
                Button {
                    showsDeepScan = true
                } label: {
                    Label(L10n.text(model.deepScanProgress == nil ? "Deep scan" : "View deep scan"), systemImage: "viewfinder")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }.disabled(!model.canPrepareDeepScan && !model.isDeepScanActivityInProgress && model.deepScanProgress == nil)
                    .accessibilityIdentifier("storageMap.deepScan").layoutProbe("storageMap.deepScan")
                reviewContinuation
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        ScanCoverageDisclosure(model: model)
                        Text(L10n.text("Video grouping checks a limited set of videos available on this iPhone. Results may not include every match."))
                    }.font(.subheadline).padding(.top, 8)
                } label: {
                    Text(L10n.text("Scan details")).accessibilityIdentifier("storageMap.scanDetails")
                }
            }
        }.padding(16) }
        .ckScreen().navigationTitle(L10n.text("Organize")).navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showsDeepScan) { DeepScanSheet(model: model) }
        .alert(L10n.text("Review updated"), isPresented: Binding(get: { model.reviewLifecycleMessage != nil }, set: { if !$0 { model.dismissReviewLifecycleMessage() } })) {
            Button(L10n.text("OK")) { model.dismissReviewLifecycleMessage() }
        } message: { Text(model.reviewLifecycleMessage ?? "") }
    }

    private func taskRow(title: String, detail: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: symbol).font(.title3).foregroundStyle(CKColor.focus).frame(width: 28).accessibilityHidden(true)
                    Text(L10n.text(title)).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(CKColor.secondary).accessibilityHidden(true)
                }.frame(minHeight: 44).layoutProbe(id + ".action")
                Text(L10n.text(detail)).font(.subheadline).foregroundStyle(CKColor.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).layoutProbe(id + ".description")
            }.padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id).layoutProbe(id)
    }

    @ViewBuilder private var scanStatus: some View {
        if !hasPhotoAccess {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("Photo access is off.")).font(.headline)
                Button(L10n.text(model.access == .denied ? "Open Settings" : "Choose Photo Access")) {
                    if model.access == .denied { model.managePhotoAccess() }
                    else { Task { await model.beginPhotoReview() } }
                }.buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("storageMap.rescan").layoutProbe("storageMap.rescan")
            }.layoutProbe("storageMap.scanStatus")
        } else if model.scanState != .complete {
            VStack(alignment: .leading, spacing: 10) {
                switch model.scanState {
                case .running:
                    Text(L10n.text("Finding items to organize…")).font(.headline)
                    ProgressView(value: Double(model.scanAnalyzed), total: Double(max(model.scanTotal, 1)))
                case .paused: Label(L10n.text("Scan paused"), systemImage: "pause.circle")
                case .failed: Label(L10n.text("The scan stopped. Retry when you’re ready."), systemImage: "exclamationmark.triangle")
                case .idle: Text(L10n.text("Start On-device Scan"))
                case .complete: EmptyView()
                }
                scanResultSummary
                Button(L10n.text(model.scanState == .running ? "Pause Scan" : model.scanState == .paused ? "Resume Scan" : "Scan again")) {
                    if model.isScanning { model.pauseScan() } else { model.startScan() }
                }.frame(minHeight: 44).disabled(model.isDeepScanActivityInProgress || model.isDeleting)
                    .accessibilityIdentifier("storageMap.rescan").layoutProbe("storageMap.rescan")
            }.layoutProbe("storageMap.scanStatus")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                scanResultSummary
                ScanCoverageDisclosure(model: model, showDetails: false)
                if visibleIDs.isEmpty && !model.protectionUnknown {
                    Text(L10n.text("No matches in this scan. Your library may still contain other items."))
                        .font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("storageMap.empty").layoutProbe("storageMap.empty")
                }
                if model.visualUnavailableCount > 0 || model.unavailableAssetCount > 0 {
                    Text(L10n.text("Some items still need checking.")).font(.subheadline).foregroundStyle(CKColor.secondary)
                }
                Button(L10n.text("Scan again")) { model.startScan() }
                    .frame(minHeight: 44).disabled(model.isScanning || model.isDeepScanActivityInProgress || model.isDeleting)
                    .accessibilityIdentifier("storageMap.rescan").layoutProbe("storageMap.rescan")
            }
        }
    }

    @ViewBuilder private var scanResultSummary: some View {
        if model.hasCompletedScan {
            if model.isScanning {
                Text(L10n.text("Showing previous results while checking for updates…"))
                    .accessibilityIdentifier("storageMap.cachedResults")
            } else if model.scanResultsNeedUpdate {
                Text(L10n.text("Results may be out of date. Scan again to check."))
                    .accessibilityIdentifier("storageMap.cachedResults")
            } else if model.lastSuccessfulScanAt == nil {
                Text(L10n.text("Showing results from your last scan."))
                    .accessibilityIdentifier("storageMap.cachedResults")
            }
            if let checked = model.lastSuccessfulScanAt {
                Text(L10n.format("Last checked: %@", checked.formatted(date: .abbreviated, time: .shortened)))
                    .accessibilityIdentifier("storageMap.lastChecked")
            }
        }
    }

    @ViewBuilder private var reviewContinuation: some View {
        if let session = model.reviewSession, !model.protectionUnknown {
            Button(L10n.text("Current choices")) { model.path.append(.review(session.category)) }
                .frame(minHeight: 44).accessibilityIdentifier("storageMap.resumeReview").layoutProbe("storageMap.resumeReview")
        } else if model.resumeReviewOffer != nil && !model.protectionUnknown {
            Button(L10n.text("Resume review")) { model.resumeReview() }
                .frame(minHeight: 44).accessibilityIdentifier("storageMap.resumeReview").layoutProbe("storageMap.resumeReview")
        } else if !model.recommendations.isEmpty && !model.protectionUnknown {
            Button(L10n.text("Review recommended items")) { model.beginRecommendedReview() }
                .frame(minHeight: 44).accessibilityIdentifier("storageMap.recommended").layoutProbe("storageMap.recommended")
        }
    }
}

/// Presentation state only: changing layout must never rebuild a review session.
enum CatalogLayout: String, CaseIterable {
    case grid, list
    func columns(accessibilitySize: Bool) -> [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .top), count: self == .list || accessibilitySize ? 1 : 2)
    }
}

struct CatalogLayoutControl: View {
    @Binding var layout: CatalogLayout
    let scope: String
    var body: some View {
        HStack(spacing: 8) {
            ForEach(CatalogLayout.allCases, id: \.self) { option in
                Button { layout = option } label: {
                    Label(L10n.text(option == .grid ? "Grid view" : "List view"), systemImage: option == .grid ? "square.grid.2x2" : "list.bullet")
                        .font(.subheadline).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.bordered).tint(layout == option ? CKColor.focus : CKColor.secondary)
                    .accessibilityAddTraits(layout == option ? [.isSelected] : [])
                    .accessibilityIdentifier("\(scope).layout.\(option.rawValue)")
            }
        }.accessibilityElement(children: .contain)
    }
}

struct CatalogCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}

/// Local, permission-checked thumbnails only. Missing originals have a finite placeholder.
struct CatalogThumbnail: View {
    @ObservedObject var model: AppModel
    let item: LibraryItem?
    @State private var image: UIImage?
    var body: some View {
        RoundedRectangle(cornerRadius: 10).fill(CKColor.muted)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    } else {
                        Image(systemName: item?.isVideo == true ? "video" : "photo")
                            .font(.title2).foregroundStyle(CKColor.secondary)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                }
            }.clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
            .task(id: item?.id) {
                image = nil
                if let item {
                    let loaded = await model.photoLibrary.thumbnail(identifier: item.id, targetSize: CGSize(width: 360, height: 360))
                    guard !Task.isCancelled else { return }
                    image = loaded
                }
            }
    }
}

struct CategoryCatalogView: View {
    @ObservedObject var model: AppModel
    let videos: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var layout: CatalogLayout = .grid
    private var categories: [MediaCategory] { videos ? [.exactDuplicateVideos, .similarVideos, .screenRecordings, .largeVideos] : [.exactDuplicates, .similar, .screenshots] }

    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("Choose a category to start.")).font(.headline)
            Text(L10n.text("Exact copies have the same content. Similar items need your review.")).font(.subheadline).foregroundStyle(CKColor.secondary)
            Text(L10n.text("Recognized members include the keeper. Candidates exclude the keeper. Pending deletion counts only items you selected.")).font(.caption).foregroundStyle(CKColor.secondary).accessibilityIdentifier("catalog.countMeaning")
            if model.reviewSession == nil && model.resumeReviewOffer != nil {
                Text(L10n.text("Resume your saved choices before starting another review.")).font(.subheadline)
                Button(L10n.text("Resume review")) { model.resumeReview() }
                    .buttonStyle(CKSecondaryButtonStyle()).accessibilityIdentifier("catalog.resumeReview")
            }
            if !model.access.permitsReading {
                Text(L10n.text("Photo access is off.")).foregroundStyle(CKColor.secondary)
                Button(L10n.text("Manage Photo Access")) { model.managePhotoAccess() }.buttonStyle(PrimaryButtonStyle())
            }
            CatalogLayoutControl(layout: $layout, scope: videos ? "videos.catalog" : "photos.catalog")
            LazyVGrid(columns: layout.columns(accessibilitySize: dynamicTypeSize.isAccessibilitySize), alignment: .leading, spacing: 12) {
                ForEach(categories, id: \.self) { category in
                    let items = model.items(in: category)
                    Button { choose(category) } label: {
                        (layout == .grid ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))) {
                            CatalogThumbnail(model: model, item: items.first).frame(width: layout == .list ? 72 : nil)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(category.displayTitle).font(.headline)
                                Text(items.isEmpty ? L10n.text("No matching items in this scan") : L10n.count([MediaCategory.exactDuplicates, .similar, .exactDuplicateVideos, .similarVideos].contains(category) ? "%lld candidates" : "%lld items", model.candidateCount(in: category)))
                                    .font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("catalog.candidates.\(category.rawValue)")
                                Text(L10n.count("%lld pending deletion", model.pendingCount(in: category)))
                                    .font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("catalog.pending.\(category.rawValue)")
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(12).contentShape(Rectangle())
                    }.buttonStyle(CatalogCardButtonStyle()).background(CKColor.surface, in: RoundedRectangle(cornerRadius: 16))
                        .disabled(items.isEmpty || !model.access.permitsReading || model.protectionUnknown)
                        .accessibilityIdentifier("storageMap.category.\(category.rawValue)").layoutProbe("storageMap.category.\(category.rawValue)")
                }
            }
            if dynamicTypeSize.isAccessibilitySize && !model.selectedIdentifiers.isEmpty { ReviewSelectionPanel(model: model).ckPanel() }
        }.padding(16) }.safeAreaInset(edge: .bottom) {
            if !dynamicTypeSize.isAccessibilitySize && !model.selectedIdentifiers.isEmpty {
                ReviewSelectionPanel(model: model).padding(16).background(CKColor.surface)
            }
        }.ckScreen().navigationTitle(L10n.text(videos ? "Organize videos" : "Organize photos")).navigationBarTitleDisplayMode(.inline)
    }
    private func choose(_ category: MediaCategory) {
        model.beginReview(category: category)
        if model.reviewSession?.category == category { model.path.append(.review(category)) }
    }
}

struct ReviewView: View {
    @ObservedObject var model: AppModel
    @State private var layout: CatalogLayout = .grid
    let category: MediaCategory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var columns: [GridItem] { layout.columns(accessibilitySize: dynamicTypeSize.isAccessibilitySize) }
    private var isGroupedReview: Bool {
        [.exactDuplicates, .similar, .exactDuplicateVideos, .similarVideos].contains(category)
    }
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 16) {
        ReviewBatchHeader(model: model)
        Text(L10n.text("Mark the items you do not want to keep.")).font(.body).layoutProbe("review.intent")
        Text(L10n.format("%@ remaining in this batch · %@ completed", (model.currentReviewBatch?.candidateIDs.count ?? 0).formatted(), (model.currentReviewBatch?.completedCount ?? 0).formatted())).font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("review.batchCounts")
        if category == .screenshots || category == .screenRecordings {
            Button(model.eligibleBatchSelectionCount(for: category).map { L10n.count("Mark these %lld items", $0) } ?? L10n.text("Select these items")) { model.selectEligibleItemsInCurrentBatch(for: category) }
                .buttonStyle(CKSecondaryButtonStyle())
                .disabled(!model.canSelectEligibleItemsInCurrentBatch(for: category))
                .accessibilityIdentifier("review.selectEligibleBatch")
        } else if category == .exactDuplicates || category == .exactDuplicateVideos {
            Button(model.eligibleBatchSelectionCount(for: category).map { L10n.count("Mark these %lld copies", $0) } ?? L10n.text("Select these copies")) { model.selectOtherItemsInCurrentBatch() }
                .buttonStyle(CKSecondaryButtonStyle())
                .disabled(!model.canSelectOtherItemsInCurrentBatch)
                .accessibilityIdentifier("review.selectExactBatch")
        }
        if category != .largeVideos { Text(L10n.text("Only this batch. Kept and protected items are not marked.")).font(.caption).foregroundStyle(CKColor.secondary) }
        if category == .similar { Text(L10n.text("Groups match close capture times, proportions and local visual features. Suggestions are not a quality guarantee. Compare before deciding; nothing is preselected.")) }
        if category == .similarVideos { Text(L10n.text("Sampled frames look similar. Audio, edits, or other moments can differ. Preview before deciding.")) }
        if category == .exactDuplicates || category == .exactDuplicateVideos { Text(L10n.text("Items in each group have matching file content. Review the suggested copy before choosing what to delete.")) }
        if model.libraryChanged || model.batchSelectionNeedsReview { Label(L10n.text("Your library changed. Review again before deleting."), systemImage: "exclamationmark.triangle") }
        CatalogLayoutControl(layout: $layout, scope: "review")
        if isGroupedReview {
            let groups = similarityGroups
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    SimilarityGroupCard(group: group, position: index + 1, total: groups.count, model: model, layout: layout)
                }
            }
            let groupedIDs = Set(groups.flatMap { $0.items.map(\.id) })
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(currentItems.filter { !groupedIDs.contains($0.id) }) { LibraryAssetTile(item: $0, model: model) }
            }
        } else { LazyVGrid(columns: columns, spacing: 12) { ForEach(currentItems) { LibraryAssetTile(item: $0, model: model) } } }
        if let message = model.reviewPersistenceMessage { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).accessibilityIdentifier("review.persistenceError") }
        Button(L10n.text("Complete Batch")) { model.completeCurrentBatch() }.buttonStyle(CKSecondaryButtonStyle()).accessibilityIdentifier("review.completeBatch").layoutProbe("review.completeBatch")
        Text(L10n.text("Unmarked items are kept for now. Marked items stay selected.")).font(.caption).foregroundStyle(CKColor.secondary)
        if dynamicTypeSize.isAccessibilitySize { selectionPanel.ckPanel().layoutProbe("review.selection.inline") }
    }.padding(16) }.safeAreaInset(edge: .bottom) {
        if !dynamicTypeSize.isAccessibilitySize { selectionPanel.padding(16).background(CKColor.surface).layoutProbe("review.footer") }
    }.ckScreen().navigationTitle(category.displayTitle).navigationBarTitleDisplayMode(.inline) }
    private var selectionPanel: some View { ReviewSelectionPanel(model: model) }
    private var currentItems: [LibraryItem] { let ids = Set(model.currentReviewBatch?.candidateIDs ?? []); return model.items(in: category).filter { ids.contains($0.id) } }
    private var similarityGroups: [SimilarityGroup] {
        Set(currentItems.compactMap(\.duplicateGroup)).sorted().compactMap { model.reviewGroup(id: $0) }
    }
}

struct ReviewSelectionPanel: View {
    @ObservedObject var model: AppModel
    @State private var preparationFailed = false
    var body: some View { VStack(alignment: .leading, spacing: 8) {
        Text(L10n.countAndSize("%lld selected · estimated %@", count: model.selectedIdentifiers.count,
                              size: ByteCountFormatter.string(fromByteCount: model.selectedBytes, countStyle: .file)))
            .font(.subheadline).monospacedDigit().accessibilityIdentifier("review.selectionCount")
        Button(L10n.count("Delete all %lld pending items", model.selectedIdentifiers.count)) {
            if model.prepareDeletion(scope: .allPending) { preparationFailed = false; model.path.append(.summary) }
            else { preparationFailed = true }
        }.buttonStyle(PrimaryButtonStyle())
            .disabled(model.selectedIdentifiers.isEmpty || model.libraryChanged || model.isDeleting || model.isScanning || model.isDeepScanActivityInProgress)
            .accessibilityIdentifier("review.reviewSelection")
        if preparationFailed {
            Label(L10n.text("Cleanup is unavailable right now. You can still review your items."), systemImage: "exclamationmark.triangle")
                .font(.caption).accessibilityIdentifier("review.preparationUnavailable")
        }
        CandidateDeletionObservation(model: model)
    } }
}

struct CandidateDeletionObservation: View {
    @ObservedObject var model: AppModel
    var body: some View { Group {
        #if DEBUG
        if let value = DebugE2EFixture.candidateDeletionObservation(model) {
            Text(value).font(.caption2).accessibilityIdentifier("candidate.deleteCalls")
        }
        #endif
    } }
}

struct SimilarityGroupCard: View {
    let group: SimilarityGroup
    let position: Int
    let total: Int
    @ObservedObject var model: AppModel
    var layout: CatalogLayout = .grid
    private var candidates: [LibraryItem] { group.items.filter { $0.id != model.keeperID(for: group) } }
    private var protectedCount: Int { candidates.filter { $0.isProtected || model.effectiveExcludedIDs.contains($0.id) }.count }
    var body: some View {
        Button { model.path.append(.group(group.id)) } label: {
            (layout == .grid ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))) {
                CatalogThumbnail(model: model, item: group.items.first).frame(width: layout == .list ? 72 : nil)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.format("Group %@ of %@ · %@", position.formatted(), total.formatted(), L10n.count("%lld items", group.items.count))).font(.headline)
                    Text(L10n.text("1 keeper")).font(.subheadline)
                    Text(L10n.count("%lld candidates", candidates.count)).accessibilityIdentifier("review.groupCandidates.\(group.id)")
                    Text(L10n.count("%lld pending deletion", model.pendingCount(in: group))).accessibilityIdentifier("review.groupPending.\(group.id)")
                    if protectedCount > 0 { Text(L10n.count("%lld protected candidates", protectedCount)) }
                }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(CatalogCardButtonStyle()).ckPanel().accessibilityIdentifier("review.group.\(group.id)")
    }
}

struct GroupCandidateView: View {
    @ObservedObject var model: AppModel
    let groupID: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var columns: [GridItem] { dynamicTypeSize.isAccessibilitySize ? [GridItem(.flexible(minimum: 0))] : [GridItem(.flexible(minimum: 0)), GridItem(.flexible(minimum: 0))] }
    private var groupIDs: [String] { Set(model.reviewSession?.candidates.compactMap(\.groupID) ?? []).sorted() }
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            if let group = model.reviewGroup(id: groupID) {
                SimilarityGroupView(group: group, position: (groupIDs.firstIndex(of: groupID) ?? 0) + 1,
                                    total: groupIDs.count, model: model, columns: columns)
            } else {
                Text(L10n.text("Your library changed. Review again before deleting."))
            }
            if let message = model.reviewPersistenceMessage { Text(message).foregroundStyle(.red) }
            if dynamicTypeSize.isAccessibilitySize { ReviewSelectionPanel(model: model).ckPanel() }
        }.padding(16) }.safeAreaInset(edge: .bottom) {
            if !dynamicTypeSize.isAccessibilitySize { ReviewSelectionPanel(model: model).padding(16).background(CKColor.surface) }
        }.ckScreen().navigationTitle(L10n.text("Review candidates")).navigationBarTitleDisplayMode(.inline)
    }
}

struct ReviewBatchHeader: View {
    @ObservedObject var model: AppModel
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(L10n.format("Batch %@ of %@", (model.currentReviewBatch?.number ?? 0).formatted(), (model.currentReviewBatch?.totalBatches ?? 0).formatted())).font(.headline).accessibilityIdentifier("review.batchProgress")
            if !typeSize.isAccessibilitySize { Spacer() }
            Menu {
                Picker(L10n.text("Batch size"), selection: Binding(get: { model.reviewSession?.batchSize ?? 20 }, set: { model.setBatchSize($0) })) {
                    Text("20").tag(20); Text("50").tag(50); Text("100").tag(100)
                }
            } label: { Label(L10n.text("Batch size"), systemImage: "ellipsis") }
                .frame(minHeight: 44).accessibilityIdentifier("review.batchSize")
        }
    }
}

struct SimilarityGroup: Identifiable { let id: String; let items: [LibraryItem] }

struct SimilarityGroupView: View {
    let group: SimilarityGroup
    let position: Int
    let total: Int
    @ObservedObject var model: AppModel
    let columns: [GridItem]
    var body: some View { VStack(alignment: .leading, spacing: 12) {
        Text(L10n.format("Group %@ of %@ · %@", position.formatted(), total.formatted(), L10n.count("%lld items", group.items.count))).font(.headline)
        let keeperID = model.keeperID(for: group)
        let keeper = group.items.first(where: { $0.id == keeperID })
        let reference = keeper ?? group.items.first
        let candidates = group.items.filter { $0.id != reference?.id }
        Text(L10n.count("%lld candidates", candidates.count)).accessibilityIdentifier("group.candidateCount")
        Text(L10n.count("%lld pending deletion", model.pendingCount(in: group))).accessibilityIdentifier("group.pendingCount")
        Text(L10n.text("Recognized members include the keeper. Candidates exclude the keeper. Pending deletion counts only items you selected.")).font(.caption).foregroundStyle(CKColor.secondary).accessibilityIdentifier("group.countMeaning")
        let protectedCount = candidates.filter { $0.isProtected || model.effectiveExcludedIDs.contains($0.id) }.count
        if protectedCount > 0 { Text(L10n.count("%lld protected candidates", protectedCount)) }
        if let reference {
            VStack(alignment: .leading, spacing: 6) {
                Label(keeper == nil ? L10n.text("Reference item") : L10n.text("Suggested keeper"), systemImage: "shield.checkered").font(.headline).foregroundStyle(CKColor.keep)
                let isProtectedKeeper = keeper.map { $0.isProtected || model.effectiveExcludedIDs.contains($0.id) } ?? false
                Text(isProtectedKeeper ? L10n.text("This item is already protected.") : (model.reviewSession?.keeperOverrides?[group.id] == reference.id ? L10n.text("Your preferred keeper.") : model.keeperReason(for: group.id))).font(.caption).foregroundStyle(CKColor.secondary)
                if !candidates.isEmpty {
                    Button(model.eligibleGroupSelectionCount(in: group).map { L10n.count(reference.category == .similar || reference.category == .similarVideos ? "Mark these %lld items" : "Mark these %lld copies", $0) } ?? L10n.text("Select these items")) { model.selectOtherItems(in: group) }
                        .buttonStyle(CKSecondaryButtonStyle()).disabled(!model.canSelectOtherItems(in: group))
                        .accessibilityIdentifier("review.selectOthers.\(group.id)")
                        .layoutProbe("review.selectOthers.\(group.id)")
                    Text(L10n.text("This only selects items. Nothing is deleted until you review and confirm.")).font(.caption).foregroundStyle(CKColor.secondary)
                    Text(L10n.text("Only this group. Kept and protected items are not marked.")).font(.caption).foregroundStyle(CKColor.secondary)
                }
                LibraryAssetTile(item: reference, model: model, showsKeeperBadge: false, retained: keeper != nil)
                if !reference.isVideo, let other = group.items.first(where: { $0.id != reference.id && !$0.isVideo }) {
                    Button(L10n.text("Compare photos")) { model.path.append(.compare(reference.id, other.id)) }.frame(minHeight: 44)
                }
            }.ckPanel(tinted: true)
        }
        if !candidates.isEmpty {
            Text(L10n.text("Review candidates")).font(.subheadline.bold())
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(candidates) { candidate in VStack {
                    LibraryAssetTile(item: candidate, model: model, showsKeeperBadge: false)
                    if let reference, !reference.isVideo, !candidate.isVideo {
                        Button(L10n.text("Compare with reference")) { model.path.append(.compare(reference.id, candidate.id)) }.frame(minHeight: 44)
                    }
                    if candidate.isVideo && model.canChooseKeeper(candidate.id, groupID: group.id) {
                        Button(L10n.text("Prefer to keep this video")) { model.chooseKeeper(candidate.id, groupID: group.id) }
                            .buttonStyle(CKSecondaryButtonStyle()).accessibilityIdentifier("review.chooseKeeper.\(candidate.id)")
                    }
                } }
            }
        }
    }.padding(.vertical, 8)
    .accessibilityElement(children: .contain)
    }
}

struct LibraryAssetTile: View {
    let item: LibraryItem
    @ObservedObject var model: AppModel
    var showsKeeperBadge = true
    var retained = false
    @State private var thumbnail: UIImage?
    var body: some View { VStack(alignment: .leading, spacing: 8) {
        Button { model.path.append(.preview(item.id)) } label: {
            RoundedRectangle(cornerRadius: 10).fill(CKColor.muted)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    GeometryReader { proxy in
                        if let thumbnail {
                            Image(uiImage: thumbnail).resizable().scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        } else { ProgressView().frame(width: proxy.size.width, height: proxy.size.height) }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).accessibilityLabel(L10n.format("Preview %@", accessibilityIdentity)).accessibilityIdentifier("review.preview.\(item.id)").accessibilityHint(L10n.text("Opens a full-size preview")).layoutProbe("preview.\(item.id)")
        Text(L10n.format("Estimated %@", ByteCountFormatter.string(fromByteCount: item.estimatedBytes, countStyle: .file))).font(.caption).layoutProbe("metadata.\(item.id)")
        if showsKeeperBadge && item.isSuggestedKeeper { Label(L10n.text("Suggested keeper"), systemImage: "shield.checkered").font(.caption).foregroundStyle(CKColor.keep) }
        if retained { Label(L10n.text("Keep"), systemImage: "shield.checkered").foregroundStyle(CKColor.keep).accessibilityIdentifier("review.retained.\(item.id)") }
        else if item.isProtected && !model.unlockedIdentifiers.contains(item.id) {
            Label(L10n.text("Protected"), systemImage: "lock.shield").foregroundStyle(CKColor.keep)
            Button(L10n.text("Protected · Unlock")) { model.unlockedIdentifiers.insert(item.id) }.buttonStyle(.borderless).frame(minHeight: 44).accessibilityLabel(L10n.format("Unlock %@, protected", accessibilityIdentity))
        }
        else {
            if model.selectedIdentifiers.contains(item.id) {
                Label(L10n.text("Pending deletion"), systemImage: "trash").accessibilityIdentifier("review.pending.\(item.id)")
            } else if model.decision(for: item.id) == .keepForNow {
                Label(L10n.text("Kept for now"), systemImage: "shield.checkered").foregroundStyle(CKColor.keep).accessibilityIdentifier("review.kept.\(item.id)")
            }
            Button { model.toggle(identifier: item.id) } label: {
                Label(model.selectedIdentifiers.contains(item.id) ? L10n.text("Remove from deletion") : L10n.text("Mark for deletion"),
                      systemImage: model.selectedIdentifiers.contains(item.id) ? "checkmark.circle.fill" : "circle")
            }.buttonStyle(CKSecondaryButtonStyle())
                .disabled(!model.selectedIdentifiers.contains(item.id) && !model.canMarkForDeletion(identifier: item.id))
                .accessibilityIdentifier("review.select.\(item.id)")
                .accessibilityLabel(L10n.format("%@ %@", model.selectedIdentifiers.contains(item.id) ? L10n.text("Deselect") : L10n.text("Select"), accessibilityIdentity))
                .accessibilityHint(L10n.text("Marks this item for the Photos deletion confirmation"))
        }
        if !retained {
            Button(L10n.text("Keep")) { model.keep(identifier: item.id) }.frame(minHeight: 44).disabled(model.isDeleting)
                .accessibilityIdentifier("review.keep.\(item.id)")
        }
        Button(L10n.text("Skip & protect")) { model.skipAndProtect(identifier: item.id) }.font(.subheadline).frame(minHeight: 44).accessibilityIdentifier("review.skipProtect.\(item.id)").layoutProbe("skip.\(item.id)")
    }.ckPanel(tinted: model.selectedIdentifiers.contains(item.id)).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).layoutProbe("tile.\(item.id)").task(id: item.id) { thumbnail = await model.photoLibrary.thumbnail(identifier: item.id, targetSize: CGSize(width: 360, height: 360)) } }
    private var accessibilityIdentity: String {
        let date = item.createdAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? L10n.text("unknown date")
        let size = ByteCountFormatter.string(fromByteCount: item.estimatedBytes, countStyle: .file)
        let states = [showsKeeperBadge && item.isSuggestedKeeper ? L10n.text("suggested keeper") : nil, item.isProtected ? L10n.text("protected") : nil, model.selectedIdentifiers.contains(item.id) ? L10n.text("selected") : nil].compactMap { $0 }.joined(separator: ", ")
        return L10n.format("%@, %@, estimated %@", item.title, date, size) + (states.isEmpty ? "" : L10n.format(", %@", states))
    }
}

struct PreviewView: View {
    @ObservedObject var model: AppModel
    let identifier: String
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var preparationFailed = false
    private var item: LibraryItem? { model.item(identifier: identifier) }
    var body: some View { ScrollView { VStack(spacing: 20) {
        if let player { VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit).frame(minHeight: 180).layoutProbe("preview.player").onAppear { player.play() } }
        else if let image { Image(uiImage: image).resizable().scaledToFit() }
        else if item == nil { ContentUnavailableView(L10n.text("Media unavailable"), systemImage: "exclamationmark.triangle") }
        else { ProgressView() }
        if let item { CKPanel { VStack(alignment: .leading, spacing: 16) {
            Text(L10n.format("%@ × %@ · estimated %@", (item.pixelWidth).formatted(), (item.pixelHeight).formatted(), ByteCountFormatter.string(fromByteCount: item.estimatedBytes, countStyle: .file))).accessibilityIdentifier("preview.metadata")
            if let groupID = item.duplicateGroup, let group = model.reviewGroup(id: groupID), model.keeperID(for: group) == identifier {
                Label(L10n.text("Keep"), systemImage: "shield.checkered").foregroundStyle(CKColor.keep)
            } else {
                Button(model.selectedIdentifiers.contains(identifier) ? L10n.text("Remove from deletion") : L10n.text("Mark for deletion")) { model.toggle(identifier: identifier) }
                    .buttonStyle(PrimaryButtonStyle()).disabled(!model.selectedIdentifiers.contains(identifier) && !model.canMarkForDeletion(identifier: identifier))
                    .accessibilityIdentifier("preview.markDeletion")
                Button(L10n.text("Keep")) { model.keep(identifier: identifier) }.buttonStyle(CKSecondaryButtonStyle()).disabled(model.isDeleting)
                    .accessibilityIdentifier("preview.keep")
                Button(L10n.text("Delete this item")) {
                    preparationFailed = !model.requestSingleDeletion(identifier: identifier)
                }
                    .buttonStyle(CKSecondaryButtonStyle()).disabled(!model.canMarkForDeletion(identifier: identifier))
                    .accessibilityIdentifier("preview.deleteSingle")
                Text(L10n.text("Opens confirmation for this item. Other pending choices are kept.")).font(.caption).foregroundStyle(CKColor.secondary)
                if preparationFailed {
                    Label(L10n.text("Cleanup is unavailable right now. You can still review your items."), systemImage: "exclamationmark.triangle")
                        .font(.caption).accessibilityIdentifier("preview.preparationUnavailable")
                }
            }
        } } }
    }.padding(16) }.ckScreen().navigationTitle(L10n.text("Preview")).navigationBarTitleDisplayMode(.inline).task(id: identifier) {
        guard let item else { return }
        if item.isVideo, let playerItem = await model.photoLibrary.playerItem(identifier: identifier) { player = AVPlayer(playerItem: playerItem) }
        else { image = await model.photoLibrary.image(identifier: identifier) }
    }.onDisappear { player?.pause() } }
}

struct SummaryView: View {
    @ObservedObject var model: AppModel
    @State private var showPurchase = false
    @State private var deleting = false
    @State private var presentedPlan: PreparedDeletion?
    @State private var capturedInitialPlan = false
    @State private var confirmationInvalid = false
    @Environment(\.dismiss) private var dismiss
    private var displayedPlan: PreparedDeletion? { presentedPlan ?? model.preparedDeletion }
    private var plannedCount: Int { displayedPlan?.identifiers.count ?? 0 }
    private var plannedBytes: Int64 { displayedPlan?.estimatedBytes ?? 0 }
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 20) {
        CKPanel { VStack(alignment: .leading, spacing: 16) {
            CKIconBadge(symbol: "checklist")
            Text(L10n.text("Review before deleting")).font(.system(.title2, design: .rounded).bold()).accessibilityIdentifier("summary.title")
            Text(L10n.countAndSize("You selected %lld items, estimated %@. Nothing else will be changed.", count: plannedCount, size: ByteCountFormatter.string(fromByteCount: plannedBytes, countStyle: .file))).accessibilityIdentifier("summary.estimatedSize")
            if let prepared = displayedPlan {
                switch prepared.scope {
                case .allPending: Text(L10n.text("All pending choices across categories.")).accessibilityIdentifier("summary.scope")
                case .subset(let ids): Text(L10n.text(ids.count == 1 ? "Only this item. Other pending choices are kept." : "Only these items. Other pending choices are kept.")).accessibilityIdentifier("summary.scope")
                }
            }
        } }
        VStack(alignment: .leading, spacing: 10) {
            AllowanceSummaryView(model: model, showsUnlockAction: false)
            if !model.hasUnlimitedAccess, let preview = model.deletionAllowancePreview {
                Text(L10n.count("This operation may use %lld ordinary deletion credits", preview.ordinaryItemCount))
                if preview.potentialOriginalCleanupCount > 0 {
                    Text(L10n.text("Only confirmed ordinary deletions use your allowance. A compressed-copy exemption is checked again before deleting.")).font(.caption)
                }
            } else if !model.hasUnlimitedAccess { Text(L10n.text("Free allowance could not be verified")) }
        }.layoutProbe("summary.allowance")
        Label(L10n.text("Deleted items move to Recently Deleted in Photos, where Apple may keep them for up to 30 days unless you remove them sooner."), systemImage: "arrow.uturn.backward.circle").ckPanel()
        switch model.deletionGate {
        case .allowed: Button { Task {
            guard let presentedPlan, model.restorePreparedDeletion(presentedPlan) else { confirmationInvalid = true; return }
            deleting = true
            await model.deleteSelected()
            deleting = false
            model.path.append(.result)
        } } label: {
            if deleting { HStack { ProgressView().tint(CKColor.onFocus); Text(L10n.text("Waiting for Photos…")) } } else { Text(L10n.count("Delete %lld items", plannedCount)) }
        }.buttonStyle(PrimaryButtonStyle(destructive: true)).disabled(confirmationInvalid || plannedCount == 0 || model.libraryChanged || deleting || model.isDeleting || model.isDeepScanActivityInProgress).accessibilityIdentifier("summary.deleteConfirm")
        case .purchaseRequired: Button(L10n.text("Unlock to delete these items")) { showPurchase = true }.buttonStyle(PrimaryButtonStyle())
        case .unavailable:
            if !confirmationInvalid {
                Label(L10n.text("Cleanup is unavailable right now. You can still review your items."), systemImage: "exclamationmark.triangle")
                    .ckPanel().accessibilityIdentifier("summary.cleanupUnavailable")
            }
        }
        if confirmationInvalid {
            Label(L10n.text("Cleanup is unavailable right now. You can still review your items."), systemImage: "exclamationmark.triangle")
                .font(.caption).accessibilityIdentifier("summary.confirmationInvalid")
        }
        Text(L10n.text("iPhone asks you to confirm before deleting.")).font(.caption).foregroundStyle(CKColor.secondary)
        Text(L10n.text("Canceling here keeps your pending choices. Nothing is deleted.")).font(.caption).foregroundStyle(CKColor.secondary)
        CandidateDeletionObservation(model: model)
        Button(L10n.text("Back to change selection")) { dismiss() }.buttonStyle(CKSecondaryButtonStyle()).accessibilityIdentifier("summary.changeSelection")
    }.padding(16) }.ckScreen().sheet(isPresented: $showPurchase) { PurchaseView(store: model.store) }.navigationTitle(L10n.text("Review Selection")).navigationBarTitleDisplayMode(.inline).accessibilityIdentifier("summary.screen")
        .onAppear {
            if !capturedInitialPlan {
                capturedInitialPlan = true
                if model.preparedDeletion == nil { model.prepareDeletion(scope: .allPending) }
                presentedPlan = model.preparedDeletion
            }
            guard let presentedPlan else { confirmationInvalid = true; return }
            confirmationInvalid = !model.restorePreparedDeletion(presentedPlan)
        }
        .onDisappear { model.clearPreparedDeletion() }
    }
}

struct PurchaseView: View {
    @ObservedObject var store: StoreService
    @Environment(\.dismiss) private var dismiss
    var body: some View { NavigationStack { ScrollView { VStack(alignment: .leading, spacing: 20) {
        CKPanel { VStack(alignment: .leading, spacing: 16) {
            CKIconBadge(symbol: "checkmark.seal")
            Text(L10n.text("Lifetime Unlock")).font(.system(.title2, design: .rounded).bold())
            Text(L10n.text("One-time purchase. Unlimited cleanup and full video compression forever. No subscription or recurring charge."))
            Text(L10n.text("Free includes 100 confirmed item deletions, 20 successful video compressions and 5 ZIP archives. Safety, protection, previews and recovery stay free.")).font(.subheadline)
        } }
        if store.entitlement == .lifetime {
            Label(L10n.text("You are already unlocked."), systemImage: "checkmark.seal")
        } else {
        if case .legacy(let expiry) = store.entitlement, expiry > Date() { Text(L10n.text("Temporary access is active.")) }
        switch store.state {
        case .loading: ProgressView(L10n.text("Loading products…")).ckPanel()
        case .cancelled: Label(L10n.text("Purchase canceled. Your selections are still here."), systemImage: "info.circle").ckPanel()
        case .failed(let message), .unavailable(let message): Label(message, systemImage: "exclamationmark.triangle").ckPanel()
        case .available: ForEach(store.products) { product in CKPanel { VStack(alignment: .leading, spacing: 16) {
            Text(product.displayPrice).font(.system(.title2, design: .rounded).bold()).monospacedDigit()
            Button { Task { await store.purchase(product) } } label: {
                if store.operationInProgress { HStack { ProgressView().tint(CKColor.onFocus); Text(L10n.text("Purchasing…")) } }
                else { Text(L10n.format("Buy Lifetime Unlock · %@", product.displayPrice)) }
            }.buttonStyle(PrimaryButtonStyle()).disabled(store.operationInProgress)
        } } }
        }
        }
        Text(L10n.text("Payment is charged once to your Apple Account after confirmation.")).font(.subheadline)
        Button { Task { await store.restore() } } label: { if store.operationInProgress { HStack { ProgressView(); Text(L10n.text("Restoring…")) } } else { Text(L10n.text("Restore Purchases")) } }.buttonStyle(CKSecondaryButtonStyle()).disabled(store.operationInProgress).accessibilityIdentifier("purchase.restorePurchases")
        if let url = LegalLinks.privacy { Link(L10n.text("Privacy Policy"), destination: url).accessibilityIdentifier("purchase.privacy") }
        if let url = LegalLinks.terms { Link(L10n.text("Terms of Use"), destination: url).accessibilityIdentifier("purchase.terms") }
    }.padding(16) }.toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Close")) { dismiss() }.accessibilityIdentifier("purchase.close") } } }.ckScreen() }
}

struct ResultView: View {
    @ObservedObject var model: AppModel
    var body: some View { ScrollView { VStack(alignment: .leading, spacing: 20) {
        CKPanel { VStack(alignment: .leading, spacing: 16) {
            Image(systemName: model.result == .success ? "checkmark.circle.fill" : "exclamationmark.circle").font(.system(size: 32)).foregroundStyle(model.result == .success ? CKColor.keep : CKColor.danger)
            Text(model.result == .success ? L10n.text("Cleanup complete") : model.result == .cancelled ? L10n.text("Deletion canceled") : model.result == .changedLibrary ? L10n.text("Your library changed") : model.result == .noChanges ? L10n.text("Nothing was deleted") : L10n.text("Some items couldn’t be deleted")).font(.system(.title2, design: .rounded).bold())
            Text(L10n.format("%@ deleted · %@ unchanged · estimated removed media %@", (model.deleteOutcome.deleted.count).formatted(), (model.deleteOutcome.unchanged.count).formatted(), ByteCountFormatter.string(fromByteCount: model.deleteOutcome.estimatedDeletedBytes, countStyle: .file)))
        } }
        DisclosureGroup(L10n.text("Recovery guide")) { Text(L10n.text("Open the Photos app, then go to Albums › Recently Deleted to review or recover items Apple still retains.")) }
        if model.result == .partial || model.result == .failed {
            Button(L10n.text("Review Unchanged Items")) { model.reviewUnchangedItems() }.buttonStyle(PrimaryButtonStyle()).accessibilityHint(L10n.text("Returns to the deletion summary with unchanged items still selected"))
        } else { Button(model.result == .changedLibrary ? L10n.text("Review Again") : L10n.text("Done")) { model.finishResult() }.buttonStyle(PrimaryButtonStyle()) }
    }.padding(16) }.ckScreen().navigationBarBackButtonHidden() }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var restoreMessage: String?
    var body: some View { NavigationStack { List {
        Section { Button(L10n.text("Manage Photo Access")) { model.managePhotoAccess() }; Button(L10n.text("Rescan Library")) { model.startScan() }.disabled(model.isScanning) } header: { CKSectionHeading(title: L10n.text("Photos"), symbol: "photo") }
        DeletionRecoverySection(model: model)
        Section { NavigationLink(L10n.text("Albums and recent media")) { ProtectionRulesView(model: model) }; Text(L10n.text("Safety, protection, previews and recovery are always free.")).font(.subheadline) } header: { CKSectionHeading(title: L10n.text("Protection rules"), symbol: "lock.shield") }
        Section {
            if model.protectedRecords.isEmpty { Text(L10n.text("No manually protected items")) }
            ForEach(model.protectedRecords) { record in HStack { Text(L10n.text("Protected item")); Spacer(); Button(L10n.text("Remove protection")) { model.removeUserProtection(identifier: record.id) }.accessibilityIdentifier("settings.removeProtection.\(record.id)") } }
        } header: { CKSectionHeading(title: L10n.text("Protected Items"), symbol: "shield.checkered") }
        Section {
            AllowanceSummaryView(model: model)
            Button { Task { await model.store.restore(); restoreMessage = restoreResultMessage } } label: {
                if model.store.operationInProgress { HStack { ProgressView(); Text(L10n.text("Restoring…")) } } else { Text(L10n.text("Restore Purchases")) }
            }.frame(minHeight: 44).disabled(model.store.operationInProgress).accessibilityIdentifier("settings.restorePurchases")
            if let restoreMessage { Text(restoreMessage).font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityLabel(L10n.format("Restore result: %@", restoreMessage)) }
        } header: { CKSectionHeading(title: L10n.text("Purchases"), symbol: "checkmark.seal") }
        Section {
            if let url = LegalLinks.privacy { Link(L10n.text("Privacy Policy"), destination: url).accessibilityIdentifier("settings.privacy") }
            if let url = LegalLinks.terms { Link(L10n.text("Terms of Use"), destination: url).accessibilityIdentifier("settings.terms") }
            if LegalLinks.privacy == nil || LegalLinks.terms == nil { Text(L10n.text("Legal links must be configured for release.")).foregroundStyle(CKColor.secondary) }
        } header: { CKSectionHeading(title: L10n.text("Legal"), symbol: "doc.text") }
        Section {
            if let url = LegalLinks.website { Link(L10n.text("Official Website"), destination: url).accessibilityIdentifier("settings.website") }
            if let url = LegalLinks.support { Link(L10n.text("Support & Feedback"), destination: url).accessibilityIdentifier("settings.support") }
            else { Text(L10n.text("Support contact is not configured in this build.")).foregroundStyle(CKColor.secondary).accessibilityIdentifier("settings.supportUnavailable") }
        } header: { CKSectionHeading(title: L10n.text("Help"), symbol: "questionmark.circle") }
        Section { Text(L10n.text("Photo analysis happens on this iPhone. Stillmint does not upload your photos or videos.")) }
    }.ckList().navigationTitle(L10n.text("Settings")).navigationBarTitleDisplayMode(.inline) } }
    private var restoreResultMessage: String {
        switch model.store.state {
        case .available: return L10n.text("Purchases are up to date.")
        case .cancelled: return L10n.text("Restore was canceled.")
        case .failed(let message), .unavailable(let message): return message
        case .loading: return L10n.text("Checking purchases…")
        }
    }
}

enum LegalLinks {
    enum Page: String, CaseIterable { case website = "", privacy, terms, support }
    static var website: URL? { configured(.website) }
    static var privacy: URL? { configured(.privacy) }
    static var terms: URL? { configured(.terms) }
    static var support: URL? { configured(.support) }

    private static func configured(_ page: Page) -> URL? {
        url(for: page, preferredLanguages: Bundle.main.preferredLocalizations,
            configuredBaseURL: Bundle.main.object(forInfoDictionaryKey: "CKWebsiteURL") as? String)
    }

    /// Follow the app's selected localization, not its region or formatting locale.
    static func url(for page: Page, preferredLanguages: [String], configuredBaseURL: String?) -> URL? {
        guard let base = validatedURL(configuredBaseURL),
              base.path.isEmpty || base.path == "/", base.query == nil else { return nil }
        let language = preferredLanguages.compactMap(websiteLanguage).first ?? "en"
        let localizedRoot = base.appendingPathComponent(language, isDirectory: true)
        return page == .website ? localizedRoot : localizedRoot.appendingPathComponent(page.rawValue, isDirectory: true)
    }

    private static func websiteLanguage(_ identifier: String) -> String? {
        let language = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-").lowercased()
        if language == "zh" || language == "zh-cn" || language == "zh-sg" || language == "zh-hans" || language.hasPrefix("zh-hans-") { return "zh-Hans" }
        let code = language.split(separator: "-").first.map(String.init) ?? ""
        return ["en", "de", "es", "fr", "ja", "ko"].contains(code) ? code : nil
    }

    static func validatedURL(_ value: String?) -> URL? {
        guard let value, !value.isEmpty, !value.contains("$("), !value.contains("<"),
              !value.lowercased().contains("placeholder"), !value.lowercased().contains("your-domain"),
              let url = URL(string: value), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), host.contains("."),
              !["example.com", "example.org", "example.net"].contains(host),
              !host.hasSuffix(".example"), !host.hasSuffix(".invalid"), !host.hasSuffix(".test"), !host.hasSuffix(".local"),
              host.range(of: "^[0-9.]+$", options: .regularExpression) == nil,
              url.user == nil, url.password == nil, url.fragment == nil else { return nil }
        return url
    }
}
