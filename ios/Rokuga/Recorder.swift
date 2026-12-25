import AVFoundation
import Observation

enum RecMode: String, CaseIterable, Identifiable {
    case camera = "カメラ"
    case audio = "音声だけ"
    var id: String { rawValue }
}

/// カメラ（映像＋音声 .mov）か、音声だけ（.m4a）を録る
@MainActor @Observable
final class Recorder: NSObject {
    let mode: RecMode
    private(set) var isRecording = false
    private(set) var startedAt: Date?
    private(set) var level: Float = 0
    private(set) var front = false
    var error: String?

    let session = AVCaptureSession()
    private let movie = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "rokuga.capture")
    private var videoInput: AVCaptureDeviceInput?
    private var audioRecorder: AVAudioRecorder?
    private var meter: Timer?
    private var finished: ((URL?) -> Void)?
    var rotation: AVCaptureDevice.RotationCoordinator?
    /// 割り込み（電話・画面の切り替え）で止まったときに呼ぶ。画面側が保存する
    var interrupted: ((URL) -> Void)?

    init(mode: RecMode) { self.mode = mode }

    /// 許可を取り、カメラなら映像を映し始める。使えれば true
    func prepare() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "マイクが許可されていません。設定アプリ › 録画 で許可してください"
            return false
        }
        if mode == .audio { return true }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            error = "カメラが許可されていません。設定アプリ › 録画 で許可してください"
            return false
        }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720  // 1.5 時間で数 GB に収める
        if let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
        }
        if session.canAddOutput(movie) { session.addOutput(movie) }
        session.commitConfiguration()
        setCamera(front: false)
        guard videoInput != nil else {
            error = "カメラが見つかりません。「音声だけ」で録ってください"
            return false
        }
        let session = self.session
        queue.async { session.startRunning() }
        return true
    }

    func flip() { setCamera(front: !front) }

    private func setCamera(front: Bool) {
        guard !isRecording,
              let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        session.beginConfiguration()
        if let old = videoInput { session.removeInput(old) }
        if session.canAddInput(input) { session.addInput(input); videoInput = input }
        session.commitConfiguration()
        self.front = front
    }

    var device: AVCaptureDevice? { videoInput?.device }

    func start() {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(mode == .camera ? "mov" : "m4a")")
        if mode == .camera {
            if let connection = movie.connection(with: .video) {
                if let angle = rotation?.videoRotationAngleForHorizonLevelCapture, connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                if movie.availableVideoCodecTypes.contains(.hevc) {
                    movie.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
                }
            }
            movie.startRecording(to: url, recordingDelegate: self)
        } else {
            do {
                let s = AVAudioSession.sharedInstance()
                try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try s.setActive(true)
                let r = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000,
                ])
                r.isMeteringEnabled = true
                guard r.record() else { throw NSError(domain: "rokuga", code: 1) }
                audioRecorder = r
                meter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.updateMeter() }
                }
            } catch {
                self.error = "録音を始められませんでした: \(error.localizedDescription)"
                return
            }
        }
        isRecording = true
        startedAt = Date()
    }

    private func updateMeter() {
        guard let r = audioRecorder else { return }
        r.updateMeters()
        level = max(0, min(1, (r.averagePower(forChannel: 0) + 50) / 50))
    }

    /// 止めて、録れたファイルを返す（録れていなければ nil）
    func stop(_ done: @escaping (URL?) -> Void) {
        guard isRecording else { return done(nil) }
        if mode == .camera {
            finished = done
            movie.stopRecording()
        } else {
            meter?.invalidate()
            let url = audioRecorder?.url
            audioRecorder?.stop()
            audioRecorder = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            isRecording = false
            done(url)
        }
    }

    func teardown() {
        let session = self.session
        queue.async { session.stopRunning() }
    }
}

extension Recorder: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        // 電話や画面の切り替えで止まったときも、そこまでのファイルが使えれば残す
        let ok = error == nil || ((error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false)
        Task { @MainActor in
            self.isRecording = false
            let done = self.finished
            self.finished = nil
            if let done {
                done(ok ? url : nil)
            } else if ok {
                // こちらから止めていない（割り込みで止まった）
                self.interrupted?(url)
            }
        }
    }
}
