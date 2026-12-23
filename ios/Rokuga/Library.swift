import AVFoundation
import Observation
import UIKit

/// 1 本の録画（フォルダ 1 つ）に付ける情報。フォルダの中の .rokuga.json に置く
struct Meta: Codable, Hashable {
    var id = UUID()
    var title: String
    var date: Date
    /// camera / audio / import
    var source: String
    /// waiting / transcribing / done / failed
    var status = "waiting"
    var duration: Double = 0
    var error: String?
    var savedToDrive = false
}

struct Recording: Identifiable, Hashable {
    let folder: URL
    var meta: Meta
    var media: URL?
    var id: UUID { meta.id }
    var label: String { folder.lastPathComponent }
    var transcript: URL { folder.appending(path: "\(label) 文字起こし.txt") }
    var subtitles: URL { folder.appending(path: "\(label) 文字起こし.srt") }
    var isVideo: Bool { media.map { !audioExtensions.contains($0.pathExtension.lowercased()) } ?? false }
    /// ほかのアプリへ送るファイル（あるものだけ）
    var files: [URL] { ([media, transcript, subtitles] as [URL?]).compactMap { $0 }.filter { FileManager.default.fileExists(atPath: $0.path) } }
}

let audioExtensions: Set<String> = ["m4a", "mp3", "wav", "aac", "caf", "aiff", "aif"]
let mediaExtensions: Set<String> = audioExtensions.union(["mov", "mp4", "m4v"])
private let metaName = ".rokuga.json"

/// 録ったもの・取り込んだものの一覧。Documents の下に「日時 名前」のフォルダで置く（Mac 版と同じ形）。
/// 「ファイル」アプリの「この iPhone 内 › 録画」からも見える
@MainActor @Observable
final class Library {
    static let root = URL.documentsDirectory
    private(set) var items: [Recording] = []
    /// 文字起こし中のものの進み具合（0〜1）
    var progress: [UUID: Double] = [:]
    var importing = 0
    var message: String?
    /// 録画中は画面を消さない。文字起こし中も消さない（消すと止まることがある）
    var recording = false { didSet { updateIdleTimer() } }
    private var queue: [UUID] = []
    private var running = false

    init() {
        reload()
        // 途中で終わったものは最初からやり直す
        for r in items where r.meta.status == "waiting" || r.meta.status == "transcribing" { enqueue(r.id) }
    }

    func reload() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        items = dirs.compactMap(load).sorted { $0.meta.date > $1.meta.date }
    }

    func item(_ id: UUID) -> Recording? { items.first { $0.id == id } }

    private func load(_ dir: URL) -> Recording? {
        guard let data = try? Data(contentsOf: dir.appending(path: metaName)),
              let meta = try? JSONDecoder.iso.decode(Meta.self, from: data) else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let media = files.first { mediaExtensions.contains($0.pathExtension.lowercased()) }
        return Recording(folder: dir, meta: meta, media: media)
    }

    private func save(_ meta: Meta, in dir: URL) {
        try? JSONEncoder.iso.encode(meta).write(to: dir.appending(path: metaName), options: .atomic)
    }

    private func update(_ id: UUID, _ change: (inout Meta) -> Void) {
        guard var r = item(id) else { return }
        change(&r.meta)
        save(r.meta, in: r.folder)
        reload()
    }

    /// 録った・取り込んだファイルを新しいフォルダに移して、文字起こしの列に並べる
    func add(media tmp: URL, title: String, date: Date, source: String) throws {
        let name = title.trimmingCharacters(in: .whitespaces)
        let label = "\(date.formatted(.label)) \(safe(name.isEmpty ? "会議" : name))"
        let folder = unique(Self.root.appending(path: label))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: tmp, to: folder.appending(path: "\(folder.lastPathComponent).\(tmp.pathExtension.lowercased())"))
        let meta = Meta(title: name.isEmpty ? "会議" : name, date: date, source: source)
        save(meta, in: folder)
        reload()
        enqueue(meta.id)
    }

    /// 名前を変える。先頭の日時は残し、フォルダと中のファイル名、文字起こしの 1 行目をそろえて変える
    func rename(_ id: UUID, to title: String) {
        guard let r = item(id), r.meta.status != "transcribing" else { return }
        let name = safe(title.trimmingCharacters(in: .whitespaces))
        let label = "\(r.meta.date.formatted(.label)) \(name)"
        guard label != r.label else { return }
        let fm = FileManager.default
        let folder = unique(Self.root.appending(path: label))
        do {
            try fm.moveItem(at: r.folder, to: folder)
            for f in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where f.lastPathComponent.hasPrefix(r.label) {
                let rest = f.lastPathComponent.dropFirst(r.label.count)
                try fm.moveItem(at: f, to: folder.appending(path: folder.lastPathComponent + rest))
            }
            let txt = folder.appending(path: "\(folder.lastPathComponent) 文字起こし.txt")
            if var text = try? String(contentsOf: txt, encoding: .utf8), text.hasPrefix(r.label) {
                text.replaceSubrange(text.startIndex..<text.index(text.startIndex, offsetBy: r.label.count), with: folder.lastPathComponent)
                try text.write(to: txt, atomically: true, encoding: .utf8)
            }
            var meta = r.meta
            meta.title = name
            save(meta, in: folder)
        } catch {
            message = "名前を変えられませんでした: \(error.localizedDescription)"
        }
        reload()
    }

    func delete(_ id: UUID) {
        guard let r = item(id) else { return }
        try? FileManager.default.removeItem(at: r.folder)
        queue.removeAll { $0 == id }
        reload()
    }

    func markSaved(_ id: UUID) { update(id) { $0.savedToDrive = true } }

    func retranscribe(_ id: UUID) {
        update(id) { $0.status = "waiting"; $0.error = nil }
        enqueue(id)
    }

    // MARK: 文字起こし（1 本ずつ順に）

    private func enqueue(_ id: UUID) {
        if !queue.contains(id) { queue.append(id) }
        Task { await runQueue() }
    }

    private func runQueue() async {
        guard !running else { return }
        running = true
        updateIdleTimer()
        while !queue.isEmpty {
            let id = queue.removeFirst()
            guard let r = item(id), let media = r.media else { continue }
            update(id) { $0.status = "transcribing" }
            progress[id] = 0
            do {
                let result = try await Transcriber.run(media) { p in
                    Task { @MainActor in self.progress[id] = p }
                }
                // 文字起こしの途中で名前は変えられないので、フォルダは同じ
                write(result.segments, for: r, duration: result.duration)
                update(id) { $0.status = "done"; $0.duration = result.duration; $0.error = nil }
            } catch {
                update(id) { $0.status = "failed"; $0.error = error.localizedDescription }
            }
            progress[id] = nil
        }
        running = false
        updateIdleTimer()
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = recording || running
    }

    /// Mac 版（engine/process.py）と同じ形の .txt と .srt を書く
    private func write(_ segs: [Transcriber.Segment], for r: Recording, duration: Double) {
        var head = "\(r.label)\n\(r.meta.source == "import" ? "撮影" : "録画")開始 \(r.meta.date.formatted(.minute))　長さ \(hms(duration))　（iPhone の中で文字起こし。固有名詞は誤りがあり得る）\n"
        head += "音声が 1 本なので、話者（［相手］［自分］）は分けていない\n\n"
        let txt = head + segs.map { "[\(hms($0.start))] \($0.text)\n" }.joined()
        let srt = segs.enumerated().map { i, s in "\(i + 1)\n\(srtTime(s.start)) --> \(srtTime(s.end))\n\(s.text)\n\n" }.joined()
        try? txt.write(to: r.transcript, atomically: true, encoding: .utf8)
        try? srt.write(to: r.subtitles, atomically: true, encoding: .utf8)
    }
}

// MARK: 小物

func hms(_ sec: Double) -> String {
    let s = Int(sec.rounded())
    return String(format: "%02d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
}

private func srtTime(_ sec: Double) -> String {
    let ms = Int((sec * 1000).rounded())
    return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms % 3_600_000 / 60000, ms % 60000 / 1000, ms % 1000)
}

/// ファイル名に使えない文字を空白にする（Mac 版の safe と同じ）
func safe(_ name: String) -> String {
    let bad = CharacterSet(charactersIn: "\\/:*?\"<>|\n\r\t")
    let cleaned = name.components(separatedBy: bad).joined(separator: " ")
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return cleaned.isEmpty ? "会議" : String(cleaned.prefix(80))
}

private func unique(_ base: URL) -> URL {
    var url = base, n = 2
    while FileManager.default.fileExists(atPath: url.path) {
        url = base.deletingLastPathComponent().appending(path: "\(base.lastPathComponent) (\(n))")
        n += 1
    }
    return url
}

/// 撮った日時。iPhone は QuickTime メタデータの creationdate、ほかは作成日時、無ければファイルの日時
func captureDate(_ url: URL) async -> Date {
    let asset = AVURLAsset(url: url)
    let qt = (try? await asset.loadMetadata(for: .quickTimeMetadata)) ?? []
    if let item = AVMetadataItem.metadataItems(from: qt, filteredByIdentifier: .quickTimeMetadataCreationDate).first,
       let d = try? await item.load(.dateValue) { return d }
    if let item = try? await asset.load(.creationDate), let d = try? await item.load(.dateValue) { return d }
    let v = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
    return v?.creationDate ?? v?.contentModificationDate ?? Date()
}

extension FormatStyle where Self == Date.VerbatimFormatStyle {
    /// フォルダ名の先頭「2026-12-23 1758」
    static var label: Date.VerbatimFormatStyle {
        .init(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian))
    }
    /// 文字起こしの見出し「2026-12-23 17:58」
    static var minute: Date.VerbatimFormatStyle {
        .init(format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian))
    }
}

extension JSONEncoder {
    static let iso: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
}

extension JSONDecoder {
    static let iso: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
