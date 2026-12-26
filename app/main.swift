// 会議録画.app — 録画ボタンの窓。録画そのものは OBS、OBS の起動・停止は同梱の engine/rec-toggle がする。
// 止めたあとの文字起こし（engine/process.py）もこのアプリが起動する。常駐の仕組み（launchd）は使わない。
//
// 生の録画は ~/Library/Application Support/MeetingRecorder/raw に置かれ、処理が済むと保存先
// （設定で選ぶ。既定は ~/Movies/会議録画）へ「日付 時刻 会議名」のフォルダとして移る。
// アプリを閉じても録画は続く。開き直すと録画中・処理待ちの表示に戻り、残った録画の処理も続きから始める。
import AppKit
import AVKit
import Combine
import SwiftUI

let home = FileManager.default.homeDirectoryForCurrentUser
let appHome = home.appendingPathComponent("Library/Application Support/MeetingRecorder")
let rawDir = appHome.appendingPathComponent("raw")
let engineDir = Bundle.main.resourceURL!.appendingPathComponent("engine")
let obsBundleID = "com.obsproject.obs-studio"
let defaultTitle = "会議"
let labelPrefix = try! NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2} \d{4}"#)

enum Phase: Equatable {
    case idle, starting, recording(since: Date), stopping, processing
}

/// 処理待ち・失敗した生の録画
struct RawItem: Identifiable, Equatable {
    let video: URL
    var title: String
    var failed: String?
    var id: URL { video }
}

func uvPath() -> String? {
    ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", home.appendingPathComponent(".local/bin/uv").path]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// ファイル名に使えない文字を除く（engine/process.py の safe と同じ）
func sanitize(_ s: String) -> String {
    let bad = CharacterSet(charactersIn: "\\/:*?\"<>|\n\r\t")
    let cleaned = s.components(separatedBy: bad).joined(separator: " ")
        .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return cleaned.isEmpty ? defaultTitle : String(cleaned.prefix(80))
}

func readTitle(_ video: URL) -> String {
    let meta = video.deletingPathExtension().appendingPathExtension("json")
    guard let data = try? Data(contentsOf: meta),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let t = obj["title"] as? String, !t.isEmpty else { return "" }
    return t
}

/// 録画の横の .json（{"title": ..., "mode": ...}）に書き足す。process.py が読む
func writeMeta(_ video: URL, _ values: [String: Any]) {
    let meta = video.deletingPathExtension().appendingPathExtension("json")
    var obj = (try? Data(contentsOf: meta)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    obj.merge(values) { _, new in new }
    if let data = try? JSONSerialization.data(withJSONObject: obj) {
        try? data.write(to: meta)
    }
}

@MainActor
final class Recorder: ObservableObject {
    @Published var phase: Phase = .idle
    @Published var now = Date()
    @Published var recent: [URL] = []
    @Published var pending: [RawItem] = []
    @Published var error: String?
    /// 次に録る（録画中なら今の）会議の名前。空なら「会議」
    @Published var title = "" { didSet { if let v = liveVideo { writeMeta(v, ["title": title]) } } }
    /// 次に録る（録画中なら今の）会議のタグ。process.py が 情報.json に書く（docs/recording-folder.md）
    @Published var tags: [String] = [] { didSet { if let v = liveVideo { writeMeta(v, ["tags": tags]) } } }
    /// 保存先の タグ.json（iPhone 版と共有する、よく使うボタン）
    @Published var presets: [Preset] = []
    /// まとめるために選んだ録画（最近の録画のチェック）
    @Published var selecting = false
    @Published var selected: Set<URL> = []
    @Published var merging = false
    @Published var dropParts = false
    /// 頭と終わりを切る録画（開いているシート）・切っている最中・切る前に戻せるもの
    @Published var trimFolder: URL?
    @Published var trimmingNow = false
    @Published var lastTrim: (media: URL, backup: URL)?
    /// 何を録るか。アプリを開くたびに「画面」から始める
    @Published var mode: RecMode = .screen { didSet { if mode != oldValue { optionsChanged() } } }
    /// 録るディスプレイ・カメラ。つながっていなければメインのディスプレイ・最初のカメラを使う
    @Published var displayID = UserDefaults.standard.string(forKey: "display") ?? "" {
        didSet { UserDefaults.standard.set(displayID, forKey: "display"); if displayID != oldValue { optionsChanged() } }
    }
    @Published var cameraID = UserDefaults.standard.string(forKey: "camera") ?? "" {
        didSet { UserDefaults.standard.set(cameraID, forKey: "camera"); if cameraID != oldValue { optionsChanged() } }
    }
    @Published var displays: [Display] = []
    @Published var cameras: [Camera] = []
    @Published var outputDir: URL {
        didSet { UserDefaults.standard.set(outputDir.path, forKey: "outputDir") }
    }
    // 録る前に確かめる
    @Published var checking = false
    @Published var perms = ObsPermissions()
    @Published var output: AudioDevice?
    @Published var input: AudioDevice?
    @Published var outputVisible = true
    @Published var free: Double?
    let obs = OBSLink()
    private var checkSince = Date()
    private var busy = false  // rec-toggle が走っている間
    private var startedAt: Date?
    private var liveVideo: URL?
    /// 録り終えた録画。止めた直後は最終更新が新しいので、次の録画と取り違えないよう除く
    private var finished: Set<URL> = []
    private var processor: Process?
    private var lastProcessStart = Date.distantPast
    private var timer: Timer?
    private var bag: AnyCancellable?
    private var needsReload = false
    /// 取り込み中のファイル名（窓に出す）と、順に取り込むための待ち行列（importer.swift）
    @Published var importing: [String] = []
    var importQueue: Task<Void, Never>?  // 確かめている途中で録るものが変わった

    init() {
        let saved = UserDefaults.standard.string(forKey: "outputDir")
        outputDir = saved.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent("Movies/会議録画")
        try? FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        bag = obs.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: obsBundleID) == nil {
            error = "OBS が入っていません。brew install --cask obs で入れてください"
        } else if uvPath() == nil {
            error = "uv が入っていません。brew install uv で入れてください"
        }
        refreshDevices()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var obsRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == obsBundleID }
    }

    var isRecording: Bool { if case .recording = phase { return true }; return false }
    /// 録るものを選べるか（録画の前後だけ）
    var canChoose: Bool { phase == .idle || phase == .processing }
    var display: Display? { displays.first { $0.uuid == displayID } ?? displays.first { $0.isMain } ?? displays.first }
    var camera: Camera? { cameras.first { $0.id == cameraID } ?? cameras.first }

    private func refreshDevices() {
        let d = Display.all(), c = Camera.all()
        if d != displays { displays = d }
        if c != cameras { cameras = c }
    }

    private func optionsChanged() {
        if checking { needsReload = true }
    }
    var isProcessing: Bool { processor?.isRunning == true }

    /// 書き込まれている最中の生の録画（最終更新が 5 秒以内）
    func liveFile() -> (URL, Date)? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: rawDir, includingPropertiesForKeys: keys) else { return nil }
        for f in files where f.pathExtension == "mp4" && !finished.contains(f) && !isImported(f) {
            guard let v = try? f.resourceValues(forKeys: Set(keys)),
                  let m = v.contentModificationDate, Date().timeIntervalSince(m) < 5 else { continue }
            return (f, v.creationDate ?? m)
        }
        return nil
    }

    private func scanRaw(excluding live: URL?) -> [RawItem] {
        let files = (try? FileManager.default.contentsOfDirectory(at: rawDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { mediaExtensions.contains($0.pathExtension.lowercased()) && $0 != live }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { v in
                let failed = try? String(contentsOf: v.appendingPathExtension("failed"), encoding: .utf8)
                return RawItem(video: v, title: readTitle(v), failed: failed)
            }
    }

    func refresh() {
        now = Date()
        recent = ((try? FileManager.default.contentsOfDirectory(
            at: outputDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .prefix(8).map { $0 }
        if Int(now.timeIntervalSince1970) % 5 == 0 { loadPresets() }

        let running = obsRunning
        if running { obs.connect() } else if obs.connected { obs.disconnect() }
        if checking { refreshChecks() }

        let live = running ? liveFile() : nil
        if let (video, _) = live, liveVideo != video {
            // 録画が始まった。会議名を録画の横に書いておく（process.py が読む）
            liveVideo = video
            writeMeta(video, ["title": title, "mode": mode.rawValue, "tags": tags])
        } else if live == nil, let done = liveVideo {
            finished.insert(done)
            liveVideo = nil
            title = ""  // 次の会議に備えて空にする
            tags = []
        }
        let items = scanRaw(excluding: live?.0)
        if items != pending { pending = items }
        if !isRecording && Int(now.timeIntervalSince1970) % 3 == 0 { refreshDevices() }

        if busy { return }
        if needsReload && checking && running && canChoose {
            // 確かめている OBS を、新しい録るもので起動し直す
            needsReload = false
            perms = ObsPermissions()
            checkSince = Date()
            obs.resetHeard()
            obs.screenshot = nil
            run("reload", showing: phase)
            return
        }
        if let (_, since) = live {
            startedAt = nil
            phase = .recording(since: since)
        } else if running && startedAt != nil {
            // 起動直後はまだファイルが無い。30 秒たっても無ければ失敗とみなす
            if let s = startedAt, now.timeIntervalSince(s) > 30 {
                error = "OBS は起動しましたが録画が始まりません。メニューバーの OBS を開いて確かめてください"
                startedAt = nil
            }
            phase = .starting
        } else {
            startedAt = nil
            let waiting = pending.filter { $0.failed == nil }
            phase = isProcessing || !waiting.isEmpty ? .processing : .idle
            // 書き終わって少し経った録画があれば処理を始める。何もせず終わる場合に備えて 30 秒はあける
            let settled = waiting.contains {
                let m = (try? $0.video.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return now.timeIntervalSince(m ?? now) > 6
            }
            if settled && !isProcessing && now.timeIntervalSince(lastProcessStart) > 30 { startProcessing() }
        }
    }

    private func refreshChecks() {
        if obs.connected && Int(now.timeIntervalSince1970) % 2 == 0 { obs.refreshScreenshot() }
        if perms.screen == nil || perms.mic == nil || perms.camera == nil { perms = ObsPermissions.read(since: checkSince) }
        output = AudioDevice.defaultDevice(input: false)
        input = AudioDevice.defaultDevice(input: true)
        outputVisible = FileManager.default.fileExists(atPath: outputDir.path)
        free = freeGB()
    }

    func toggle() {
        error = nil
        switch phase {
        case .recording, .starting:
            run("stop", showing: .stopping)
        default:
            if needsReload {
                error = "OBS を起動し直しています。数秒待ってからもう一度押してください"
            } else if obsRunning && obs.connected {
                // 確かめるために起動した OBS で、そのまま録画を始める
                checking = false
                startedAt = Date()
                phase = .starting
                obs.request("StartRecord") { res in
                    if res == nil { self.error = "録画を始められませんでした" }
                }
            } else if obsRunning {
                error = "OBS の準備中です。数秒待ってからもう一度押してください"
            } else {
                startedAt = Date()
                run("start", showing: .starting)
            }
        }
    }

    func startCheck() {
        error = nil
        checking = true
        checkSince = Date()
        perms = ObsPermissions()
        obs.resetHeard()
        refreshChecks()
        if !obsRunning { run("preview", showing: phase) }
    }

    func endCheck() {
        checking = false
        if !isRecording && phase != .starting { run("close", showing: phase) }
    }

    func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home.path)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["MR_HOME"] = appHome.path
        env["MR_MODE"] = mode.rawValue  // 録るもの（engine/setup_obs.py）
        env["MR_DISPLAY"] = display?.uuid ?? ""
        env["MR_CAMERA"] = camera?.id ?? ""
        return env
    }

    func run(_ arg: String, showing: Phase) {
        busy = true
        phase = showing
        let p = Process()
        p.executableURL = engineDir.appendingPathComponent("rec-toggle")
        p.arguments = [arg]
        p.environment = environment()
        p.terminationHandler = { proc in
            Task { @MainActor in
                self.busy = false
                if proc.terminationStatus != 0 {
                    switch arg {
                    case "stop": self.error = "録画が止まりません。メニューバーの OBS で「録画終了」を押してください"
                    case "start": self.error = "録画を始められませんでした"
                    default: break
                    }
                }
                self.refresh()
            }
        }
        do { try p.run() } catch {
            busy = false
            self.error = "rec-toggle を起動できません: \(error.localizedDescription)"
        }
    }

    /// 生の録画の文字起こしと保存先への移動（engine/process.py）を始める。動いていれば何もしない
    func startProcessing() {
        guard processor == nil, let uv = uvPath() else { return }
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let logURL = appHome.appendingPathComponent("process.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let logFile = try? FileHandle(forWritingTo: logURL)
        logFile?.seekToEndOfFile()
        var env = environment()
        env["UV_PROJECT_ENVIRONMENT"] = appHome.appendingPathComponent("venv").path  // アプリの中を書き換えない
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--frozen", "--quiet", "--project", engineDir.path,
                       "python", engineDir.appendingPathComponent("process.py").path, "--out", outputDir.path]
        p.environment = env
        p.standardOutput = logFile
        p.standardError = logFile
        p.terminationHandler = { _ in
            Task { @MainActor in
                self.processor = nil
                try? logFile?.close()
                self.refresh()
            }
        }
        do {
            try p.run()
            processor = p
            lastProcessStart = Date()
        } catch {
            self.error = "文字起こしを起動できません: \(error.localizedDescription)"
        }
    }

    func retry(_ item: RawItem) {
        try? FileManager.default.removeItem(at: item.video.appendingPathExtension("failed"))
        refresh()
    }

    func setPendingTitle(_ item: RawItem, _ newTitle: String) {
        writeMeta(item.video, ["title": newTitle])
        refresh()
    }

    /// 処理済みの録画の会議名を変える。フォルダ名と、中の動画・文字起こしのファイル名、文字起こしの 1 行目を書き換える。
    /// 先頭の「日付 時刻」は残す
    func rename(_ folder: URL, to newTitle: String) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        // 中のファイルの名前の元（フォルダ名は重複よけに「 (2)」が付くことがあるので、動画のファイル名から取る）
        let oldLabel = files.first { mediaExtensions.contains($0.pathExtension.lowercased()) }?.deletingPathExtension().lastPathComponent
            ?? folder.lastPathComponent
        let ns = oldLabel as NSString
        let prefix = labelPrefix.firstMatch(in: oldLabel, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
        let newLabel = [prefix, sanitize(newTitle)].compactMap { $0 }.joined(separator: " ")
        guard newLabel != oldLabel else { return }
        do {
            for f in files where f.lastPathComponent.hasPrefix(oldLabel) {
                let name = newLabel + f.lastPathComponent.dropFirst(oldLabel.count)
                if f.pathExtension == "txt", var text = try? String(contentsOf: f, encoding: .utf8),
                   text.hasPrefix(oldLabel) {
                    text = newLabel + text.dropFirst(oldLabel.count)
                    try text.write(to: f, atomically: true, encoding: .utf8)
                }
                try fm.moveItem(at: f, to: folder.appendingPathComponent(name))
            }
            var dest = folder.deletingLastPathComponent().appendingPathComponent(newLabel)
            var n = 2
            while fm.fileExists(atPath: dest.path) {
                dest = folder.deletingLastPathComponent().appendingPathComponent("\(newLabel) (\(n))")
                n += 1
            }
            try fm.moveItem(at: folder, to: dest)
            var info = readInfo(dest)
            if !info.isEmpty {
                info["名前"] = sanitize(newTitle)
                info["パート"] = parts(dest)
                writeInfo(dest, info)
            }
        } catch {
            self.error = "名前を変えられませんでした: \(error.localizedDescription)"
        }
        refresh()
    }

    // MARK: タグ（docs/recording-folder.md）

    var presetsURL: URL { outputDir.appendingPathComponent("タグ.json") }

    func loadPresets() {
        let list = (try? Data(contentsOf: presetsURL)).flatMap { try? JSONDecoder().decode([Preset].self, from: $0) } ?? []
        if list != presets { presets = list }
    }

    func savePresets(_ list: [Preset]) {
        presets = list
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        if let data = try? e.encode(list) { try? data.write(to: presetsURL, options: .atomic) }
    }

    func tags(of folder: URL) -> [String] {
        readInfo(folder)["タグ"] as? [String] ?? []
    }

    func setTags(_ folder: URL, _ tags: [String]) {
        var info = readInfo(folder)
        if info.isEmpty {
            // 決まりより前の録画。分かることだけ書く
            info["名前"] = titlePart(folder.lastPathComponent)
            info["録った端末"] = "Mac"
        }
        info["タグ"] = tags
        info["パート"] = parts(folder)
        writeInfo(folder, info)
        objectWillChange.send()
    }

    func readInfo(_ folder: URL) -> [String: Any] {
        (try? Data(contentsOf: folder.appendingPathComponent("情報.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    func writeInfo(_ folder: URL, _ info: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return }
        try? data.write(to: folder.appendingPathComponent("情報.json"), options: .atomic)
    }

    func parts(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { mediaExtensions.contains($0.pathExtension.lowercased()) }.map(\.lastPathComponent).sorted()
    }

    /// 録画のフォルダをゴミ箱へ入れる。保存先が Google ドライブなら、Drive の上でもゴミ箱に入る（30 日は戻せる）
    func trashFolder(_ folder: URL) {
        do { try FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        catch { self.error = "ゴミ箱に入れられませんでした: \(error.localizedDescription)" }
        if lastTrim?.media.deletingLastPathComponent() == folder { lastTrim = nil }
        refresh()
    }

    /// 動画か音声の 1 本を start〜end 秒だけ残す（engine/trim.py）
    func trim(_ media: URL, from start: Double, to end: Double) {
        guard !trimmingNow else { return }
        trimmingNow = true
        let backup = FileManager.default.temporaryDirectory.appendingPathComponent("rokuga-trim-\(UUID().uuidString)")
        runEngine("trim.py", [media.path, String(start), String(end), backup.path]) { ok, _, msg in
            self.trimmingNow = false
            if ok {
                if let old = self.lastTrim { try? FileManager.default.removeItem(at: old.backup) }
                self.lastTrim = (media, backup)
                self.trimFolder = nil
            } else {
                self.error = msg.isEmpty ? "切れませんでした" : msg
            }
            self.refresh()
        }
    }

    /// 切る前に戻す（いちばん最後に切ったものだけ）
    func undoTrim() {
        guard let t = lastTrim else { return }
        let folder = t.media.deletingLastPathComponent()
        for f in (try? FileManager.default.contentsOfDirectory(at: t.backup, includingPropertiesForKeys: nil)) ?? [] {
            _ = try? FileManager.default.replaceItemAt(folder.appendingPathComponent(f.lastPathComponent), withItemAt: f)
        }
        try? FileManager.default.removeItem(at: t.backup)
        lastTrim = nil
        refresh()
    }

    func mediaFiles(_ folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { mediaExtensions.contains($0.pathExtension.lowercased()) && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func runEngine(_ script: String, _ args: [String], done: @escaping @MainActor (Bool, Data, String) -> Void) {
        guard let uv = uvPath() else { done(false, Data(), "uv が見つかりません"); return }
        var env = environment()
        env["UV_PROJECT_ENVIRONMENT"] = appHome.appendingPathComponent("venv").path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--frozen", "--quiet", "--project", engineDir.path,
                       "python", engineDir.appendingPathComponent(script).path] + args
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.terminationHandler = { proc in
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in done(proc.terminationStatus == 0, data, msg) }
        }
        do { try p.run() } catch { done(false, Data(), "起動できません: \(error.localizedDescription)") }
    }

    /// 選んだ録画を 1 つのフォルダにまとめる（engine/merge.py、docs/recording-folder.md）
    func mergeSelected() {
        guard selected.count >= 2, !merging, let uv = uvPath() else { return }
        merging = true
        var env = environment()
        env["UV_PROJECT_ENVIRONMENT"] = appHome.appendingPathComponent("venv").path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = ["run", "--frozen", "--quiet", "--project", engineDir.path,
                       "python", engineDir.appendingPathComponent("merge.py").path]
            + selected.map(\.path) + (dropParts ? [] : ["--keep-parts"])
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.terminationHandler = { proc in
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            Task { @MainActor in
                self.merging = false
                if proc.terminationStatus == 0,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    for path in obj["trash"] as? [String] ?? [] {
                        try? FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                    }
                    self.selected = []
                    self.selecting = false
                } else {
                    self.error = msg.isEmpty ? "まとめられませんでした" : msg.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.refresh()
            }
        }
        do { try p.run() } catch {
            merging = false
            self.error = "まとめる処理を起動できません: \(error.localizedDescription)"
        }
    }

    func chooseOutputDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = outputDir
        panel.prompt = "ここに保存"
        if panel.runModal() == .OK, let url = panel.url {
            outputDir = url
            refresh()
        }
    }
}

func clock(_ t: TimeInterval) -> String {
    let s = max(0, Int(t))
    return String(format: "%02d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
}

struct RecordButton: View {
    @ObservedObject var rec: Recorder
    var waiting: Bool { rec.phase == .starting || rec.phase == .stopping }

    var body: some View {
        Button(action: rec.toggle) {
            ZStack {
                Circle().fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                Circle().strokeBorder(Color.red.opacity(0.85), lineWidth: 6)
                if rec.isRecording {
                    RoundedRectangle(cornerRadius: 10).fill(Color.red).frame(width: 62, height: 62)
                } else {
                    Circle().fill(Color.red).frame(width: 92, height: 92)
                }
                if waiting { ProgressView().controlSize(.large).tint(.white) }
            }
            .frame(width: rec.checking ? 120 : 172, height: rec.checking ? 120 : 172)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(waiting)
        .keyboardShortcut("r", modifiers: [.command])  // ⌘R
        .accessibilityLabel(rec.isRecording ? "録画を止める" : "録画を始める")
    }
}

// MARK: - 録るものを選ぶ

struct ModePicker: View {
    @ObservedObject var rec: Recorder

    var body: some View {
        VStack(spacing: 6) {
            Picker("録るもの", selection: $rec.mode) {
                ForEach(RecMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 280)

            // 2 つ以上あるときだけ、どれを録るか選ばせる
            if rec.mode == .screen && rec.displays.count > 1 {
                Picker("録る画面", selection: Binding(get: { rec.display?.uuid ?? "" }, set: { rec.displayID = $0 })) {
                    ForEach(rec.displays, id: \.uuid) { d in
                        Text(d.isMain ? "\(d.name)（メイン）" : d.name).tag(d.uuid)
                    }
                }
                .frame(width: 280)
            }
            if rec.mode == .camera {
                if rec.cameras.count > 1 {
                    Picker("カメラ", selection: Binding(get: { rec.camera?.id ?? "" }, set: { rec.cameraID = $0 })) {
                        ForEach(rec.cameras, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    .frame(width: 280)
                } else if rec.cameras.isEmpty {
                    Text("カメラが見つかりません").font(.caption).foregroundStyle(.red)
                }
                Text("対面の会議では、その場の声はマイクから入るので［自分］として書かれます")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(width: 280).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(!rec.canChoose)
    }
}

// MARK: - 確かめる画面の部品

/// ok: true=大丈夫 / false=要対応 / nil=まだ分からない
struct CheckRow: View {
    let ok: Bool?
    let title: String
    var detail: String? = nil
    var warnOnly = false
    var fixLabel: String? = nil
    var fix: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                switch ok {
                case .some(true): Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .some(false): Image(systemName: warnOnly ? "exclamationmark.triangle.fill" : "xmark.circle.fill")
                    .foregroundStyle(warnOnly ? .orange : .red)
                case .none: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
                }
            }
            .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
            if ok == false, let fixLabel, let fix { Button(fixLabel, action: fix).controlSize(.small) }
        }
    }
}

struct MeterRow: View {
    let title: String
    let db: Double?
    let heard: Bool
    let hint: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CheckRow(ok: heard ? true : nil, title: title, detail: heard ? "音が入っています" : hint)
            GeometryReader { g in
                let frac = max(0, min(1, ((db ?? -100) + 60) / 60))
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.18))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(frac > 0.9 ? Color.orange : Color.green)
                        .frame(width: g.size.width * frac)
                        .animation(.linear(duration: 0.08), value: frac)
                }
            }
            .frame(height: 8)
            .padding(.leading, 24)
        }
    }
}

struct CheckPanel: View {
    @ObservedObject var rec: Recorder

    var body: some View {
        let obs = rec.obs
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("録る前に確かめる").font(.headline)
                Spacer()
                Button("閉じる") { rec.endCheck() }.controlSize(.small)
            }

            if rec.mode == .audio {
                CheckRow(ok: true, title: "音声だけを録ります", detail: "映像は残しません。保存先には音声（.m4a）と文字起こしが入ります")
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.85))
                    if let img = obs.screenshot {
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        VStack(spacing: 6) {
                            ProgressView().controlSize(.small).tint(.white)
                            Text(obs.connected ? "映像を待っています" : "OBS を起動しています…")
                                .font(.caption).foregroundStyle(.white.opacity(0.8))
                        }
                    }
                }
                .frame(width: 324, height: 182)  // 窓の幅 400 − 余白。16:9
                .clipShape(RoundedRectangle(cornerRadius: 6))
                Text(rec.mode == .camera
                     ? "これが録られる映像です（\(rec.camera?.name ?? "カメラ")。2 秒ごとに更新）"
                     : "これが録られる映像です（\(rec.display?.name ?? "ディスプレイ") 全体。2 秒ごとに更新）")
                    .font(.caption).foregroundStyle(.secondary)
            }

            CheckRow(ok: rec.perms.screen, title: "画面収録の許可（OBS）",
                     detail: rec.perms.screen == false
                        ? (rec.mode == .screen ? "無いと映像が真っ黒になり、相手の声も入りません" : "無いと相手の声（Mac から出る音）が入りません")
                        : nil,
                     fixLabel: "設定を開く", fix: { openPrivacy("Privacy_ScreenCapture") })
            if rec.mode == .camera {
                // 初めてのときは OBS がカメラを開いた時点で許可の窓が出る。ログの結果は次の起動まで変わらない
                CheckRow(ok: rec.perms.camera == true ? true : (obs.screenshot == nil ? nil : false), title: "カメラの許可（OBS）",
                         detail: rec.perms.camera == true ? nil : "許可を求める窓が出たら「許可」を押してください。映像が黒いままなら設定で OBS を許可します",
                         warnOnly: true, fixLabel: "設定を開く", fix: { openPrivacy("Privacy_Camera") })
            }
            CheckRow(ok: rec.perms.mic, title: "マイクの許可（OBS）",
                     fixLabel: "設定を開く", fix: { openPrivacy("Privacy_Microphone") })

            MeterRow(title: "相手の声（Mac から出る音）", db: obs.levels[remoteSource],
                     heard: obs.heard.contains(remoteSource), hint: "動画や音楽を流して、バーが動けば入っています")
            MeterRow(title: "自分の声（\(rec.input?.name ?? "マイク")）", db: obs.levels[micSource],
                     heard: obs.heard.contains(micSource), hint: "何か話して、バーが動けば入っています")

            if let out = rec.output {
                CheckRow(ok: !out.isBuiltInSpeaker, title: "音の出口: \(out.name)",
                         detail: out.isBuiltInSpeaker ? "スピーカーでも録れます（文字起こしの前に回り込みを消します）。イヤホンのほうが確実です" : nil,
                         warnOnly: true)
            }
            CheckRow(ok: rec.outputVisible, title: "保存先: \(rec.outputDir.lastPathComponent)",
                     detail: rec.outputVisible ? nil : "見えません（Google ドライブなら、そのアプリが起動しているか）。録画はアプリの中に残ります",
                     warnOnly: true)
            if let free = rec.free {
                CheckRow(ok: free >= 5, title: String(format: "Mac の空き容量 %.0f GB", free),
                         detail: free >= 5 ? nil : "1 時間でおよそ 1 GB 使います", warnOnly: true)
            }
            Text("このまま上の赤いボタンを押すと録画が始まります")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

/// 録画中に出す小さな音量計（確かめる画面を閉じていても、音が入っているか見える）
struct LiveMeters: View {
    @ObservedObject var rec: Recorder

    var body: some View {
        VStack(spacing: 6) {
            MeterRow(title: "相手の声", db: rec.obs.levels[remoteSource], heard: rec.obs.heard.contains(remoteSource), hint: "")
            MeterRow(title: "自分の声", db: rec.obs.levels[micSource], heard: rec.obs.heard.contains(micSource), hint: "")
        }
    }
}

// MARK: - 名前の変更

/// 名前を表示し、鉛筆を押すとその場で書き換えられる行
struct EditableName: View {
    let shown: String
    let initial: String
    var icon = "folder"
    var open: (() -> Void)? = nil
    let commit: (String) -> Void
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary)
            if editing {
                TextField("会議名", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { editing = false; commit(text) }
                    .onExitCommand { editing = false }
                Button("決定") { editing = false; commit(text) }.controlSize(.small)
            } else {
                Button { open?() } label: {
                    Text(shown).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(open == nil)
                Button {
                    text = initial
                    editing = true
                    focused = true
                } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless)
                .help("会議名を変える")
            }
        }
        .font(.callout)
    }
}

func titlePart(_ folderName: String) -> String {
    let ns = folderName as NSString
    guard let m = labelPrefix.firstMatch(in: folderName, range: NSRange(location: 0, length: ns.length)) else {
        return folderName
    }
    return ns.substring(from: m.range.length).trimmingCharacters(in: .whitespaces)
}

struct ContentView: View {
    @StateObject var rec = Recorder()
    @State private var dropTarget = false
    @State private var trashing: URL?

    var status: (String, String) {
        switch rec.phase {
        case .idle:
            switch rec.mode {
            case .screen: return ("待機中", "ボタンで画面・相手の声・マイクを録り始めます")
            case .camera: return ("待機中", "ボタンでカメラ・相手の声・マイクを録り始めます")
            case .audio: return ("待機中", "ボタンで相手の声とマイクだけを録り始めます")
            }
        case .starting: return ("起動しています…", "OBS をメニューバーに起動して録画を始めます")
        case .recording(let since): return (clock(rec.now.timeIntervalSince(since)), "録画中。止めるときはもう一度押します")
        case .stopping: return ("止めています…", "録画ファイルを閉じて OBS を終了します")
        case .processing: return ("文字起こし中", "終わると通知が出て、保存先に入ります")
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Text(status.0)
                    .font(.system(size: rec.checking ? 26 : 34, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(rec.isRecording ? Color.red : Color.primary)
                Text(status.1).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(.top, 8)

            if !rec.presets.isEmpty && rec.phase == .idle {
                PresetRow(rec: rec)
            }

            TextField(rec.isRecording ? "この会議の名前" : "次の会議の名前（空なら「会議」）", text: $rec.title)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.center)
                .frame(width: 280)
            TagField(tags: $rec.tags)
                .frame(width: 280)
            if rec.phase == .idle && (!rec.title.isEmpty || !rec.tags.isEmpty) {
                Button("この名前とタグを「よく使う」に足す") {
                    let name = rec.title.isEmpty ? defaultTitle : rec.title
                    rec.savePresets(rec.presets.filter { $0.button != name } + [Preset(button: name, title: name, tags: rec.tags)])
                }
                .buttonStyle(.link).font(.caption)
            }

            ModePicker(rec: rec)

            RecordButton(rec: rec)

            if let e = rec.error {
                Text(e).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if rec.checking {
                CheckPanel(rec: rec)
            } else {
                if rec.isRecording && rec.obs.connected {
                    LiveMeters(rec: rec)
                } else if rec.phase == .idle || rec.phase == .processing {
                    Button { rec.startCheck() } label: {
                        Label("録る前に確かめる", systemImage: "checklist")
                    }
                    .help("録画せずに OBS を起動して、映像・音・許可を確かめます（任意）")
                }

                Text("相手の会議を録るときは、主催者に一言断ってください。")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                if !rec.pending.isEmpty || !rec.importing.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("処理待ち").font(.headline)
                        ForEach(Array(rec.importing.enumerated()), id: \.offset) { _, name in
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("取り込み中: \(name)").font(.callout).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        ForEach(rec.pending) { item in
                            let name = item.title.isEmpty ? defaultTitle : item.title
                            EditableName(shown: "\(item.video.deletingPathExtension().lastPathComponent)  \(name)",
                                         initial: item.title, icon: item.failed == nil ? "hourglass" : "exclamationmark.triangle") {
                                rec.setPendingTitle(item, $0)
                            }
                            if let f = item.failed {
                                HStack {
                                    Text("処理できませんでした: \(f)").font(.caption).foregroundStyle(.red).lineLimit(2)
                                    Spacer()
                                    Button("再試行") { rec.retry(item) }.controlSize(.small)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("最近の録画").font(.headline)
                        Spacer()
                        Button(rec.selecting ? "やめる" : "まとめる…") { rec.selecting.toggle(); rec.selected = [] }
                            .buttonStyle(.link)
                            .help("分けて録った会議を 1 つのフォルダにまとめ、動画と文字起こしをつなぎます")
                        Button("動画を取り込む…") { rec.chooseImport() }
                            .buttonStyle(.link)
                            .help("スマホで撮った動画などを文字起こしして保存先に入れます。窓にドラッグしても取り込めます")
                        Button("フォルダを開く") { NSWorkspace.shared.open(rec.outputDir) }
                            .buttonStyle(.link)
                    }
                    if rec.recent.isEmpty {
                        Text("まだありません").foregroundStyle(.secondary).font(.callout)
                    }
                    if rec.selecting {
                        Text("まとめる録画を 2 つ以上選んでください（同じ会議のパート）").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(rec.recent, id: \.self) { url in
                        if rec.selecting {
                            Toggle(url.lastPathComponent, isOn: Binding(
                                get: { rec.selected.contains(url) },
                                set: { if $0 { rec.selected.insert(url) } else { rec.selected.remove(url) } }))
                            .toggleStyle(.checkbox).font(.callout).lineLimit(1)
                        } else {
                        EditableName(shown: url.lastPathComponent, initial: titlePart(url.lastPathComponent),
                                     open: { NSWorkspace.shared.open(url) }) { rec.rename(url, to: $0) }
                        HStack(spacing: 8) {
                            TagField(tags: Binding(get: { rec.tags(of: url) }, set: { rec.setTags(url, $0) }), compact: true)
                            Button { rec.trimFolder = url } label: { Image(systemName: "scissors") }
                                .buttonStyle(.borderless).help("頭と終わりを切る")
                            Button { trashing = url } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help("ゴミ箱に入れる")
                        }
                        .padding(.leading, 22)
                        if let t = rec.lastTrim, t.media.deletingLastPathComponent() == url {
                            Button("切る前に戻す") { rec.undoTrim() }.buttonStyle(.link).font(.caption).padding(.leading, 22)
                        }
                        }
                    }
                    if rec.selecting {
                        Toggle("つないだら、元のパートの動画をゴミ箱に入れる", isOn: $rec.dropParts)
                            .toggleStyle(.checkbox).font(.caption)
                        HStack {
                            if rec.merging { ProgressView().controlSize(.small); Text("まとめています…").font(.caption) }
                            Spacer()
                            Button("選んだ \(rec.selected.count) 本をまとめる") { rec.mergeSelected() }
                                .disabled(rec.selected.count < 2 || rec.merging)
                        }
                    }
                    HStack(spacing: 6) {
                        Text("保存先: \(rec.outputDir.path.replacingOccurrences(of: home.path, with: "~"))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        Spacer()
                        Button("変更") { rec.chooseOutputDir() }.controlSize(.small)
                    }
                    .padding(.top, 4)
                }
            }
        }
        .padding(24)
        .frame(width: 400)
        .contentShape(Rectangle())  // 何も描いていない余白にも落とせるように
        .onDrop(of: [.fileURL, .movie, .audio], isTargeted: $dropTarget) { rec.handleDrop($0) }
        .confirmationDialog("「\(trashing?.lastPathComponent ?? "")」をゴミ箱に入れますか？",
                            isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } })) {
            Button("ゴミ箱に入れる", role: .destructive) { if let t = trashing { rec.trashFolder(t) }; trashing = nil }
        } message: {
            Text("フォルダごとゴミ箱に入ります。保存先が Google ドライブなら Drive でもゴミ箱に入り、30 日は戻せます。")
        }
        .sheet(isPresented: Binding(get: { rec.trimFolder != nil }, set: { if !$0 { rec.trimFolder = nil } })) {
            if let f = rec.trimFolder { TrimSheet(rec: rec, folder: f) }
        }
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.08)))
                    .overlay(Text("離すと取り込みます").font(.title3.weight(.semibold)))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 確かめるためだけに起動した OBS は、アプリを閉じたら一緒に閉じる（録画中なら rec-toggle close が断る）。
    /// 文字起こしの処理は止めない（終わるまで動き、残りは次にアプリを開いたときに続ける）
    func applicationWillTerminate(_ notification: Notification) {
        let p = Process()
        p.executableURL = engineDir.appendingPathComponent("rec-toggle")
        p.arguments = ["close"]
        try? p.run()
    }
}

@main
struct MeetingRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Window("会議録画", id: "main") { ContentView() }
            .windowResizability(.contentSize)
    }
}

/// 「録画を始める」の上に並べるボタン。保存先の タグ.json と同じ形（iPhone 版と共有）
struct Preset: Codable, Hashable {
    var button: String
    var title: String
    var tags: [String]
    enum CodingKeys: String, CodingKey { case button = "ボタン", title = "名前", tags = "タグ" }
}

struct PresetRow: View {
    @ObservedObject var rec: Recorder
    var body: some View {
        VStack(spacing: 4) {
            Text("よく使う（押すとすぐ録り始める）").font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(rec.presets, id: \.button) { p in
                        Button {
                            rec.title = p.title
                            rec.tags = p.tags
                            rec.toggle()
                        } label: { Label(p.button, systemImage: "record.circle") }
                        .contextMenu {
                            Button("消す", role: .destructive) { rec.savePresets(rec.presets.filter { $0.button != p.button }) }
                        }
                    }
                }
            }
        }
    }
}

/// タグを「, 」区切りで打つ欄。押すと編集、Enter で決まる
struct TagField: View {
    @Binding var tags: [String]
    var compact = false
    @State private var text = ""
    @State private var editing = false

    var body: some View {
        HStack(spacing: 4) {
            if editing {
                TextField("タグ（, で区切る）", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commit)
                    .onExitCommand { editing = false }
                Button("決定", action: commit).controlSize(.small)
            } else {
                Button {
                    text = tags.joined(separator: ", ")
                    editing = true
                } label: {
                    Text(tags.isEmpty ? (compact ? "＋タグ" : "タグを付ける") : tags.map { "#\($0)" }.joined(separator: " "))
                        .font(compact ? .caption : .callout)
                        .foregroundStyle(tags.isEmpty ? Color.secondary : Color.accentColor)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: compact ? .leading : .center)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func commit() {
        editing = false
        var seen = Set<String>()
        tags = text.split(whereSeparator: { $0 == "," || $0 == "、" }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// 再生しながら「ここから」「ここまで」を決めて切る（Mac 版）
struct TrimSheet: View {
    @ObservedObject var rec: Recorder
    let folder: URL
    @State private var media: URL?
    @State private var player = AVPlayer()
    @State private var length: Double = 0
    @State private var start: Double = 0
    @State private var end: Double = 0

    var body: some View {
        let files = rec.mediaFiles(folder)
        VStack(alignment: .leading, spacing: 12) {
            Text("頭と終わりを切る").font(.headline)
            Text(folder.lastPathComponent).font(.caption).foregroundStyle(.secondary)
            if files.count > 1 {
                Picker("切るもの", selection: $media) {
                    ForEach(files, id: \.self) { Text($0.lastPathComponent).tag(Optional($0)) }
                }
                Text("パートが何本かあるフォルダです。文字起こしはつないだ時間なので、つないだ動画を切ったときだけ詰めます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VideoPlayer(player: player).frame(height: 260)
            row("ここから", start) { start = min(now, end - 1) }
            row("ここまで", end) { end = max(now, start + 1) }
            Text("残すのは \(hms(start)) から \(hms(end)) まで（\(hms(max(0, end - start)))）。変換せずに切るので、切れ目が 1〜2 秒ずれることがあります。元は「切る前に戻す」まで取っておきます。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if rec.trimmingNow { ProgressView().controlSize(.small); Text("切っています…").font(.caption) }
                Spacer()
                Button("やめる") { rec.trimFolder = nil }.keyboardShortcut(.cancelAction)
                Button("切る") { player.pause(); if let m = media { rec.trim(m, from: start, to: end) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(media == nil || rec.trimmingNow || end - start < 1 || (start < 0.5 && end > length - 0.5))
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { media = files.first }
        .onChange(of: media) { load() }
        .onDisappear { player.pause() }
    }

    private var now: Double { player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0 }

    private func load() {
        guard let m = media else { return }
        player.replaceCurrentItem(with: AVPlayerItem(url: m))
        Task {
            length = (try? await AVURLAsset(url: m).load(.duration).seconds) ?? 0
            start = 0
            end = length
        }
    }

    private func row(_ name: String, _ value: Double, set: @escaping () -> Void) -> some View {
        HStack {
            Text(name).frame(width: 60, alignment: .leading)
            Text(hms(value)).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button("いまの位置にする", action: set)
            Button { player.seek(to: CMTime(seconds: value, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) } label: {
                Image(systemName: "play.circle")
            }.buttonStyle(.borderless).help("この位置へ移る")
        }
    }
}

func hms(_ sec: Double) -> String {
    let s = Int(sec.isFinite ? sec.rounded() : 0)
    return String(format: "%02d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
}
