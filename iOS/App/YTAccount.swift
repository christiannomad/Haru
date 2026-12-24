import SwiftUI
import WebKit
import Security
import CryptoKit

/// 앱 안에서 유튜브에 로그인하고 그 계정의 좋아요·재생목록·기록·추천을 가져온다.
/// 로그인 쿠키는 WebKit 저장소에만 두고 따로 복사해 저장하지 않는다. 비밀번호는 앱이 보지 않는다.
@MainActor
enum YTAccount {
    private static let loginKey = "ytLoggedIn"
    static var loggedIn: Bool {
        get { UserDefaults.standard.bool(forKey: loginKey) }
        set { UserDefaults.standard.set(newValue, forKey: loginKey) }
    }

    static func cookies() async -> [HTTPCookie] {
        let store = WKWebsiteDataStore.default()
        // 앱을 새로 켠 직후에는 저장소를 한 번 깨워야 쿠키가 읽힌다
        _ = await store.dataRecords(ofTypes: [WKWebsiteDataTypeCookies])
        var all = await store.httpCookieStore.allCookies()
        if signedIn(all) {
            CookieBackup.save(all)
        } else if loggedIn {
            // 재설치·강제 종료 뒤 WebKit 쿠키가 사라졌으면 키체인에 둔 것으로 되살린다
            for c in CookieBackup.load() { await store.httpCookieStore.setCookie(c) }
            all = await store.httpCookieStore.allCookies()
        }
        return all.filter { $0.domain.hasSuffix("youtube.com") }
    }

    private static func signedIn(_ all: [HTTPCookie]) -> Bool {
        all.contains { $0.domain.hasSuffix("youtube.com") && ($0.name == "SAPISID" || $0.name == "__Secure-3PAPISID") }
    }

    static func hasSession() async -> Bool {
        await cookies().contains { $0.name == "SAPISID" || $0.name == "__Secure-3PAPISID" }
    }

    static func signOut() async {
        loggedIn = false
        CookieBackup.clear()
        let store = WKWebsiteDataStore.default()
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    /// 본 영상을 내 계정 시청 기록에 남기기
    static func markWatched(_ id: String) async {
        let jar = await cookies()
        await InnerTube.markWatched(videoID: id, cookies: Dictionary(jar.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a }))
    }

    /// 여기서 본 지점을 내 계정에 알리기 (유튜브 앱·브라우저에서 이어 볼 수 있게)
    static func reportPosition(_ id: String, _ time: Double, _ duration: Double) async {
        guard loggedIn else { return }
        let jar = await cookies()
        await InnerTube.reportPosition(videoID: id, position: time, duration: duration,
                                       cookies: Dictionary(jar.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a }))
    }

    /// 시청 기록만 새로 받기 (다른 기기에서 본 것)
    static func history() async -> [Track]? { await pages("FEhistory", limit: 200)?.tracks }

    // MARK: 요청

    /// 이 영상/채널을 내 계정이 구독 중인지. body 는 ["videoId": …] (endpoint "next") 또는 ["browseId": …] ("browse")
    static func isSubscribed(_ endpoint: String, _ body: [String: Any]) async -> Bool? {
        guard let root = await post(body, endpoint) else { return nil }
        func find(_ o: Any) -> Bool? {
            if let d = o as? [String: Any] {
                if let b = d["subscribed"] as? Bool { return b }
                for v in d.values { if let b = find(v) { return b } }
            } else if let a = o as? [Any] {
                for v in a { if let b = find(v) { return b } }
            }
            return nil
        }
        return find(root)
    }

    /// 구독 / 구독 취소. 내 유튜브 계정에 그대로 반영된다
    static func setSubscribed(_ on: Bool, channelID: String) async -> Bool {
        await post(["channelIds": [channelID]], on ? "subscription/subscribe" : "subscription/unsubscribe") != nil
    }

    private static func post(_ body: [String: Any], _ endpoint: String = "browse") async -> [String: Any]? {
        let jar = await cookies()
        guard let sapisid = (jar.first { $0.name == "SAPISID" } ?? jar.first { $0.name == "__Secure-3PAPISID" })?.value else { return nil }
        let origin = "https://www.youtube.com"
        let ts = Int(Date().timeIntervalSince1970)
        let hash = Insecure.SHA1.hash(data: Data("\(ts) \(sapisid) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
        var b = body
        b["context"] = ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": ytHL, "gl": "KR"]]
        var req = URLRequest(url: URL(string: "\(origin)/youtubei/v1/\(endpoint)?prettyPrint=false")!, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue(origin, forHTTPHeaderField: "X-Origin")
        req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        req.setValue(jar.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    /// 한 목록(browse) 전체. 이어지는 묶음은 limit 까지 따라간다.
    private static func pages(_ browseID: String, limit: Int) async -> (tracks: [Track], lists: [YTPlaylist])? {
        guard let first = await post(["browseId": browseID]) else { return nil }
        var tracks: [Track] = [], lists: [YTPlaylist] = []
        var root: [String: Any]? = first
        var rounds = 0
        var percents: [String: Double] = [:]
        while let r = root, rounds < 15 {
            rounds += 1
            if browseID == "FEhistory" { percents.merge(InnerTube.resumePercents(in: r)) { a, _ in a } }
            var next: String?
            parse(r, &tracks, &lists, &next)
            guard tracks.count < limit, let n = next else { break }
            root = await post(["continuation": n])
        }
        if browseID == "FEhistory" {
            // 유튜브 앱·브라우저에서 보던 지점을 이어 보기에 합친다
            let durations = Dictionary(tracks.compactMap { t in t.duration.map { (t.id, $0) } }, uniquingKeysWith: { a, _ in a })
            VideoResume.mergeRemote(percents, durations: durations)
        }
        var seen = Set<String>(), seenL = Set<String>()
        return (Array(tracks.filter { seen.insert($0.id).inserted }.prefix(limit)), lists.filter { seenL.insert($0.id).inserted })
    }

    struct Snapshot {
        var recommended: [Track] = [], history: [Track] = [], liked: [Track] = []
        var playlists: [YTPlaylist] = []
        var tracks: [String: [Track]] = [:]
    }

    /// nil = 로그인이 풀렸거나 네트워크 실패
    static func fetch() async -> Snapshot? {
        guard let liked = await pages("VLLL", limit: 1000) else { return nil }
        var s = Snapshot()
        s.liked = liked.tracks
        s.history = await pages("FEhistory", limit: 200)?.tracks ?? []
        s.recommended = await pages("FEwhat_to_watch", limit: 60)?.tracks ?? []
        let lists = await pages("FEplaylist_aggregation", limit: 100)?.lists ?? []
        // 좋아요(LL)·나중에 볼 동영상(WL)·믹스(RD)는 뺀다
        s.playlists = lists.filter { $0.id != "LL" && $0.id != "WL" && !$0.id.hasPrefix("RD") }
        for p in s.playlists.prefix(30) {
            if let t = await pages("VL" + p.id, limit: 300)?.tracks { s.tracks[p.id] = t }
        }
        return s
    }

    // MARK: 응답 읽기

    private static func text(_ o: Any?) -> String {
        guard let o = o as? [String: Any] else { return "" }
        if let s = o["simpleText"] as? String { return s }
        if let s = o["content"] as? String { return s }
        return (o["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
    }

    private static func firstString(_ o: Any, key: String) -> String? {
        if let d = o as? [String: Any] {
            if let s = d[key] as? String { return s }
            for v in d.values { if let s = firstString(v, key: key) { return s } }
        } else if let a = o as? [Any] {
            for v in a { if let s = firstString(v, key: key) { return s } }
        }
        return nil
    }

    private static func thumb(_ o: Any) -> String? {
        if let d = o as? [String: Any] {
            if let a = (d["thumbnails"] ?? d["sources"]) as? [[String: Any]], let u = a.last?["url"] as? String { return u.hasPrefix("//") ? "https:" + u : u }
            for v in d.values { if let u = thumb(v) { return u } }
        } else if let a = o as? [Any] {
            for v in a { if let u = thumb(v) { return u } }
        }
        return nil
    }

    private static func track(_ id: String, _ title: String, _ channel: String, _ length: String) -> Track {
        let artist = channel.hasSuffix(" - Topic") ? String(channel.dropLast(8)) : channel
        return Track(id: id, title: title, artist: artist, duration: YouTubeSearch.parseLength(length), channel: channel)
    }

    private static func parse(_ o: Any, _ tracks: inout [Track], _ lists: inout [YTPlaylist], _ next: inout String?) {
        if let a = o as? [Any] { for v in a { parse(v, &tracks, &lists, &next) }; return }
        guard let d = o as? [String: Any] else { return }
        if let v = (d["playlistVideoRenderer"] ?? d["videoRenderer"] ?? d["compactVideoRenderer"]) as? [String: Any],
           let id = v["videoId"] as? String {
            let ch = text(v["shortBylineText"] ?? v["ownerText"] ?? v["longBylineText"])
            tracks.append(track(id, text(v["title"]), ch, text(v["lengthText"])))
            return
        }
        if let l = d["lockupViewModel"] as? [String: Any], let id = l["contentId"] as? String {
            let type = l["contentType"] as? String ?? ""
            let m = (l["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
            let title = text(m?["title"])
            if type.contains("VIDEO") {
                let rows = ((m?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any])?["metadataRows"] as? [[String: Any]] ?? []
                let ch = (rows.first?["metadataParts"] as? [[String: Any]])?.first.map { text($0["text"]) } ?? ""
                let badge = firstString(l["contentImage"] ?? [:], key: "text") ?? ""
                tracks.append(track(id, title, ch, badge))
            } else if type.contains("PLAYLIST") {
                let badge = firstString(l["contentImage"] ?? [:], key: "text") ?? ""
                lists.append(YTPlaylist(id: id, title: title, thumbnail: thumb(l["contentImage"] ?? [:]), count: Int(badge.filter(\.isNumber))))
            }
            return
        }
        if let p = (d["gridPlaylistRenderer"] ?? d["playlistRenderer"]) as? [String: Any], let id = p["playlistId"] as? String {
            lists.append(YTPlaylist(id: id, title: text(p["title"]), thumbnail: thumb(p["thumbnail"] ?? p["thumbnails"] ?? [:]), count: nil))
            return
        }
        if let c = d["continuationItemRenderer"] as? [String: Any] {
            next = firstString(c, key: "token") ?? next
            return
        }
        for v in d.values { parse(v, &tracks, &lists, &next) }
    }
}

// MARK: 화면

private struct LoginWeb: UIViewRepresentable {
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }
    func makeUIView(context: Context) -> WKWebView {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .default()
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = context.coordinator
        w.load(URLRequest(url: URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fm.youtube.com%2F")!))
        return w
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let done: () -> Void
        private var finished = false
        init(done: @escaping () -> Void) { self.done = done }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !finished, webView.url?.host()?.hasSuffix("youtube.com") == true else { return }
            Task { @MainActor in
                guard !finished, await YTAccount.hasSession() else { return }
                finished = true
                done()
            }
        }
    }
}

struct YTAccountView: View {
    @Environment(Store.self) private var store
    @State private var showLogin = false
    @State private var askClean = false
    @State private var loggedIn = YTAccount.loggedIn

    var body: some View {
        List {
            if loggedIn {
                Section(store.ytStatus ?? L("유튜브에 로그인돼 있어요", "Signed in to YouTube")) {
                    Button(store.ytSyncing ? L("가져오는 중…", "Syncing…") : L("지금 새로 가져오기", "Sync Now")) {
                        Task { await store.syncYouTube() }
                    }.disabled(store.ytSyncing)
                    Button(L("로그아웃", "Sign Out"), role: .destructive) {
                        Task { await YTAccount.signOut(); store.clearYouTube(); loggedIn = false }
                    }
                }
            } else {
                Section {
                    Button(L("유튜브 로그인", "Sign in to YouTube")) { showLogin = true }
                } footer: {
                    Text(L("저장한 암호는 키보드 위 자동 채우기로 넣을 수 있어요. 암호는 앱에 저장되지 않아요.",
                           "Use AutoFill above the keyboard for saved passwords. The app never stores your password."))
                }
            }
        }
        .navigationTitle(L("유튜브 계정", "YouTube Account"))
        .sheet(isPresented: $showLogin) {
            NavigationStack {
                LoginWeb {
                    showLogin = false
                    YTAccount.loggedIn = true
                    Task { _ = await YTAccount.cookies() }   // 새 로그인 쿠키를 바로 보관
                    loggedIn = true
                    if store.hasMacData { askClean = true } else { Task { await store.syncYouTube() } }
                }
                .ignoresSafeArea(edges: .bottom)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L("닫기", "Close")) { showLogin = false } } }
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .alert(L("맥에서 가져온 기록을 지울까요?", "Remove data copied from the Mac?"), isPresented: $askClean) {
            Button(L("지우고 내 계정만 보기", "Remove, show only my account"), role: .destructive) {
                store.removeMacData()
                Task { await store.syncYouTube() }
            }
            Button(L("남겨 두기", "Keep"), role: .cancel) { Task { await store.syncYouTube() } }
        } message: {
            Text(L("스포티파이 목록, 즐겨찾기, 재생 기록처럼 다른 사람 맥에서 담아 온 것이 지워져요. 이 폰에서 직접 추가한 것은 남아요.",
                   "Spotify lists, favorites and history copied from a Mac are removed. Things added on this phone stay."))
        }
    }
}

/// 유튜브 로그인 쿠키를 이 기기의 키체인에만 보관한다 (밖으로 나가지 않는다)
private enum CookieBackup {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "haru.youtube.cookies", kSecAttrAccount as String: "session"]
    }
    static func save(_ cookies: [HTTPCookie]) {
        let list: [[String: Any]] = cookies.filter { $0.domain.hasSuffix("youtube.com") || $0.domain.hasSuffix("google.com") }.map { c in
            var d: [String: Any] = ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path, "secure": c.isSecure]
            if let e = c.expiresDate { d["expires"] = e }
            return d
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0) else { return }
        let value: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if SecItemUpdate(query as CFDictionary, value as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query.merging(value) { $1 } as CFDictionary, nil)
        }
    }
    static func load() -> [HTTPCookie] {
        var out: CFTypeRef?
        let q = query.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            var p: [HTTPCookiePropertyKey: Any] = [:]
            p[.name] = d["name"]; p[.value] = d["value"]; p[.domain] = d["domain"]; p[.path] = d["path"]
            if d["secure"] as? Bool == true { p[.secure] = "TRUE" }
            p[.expires] = d["expires"]
            return HTTPCookie(properties: p)
        }
    }
    static func clear() { SecItemDelete(query as CFDictionary) }
}
