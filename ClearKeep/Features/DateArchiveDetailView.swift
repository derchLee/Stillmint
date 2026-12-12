import SwiftUI

struct DateArchiveDetailView: View {
    @ObservedObject var model: DateArchiveModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var preview: ArchiveCandidate?
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Text(model.selectionText).font(.headline).accessibilityIdentifier("archive.detailSelection")
            ArchiveAllowanceView(model: model)
            Text(L10n.text("All matching items start selected. Unselect anything you do not want in the ZIP.")).font(.subheadline).foregroundStyle(CKColor.secondary)
            (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 16))) {
                Button(L10n.text("Select all")) { model.selectAll(true) }.frame(minHeight: 44)
                Button(L10n.text("Unselect all")) { model.selectAll(false) }.frame(minHeight: 44)
            }.disabled(model.isBusy || model.isDirty)
            ArchiveMessageView(model: model)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 280 : 140), spacing: 12)], spacing: 12) {
                ForEach(model.session?.listing.candidates ?? []) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(format: L10n.text("Item %lld"), Int64((model.session?.listing.candidates.firstIndex(where: { $0.id == item.id }) ?? 0) + 1))).font(.caption.bold())
                        Button { preview = item } label: {
                            ArchiveThumbnail(source: model.source, item: item, size: CGSize(width: 300, height: 240)).frame(height: 110).frame(maxWidth: .infinity).clipped()
                        }.buttonStyle(.plain).accessibilityLabel(L10n.text("Preview") + ", " + item.createdAt.formatted(date: .abbreviated, time: .shortened)).accessibilityIdentifier("archive.preview.\(item.id)")
                        Text(item.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(CKColor.secondary)
                        if model.isAffected(item) {
                            Label(L10n.text("Original unavailable. Unselect this item or download it in Photos and retry."), systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(CKColor.danger).accessibilityIdentifier("archive.unavailable.\(item.id)")
                        }
                        Button { model.toggle(item.id) } label: {
                            Label(L10n.text(kindKey(item.kind)), systemImage: model.session?.selectedIDs.contains(item.id) == true ? "checkmark.circle.fill" : "circle").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(CKColor.focus)
                            .accessibilityLabel(Text(String(format: L10n.text("Item %lld"), Int64((model.session?.listing.candidates.firstIndex(where: { $0.id == item.id }) ?? 0) + 1)) + ", " + L10n.text(kindKey(item.kind)) + ", " + item.createdAt.formatted(date: .abbreviated, time: .shortened)))
                            .accessibilityValue(Text(L10n.text(model.session?.selectedIDs.contains(item.id) == true ? "Selected" : "Not selected")))
                            .accessibilityAddTraits(model.session?.selectedIDs.contains(item.id) == true ? [.isSelected] : [])
                            .accessibilityIdentifier("archive.select.\(item.id)").disabled(model.isBusy || model.isDirty)
                    }.padding(12).background(CKColor.surface, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            if typeSize.isAccessibilitySize { ArchiveActionBar(model: model) }
        }.padding(16) }.ckScreen().navigationTitle(L10n.text("Review selected items")).navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) { if !typeSize.isAccessibilitySize { ArchiveActionBar(model: model) } }
            .sheet(item: $preview) { item in NavigationStack { VStack(spacing: 16) {
                ArchiveThumbnail(source: model.source, item: item, size: CGSize(width: 1200, height: 1200)).frame(maxWidth: .infinity, maxHeight: .infinity)
                Text(item.createdAt.formatted(date: .long, time: .shortened)); Text(L10n.text(kindKey(item.kind)))
            }.padding().ckScreen().navigationTitle(L10n.text("Preview")).toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { preview = nil } } } } }
    }
    private func kindKey(_ kind: ArchiveMediaKind) -> String { switch kind { case .photo: "Photo"; case .video: "Video"; case .livePhoto: "Live Photo" } }
}
struct ArchiveThumbnail: View {
    let source: any ArchiveSource
    let item: ArchiveCandidate
    let size: CGSize
    @State private var image: UIImage?
    var body: some View { Group {
        if let image { Image(uiImage: image).resizable().scaledToFit() }
        else { Image(systemName: item.kind == .video ? "video" : "photo").font(.largeTitle).foregroundStyle(CKColor.secondary).frame(maxWidth: .infinity, maxHeight: .infinity).background(CKColor.muted) }
    }.task(id: item.id) { image = await source.thumbnail(id: item.id, size: size) }.accessibilityHidden(true) }
}
