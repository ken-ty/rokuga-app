import Foundation
import UIKit

/// 1 本の録画フォルダを、マイドライブの「録画」の下に同じ名前のフォルダで上げる（Mac 版と同じ並び）。
/// 上がったかは、Drive が返すファイルの大きさが手元と同じかで確かめる
struct DriveUploader {
    static let rootName = "録画"
    let auth: GoogleAuth

    /// 上げ終わったファイル名を `done` に足しながら進む。途中で落ちても、次はその続きから（ファイル単位）
    func upload(_ r: Recording, folderID: String?, done: [String], ids: [String: String],
                saved: @escaping @MainActor (_ folderID: String, _ file: String, _ fileID: String) -> Void,
                progress: @escaping @MainActor (Double) -> Void) async throws {
        let root = try await findOrCreate(Self.rootName, in: "root")
        let folder: String
        if let folderID, try await exists(folderID) { folder = folderID } else { folder = try await findOrCreate(r.label, in: root) }

        let files = r.files.filter { !done.contains($0.lastPathComponent) }
        let sizes = files.map { size($0) }
        let total = max(1, sizes.reduce(0, +))
        var sent: Int64 = 0
        for (file, sz) in zip(files, sizes) {
            let base = sent
            let id = try await put(file, size: sz, in: folder, replacing: ids[file.lastPathComponent]) { p in progress(Double(base + p) / Double(total)) }
            sent += sz
            await saved(folder, file.lastPathComponent, id)
        }
        await progress(1)
    }

    // MARK: Drive API

    /// 上げて、Drive のファイル ID を返す。`replacing` があれば、そのファイルの中身を書き換える（情報.json 用）
    @discardableResult
    private func put(_ file: URL, size: Int64, in folder: String, replacing: String? = nil, progress: @escaping @MainActor (Int64) -> Void) async throws -> String {
        // 1. 上げる口を開く（resumable upload）
        let path = replacing.map { "files/\($0)" } ?? "files"
        var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/\(path)?uploadType=resumable&fields=id,size")!)
        start.httpMethod = replacing == nil ? "POST" : "PATCH"
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        let meta: [String: Any] = replacing == nil ? ["name": file.lastPathComponent, "parents": [folder]] : [:]
        start.httpBody = try JSONSerialization.data(withJSONObject: meta)
        let (_, res) = try await send(start)
        guard let location = res.value(forHTTPHeaderField: "Location"), let url = URL(string: location) else {
            throw DriveError.message("Drive に上げ始められませんでした")
        }

        // 2. 中身を送る
        var body = URLRequest(url: url)
        body.httpMethod = "PUT"
        body.setValue(String(size), forHTTPHeaderField: "Content-Length")
        body.setValue("Bearer \(try await auth.token())", forHTTPHeaderField: "Authorization")
        let delegate = Progress(progress)
        let (data, put) = try await URLSession.shared.upload(for: body, fromFile: file, delegate: delegate)
        guard let http = put as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DriveError.message("Drive へ送れませんでした（\((put as? HTTPURLResponse)?.statusCode ?? 0)）")
        }

        // 3. 大きさが同じかを確かめる
        struct Res: Decodable { let id: String; let size: String? }
        let got = try JSONDecoder().decode(Res.self, from: data)
        guard Int64(got.size ?? "") == size else {
            throw DriveError.message("\(file.lastPathComponent) の大きさが Drive と合いません")
        }
        return got.id
    }

    /// フォルダを Drive のゴミ箱へ入れる（30 日は Drive から戻せる）
    func trash(_ id: String) async throws {
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?fields=id")!)
        req.httpMethod = "PATCH"
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["trashed": true])
        _ = try await send(req)
    }

    // MARK: タグ.json（録画の直下）

    func readPresets() async throws -> Data? {
        let root = try await findOrCreate(Self.rootName, in: "root")
        guard let id = try await findFile("タグ.json", in: root) else { return nil }
        return try await send(URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?alt=media")!)).0
    }

    func writePresets(_ data: Data) async throws {
        let root = try await findOrCreate(Self.rootName, in: "root")
        let tmp = FileManager.default.temporaryDirectory.appending(path: "タグ.json")
        try data.write(to: tmp, options: .atomic)
        try await put(tmp, size: Int64(data.count), in: root, replacing: try await findFile("タグ.json", in: root)) { _ in }
    }

    private func findFile(_ name: String, in parent: String) async throws -> String? {
        var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        c.queryItems = [
            .init(name: "q", value: "name = '\(name)' and '\(parent)' in parents and trashed = false"),
            .init(name: "fields", value: "files(id)"),
        ]
        struct List: Decodable { struct F: Decodable { let id: String }; let files: [F] }
        let (data, _) = try await send(URLRequest(url: c.url!))
        return try JSONDecoder().decode(List.self, from: data).files.first?.id
    }

    private func findOrCreate(_ name: String, in parent: String) async throws -> String {
        let esc = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        c.queryItems = [
            .init(name: "q", value: "name = '\(esc)' and '\(parent)' in parents and mimeType = 'application/vnd.google-apps.folder' and trashed = false"),
            .init(name: "fields", value: "files(id)"),
            .init(name: "spaces", value: "drive"),
        ]
        struct List: Decodable { struct F: Decodable { let id: String }; let files: [F] }
        let (data, _) = try await send(URLRequest(url: c.url!))
        if let id = try JSONDecoder().decode(List.self, from: data).files.first?.id { return id }

        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?fields=id")!)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": name, "mimeType": "application/vnd.google-apps.folder", "parents": [parent],
        ])
        struct Made: Decodable { let id: String }
        let (made, _) = try await send(req)
        return try JSONDecoder().decode(Made.self, from: made).id
    }

    /// 前に作ったフォルダがまだあるか（ゴミ箱に入れられていたら作り直す）
    private func exists(_ id: String) async throws -> Bool {
        let req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?fields=trashed")!)
        struct F: Decodable { let trashed: Bool }
        guard let (data, _) = try? await send(req) else { return false }
        return (try? JSONDecoder().decode(F.self, from: data).trashed == false) ?? false
    }

    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var req = req
        req.setValue("Bearer \(try await auth.token())", forHTTPHeaderField: "Authorization")
        let (data, res) = try await URLSession.shared.data(for: req)
        guard let http = res as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DriveError.message("Drive がエラーを返しました: \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        return (data, http)
    }

    private func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private final class Progress: NSObject, URLSessionTaskDelegate {
        let report: @MainActor (Int64) -> Void
        init(_ report: @escaping @MainActor (Int64) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            Task { @MainActor in report(totalBytesSent) }
        }
    }
}
