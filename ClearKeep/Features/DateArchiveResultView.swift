import SwiftUI

struct DateArchiveResultView: View {
    @ObservedObject var model: DateArchiveModel
    let result: ArchiveResult
    @State private var export: ArchiveExportPayload?
    @State private var share: ArchiveExportPayload?
    @State private var exportCleanup: ArchiveExportPayload?
    @State private var shareCleanup: ArchiveExportPayload?
    @State private var exportMessage: String?
    @State private var preparingCopy = false
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 20) {
            Label(L10n.text("ZIP created"), systemImage: "checkmark.circle.fill").font(.title2.bold()).foregroundStyle(CKColor.focus).accessibilityIdentifier("archive.completed")
            Text(result.fileName).font(.headline).textSelection(.enabled).accessibilityIdentifier("archive.filename")
            Text(ByteCountFormatter.string(fromByteCount: result.actualBytes, countStyle: .file)).accessibilityIdentifier("archive.actualSize")
            Text(String(format: L10n.text("%lld items · %lld original resources"), Int64(result.itemCount), Int64(result.resourceCount))).accessibilityIdentifier("archive.resultCounts")
            CKPanel { VStack(alignment: .leading, spacing: 10) {
                Label(L10n.text("Saved on this iPhone"), systemImage: "folder").font(.headline)
                Text((model.isSyntheticFixture ? L10n.text("Synthetic test archive in the app sandbox") : L10n.text("Files → On My iPhone → Stillmint → Archives")) + " → " + result.fileName).textSelection(.enabled).accessibilityIdentifier("archive.location")
                Text(L10n.text("Your original photos and videos are unchanged.")).font(.footnote).foregroundStyle(CKColor.secondary)
            } }
            NavigationLink { List(result.entries) { entry in VStack(alignment: .leading, spacing: 6) {
                Text(entry.entryPath).font(.subheadline).textSelection(.enabled)
                Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)).font(.caption).foregroundStyle(CKColor.secondary)
            }.padding(.vertical, 4) }.navigationTitle(L10n.text("ZIP contents")).ckScreen() } label: { Label(L10n.text("View ZIP contents"), systemImage: "list.bullet").frame(minHeight: 44) }.accessibilityIdentifier("archive.contents")
            Button { prepareExport(sharing: false) } label: { Label(L10n.text("Save a copy to Files"), systemImage: "square.and.arrow.down") }.buttonStyle(PrimaryButtonStyle()).disabled(preparingCopy).accessibilityIdentifier("archive.export")
            Button { prepareExport(sharing: true) } label: { Label(L10n.text("Share ZIP"), systemImage: "square.and.arrow.up") }.buttonStyle(CKSecondaryButtonStyle()).disabled(preparingCopy).accessibilityIdentifier("archive.share")
            if let exportMessage { Text(exportMessage).font(.subheadline).accessibilityIdentifier("archive.exportMessage") }
            ArchiveMessageView(model: model)
        }.padding(16) }.ckScreen().navigationTitle(L10n.text("Archive ready")).navigationBarTitleDisplayMode(.inline)
        .sheet(item: $export, onDismiss: { exportCleanup?.cleanup(); exportCleanup = nil }) { payload in
            ArchiveSystemExport(url: payload.url) { destination in
                if let destination {
                    exportMessage = String(format: L10n.text("Copy saved: %@"), destination.lastPathComponent)
                } else { exportMessage = L10n.text("Save a copy cancelled. Your local ZIP is still in Files → On My iPhone → Stillmint → Archives.") }
                export = nil
            }
        }
        .sheet(item: $share, onDismiss: { shareCleanup?.cleanup(); shareCleanup = nil }) { payload in ArchiveShareSheet(url: payload.url) }
    }
    private func prepareExport(sharing: Bool) {
        guard let url = model.fileURL(result) else { return }
        guard !preparingCopy else { return }
        preparingCopy = true
        Task { @MainActor in
            defer { preparingCopy = false }
            do {
                let payload = try await Task.detached(priority: .userInitiated) { try ArchiveExportPayload(source: url, expectedSHA256: result.archiveSHA256) }.value
                if sharing { shareCleanup = payload; share = payload } else { exportCleanup = payload; export = payload }
            } catch { exportMessage = L10n.text("A copy could not be prepared. Check storage and retry. Your local ZIP is still available.") }
        }
    }
}
