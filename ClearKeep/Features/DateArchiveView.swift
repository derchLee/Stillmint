import SwiftUI

struct DateArchiveView: View {
    @StateObject private var model: DateArchiveModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var dateField: ArchiveDateField?
    @State private var showsPurchase = false
    private var store: StoreService?
    init(library: PhotoLibraryServing, allowance: ArchiveAllowance? = nil, isUnlimited: @escaping () -> Bool = { false }, store: StoreService? = nil) {
        self.store = store
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--clearkeep-e2e"), ProcessInfo.processInfo.arguments.contains("--e2e-date-archive") {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("DateArchive-UIFixture").appendingPathComponent(UUID().uuidString)
            let history = ArchiveHistoryStore(archivesDirectory: base.appendingPathComponent("Archives"), supportDirectory: base.appendingPathComponent("History"))
            _model = StateObject(wrappedValue: DateArchiveModel(source: DateArchiveFixtureSource(), history: history, allowance: ArchiveAllowance(ledger: InMemoryArchiveQuotaLedger(), history: history)))
            return
        }
        #endif
        if let photos = library as? PhotoLibraryService {
            _model = StateObject(wrappedValue: DateArchiveModel(source: PhotoKitArchiveSource(library: photos), allowance: allowance ?? ArchiveAllowance(), isUnlimited: isUnlimited))
        } else {
            _model = StateObject(wrappedValue: DateArchiveModel(source: UnavailableArchiveSource()))
        }
    }
    init(model: DateArchiveModel) { _model = StateObject(wrappedValue: model) }
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 20) {
            Text(L10n.text("Archive original photos and videos by date. Your originals stay unchanged.")).foregroundStyle(CKColor.secondary)
            CKPanel { VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("Start date"))
                    dateButton(.start)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("End date"))
                    dateButton(.end)
                }
                Text(L10n.text("Both the start and end day are included.")).font(.footnote).foregroundStyle(CKColor.secondary)
                if !model.validDates { Text(L10n.text("Choose an end date on or after the start date.")).foregroundStyle(CKColor.danger) }
                Button { model.query() } label: {
                    if model.isQuerying { ProgressView().accessibilityLabel(L10n.text("Querying date range")) }
                    else { Text(L10n.text("Query this date range")) }
                }.buttonStyle(CKSecondaryButtonStyle()).disabled(!model.validDates || model.isQuerying).accessibilityIdentifier("archive.query")
            }.disabled(model.isBusy) }
            if model.isDirty { Text(L10n.text("Dates changed. Query this range before creating a ZIP.")).foregroundStyle(CKColor.secondary).accessibilityIdentifier("archive.dirty") }
            if let session = model.session {
                CKPanel { VStack(alignment: .leading, spacing: 12) {
                    Text(model.selectionText).font(.headline).accessibilityIdentifier("archive.selection")
                    Text(model.estimatedText).font(.subheadline).foregroundStyle(CKColor.secondary)
                    if session.listing.accessScope == .limited { Text(L10n.text("Only items Stillmint is allowed to access are included.")).font(.footnote) }
                    if session.listing.undatedCount > 0 { Text(String(format: L10n.text("%lld items without a date are not included."), Int64(session.listing.undatedCount))).font(.footnote) }
                    if session.listing.candidates.isEmpty { Text(L10n.text("No accessible photos or videos match this date range.")) }
                    NavigationLink { DateArchiveDetailView(model: model) } label: { Label(L10n.text("Review selected items"), systemImage: "square.grid.2x2").frame(minHeight: 44) }
                        .disabled(model.isDirty || model.isBusy || model.isQuerying || session.listing.candidates.isEmpty).accessibilityIdentifier("archive.details")
                } }
            }
            (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 16))) {
                Button(L10n.text("Choose Photo Access")) { Task { await model.source.requestAccess(); model.query() } }.frame(minHeight: 44)
                Button(L10n.text("Manage Access")) { model.source.manageAccess() }.frame(minHeight: 44)
            }.disabled(model.isBusy || model.isQuerying)
            ArchiveAllowanceView(model: model)
            if !model.isUnlimited(), model.allowance.remaining == 0, let store {
                Button(L10n.text("View permanent unlock")) { showsPurchase = true }.frame(minHeight: 44).accessibilityIdentifier("archive.unlock")
                    .sheet(isPresented: $showsPurchase) { PurchaseView(store: store) }
            }
            ArchiveMessageView(model: model)
            Text(L10n.text("Original information, including location, is preserved. ZIP files may be slightly larger than the original files.")).font(.footnote).foregroundStyle(CKColor.secondary)
            NavigationLink {
                ScrollView { Text((Bundle.main.url(forResource: "ThirdPartyLicenses", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }) ?? L10n.text("Licenses could not be loaded.")).font(.footnote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(16) }.ckScreen().navigationTitle(L10n.text("Open-source licenses"))
            } label: { Label(L10n.text("Open-source licenses"), systemImage: "doc.text").frame(minHeight: 44) }
            if typeSize.isAccessibilitySize { ArchiveActionBar(model: model) }
            if !model.history.isEmpty {
                Text(L10n.text("Created archives")).font(.headline)
                ForEach(model.history) { archive in
                    Button { if model.fileURL(archive) != nil { model.result = archive } } label: {
                        Label { VStack(alignment: .leading, spacing: 4) { Text(archive.fileName).lineLimit(3); Text(ByteCountFormatter.string(fromByteCount: archive.actualBytes, countStyle: .file)).font(.caption) } } icon: { Image(systemName: "doc.zipper") }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }.accessibilityIdentifier("archive.history.\(archive.id)")
                }
            }
        }.padding(16) }
        .ckScreen().navigationTitle(L10n.text("Archive by date")).navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { if !typeSize.isAccessibilitySize { ArchiveActionBar(model: model) } }
        .onAppear { model.allowance.refresh() }
        .sheet(item: $dateField) { field in
            NavigationStack { ArchiveCalendarPicker(selected: field == .start ? model.startDate : model.endDate, minimum: field == .end ? model.startDate : nil) { date in
                if field == .start { model.startDate = date } else { model.endDate = date }
                dateField = nil
            }.navigationTitle(L10n.text(field == .start ? "Start date" : "End date")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dateField = nil } } }
            }.presentationDetents([.medium, .large])
        }
        .sheet(item: $model.result) { result in NavigationStack { DateArchiveResultView(model: model, result: result).toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { model.result = nil } } } } }
    }
    private func dateButton(_ field: ArchiveDateField) -> some View {
        Button { dateField = field } label: {
            Text((field == .start ? model.startDate : model.endDate).formatted(date: .abbreviated, time: .omitted)).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.accessibilityLabel(L10n.text(field == .start ? "Start date" : "End date"))
            .accessibilityValue((field == .start ? model.startDate : model.endDate).formatted(date: .long, time: .omitted))
            .accessibilityIdentifier(field == .start ? "archive.startDate" : "archive.endDate")
    }
}

private enum ArchiveDateField: String, Identifiable { case start, end; var id: String { rawValue } }
private struct ArchiveCalendarPicker: UIViewRepresentable {
    let selected: Date
    let minimum: Date?
    let onSelect: (Date) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UICalendarView {
        let view = UICalendarView()
        view.calendar = .current; view.locale = .current; view.fontDesign = .rounded
        if let minimum { view.availableDateRange = DateInterval(start: Calendar.current.startOfDay(for: minimum), end: .distantFuture) }
        let selection = UICalendarSelectionSingleDate(delegate: context.coordinator)
        view.selectionBehavior = selection
        // Keep the visible month, but no selected day: tapping the same current date
        // must fire a selection event rather than deselecting an already chosen date.
        view.setVisibleDateComponents(Calendar.current.dateComponents([.year, .month, .day], from: selected), animated: false)
        view.accessibilityIdentifier = "archive.calendar"
        return view
    }
    func updateUIView(_ view: UICalendarView, context: Context) { context.coordinator.parent = self }
    final class Coordinator: NSObject, UICalendarSelectionSingleDateDelegate {
        var parent: ArchiveCalendarPicker
        init(_ parent: ArchiveCalendarPicker) { self.parent = parent }
        func dateSelection(_ selection: UICalendarSelectionSingleDate, didSelectDate components: DateComponents?) {
            guard let components, let date = Calendar.current.date(from: components) else { return }
            parent.onSelect(date)
        }
        func dateSelection(_ selection: UICalendarSelectionSingleDate, canSelectDate components: DateComponents?) -> Bool {
            guard let components, let date = Calendar.current.date(from: components) else { return false }
            return parent.minimum.map { date >= Calendar.current.startOfDay(for: $0) } ?? true
        }
    }
}
struct ArchiveAllowanceView: View {
    @ObservedObject var model: DateArchiveModel
    @ObservedObject private var allowance: ArchiveAllowance
    init(model: DateArchiveModel) { self.model = model; allowance = model.allowance }
    var body: some View {
        Text(model.isUnlimited() ? L10n.text("Unlimited access") : allowance.remaining.map { L10n.count("%lld free ZIP archives remaining", $0) } ?? L10n.text("Free allowance could not be verified"))
            .font(.subheadline).accessibilityIdentifier("archive.remainingAllowance")
    }
}

struct ArchiveMessageView: View {
    @ObservedObject var model: DateArchiveModel
    var body: some View { if let message = model.message { Text(message).font(.subheadline).foregroundStyle(CKColor.secondary).accessibilityIdentifier("archive.message").accessibilityAddTraits(.updatesFrequently) } }
}
struct ArchiveActionBar: View {
    @ObservedObject var model: DateArchiveModel
    var body: some View { VStack(alignment: .leading, spacing: 8) {
        if model.isBusy {
            if let progress = model.progress {
                HStack { ProgressView(); Text(L10n.text(stageKey(progress.stage))).font(.headline) }
                Text(String(format: L10n.text("%lld of %lld resources · %@ read"), Int64(progress.completedResources), Int64(progress.totalResources), ByteCountFormatter.string(fromByteCount: progress.completedBytes, countStyle: .file))).font(.footnote)
            }
            Button(L10n.text("Cancel")) { model.cancel() }.buttonStyle(CKSecondaryButtonStyle()).accessibilityIdentifier("archive.cancel")
        } else {
            Text(model.selectionText).font(.subheadline).accessibilityIdentifier("archive.footerSelection")
            Button(L10n.text("Create original ZIP")) { model.generate() }.buttonStyle(PrimaryButtonStyle()).disabled(!model.canGenerate).accessibilityIdentifier("archive.generate")
        }
    }.padding(16).background(CKColor.surface) }
    private func stageKey(_ stage: ArchiveStage) -> String {
        switch stage { case .preparing: "Preparing archive"; case .reading: "Reading original resources"; case .writing: "Writing ZIP"; case .verifying: "Verifying archive" }
    }
}

@MainActor private final class UnavailableArchiveSource: ArchiveSource {
    func list(_ query: ArchiveDateQuery) async throws -> ArchiveListing { throw ArchiveFailure.noAccess }
    func plan(_ session: ArchiveSelectionSession) async throws -> ArchivePlan { throw ArchiveFailure.noAccess }
    func stage(_ resource: ArchiveResourcePlan, to url: URL, progress: @escaping @Sendable (Int64) -> Void) async throws -> ArchiveStagedResource { throw ArchiveFailure.noAccess }
    func validate(_ plan: ArchivePlan) async throws { throw ArchiveFailure.noAccess }
    func thumbnail(id: String, size: CGSize) async -> UIImage? { nil }
    func requestAccess() async {}
    func manageAccess() {}
}
