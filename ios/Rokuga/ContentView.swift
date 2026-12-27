import AuthenticationServices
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
    @State private var tags: [String] = []
    @State private var filter: String?
    @State private var editingPresets = false
    @State private var recording: RecMode?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var showAccount = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        @Bindable var library = library
        NavigationStack {
            List {
                if !library.presets.isEmpty {
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(library.presets) { p in
                                    Button {
                                        title = p.title
                                        tags = p.tags
                                        recording = mode
                                    } label: {
                                        Label(p.button, systemImage: "record.circle")
                                    }
                                    .buttonStyle(.bordered).tint(.red)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("よく使う（押すとすぐ録り始める）")
                            Spacer()
                            Button("編集") { editingPresets = true }.font(.caption)
                        }
                    }
                }

                Section {
                    Picker("録るもの", selection: $mode) {
                        ForEach(RecMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    TextField("名前（空なら「会議」）", text: $title)
                    TagEditor(tags: $tags, suggestions: library.allTags)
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
                    VStack(alignment: .leading, spacing: 6) {
                        if !title.isEmpty || !tags.isEmpty {
                            Button("この名前とタグを「よく使う」に足す") {
                                let name = title.isEmpty ? "会議" : title
                                library.savePresets(library.presets.filter { $0.button != name } + [Preset(button: name, title: name, tags: tags)])
                            }
                            .font(.caption)
                        }
                        Text("止めると iPhone の中で文字起こしします。相手の会議を録るときは、主催者に一言断ってください。")
                    }
                }

                if !library.auth.signedIn {
                    Section {
                        Button("Google にログインする", systemImage: "person.crop.circle.badge.plus") { showAccount = true }
                    } footer: {
                        Text("ログインすると、録ったものを Google ドライブの「録画」へ自動で上げます（Mac 版と同じ場所）。")
                    }
                }

                if library.importing > 0 {
                    Label("取り込み中（\(library.importing) 本）", systemImage: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                }

                Section {
                    let shown = library.items.filter { filter == nil || $0.meta.tagList.contains(filter!) }
                    if shown.isEmpty {
                        Text("まだありません").foregroundStyle(.secondary)
                    }
                    ForEach(shown) { r in
                        NavigationLink(value: r.id) { Row(r: r, progress: library.progress[r.id], upload: library.uploadProgress[r.id]) }
                    }
                } header: {
                    HStack {
                        Text(filter.map { "録ったもの（#\($0)）" } ?? "録ったもの")
                        Spacer()
                        if !library.allTags.isEmpty {
                            Menu {
                                Button("すべて") { filter = nil }
                                ForEach(library.allTags, id: \.self) { t in Button("#\(t)") { filter = t } }
                            } label: { Label("タグで絞る", systemImage: "line.3.horizontal.decrease.circle") }
                            .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("録画")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showAccount = true } label: {
                        Image(systemName: library.auth.signedIn ? "person.crop.circle.fill.badge.checkmark" : "person.crop.circle")
                    }
                }
                ToolbarItem { Menu {
                    Button("写真から選ぶ", systemImage: "photo.on.rectangle") { showPhotos = true }
                    Button("ファイルから選ぶ", systemImage: "folder") { showFiles = true }
                } label: {
                    Label("取り込む", systemImage: "square.and.arrow.down")
                } }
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
        .sheet(isPresented: $showAccount) { AccountView().environment(library) }
        .sheet(isPresented: $editingPresets) { PresetsView().environment(library) }
        .task { await library.pullPresets() }
        .onChange(of: phase) {
            if phase == .active {
                library.uploadPending()
                Task { await library.pullPresets() }
            }
        }
        .fullScreenCover(item: $recording) { mode in
            RecordScreen(mode: mode, title: $title, tags: $tags).environment(library)
                .onDisappear { title = ""; tags = [] }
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
    let upload: Double?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: r.meta.source == "import" ? "square.and.arrow.down" : r.isVideo ? "video" : "mic")
                .foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(r.meta.title).lineLimit(1)
                Text("\(r.meta.date.formatted(.minute))\(r.meta.duration > 0 ? "　\(hms(r.meta.duration))" : "")")
                    .font(.caption).foregroundStyle(.secondary)
                TagChips(tags: r.meta.tagList)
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
            if let upload {
                Text("上げています \(Int(upload * 100))%").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } else if r.meta.drive?.uploaded == true {
                Image(systemName: "checkmark.icloud").foregroundStyle(.green)
            } else if r.meta.drive?.error != nil {
                Image(systemName: "exclamationmark.icloud").foregroundStyle(.orange)
            }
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
    @State private var cutting = false
    @State private var tags: [String] = []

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
                Section("タグ") {
                    TagEditor(tags: $tags, suggestions: library.allTags)
                        .onChange(of: tags) { if tags != r.meta.tagList { library.setTags(id, tags) } }
                }
                Section {
                    if let folder = r.meta.drive?.folderID, r.meta.drive?.uploaded == true,
                       let url = URL(string: "https://drive.google.com/drive/folders/\(folder)") {
                        Link(destination: url) { Label("Drive で開く", systemImage: "arrow.up.forward.app") }
                    }
                    if library.auth.signedIn && r.meta.drive?.uploaded != true && library.uploadProgress[id] == nil && r.meta.status == "done" {
                        Button("Drive に上げ直す", systemImage: "arrow.clockwise.icloud") { library.enqueueUpload(id) }
                    }
                    Button("頭と終わりを切る", systemImage: "scissors") { player?.pause(); cutting = true }
                        .disabled(!library.canTrim(r))
                    if library.undo?.id == id {
                        Button("切る前に戻す", systemImage: "arrow.uturn.backward") { player = nil; library.undoTrim() }
                    }
                    Button("ほかの場所にも保存（フォルダごと）", systemImage: "folder.badge.plus") { exporting = true }
                        .disabled(r.meta.status == "waiting" || r.meta.status == "transcribing")
                    ShareLink(items: r.files) { Label("ほかのアプリへ送る", systemImage: "square.and.arrow.up") }
                    if r.meta.status == "failed" {
                        Button("もう一度文字起こしする", systemImage: "arrow.clockwise") { library.retranscribe(id) }
                    }
                } footer: {
                    if library.trimming == id {
                        Text("切っています…")
                    } else if let p = library.uploadProgress[id] {
                        Text("Google ドライブの「録画」へ上げています（\(Int(p * 100))%）。画面を閉じると止まることがあり、次に開いたときに続きから上げます。")
                    } else if r.meta.drive?.uploaded == true {
                        Text("Google ドライブの「録画 › \(r.label)」に上がっています（大きさも確かめ済み）。")
                    } else if let e = r.meta.drive?.error {
                        Text("Drive に上げられませんでした: \(e)")
                    } else if !library.auth.signedIn {
                        Text("Google にログインすると、Drive の「録画」へ自動で上げます。")
                    }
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
            .task(id: "\(r.folder.path)|\(r.meta.duration)") {
                player = r.media.map { AVPlayer(url: $0) }
                tags = r.meta.tagList
            }
            .task(id: "\(r.folder.path)|\(r.meta.status)|\(r.meta.duration)") {
                transcript = (try? String(contentsOf: r.transcript, encoding: .utf8)) ?? ""
            }
            .alert("名前を変える", isPresented: $renaming) {
                TextField("名前", text: $newTitle)
                Button("変える") { library.rename(id, to: newTitle) }
                Button("やめる", role: .cancel) {}
            } message: {
                Text("先頭の日時はそのまま残ります")
            }
            .confirmationDialog(r.meta.drive?.folderID == nil
                                ? "「\(r.meta.title)」を削除しますか？動画と文字起こしが iPhone から消え、戻せません。"
                                : "「\(r.meta.title)」を削除しますか？iPhone から消え、Drive のフォルダはゴミ箱に入ります（Drive のゴミ箱から 30 日は戻せます）。",
                                isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("削除", role: .destructive) { player = nil; library.delete(id); dismiss() }
            }
            .sheet(isPresented: $cutting) {
                TrimView(r: r) { a, b in
                    cutting = false
                    player = nil
                    Task { await library.trim(id, from: a, to: b) }
                }
            }
            .sheet(isPresented: $exporting) {
                FolderExporter(folder: r.folder) { _ in
                    exporting = false
                }
                .ignoresSafeArea()
            }
        } else {
            ContentUnavailableView("見つかりません", systemImage: "questionmark.folder")
        }
    }
}

/// Google のログイン（1 回だけ）
struct AccountView: View {
    @Environment(Library.self) private var library
    @Environment(\.webAuthenticationSession) private var web
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if library.auth.signedIn {
                        LabeledContent("ログイン中", value: library.auth.email ?? "Google アカウント")
                        Button("ログアウト", role: .destructive) { library.auth.signOut() }
                    } else {
                        Button {
                            busy = true
                            Task {
                                defer { busy = false }
                                do {
                                    try await library.auth.signIn { url, scheme in
                                        try await web.authenticate(using: url, callbackURLScheme: scheme, preferredBrowserSession: .ephemeral)
                                    }
                                    library.uploadPending()
                                    dismiss()
                                } catch {
                                    self.error = error.localizedDescription
                                }
                            }
                        } label: {
                            Label(busy ? "ログイン中…" : "Google にログインする", systemImage: "person.crop.circle.badge.plus")
                        }
                        .disabled(busy)
                    }
                } footer: {
                    Text("録ったものを、文字起こしが済みしだい、マイドライブの「録画」の下に「日時 名前」のフォルダで上げます。")
                }
                if let error { Section { Text(error).foregroundStyle(.orange) } }
            }
            .navigationTitle("Google ドライブ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("閉じる") { dismiss() } }
        }
    }
}

/// よく使うボタンの並べ替え・削除。Drive の 録画/タグ.json に書く（Mac 版と共有）
struct PresetsView: View {
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var list: [Preset] = []

    var body: some View {
        NavigationStack {
            List {
                ForEach($list) { $p in
                    VStack(alignment: .leading) {
                        TextField("ボタンの名前", text: $p.button).font(.headline)
                        TextField("録画の名前", text: $p.title).font(.callout)
                        TagEditor(tags: $p.tags, suggestions: library.allTags)
                    }
                }
                .onDelete { list.remove(atOffsets: $0) }
                .onMove { list.move(fromOffsets: $0, toOffset: $1) }
            }
            .navigationTitle("よく使う")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("やめる") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { library.savePresets(list.filter { !$0.button.isEmpty }); dismiss() }
                }
                ToolbarItem(placement: .bottomBar) { EditButton() }
            }
            .onAppear { list = library.presets }
        }
    }
}

/// 再生しながら「ここから」「ここまで」を決めて切る
struct TrimView: View {
    let r: Recording
    let cut: (Double, Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var length: Double = 0
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var now: Double = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if r.isVideo {
                        VideoPlayer(player: player).frame(height: 220).listRowInsets(EdgeInsets())
                    } else if let player {
                        AudioControls(player: player)
                    }
                    if length > 0 {
                        Slider(value: Binding(get: { now }, set: { now = $0; seek($0) }), in: 0...length)
                        Text("いま \(hms(now))　/　\(hms(length))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Section {
                    row("ここから", $start) { start = min(now, end - 1) }
                    row("ここまで", $end) { end = max(now, start + 1) }
                } footer: {
                    Text("残すのは \(hms(start)) から \(hms(end)) まで（\(hms(end - start))）。動画は変換せずに切るので、切れ目が 1〜2 秒ずれることがあります。文字起こしは残す範囲の行だけ残します。")
                }
            }
            .navigationTitle("頭と終わりを切る")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("やめる") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("切る") { player?.pause(); cut(start, end) }
                        .disabled(length == 0 || end - start < 1 || (start < 0.5 && end > length - 0.5))
                }
            }
            .task {
                guard let m = r.media else { return }
                let p = AVPlayer(url: m)
                player = p
                length = (try? await AVURLAsset(url: m).load(.duration).seconds) ?? r.meta.duration
                end = length
                p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { t in
                    MainActor.assumeIsolated { now = t.seconds }
                }
            }
            .onDisappear { player?.pause() }
        }
    }

    private func row(_ name: String, _ value: Binding<Double>, set: @escaping () -> Void) -> some View {
        HStack {
            Text(name)
            Text(hms(value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button("いまの位置にする") { set() }.buttonStyle(.bordered)
            Button { seek(value.wrappedValue) } label: { Image(systemName: "play.circle") }.buttonStyle(.borderless)
        }
    }

    private func seek(_ t: Double) {
        now = t
        player?.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}
