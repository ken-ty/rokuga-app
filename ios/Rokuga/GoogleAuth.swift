import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import Security

/// Google に 1 回ログインして、Drive に上げるためのトークンを持つ。
/// SDK は使わず、OAuth 2.0（PKCE）を ASWebAuthenticationSession で回す。
/// クライアント ID は Local.xcconfig に書く（docs/ios-drive-setup.md）
@MainActor @Observable
final class GoogleAuth {
    /// 値は Local.xcconfig から Info.plist に入る（公開リポジトリには入れない）
    static let clientID = (Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String ?? "")
        .trimmingCharacters(in: .whitespaces)
    /// ログインできるアカウントを、この Workspace のドメインに絞る（空なら絞らない）
    static let hostedDomain = (Bundle.main.object(forInfoDictionaryKey: "GoogleHostedDomain") as? String ?? "")
        .trimmingCharacters(in: .whitespaces)
    static var configured: Bool { clientID.hasSuffix(".apps.googleusercontent.com") }
    /// iOS 用クライアントの URL スキームは、クライアント ID を前後逆にしたもの
    static var scheme: String { "com.googleusercontent.apps." + clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "") }
    private static var redirect: String { "\(scheme):/oauth2redirect" }
    private static let scopes = "openid email https://www.googleapis.com/auth/drive"

    /// ログインしているアカウント（表示用）
    private(set) var email: String? = UserDefaults.standard.string(forKey: "googleEmail")
    private(set) var signedIn = Keychain.read() != nil

    private var accessToken: String?
    private var expires = Date.distantPast

    /// ログインの画面を出す。`authenticate` は SwiftUI の `\.webAuthenticationSession` を渡す
    func signIn(_ authenticate: (URL, String) async throws -> URL) async throws {
        guard Self.configured else { throw DriveError.message("Google の準備がまだです（Local.xcconfig に GOOGLE_CLIENT_ID を書いてビルドし直す）") }
        let verifier = Self.randomString()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: Self.clientID),
            .init(name: "redirect_uri", value: Self.redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Self.scopes),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "select_account consent"),
        ]
        if !Self.hostedDomain.isEmpty { c.queryItems?.append(.init(name: "hd", value: Self.hostedDomain)) }
        let callback = try await authenticate(c.url!, Self.scheme)
        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value else {
            throw DriveError.message("ログインが途中で終わりました")
        }
        let token = try await Self.token([
            "client_id": Self.clientID, "code": code, "code_verifier": verifier,
            "grant_type": "authorization_code", "redirect_uri": Self.redirect,
        ])
        guard let refresh = token.refresh_token else { throw DriveError.message("Google から更新用のトークンが返りませんでした") }
        Keychain.write(refresh)
        signedIn = true
        accessToken = token.access_token
        expires = Date().addingTimeInterval(Double(token.expires_in) - 60)
        email = token.id_token.flatMap(Self.email)
        UserDefaults.standard.set(email, forKey: "googleEmail")
    }

    func signOut() {
        Keychain.delete()
        signedIn = false
        accessToken = nil
        email = nil
        UserDefaults.standard.removeObject(forKey: "googleEmail")
    }

    /// 使えるアクセストークン。切れていたら更新する
    func token() async throws -> String {
        if let accessToken, Date() < expires { return accessToken }
        guard let refresh = Keychain.read() else { throw DriveError.notSignedIn }
        let t: Token
        do {
            t = try await Self.token(["client_id": Self.clientID, "refresh_token": refresh, "grant_type": "refresh_token"])
        } catch {
            signedIn = Keychain.read() != nil
            throw error
        }
        accessToken = t.access_token
        expires = Date().addingTimeInterval(Double(t.expires_in) - 60)
        return t.access_token
    }

    private struct Token: Decodable {
        let access_token: String
        let expires_in: Int
        let refresh_token: String?
        let id_token: String?
    }

    private static func token(_ form: [String: String]) async throws -> Token {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = form.map { .init(name: $0.key, value: $0.value) }
        req.httpBody = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, res) = try await URLSession.shared.data(for: req)
        let status = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            // 取り消された・期限切れの更新トークン（400 invalid_grant）は捨てて、ログインし直してもらう
            if form["grant_type"] == "refresh_token", status == 400 { Keychain.delete() }
            throw DriveError.message("Google のトークンを取れませんでした: \(String(decoding: data, as: UTF8.self))")
        }
        return try JSONDecoder().decode(Token.self, from: data)
    }

    /// id_token（JWT）の中身からメールアドレスだけ読む。署名は確かめない（表示にしか使わない）
    private static func email(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var s = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let d = Data(base64Encoded: s),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return obj["email"] as? String
    }

    private static func randomString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URL
    }
}

enum DriveError: LocalizedError {
    case notSignedIn
    case message(String)
    var errorDescription: String? {
        switch self {
        case .notSignedIn: "Google にログインしていません"
        case .message(let m): m
        }
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// 更新用のトークンを 1 つだけ Keychain に置く
private enum Keychain {
    static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: "io.github.ken-ty.rokuga.google"]

    static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func write(_ value: String) {
        delete()
        var q = query
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete() { SecItemDelete(query as CFDictionary) }
}
