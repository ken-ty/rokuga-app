// スマホなどで撮った動画（と音声ファイル）を取り込む。
// 生の録画と同じ raw/ にコピーし、あとは録画と同じ流れ（engine/process.py の文字起こしと保存先への移動）に乗せる。
// 元のファイルには触らない（コピーするだけ）。画質も変えない。
import AVFoundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 取り込める拡張子。engine/process.py の MEDIA と合わせる
let mediaExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "m4a", "mp3", "wav", "aac", "caf", "aiff", "aif"]
let importingDir = appHome.appendingPathComponent("importing")

func readMeta(_ video: URL) -> [String: Any] {
    let meta = video.deletingPathExtension().appendingPathExtension("json")
    guard let data = try? Data(contentsOf: meta),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

/// 取り込んだもの（録画中のファイルと取り違えないために見分ける）
func isImported(_ video: URL) -> Bool { readMeta(video)["source"] as? String == "import" }

enum ImportError: LocalizedError {
    case unsupported(String), noAudio(String)
    var errorDescription: String? {
        switch self {
        case .unsupported(let n): return "\(n) は動画・音声のファイルではありません"
        case .noAudio(let n): return "\(n) には音声が入っていません"
        }
    }
}

/// 撮った日時。iPhone は QuickTime メタデータの com.apple.quicktime.creationdate（撮った場所の時刻つき）、
/// Android は mp4 の作成日時（UTC）が入っている。iPhone の動画の作成日時は書き出した時刻のことがあるので、先に前者を見る。
/// どちらも無ければファイルの作成日時
func captureDate(_ url: URL) async -> Date {
    let asset = AVURLAsset(url: url)
    let qt = (try? await asset.loadMetadata(for: .quickTimeMetadata)) ?? []
    if let item = AVMetadataItem.metadataItems(from: qt, filteredByIdentifier: .quickTimeMetadataCreationDate).first,
       let d = try? await item.load(.dateValue) { return d }
    if let item = try? await asset.load(.creationDate), let d = try? await item.load(.dateValue) { return d }
    let v = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
    return v?.creationDate ?? v?.contentModificationDate ?? Date()
}

extension Recorder {
    /// 選んだ・落としたファイルを取り込む。前の取り込みが終わってから 1 本ずつ順にコピーする
    /// （同じ秒に撮ったものが同じ名前を取り合わないように）。removeAfter は終わったら消すフォルダ
    func importFiles(_ urls: [URL], removeAfter: URL? = nil) {
        guard !urls.isEmpty else { return }
        importing += urls.map(\.lastPathComponent)
        let before = importQueue
        importQueue = Task {
            await before?.value
            var failed: [String] = []
            for url in urls {
                do { try await importOne(url) } catch { failed.append(error.localizedDescription) }
                if let i = importing.firstIndex(of: url.lastPathComponent) { importing.remove(at: i) }
                refresh()
            }
            if let removeAfter { try? FileManager.default.removeItem(at: removeAfter) }
            // 続けて落としたものの失敗も消さずに並べる（次に録画ボタンを押すと消える）
            if !failed.isEmpty { error = [error, "取り込めませんでした: " + failed.joined(separator: " / ")].compactMap { $0 }.joined(separator: "\n") }
        }
    }

    private func importOne(_ src: URL) async throws {
        let ext = src.pathExtension.lowercased()
        let name = src.lastPathComponent
        guard mediaExtensions.contains(ext) else { throw ImportError.unsupported(name) }
        let tracks = (try? await AVURLAsset(url: src).loadTracks(withMediaType: .audio)) ?? []
        if tracks.isEmpty { throw ImportError.noAudio(name) }

        // raw/ での名前は撮った日時（OBS の録画と同じ形。process.py がここから日時を読む）
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let stem = f.string(from: await captureDate(src))
        var dest = rawDir.appendingPathComponent("\(stem).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = rawDir.appendingPathComponent("\(stem) (\(n)).\(ext)")
            n += 1
        }

        // 大きいファイルは時間がかかるので、別の場所にコピーし終えてから raw/ へ移す（途中のファイルを処理させない）。
        // 会議名の .json は先に置く（動画が raw/ に現れた時点で名前が決まっているように）
        let tmp = importingDir.appendingPathComponent(UUID().uuidString + "." + ext)
        try FileManager.default.createDirectory(at: importingDir, withIntermediateDirectories: true)
        try await Task.detached { try FileManager.default.copyItem(at: src, to: tmp) }.value
        writeMeta(dest, ["title": src.deletingPathExtension().lastPathComponent, "source": "import"])
        do {
            try FileManager.default.moveItem(at: tmp, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: dest.deletingPathExtension().appendingPathExtension("json"))
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        // 選べるのは取り込める拡張子だけ（.audiovisualContent だと扱えない形式まで選べてしまう）
        panel.allowedContentTypes = mediaExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "取り込む"
        panel.message = "スマホで撮った動画などを選びます（元のファイルはそのまま残ります）"
        if panel.runModal() == .OK { importFiles(panel.urls) }
    }

    /// ドラッグ＆ドロップ。Finder からはファイルの URL、写真アプリからは中身（一時ファイル）が来る
    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in self.importFiles([url]) } }
                }
            } else if let type = [UTType.movie, .audio].first(where: { p.hasItemConformingToTypeIdentifier($0.identifier) }) {
                handled = true
                let suggested = p.suggestedName
                // 渡される一時ファイルはこの中でしか使えないので、すぐに手元へコピーしてから取り込む
                _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { tmp, _ in
                    guard let tmp else { return }
                    let name = (suggested.map { $0 + "." + tmp.pathExtension } ?? tmp.lastPathComponent)
                    let dir = importingDir.appendingPathComponent("drop-" + UUID().uuidString)
                    let copy = dir.appendingPathComponent(name)
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try FileManager.default.copyItem(at: tmp, to: copy)
                    } catch { return }
                    // raw/ へコピーし終えたら、この受け取り用のコピーは要らない
                    Task { @MainActor in self.importFiles([copy], removeAfter: dir) }
                }
            }
        }
        return handled
    }
}
