// OBS との接続（obs-websocket v5）と、録る前に確かめる項目。
// OBS が動いている間だけつなぎ、映像のスクリーンショットと、音源ごとの音量を受け取る。
import AppKit
import AVFoundation
import CoreAudio
import CryptoKit
import Foundation

let obsSupport = home.appendingPathComponent("Library/Application Support/obs-studio")
let sceneName = "会議"  // 録る映像そのもの（どのモードでもこのシーンを映す）
let remoteSource = "相手の声（Mac の音）"  // setup_obs.py の名前と合わせる
let micSource = "自分の声（マイク）"
let heardDB = -42.0  // これより大きい音が一度でも来たら「入っている」とみなす

@MainActor
final class OBSLink: ObservableObject {
    @Published var connected = false
    @Published var screenshot: NSImage?  // 録るものを変えたらアプリが消す
    @Published var levels: [String: Double] = [:]  // 音源名 → いまのピーク (dB)
    @Published var heard: Set<String> = []
    private var task: URLSessionWebSocketTask?
    private var nextID = 0
    private var callbacks: [String: ([String: Any]?) -> Void] = [:]

    private func config() -> [String: Any]? {
        let url = obsSupport.appendingPathComponent("plugin_config/obs-websocket/config.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func connect() {
        guard task == nil, let conf = config(), conf["server_enabled"] as? Bool == true,
              let pw = conf["server_password"] as? String else { return }
        let port = conf["server_port"] as? Int ?? 4455
        let t = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)")!)
        task = t
        t.resume()
        receive(t, password: pw)
    }

    func disconnect() {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        connected = false
        levels = [:]
        screenshot = nil
        callbacks = [:]
    }

    /// 確かめ直すときに「入っている」の印を消す
    func resetHeard() { heard = [] }

    private func receive(_ t: URLSessionWebSocketTask, password: String) {
        t.receive { result in
            Task { @MainActor in
                guard self.task === t else { return }
                switch result {
                case .failure:
                    self.disconnect()
                case .success(let msg):
                    var data: Data?
                    switch msg {
                    case .string(let s): data = s.data(using: .utf8)
                    case .data(let d): data = d
                    @unknown default: break
                    }
                    if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.handle(obj, password: password)
                    }
                    self.receive(t, password: password)
                }
            }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(s)) { _ in }
    }

    private func handle(_ obj: [String: Any], password: String) {
        let op = obj["op"] as? Int ?? -1
        let d = obj["d"] as? [String: Any] ?? [:]
        switch op {
        case 0:  // Hello → Identify（パスワードは challenge と salt で混ぜて送る）
            var identify: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": 1 << 16]  // InputVolumeMeters
            if let auth = d["authentication"] as? [String: Any],
               let challenge = auth["challenge"] as? String, let salt = auth["salt"] as? String {
                let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
                identify["authentication"] = Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
            }
            send(["op": 1, "d": identify])
        case 2:
            connected = true
        case 5:
            if d["eventType"] as? String == "InputVolumeMeters",
               let inputs = (d["eventData"] as? [String: Any])?["inputs"] as? [[String: Any]] {
                var next: [String: Double] = [:]
                for input in inputs {
                    guard let name = input["inputName"] as? String,
                          let chans = input["inputLevelsMul"] as? [[Double]] else { continue }
                    let peak = chans.compactMap { $0.count > 1 ? $0[1] : nil }.max() ?? 0
                    let db = 20 * log10(max(peak, 1e-6))
                    next[name] = db
                    if db > heardDB { heard.insert(name) }
                }
                levels = next
            }
        case 7:
            if let id = d["requestId"] as? String, let cb = callbacks.removeValue(forKey: id) {
                let ok = (d["requestStatus"] as? [String: Any])?["result"] as? Bool ?? false
                cb(ok ? (d["responseData"] as? [String: Any] ?? [:]) : nil)
            }
        default:
            break
        }
    }

    func request(_ type: String, _ data: [String: Any] = [:], done: @escaping ([String: Any]?) -> Void = { _ in }) {
        guard connected else { return done(nil) }
        nextID += 1
        let id = "r\(nextID)"
        callbacks[id] = done
        send(["op": 6, "d": ["requestType": type, "requestId": id, "requestData": data]])
    }

    func refreshScreenshot() {
        request("GetSourceScreenshot", ["sourceName": sceneName, "imageFormat": "png", "imageWidth": 664]) { res in
            guard let s = res?["imageData"] as? String, let comma = s.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(s[s.index(after: comma)...])) else { return }
            self.screenshot = NSImage(data: data)
        }
    }
}

// MARK: - OBS 以外で確かめられること

/// OBS が起動時にログへ書く権限の結果。nil は「まだ分からない」
struct ObsPermissions {
    var screen: Bool?
    var mic: Bool?
    var camera: Bool?

    static func read(since: Date) -> ObsPermissions {
        let dir = obsSupport.appendingPathComponent("logs")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let latest = files.max {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast
                < (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast
        }
        guard let latest,
              let m = try? latest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              m >= since.addingTimeInterval(-5),
              let text = try? String(contentsOf: latest, encoding: .utf8) else { return ObsPermissions() }
        func find(_ what: String) -> Bool? {
            if text.contains("Permission for \(what) granted") { return true }
            if text.contains("Permission for \(what) denied") { return false }
            return nil
        }
        return ObsPermissions(screen: find("screen capture"), mic: find("audio device access"),
                              camera: find("video device access"))
    }
}

struct AudioDevice {
    let name: String
    let isBuiltInSpeaker: Bool

    static func defaultDevice(input: Bool) -> AudioDevice? {
        var addr = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }

        addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfName: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let name = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cfName) == noErr
            ? (cfName?.takeRetainedValue() as String? ?? "不明") : "不明"

        // 内蔵の出力は、ヘッドフォン端子に挿しているかどうかを data source で見分ける（'ispk' が内蔵スピーカー）
        var speaker = false
        if !input {
            addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var transport: UInt32 = 0
            size = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport)
            if transport == kAudioDeviceTransportTypeBuiltIn {
                addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
                                                  mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
                var source: UInt32 = 0
                size = UInt32(MemoryLayout<UInt32>.size)
                let ok = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &source) == noErr
                speaker = !ok || source == 0x6973_706B  // 'ispk'
            }
        }
        return AudioDevice(name: name, isBuiltInSpeaker: speaker)
    }
}

/// 生の録画を置くディスクの空き容量 (GB)
func freeGB() -> Double? {
    let v = try? appHome.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return v?.volumeAvailableCapacityForImportantUsage.map { Double($0) / 1e9 }
}

func openPrivacy(_ pane: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
}

// MARK: - 録るものの候補（ディスプレイとカメラ）

/// 何を録るか。setup_obs.py の MR_MODE と合わせる
enum RecMode: String, CaseIterable, Identifiable {
    case screen, camera, audio
    var id: String { rawValue }
    var label: String {
        switch self {
        case .screen: return "画面"
        case .camera: return "カメラ"
        case .audio: return "音声だけ"
        }
    }
}

struct Display: Hashable {
    let uuid: String
    let name: String
    let isMain: Bool

    /// いまつながっているディスプレイ。OBS の screen_capture は display_uuid で選ぶ
    static func all() -> [Display] {
        NSScreen.screens.compactMap { s in
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let str = CFUUIDCreateString(nil, u) as String? else { return nil }
            return Display(uuid: str, name: s.localizedName, isMain: CGDisplayIsMain(id) != 0)
        }
    }
}

struct Camera: Hashable {
    let id: String
    let name: String

    /// 使えるカメラ（内蔵・外付け・iPhone）。一覧を取るだけならカメラの許可は要らない
    static func all() -> [Camera] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices.map { Camera(id: $0.uniqueID, name: $0.localizedName.replacingOccurrences(of: "\u{200E}", with: "")) }
    }
}
