import AVKit
import PhotosUI
import SwiftUI

@main
struct RokugaApp: App {
    @State private var library = Library()
    var body: some Scene {
        WindowGroup {
            ContentView().environment(library)
        }
    }
}

struct ContentView: View {
    @Environment(Library.self) private var library
    @AppStorage("mode") private var mode: RecMode = .camera
    @State private var title = ""
    @State private var recording: RecMode?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var picked: [PhotosPickerItem] = []

    var body: some View {
        @Bindable var library = library
        NavigationStack {
            List {
                Section {
                    Picker("録るもの", selection: $mode) {
                        ForEach(RecMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    TextField("名前（空なら「会議」）", text: $title)
                    Button {
                        recording = mode
                    } label: {
                        Label(mode == .camera ? "録画を始める" : "録音を始める", systemImage: "record.circle")
                            .foregroundStyle(.white)
                            .font(.headline).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } footer: {
                    Text("止めると iPhone の中で文字起こしします。相手の会議を録るときは、主催者に一言断ってください。")
                }

                if library.importing > 0 {
                    Label("取り込み中（\(library.importing) 本）", systemImage: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                }

                Section("録ったもの") {
                    if library.items.isEmpty {
                        Text("まだありません").foregroundStyle(.secondary)
                    }
                    ForEach(library.items) { r in
                        NavigationLink(value: r.id) { Row(r: r, progress: library.progress[r.id]) }
                    }
                }
            }
            .navigationTitle("録画")
            .toolbar {
                Menu {
                    Button("写真から選ぶ", systemImage: "photo.on.rectangle") { showPhotos = true }
                    Button("ファイルから選ぶ", systemImage: "folder") { showFiles = true }
                } label: {
                    Label("取り込む", systemImage: "square.and.arrow.down")
                }
            }
            .navigationDestination(for: UUID.self) { DetailView(id: $0) }
            .refreshable { library.reload() }
        }
        .photosPicker(isPresented: $showPhotos, selection: $picked, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: picked) {
            let items = picked
            picked = []
            if !items.isEmpty { Task { await library.importPhotos(items) } }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .audio], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { await library.importFiles(urls) } }
        }
        .fullScreenCover(item: $recording) { mode in
            RecordScreen(mode: mode, title: title).environment(library)
                .onDisappear { title = "" }
        }
        .alert("お知らせ", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button("OK") { library.message = nil }
        } message: {
            Text(library.message ?? "")
        }
    }
}

/// 音声だけのときの再生ボタン（動画の枠を出さない）
private struct AudioControls: View {
    let player: AVPlayer
    @State private var playing = false

    var body: some View {
        HStack(spacing: 28) {
            Button { seek(-15) } label: { Image(systemName: "gobackward.15") }
            Button {
                playing ? player.pause() : player.play()
                playing.toggle()
            } label: { Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 44)) }
            Button { seek(15) } label: { Image(systemName: "goforward.15") }
        }
        .font(.title2)
        .buttonStyle(.borderless)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { _ in
            playing = false
            player.seek(to: .zero)
        }
    }

    private func seek(_ sec: Double) {
        let t = CMTimeAdd(player.currentTime(), CMTime(seconds: sec, preferredTimescale: 600))
        player.seek(to: CMTimeMaximum(.zero, t))
    }
}

private struct Row: View {
    let r: Recording
    let progress: Double?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: r.meta.source == "import" ? "square.and.arrow.down" : r.isVideo ? "video" : "mic")
                .foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(r.meta.title).lineLimit(1)
                Text("\(r.meta.date.formatted(.minute))\(r.meta.duration > 0 ? "　\(hms(r.meta.duration))" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            status
        }
    }

    @ViewBuilder private var status: some View {
        switch r.meta.status {
        case "transcribing":
            if let progress { ProgressView(value: progress).frame(width: 48) } else { ProgressView() }
        case "waiting": Text("待ち").font(.caption).foregroundStyle(.secondary)
        case "failed": Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        default:
            if r.meta.savedToDrive { Image(systemName: "checkmark.icloud").foregroundStyle(.green) }
        }
    }
}

struct DetailView: View {
    let id: UUID
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var transcript = ""
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var exporting = false
    @State private var confirmDelete = false

    var body: some View {
        if let r = library.item(id) {
            List {
                Section {
                    if r.isVideo {
                        VideoPlayer(player: player).frame(height: 220).listRowInsets(EdgeInsets())
                    } else if let player {
                        AudioControls(player: player)
                    }
                }
                Section {
                    Button("Google ドライブなどに保存（フォルダごと）", systemImage: "folder.badge.plus") { exporting = true }
                        .disabled(r.meta.status == "waiting" || r.meta.status == "transcribing")
                    ShareLink(items: r.files) { Label("ほかのアプリへ送る", systemImage: "square.and.arrow.up") }
                    if r.meta.status == "failed" {
                        Button("もう一度文字起こしする", systemImage: "arrow.clockwise") { library.retranscribe(id) }
                    }
                } footer: {
                    if r.meta.savedToDrive { Text("保存済み。同じ場所にもう一度保存すると、もう 1 組できます。") }
                }
                Section("文字起こし") {
                    switch r.meta.status {
                    case "done":
                        Text(transcript).font(.callout).textSelection(.enabled)
                    case "failed":
                        Text("文字起こしできませんでした: \(r.meta.error ?? "")").foregroundStyle(.orange)
                    default:
                        HStack {
                            ProgressView(value: library.progress[id] ?? 0)
                            Text("文字起こし中").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(r.meta.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Menu {
                    Button("名前を変える", systemImage: "pencil") { newTitle = r.meta.title; renaming = true }
                        .disabled(r.meta.status == "transcribing")
                    Button("削除", systemImage: "trash", role: .destructive) { confirmDelete = true }
                } label: { Image(systemName: "ellipsis.circle") }
            }
            .task(id: r.folder) {
                player = r.media.map { AVPlayer(url: $0) }
            }
            .task(id: "\(r.folder.path)|\(r.meta.status)") {
                transcript = (try? String(contentsOf: r.transcript, encoding: .utf8)) ?? ""
            }
            .alert("名前を変える", isPresented: $renaming) {
                TextField("名前", text: $newTitle)
                Button("変える") { library.rename(id, to: newTitle) }
                Button("やめる", role: .cancel) {}
            } message: {
                Text("先頭の日時はそのまま残ります")
            }
            .confirmationDialog("「\(r.meta.title)」を削除しますか？動画と文字起こしが iPhone から消え、戻せません。", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("削除", role: .destructive) { player = nil; library.delete(id); dismiss() }
            }
            .sheet(isPresented: $exporting) {
                FolderExporter(folder: r.folder) { ok in
                    exporting = false
                    if ok { library.markSaved(id) }
                }
                .ignoresSafeArea()
            }
        } else {
            ContentUnavailableView("見つかりません", systemImage: "questionmark.folder")
        }
    }
}
