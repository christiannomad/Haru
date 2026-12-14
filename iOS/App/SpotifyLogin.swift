import SwiftUI
import WebKit
import CryptoKit

/// 아이폰에서 직접 스포티파이에 로그인 (PKCE). 맥의 토큰을 나눠 쓰지 않고 이 기기만의 토큰을 받는다.
/// 맥 앱과 같은 Client ID·콜백 주소를 쓰고, 콜백으로 넘어가는 순간을 가로채서 코드만 꺼낸다.
enum SpotifyLogin {
    static let redirectURI = "http://127.0.0.1:43821/callback"
    static let scopes = "playlist-read-private playlist-read-collaborative user-library-read user-library-modify user-read-private"

    static var clientID: String? {
        guard let u = Bundle.main.url(forResource: "Data", withExtension: nil)?.appendingPathComponent("spotify_client.txt"),
              let s = try? String(contentsOf: u, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        return s
    }

    static func random(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<n).map { _ in chars.randomElement()! })
    }

    static func challenge(_ verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

struct SpotifyLoginSheet: View {
    let onCode: (_ code: String, _ verifier: String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var verifier = SpotifyLogin.random(64)
    @State private var state = SpotifyLogin.random(16)

    private var url: URL {
        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: SpotifyLogin.clientID ?? ""),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: SpotifyLogin.redirectURI),
            .init(name: "state", value: state),
            .init(name: "scope", value: SpotifyLogin.scopes),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: SpotifyLogin.challenge(verifier)),
        ]
        return c.url!
    }

    var body: some View {
        NavigationStack {
            SpotifyWeb(url: url) { query in
                // 상태값이 같을 때만 받는다 (취소하면 code 가 없다)
                if query["state"] == state, let code = query["code"] { onCode(code, verifier) }
                dismiss()
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(L("스포티파이 로그인", "Spotify Login"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("닫기", "Close")) { dismiss() } } }
        }
    }
}

private struct SpotifyWeb: UIViewRepresentable {
    let url: URL
    let done: ([String: String]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }
    func makeUIView(context: Context) -> WKWebView {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()   // 로그인 쿠키는 남기지 않는다
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = context.coordinator
        w.load(URLRequest(url: url))
        return w
    }
    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let done: ([String: String]) -> Void
        init(done: @escaping ([String: String]) -> Void) { self.done = done }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let u = action.request.url, u.absoluteString.hasPrefix(SpotifyLogin.redirectURI) else { decisionHandler(.allow); return }
            decisionHandler(.cancel)
            let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
            done(Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a }))
        }
    }
}
