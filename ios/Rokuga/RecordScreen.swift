import AVFoundation
import SwiftUI

/// 録っている間の画面。カメラはプレビュー、音声だけは経過時間と音の大きさ
struct RecordScreen: View {
    let mode: RecMode
    let title: String
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var recorder: Recorder
    @State private var ready = false
    @State private var saving = false

    init(mode: RecMode, title: String) {
        self.mode = mode
        self.title = title
        _recorder = State(initialValue: Recorder(mode: mode))
    }

    var body: some View {
        ZStack {
            if mode == .camera {
                Color.black.ignoresSafeArea()
                if ready { CameraPreview(recorder: recorder).ignoresSafeArea() }
            } else {
                Color(.systemBackground).ignoresSafeArea()
                VStack(spacing: 24) {
                    Image(systemName: "waveform")
                        .font(.system(size: 64))
                        .foregroundStyle(recorder.isRecording ? .red : .secondary)
                        .scaleEffect(1 + CGFloat(recorder.level) * 0.4)
                        .animation(.linear(duration: 0.1), value: recorder.level)
                    Text(recorder.isRecording ? "画面を消しても録り続けます" : "ボタンを押すと録音を始めます")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            VStack {
                HStack {
                    if !recorder.isRecording {
                        Button("閉じる") { recorder.teardown(); dismiss() }
                            .buttonStyle(.bordered)
                    }
                    Spacer()
                    if let start = recorder.startedAt, recorder.isRecording {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text(hms(ctx.date.timeIntervalSince(start)))
                                .font(.title3.monospacedDigit().bold())
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.red, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    Spacer()
                    if mode == .camera && !recorder.isRecording && ready {
                        Button { recorder.flip() } label: { Image(systemName: "arrow.triangle.2.circlepath.camera") }
                            .buttonStyle(.bordered)
                    }
                }
                .padding()
                Spacer()
                if let e = recorder.error {
                    Text(e).font(.callout).foregroundStyle(.white).padding(10)
                        .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 10)).padding()
                }
                Button(action: toggle) {
                    ZStack {
                        Circle().stroke(mode == .camera ? Color.white : Color.secondary.opacity(0.5), lineWidth: 5).frame(width: 84, height: 84)
                        RoundedRectangle(cornerRadius: recorder.isRecording ? 8 : 34)
                            .fill(.red)
                            .frame(width: recorder.isRecording ? 36 : 68, height: recorder.isRecording ? 36 : 68)
                    }
                    .shadow(radius: 4)
                }
                .disabled(!ready || saving)
                .accessibilityLabel("\(mode == .camera ? "録画" : "録音")を\(recorder.isRecording ? "止める" : "始める")")
                .padding(.bottom, 32)
            }
        }
        .interactiveDismissDisabled(recorder.isRecording)
        .task {
            ready = await recorder.prepare()
            recorder.interrupted = { url in keep(url) }
        }
    }

    private func toggle() {
        if recorder.isRecording {
            saving = true
            recorder.stop { url in
                if let url { keep(url) }
                library.recording = false
                recorder.teardown()
                dismiss()
            }
        } else {
            recorder.start()
            library.recording = recorder.isRecording
        }
    }

    private func keep(_ url: URL) {
        do {
            try library.add(media: url, title: title, date: recorder.startedAt ?? Date(), source: mode == .camera ? "camera" : "audio")
        } catch {
            library.message = "保存できませんでした: \(error.localizedDescription)"
        }
    }
}

/// カメラのプレビュー。向きは端末の傾きに合わせ、録るときの向きも同じ仕組みで決める
struct CameraPreview: UIViewRepresentable {
    let recorder: Recorder

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var observation: NSKeyValueObservation?
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.preview.session = recorder.session
        v.preview.videoGravity = .resizeAspect
        attach(v)
        return v
    }

    func updateUIView(_ v: PreviewView, context: Context) {
        // カメラを切り替えたら向きの計算もやり直す
        if recorder.rotation?.device != recorder.device { attach(v) }
    }

    private func attach(_ v: PreviewView) {
        guard let device = recorder.device else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: v.preview)
        recorder.rotation = coordinator
        let apply = { [weak v] (angle: CGFloat) in
            guard let c = v?.preview.connection, c.isVideoRotationAngleSupported(angle) else { return }
            c.videoRotationAngle = angle
        }
        apply(coordinator.videoRotationAngleForHorizonLevelPreview)
        v.observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { c, _ in
            DispatchQueue.main.async { apply(c.videoRotationAngleForHorizonLevelPreview) }
        }
    }
}
