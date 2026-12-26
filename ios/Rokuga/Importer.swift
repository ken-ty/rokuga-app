import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 写真アプリの動画を、手を加えずにファイルとして受け取る
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let copy = dir.appending(path: received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

extension Library {
    /// 写真アプリから選んだ動画を取り込む。名前は元のファイル名、日時は撮った日時
    func importPhotos(_ items: [PhotosPickerItem]) async {
        importing += items.count
        for item in items {
            defer { importing -= 1 }
            do {
                guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { continue }
                try await importFile(movie.url, copy: false)
                try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent())
            } catch {
                message = "取り込めませんでした: \(error.localizedDescription)"
            }
        }
    }

    /// 「ファイル」アプリ（iCloud Drive・Google ドライブ・AirDrop で届いたものなど）から取り込む
    func importFiles(_ urls: [URL]) async {
        importing += urls.count
        for url in urls {
            defer { importing -= 1 }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try await importFile(url, copy: true)
            } catch {
                message = "取り込めませんでした: \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    private func importFile(_ url: URL, copy: Bool) async throws {
        guard mediaExtensions.contains(url.pathExtension.lowercased()) else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSLocalizedDescriptionKey: "動画・音声のファイルではありません"])
        }
        let date = await captureDate(url)
        var src = url
        if copy {
            src = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(url.pathExtension)")
            try FileManager.default.copyItem(at: url, to: src)
        }
        try add(media: src, title: url.deletingPathExtension().lastPathComponent, date: date, source: "import")
    }
}

/// 録画のフォルダを、フォルダごと「ファイル」アプリの好きな場所（Google ドライブなど）へ書き出す
struct FolderExporter: UIViewControllerRepresentable {
    let folder: URL
    let done: (Bool) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [folder], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let done: (Bool) -> Void
        init(done: @escaping (Bool) -> Void) { self.done = done }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(true) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(false) }
    }
}
