import AVFoundation
import Speech

/// iPhone の中で日本語を文字起こしする（iOS 26 の SpeechAnalyzer。音声は外へ出ない）
enum Transcriber {
    struct Segment {
        var start: Double
        var end: Double
        var text: String
    }

    enum Failure: LocalizedError {
        case noJapanese, noAudio, cannotExport
        var errorDescription: String? {
            switch self {
            case .noJapanese: "この iPhone では日本語の文字起こしが使えません"
            case .noAudio: "音声が入っていません"
            case .cannotExport: "動画から音声を取り出せませんでした"
            }
        }
    }

    static func run(_ media: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> (segments: [Segment], duration: Double) {
        let audio = try await audioFile(for: media)
        defer { if audio != media { try? FileManager.default.removeItem(at: audio) } }
        let file = try AVAudioFile(forReading: audio)
        let duration = Double(file.length) / file.fileFormat.sampleRate

        guard let ja = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ja-JP")) else { throw Failure.noJapanese }
        let transcriber = SpeechTranscriber(locale: ja, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        // 日本語のモデルを、このアプリで使う言語として登録してから、無ければ一度だけ落としてくる
        if !(await AssetInventory.reservedLocales).contains(where: { $0.identifier(.bcp47) == ja.identifier(.bcp47) }) {
            _ = try? await AssetInventory.reserve(locale: ja)
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let collect = Task { () -> [Segment] in
            var out: [Segment] = []
            for try await r in transcriber.results {
                let text = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { out.append(Segment(start: r.range.start.seconds, end: r.range.end.seconds, text: text)) }
                progress(min(1, r.range.end.seconds / max(duration, 1)))
            }
            return out
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return (try await collect.value, duration)
    }

    /// 動画なら音声だけを一時ファイルに書き出す（AVAudioFile は動画を開けないことがある）
    private static func audioFile(for media: URL) async throws -> URL {
        if audioExtensions.contains(media.pathExtension.lowercased()) { return media }
        let asset = AVURLAsset(url: media)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw Failure.noAudio }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw Failure.cannotExport }
        let out = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        try await export.export(to: out, as: .m4a)
        return out
    }
}
