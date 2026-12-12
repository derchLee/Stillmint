import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

/// A private copy pins the bytes while Files or a share extension is using them.
struct ArchiveExportPayload: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let directory: URL
    init(source: URL, expectedSHA256: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Stillmint-Archive-Export-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        self.directory = directory; url = directory.appendingPathComponent(source.lastPathComponent)
        do {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw ArchiveFailure.writeFailure }
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            var hash = SHA256()
            while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk); hash.update(data: chunk)
            }
            try output.synchronize()
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expectedSHA256 else { throw ArchiveFailure.verificationFailed }
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}
struct ArchiveSystemExport: UIViewControllerRepresentable {
    let url: URL
    let completion: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator; return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: (URL?) -> Void
        private var finished = false
        init(completion: @escaping (URL?) -> Void) { self.completion = completion }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish(urls.first) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
        private func finish(_ url: URL?) { guard !finished else { return }; finished = true; completion(url) }
    }
}
struct ArchiveShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
