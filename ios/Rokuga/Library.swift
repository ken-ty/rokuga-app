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
    /// 古い「Google ドライブなどに保存」で付けた印。上がったかは確かめていないので、もう使わない
    var savedToDrive = false
    /// Drive の「録画」へ自動で上げた状態
    var drive: DriveState?
    /// タグ（docs/recording-folder.md）。古い録画には無いので Optional
    var tags: [String]?
    var tagList: [String] { tags ?? [] }
}

struct DriveState: Codable, Hashable {
    var folderID: String?
    /// 上げ終わって大きさも合ったファイル名
    var done: [String] = []
    var uploaded = false
    var error: String?
    /// ファイル名 → Drive のファイル ID（情報.json を書き換えるときに使う）
    var ids: [String: String]?
}

/// 「録画を始める」の上に並べるボタン。Drive の「録画/タグ.json」と同じ形
struct Preset: Codable, Hashable, Identifiable {
    var button: String
    var title: String
    var tags: [String]
    var id: String { button }
    enum CodingKeys: String, CodingKey { case button = "ボタン", title = "名前", tags = "タグ" }
}

struct Recording: Identifiable, Hashable {
    let folder: URL
    var meta: Meta
    var media: URL?
    var id: UUID { meta.id }
    var label: String { folder.lastPathComponent }
    var transcript: URL { folder.appending(path: "\(label) 文字起こし.txt") }
    var subtitles: URL { folder.appending(path: "\(label) 文字起こし.srt") }
    var info: URL { folder.appending(path: infoName) }
    var isVideo: Bool { media.map { !audioExtensions.contains($0.pathExtension.lowercased()) } ?? false }
    /// ほかのアプリへ送るファイル（あるものだけ）
    var files: [URL] { ([media, transcript, subtitles, info] as [URL?]).compactMap { $0 }.filter { FileManager.default.fileExists(atPath: $0.path) } }
}

let audioExtensions: Set<String> = ["m4a", "mp3", "wav", "aac", "caf", "aiff", "aif"]
let mediaExtensions: Set<String> = audioExtensions.union(["mov", "mp4", "m4v"])
private let metaName = ".rokuga.json"
let infoName = "情報.json"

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

    let auth = GoogleAuth()
    /// Drive へ上げているものの進み具合（0〜1）
    var uploadProgress: [UUID: Double] = [:]
    private var uploadQueue: [UUID] = []
    private var uploading = false

    init() {
        reload()
        // 途中で終わったものは最初からやり直す
        for r in items where r.meta.status == "waiting" || r.meta.status == "transcribing" { enqueue(r.id) }
        uploadPending()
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
        writeInfo(meta, in: dir)
    }

    /// Mac 版と共通の 情報.json（docs/recording-folder.md）。人が足したキーは残す
    private func writeInfo(_ meta: Meta, in dir: URL) {
        let url = dir.appending(path: infoName)
        var obj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        obj["名前"] = meta.title
        obj["録り始め"] = Date.ISO8601FormatStyle(timeZone: .current).format(meta.date)
        obj["タグ"] = meta.tagList
        obj["録った端末"] = meta.source == "import" ? "取り込み" : "iPhone"
        obj["パート"] = files.filter { mediaExtensions.contains($0.pathExtension.lowercased()) }.map(\.lastPathComponent).sorted()
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              data != (try? Data(contentsOf: url)) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func update(_ id: UUID, _ change: (inout Meta) -> Void) {
        guard var r = item(id) else { return }
        change(&r.meta)
        save(r.meta, in: r.folder)
        reload()
    }

    /// 録った・取り込んだファイルを新しいフォルダに移して、文字起こしの列に並べる
    func add(media tmp: URL, title: String, tags: [String] = [], date: Date, source: String) throws {
        let name = title.trimmingCharacters(in: .whitespaces)
        let label = "\(date.formatted(.label)) \(safe(name.isEmpty ? "会議" : name))"
        let folder = unique(Self.root.appending(path: label))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: tmp, to: folder.appending(path: "\(folder.lastPathComponent).\(tmp.pathExtension.lowercased())"))
        var meta = Meta(title: name.isEmpty ? "会議" : name, date: date, source: source)
        meta.tags = tags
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

    /// iPhone の中から消し、Drive に上がっていればそのフォルダも Drive のゴミ箱へ入れる
    func delete(_ id: UUID) {
        guard let r = item(id) else { return }
        try? FileManager.default.removeItem(at: r.folder)
        queue.removeAll { $0 == id }
        uploadQueue.removeAll { $0 == id }
        if undo?.id == id { undo = nil }
        reload()
        guard let folder = r.meta.drive?.folderID, auth.signedIn else { return }
        Task {
            do { try await DriveUploader(auth: auth).trash(folder) }
            catch { message = "Drive の「\(r.label)」はゴミ箱に入れられませんでした。Drive で消してください: \(error.localizedDescription)" }
        }
    }

    // MARK: トリミング（頭と終わりを切る）

    struct Undo { let id: UUID; let backup: URL; let meta: Meta }
    /// 切った直後だけ「元に戻す」ができる。元のファイルは一時フォルダに置いておく
    private(set) var undo: Undo?
    var trimming: UUID?

    func canTrim(_ r: Recording) -> Bool {
        r.media != nil && (r.meta.status == "done" || r.meta.status == "failed") && uploadProgress[r.id] == nil && trimming == nil
    }

    /// start〜end 秒だけ残す。動画は変換せずに切り、文字起こしは行を残して時刻を詰める
    func trim(_ id: UUID, from start: Double, to end: Double) async {
        guard let r = item(id), let media = r.media, canTrim(r), end - start >= 1 else { return }
        trimming = id
        defer { trimming = nil }
        let fm = FileManager.default
        let backup = fm.temporaryDirectory.appending(path: "trim-\(UUID().uuidString)")
        let out = r.folder.appending(path: ".切った途中.\(media.pathExtension)")
        do {
            try? fm.removeItem(at: out)
            let asset = AVURLAsset(url: media)
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw DriveError.message("この動画は切れません")
            }
            session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                            end: CMTime(seconds: end, preferredTimescale: 600))
            let type: AVFileType = switch media.pathExtension.lowercased() {
                case "mp4": .mp4
                case "m4a": .m4a
                case "m4v": .m4v
                case "caf": .caf
                case "wav": .wav
                default: .mov
            }
            try await session.export(to: out, as: type)
            let length = (try? await AVURLAsset(url: out).load(.duration).seconds) ?? (end - start)

            // 元を退避してから差し替える
            try fm.createDirectory(at: backup, withIntermediateDirectories: true)
            for f in [media, r.transcript, r.subtitles] where fm.fileExists(atPath: f.path) {
                try fm.copyItem(at: f, to: backup.appending(path: f.lastPathComponent))
            }
            _ = try fm.replaceItemAt(media, withItemAt: out)
            cutTranscript(r, from: start, to: end, length: length)
            undo.map { try? fm.removeItem(at: $0.backup) }
            undo = Undo(id: id, backup: backup, meta: r.meta)
            update(id) {
                $0.duration = length
                Self.needReupload(&$0, [media.lastPathComponent, r.transcript.lastPathComponent, r.subtitles.lastPathComponent])
            }
            enqueueUpload(id)
        } catch {
            try? fm.removeItem(at: out)
            try? fm.removeItem(at: backup)
            message = "切れませんでした: \(error.localizedDescription)"
        }
    }

    /// 切る前に戻す（切った直後、次に切るか閉じるまで）
    func undoTrim() {
        guard let u = undo, let r = item(u.id) else { return }
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: u.backup, includingPropertiesForKeys: nil)) ?? [] {
            _ = try? fm.replaceItemAt(r.folder.appending(path: f.lastPathComponent), withItemAt: f)
        }
        try? fm.removeItem(at: u.backup)
        undo = nil
        let names = r.files.map(\.lastPathComponent)
        update(u.id) {
            $0.duration = u.meta.duration
            Self.needReupload(&$0, names)
        }
        enqueueUpload(u.id)
    }

    /// 上げ直すファイルの印を外す（Drive では同じファイル ID のまま中身を書き換える）
    private static func needReupload(_ m: inout Meta, _ names: [String]) {
        guard var d = m.drive else { return }
        d.done.removeAll { names.contains($0) || $0 == infoName }
        d.uploaded = false
        m.drive = d
    }

    /// 文字起こしは録り直さない。残す範囲の行だけ残して、時刻を start だけ前へ詰める
    private func cutTranscript(_ r: Recording, from start: Double, to end: Double, length: Double) {
        if let txt = try? String(contentsOf: r.transcript, encoding: .utf8) {
            var out: [String] = []
            for line in txt.components(separatedBy: "\n") {
                if let t = stamp(line) {
                    guard t >= start - 0.5, t < end else { continue }
                    out.append("[\(hms(max(0, t - start)))]" + line.dropFirst(10))
                } else if let range = line.range(of: #"長さ \d\d:\d\d:\d\d"#, options: .regularExpression) {
                    out.append(line.replacingCharacters(in: range, with: "長さ \(hms(length))"))
                } else {
                    out.append(line)
                }
            }
            try? out.joined(separator: "\n").write(to: r.transcript, atomically: true, encoding: .utf8)
        }
        if let srt = try? String(contentsOf: r.subtitles, encoding: .utf8) {
            var blocks: [String] = []
            for block in srt.components(separatedBy: "\n\n") {
                let lines = block.components(separatedBy: "\n")
                guard lines.count >= 3, let arrow = lines[1].range(of: " --> ") else { continue }
                guard let a = srtSeconds(String(lines[1][..<arrow.lowerBound])),
                      let b = srtSeconds(String(lines[1][arrow.upperBound...])), a >= start - 0.5, a < end else { continue }
                blocks.append("\(blocks.count + 1)\n\(srtTime(max(0, a - start))) --> \(srtTime(min(b, end) - start))\n" + lines[2...].joined(separator: "\n"))
            }
            try? (blocks.joined(separator: "\n\n") + "\n\n").write(to: r.subtitles, atomically: true, encoding: .utf8)
        }
    }

    private func stamp(_ line: String) -> Double? {
        guard line.count >= 10, line.hasPrefix("["), line[line.index(line.startIndex, offsetBy: 9)] == "]" else { return nil }
        let p = line.dropFirst().prefix(8).split(separator: ":").compactMap { Double($0) }
        return p.count == 3 ? p[0] * 3600 + p[1] * 60 + p[2] : nil
    }

    /// タグを付け直す。上がった後なら 情報.json だけ上げ直す
    func setTags(_ id: UUID, _ tags: [String]) {
        update(id) {
            $0.tags = tags
            if var d = $0.drive {
                d.done.removeAll { $0 == infoName }
                d.uploaded = false
                $0.drive = d
            }
        }
        if item(id)?.meta.status == "done" { enqueueUpload(id) }
    }

    /// 一覧に出ているタグ全部（絞り込み用）
    var allTags: [String] { Array(Set(items.flatMap(\.meta.tagList) + presets.flatMap(\.tags))).sorted() }

    // MARK: よく使うボタン（Drive の 録画/タグ.json と同じものを手元にも置く）

    private static let presetsURL = root.appending(path: ".タグ.json")
    var presets: [Preset] = (try? JSONDecoder().decode([Preset].self, from: Data(contentsOf: presetsURL))) ?? []

    func savePresets(_ list: [Preset]) {
        presets = list
        if let data = try? JSONEncoder.presets.encode(list) { try? data.write(to: Self.presetsURL, options: .atomic) }
        guard auth.signedIn, let data = try? JSONEncoder.presets.encode(list) else { return }
        Task {
            do { try await DriveUploader(auth: auth).writePresets(data) }
            catch { message = "よく使うボタンを Drive に保存できませんでした: \(error.localizedDescription)" }
        }
    }

    /// Drive の方を正として読み直す（Mac 版で足したボタンも出る）
    func pullPresets() async {
        guard auth.signedIn, let data = try? await DriveUploader(auth: auth).readPresets(),
              let list = try? JSONDecoder().decode([Preset].self, from: data) else { return }
        presets = list
        try? data.write(to: Self.presetsURL, options: .atomic)
    }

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
                enqueueUpload(id)
            } catch {
                update(id) { $0.status = "failed"; $0.error = error.localizedDescription }
            }
            progress[id] = nil
        }
        running = false
        updateIdleTimer()
    }

    // MARK: Drive へ上げる（1 本ずつ順に）

    /// 文字起こしが済んでいて、まだ上がっていないものを全部並べる。起動時・ログイン時・前に戻ったときに呼ぶ
    func uploadPending() {
        guard auth.signedIn else { return }
        for r in items.reversed() where r.meta.status == "done" && r.meta.drive?.uploaded != true { enqueueUpload(r.id) }
    }

    func enqueueUpload(_ id: UUID) {
        guard auth.signedIn else { return }
        if !uploadQueue.contains(id) { uploadQueue.append(id) }
        Task { await runUploads() }
    }

    private func runUploads() async {
        guard !uploading else { return }
        uploading = true
        // 画面を閉じても、iOS が許す間は続ける
        let bg = UIApplication.shared.beginBackgroundTask(withName: "drive-upload")
        defer { UIApplication.shared.endBackgroundTask(bg) }
        let uploader = DriveUploader(auth: auth)
        while !uploadQueue.isEmpty {
            let id = uploadQueue.removeFirst()
            guard let r = item(id), r.meta.status == "done", r.meta.drive?.uploaded != true else { continue }
            uploadProgress[id] = 0
            do {
                try await uploader.upload(r, folderID: r.meta.drive?.folderID, done: r.meta.drive?.done ?? [], ids: r.meta.drive?.ids ?? [:]) { folder, file, fileID in
                    self.update(id) {
                        var d = $0.drive ?? DriveState()
                        d.folderID = folder
                        if !d.done.contains(file) { d.done.append(file) }
                        d.ids = (d.ids ?? [:]).merging([file: fileID]) { $1 }
                        $0.drive = d
                    }
                } progress: { p in
                    self.uploadProgress[id] = p
                }
                update(id) {
                    var d = $0.drive ?? DriveState()
                    d.uploaded = true
                    d.error = nil
                    $0.drive = d
                }
            } catch {
                update(id) {
                    var d = $0.drive ?? DriveState()
                    d.error = error.localizedDescription
                    $0.drive = d
                }
            }
            uploadProgress[id] = nil
        }
        uploading = false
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

private func srtSeconds(_ s: String) -> Double? {
    let p = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":").compactMap { Double($0) }
    return p.count == 3 ? p[0] * 3600 + p[1] * 60 + p[2] : nil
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

extension JSONEncoder {
    static let presets: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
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
