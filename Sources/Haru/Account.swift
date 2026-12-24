import Foundation
import Observation
import CryptoKit

/// 내 유튜브 계정 (웨일의 유튜브 로그인 상태를 yt-dlp가 직접 읽어 쓴다. 예전 방식: 내보낸 cookies.txt)
/// 추천 피드 · 시청 기록 · 좋아요 표시한 동영상 · 내 재생목록을 읽기만 한다. (시청 기록에 남기지 않음)
struct YTPlaylist: Identifiable, Codable, Hashable {
    let id: String
    let title: String
    let thumbnail: String?
    let count: Int?
}

@MainActor @Observable
final class YouTubeAccount {
    static let shared = YouTubeAccount()

    var recommended: [Track] = []
    var history: [Track] = []
    var liked: [Track] = []
    var playlists: [YTPlaylist] = []
    var loading = false
    var error: String?
    private(set) var lastFetch: Date?
    private(set) var lastHome: Date?
    private(set) var homeLoading = false
    private(set) var connected = false

    /// 쿠키 파일은 앱 데이터 폴더 안에 나만 읽을 수 있게 둔다. yt-dlp가 갱신된 쿠키를 여기에 다시 써 준다.
    static let cookieFile = AppPaths.support.appendingPathComponent("youtube_cookies.txt")
    private let cacheFile = AppPaths.support.appendingPathComponent("youtube_account.json")

    private struct Cache: Codable {
        var recommended: [Track], history: [Track], liked: [Track], playlists: [YTPlaylist], lastFetch: Date?
    }

    /// 로그인 정보를 읽어 올 브라우저 (yt-dlp 이름)
    struct Browser: Identifiable, Hashable {
        let id: String        // yt-dlp 이름
        let name: String      // 화면 이름
        let app: String       // /Applications 안 앱 이름
    }
    static let allBrowsers: [Browser] = [
        .init(id: "chrome", name: "Chrome", app: "Google Chrome.app"),
        .init(id: "safari", name: "Safari", app: "Safari.app"),
        .init(id: "whale", name: "웨일", app: "Whale.app"),
        .init(id: "edge", name: "Edge", app: "Microsoft Edge.app"),
        .init(id: "brave", name: "Brave", app: "Brave Browser.app"),
        .init(id: "firefox", name: "Firefox", app: "Firefox.app"),
        .init(id: "vivaldi", name: "Vivaldi", app: "Vivaldi.app"),
        .init(id: "opera", name: "Opera", app: "Opera.app"),
        .init(id: "chromium", name: "Chromium", app: "Chromium.app"),
    ]
    /// 이 맥에 깔린 브라우저만
    static var installedBrowsers: [Browser] {
        allBrowsers.filter { b in
            b.id == "safari" || ["/Applications", NSHomeDirectory() + "/Applications"].contains { FileManager.default.fileExists(atPath: $0 + "/" + b.app) }
        }
    }

    /// 브라우저에서 직접 읽기 (cookies.txt 를 내보낼 필요 없고, 브라우저에서 로그아웃하지 않는 한 만료되지 않는다)
    var browser: String? {
        get { UserDefaults.standard.string(forKey: "ytCookieBrowser") ?? (UserDefaults.standard.bool(forKey: "ytCookiesFromWhale") ? "whale" : nil) }
        set { UserDefaults.standard.set(newValue, forKey: "ytCookieBrowser"); UserDefaults.standard.set(false, forKey: "ytCookiesFromWhale") }
    }
    var fromBrowser: Bool { browser != nil }
    var browserName: String { Self.allBrowsers.first { $0.id == browser }?.name ?? browser ?? "" }
    /// 웨일 모드에서도 yt-dlp에는 파일로 넘긴다: 새로고침마다 웨일에서 유튜브·구글 쿠키만 뽑아 쓴다.
    /// (웨일이 일부 쿠키를 자체 방식(w12)으로 암호화해서, --cookies-from-browser whale 을 그대로 쓰면
    ///  yt-dlp가 "cannot use a string pattern on a bytes-like object" 로 죽는다)
    private var cookieArgs: [String] { ["--cookies", Self.cookieFile.path] }

    private static let exportScript = #"""
import sys, http.cookiejar
from yt_dlp.cookies import extract_cookies_from_browser
class L:
    def debug(self, *a, **k): pass
    def info(self, *a, **k): pass
    def warning(self, m, *a, **k): print(m, file=sys.stderr)
    def error(self, m, *a, **k): print(m, file=sys.stderr)
jar = extract_cookies_from_browser(sys.argv[2], logger=L())
out = http.cookiejar.MozillaCookieJar(sys.argv[1])
n = 0
for c in jar:
    d = c.domain.lstrip('.')
    if not isinstance(c.value, str): continue
    if d.endswith('youtube.com') or d.endswith('google.com') or d == 'youtu.be':
        out.set_cookie(c); n += 1
if n == 0:
    print('no youtube cookies in browser: sign in required', file=sys.stderr); sys.exit(2)
out.save(ignore_discard=True, ignore_expires=True)
"""#

    /// 브라우저 → cookies.txt (yt-dlp 안의 파이썬으로 실행해서 쿠키 해독 코드를 그대로 쓴다)
    private func exportBrowserCookies() async throws {
        guard let bin = YTDLP.binary,
              let first = (try? String(contentsOfFile: bin, encoding: .utf8))?.split(separator: "\n").first,
              first.hasPrefix("#!") else { throw NSError(domain: "yt", code: 1, userInfo: [NSLocalizedDescriptionKey: "yt-dlp를 찾지 못했어요."]) }
        let python = String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        let dest = Self.cookieFile.path
        let script = Self.exportScript
        let which = browser ?? "chrome"
        let (status, err): (Int32, String) = await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: python)
            p.arguments = ["-c", script, dest, which]
            let pipe = Pipe()
            p.standardError = pipe
            p.standardOutput = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch { return (-1, error.localizedDescription) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        }.value
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest)
        if status != 0 {
            let last = err.split(separator: "\n").last.map(String.init) ?? "브라우저 로그인 정보를 읽지 못했어요."
            throw NSError(domain: "yt", code: Int(status), userInfo: [NSLocalizedDescriptionKey: last])
        }
    }

    private init() {
        // cookies.txt 로 연결해 두었던 경우 → 웨일에서 직접 읽는 방식으로 옮기고, 복사해 둔 쿠키 파일은 지운다
        if UserDefaults.standard.object(forKey: "ytCookiesFromWhale") == nil, UserDefaults.standard.string(forKey: "ytCookieBrowser") == nil,
           FileManager.default.fileExists(atPath: Self.cookieFile.path) {
            UserDefaults.standard.set(true, forKey: "ytCookiesFromWhale")
            try? FileManager.default.removeItem(at: Self.cookieFile)
        }
        connected = browser != nil || FileManager.default.fileExists(atPath: Self.cookieFile.path)
        if connected, let d = try? Data(contentsOf: cacheFile), let c = try? JSONDecoder().decode(Cache.self, from: d) {
            recommended = c.recommended; history = c.history; liked = c.liked; playlists = c.playlists; lastFetch = c.lastFetch
        }
    }

    /// 좋아요 표시한 동영상 중 노래 (취향·믹스에 반영)
    var likedMusic: [Track] { liked.filter(YTDLP.isMusic) }

    // MARK: 연결

    func connect(from url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let text = try String(contentsOf: url, encoding: .utf8)
        // 넷스케이프 쿠키 형식이고 유튜브 로그인 쿠키가 들어 있는지
        let lines = text.split(separator: "\n").filter { !$0.hasPrefix("#") || $0.hasPrefix("#HttpOnly_") }
        let yt = lines.filter { $0.contains("youtube.com") }
        guard !yt.isEmpty else { throw YTError.failed("유튜브 쿠키가 없는 파일이에요. 유튜브 탭에서 내보낸 cookies.txt를 골라 주세요.") }
        guard yt.contains(where: { $0.contains("SID") }) else {
            throw YTError.failed("로그인 쿠키가 없어요. 브라우저에서 유튜브에 로그인한 상태로 다시 내보내 주세요.")
        }
        let fm = FileManager.default
        try? fm.removeItem(at: Self.cookieFile)
        fm.createFile(atPath: Self.cookieFile.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
        browser = nil
        connected = true
        error = nil
        Task { await refresh(force: true) }
    }

    /// 브라우저에서 직접 읽기로 연결 (크롬 계열은 처음 한 번 macOS가 ‘… Safe Storage’ 키체인 접근을 물어본다)
    func connect(browser b: String) {
        browser = b
        try? FileManager.default.removeItem(at: Self.cookieFile)
        connected = true
        error = nil
        Task { await refresh(force: true) }
    }

    func disconnect() {
        browser = nil
        try? FileManager.default.removeItem(at: Self.cookieFile)
        try? FileManager.default.removeItem(at: cacheFile)
        connected = false
        recommended = []; history = []; liked = []; playlists = []; lastFetch = nil; error = nil
    }

    // MARK: 불러오기

    /// 너무 자주 부르면 유튜브가 막을 수 있어서 3시간에 한 번만 (새로고침 버튼은 강제)
    func refresh(force: Bool = false) async {
        guard connected, !loading else { return }
        if !force, let l = lastFetch, Date().timeIntervalSince(l) < 3 * 3600 { return }
        loading = true
        error = nil
        defer { loading = false }
        // 쿠키 파일을 yt-dlp가 다시 쓰기 때문에 한 번에 하나씩
        do {
            if fromBrowser { try await exportBrowserCookies() }
            recommended = try await fetch(":ytrec", limit: 40)
            history = try await fetch(":ythistory", limit: 40)
            Task { await syncResume() }
            liked = try await fetch("https://www.youtube.com/playlist?list=LL", limit: 200)
            playlists = (try? await fetchPlaylists()) ?? playlists
            lastFetch = Date()
            lastHome = Date()
            save()
        } catch {
            let msg = error.localizedDescription
            let low = msg.lowercased()
            let b = browserName
            if browser == "safari", low.contains("operation not permitted") || low.contains("permission") {
                self.error = "Safari 로그인 정보를 읽으려면 권한이 필요해요. 시스템 설정 › 개인정보 보호 및 보안 › 전체 디스크 접근 권한에서 Haru 를 켠 뒤, 앱을 다시 열고 새로고침을 눌러 주세요."
            } else if fromBrowser, low.contains("keyring") || low.contains("keychain") || low.contains("safe storage") || low.contains("decrypt") {
                self.error = "\(b) 로그인 정보를 읽지 못했어요. 키체인 창이 뜨면 ‘항상 허용’을 눌러 주세요. 그다음 새로고침을 누르면 돼요."
            } else if fromBrowser, low.contains("sign in required") {
                self.error = "\(b)에 유튜브 로그인 정보가 없어요. \(b)에서 youtube.com 에 로그인한 뒤 새로고침을 눌러 주세요."
            } else if fromBrowser, low.contains("could not find") || low.contains("no such file") {
                self.error = "\(b) 브라우저 데이터를 찾지 못했어요. \(b)를 한 번 이상 실행해서 유튜브에 로그인했는지 확인해 주세요."
            } else if low.contains("sign in") || low.contains("login") || low.contains("cookies") || low.contains("not a bot") {
                self.error = fromBrowser
                    ? "유튜브 로그인이 필요해요. \(b)에서 youtube.com 에 로그인한 뒤 새로고침을 눌러 주세요."
                    : "로그인 정보가 만료됐어요. cookies.txt를 다시 내보내 연결해 주세요."
            } else {
                self.error = msg
            }
        }
    }

    /// 유튜브 탭을 열 때마다 추천만 가볍게 새로 받는다 (시청 기록·좋아요는 3시간에 한 번). 45초 안에는 다시 안 받는다.
    func refreshHome(force: Bool = false) async {
        guard connected, !loading, !homeLoading else { return }
        if !force, let l = lastHome, Date().timeIntervalSince(l) < 45 { return }
        homeLoading = true
        defer { homeLoading = false }
        if fromBrowser, !FileManager.default.fileExists(atPath: Self.cookieFile.path) { try? await exportBrowserCookies() }
        if let r = try? await fetch(":ytrec", limit: 40), !r.isEmpty {
            recommended = r
            lastHome = Date()
            save()
        }
    }

    func playlistTracks(_ p: YTPlaylist) async -> [Track] {
        if fromBrowser, !FileManager.default.fileExists(atPath: Self.cookieFile.path) { try? await exportBrowserCookies() }
        return (try? await fetch("https://www.youtube.com/playlist?list=\(p.id)", limit: 300)) ?? []
    }

    private func fetch(_ target: String, limit: Int) async throws -> [Track] {
        let out = try await YTDLP.run(cookieArgs + ["--flat-playlist", "-J", "--no-warnings",
                                       "--playlist-end", "\(limit)", target])
        return YTDLP.parseEntries(out)
    }

    private func fetchPlaylists() async throws -> [YTPlaylist] {
        let out = try await YTDLP.run(cookieArgs + ["--flat-playlist", "-J", "--no-warnings",
                                       "https://www.youtube.com/feed/playlists"])
        guard let d = out.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let es = root["entries"] as? [[String: Any]] else { return [] }
        return es.compactMap { e in
            guard let id = e["id"] as? String, id.count > 11, let title = e["title"] as? String else { return nil }
            let thumbs = e["thumbnails"] as? [[String: Any]]
            let thumb = thumbs?.last?["url"] as? String
            let count = (e["playlist_count"] as? Int) ?? (e["video_count"] as? Int)
            return YTPlaylist(id: id, title: title, thumbnail: thumb, count: count)
        }
    }

    private func save() {
        let c = Cache(recommended: recommended, history: history, liked: liked, playlists: playlists, lastFetch: lastFetch)
        if let d = try? JSONEncoder().encode(c) { try? d.write(to: cacheFile, options: .atomic) }
    }

    // MARK: 시청 기록 (아이폰·아이패드와 같이 본다)

    /// 로그인 쿠키 (cookies.txt 에서)
    private var cookieValues: [String: String] {
        guard let raw = try? String(contentsOf: Self.cookieFile, encoding: .utf8) else { return [:] }
        var cookies: [String: String] = [:]
        for line in raw.split(separator: "\n") {
            var l = String(line)
            if l.hasPrefix("#HttpOnly_") { l.removeFirst(10) } else if l.hasPrefix("#") { continue }
            let f = l.components(separatedBy: "\t")
            guard f.count >= 7, f[0].contains("youtube.com") || f[0].contains("google.com") else { continue }
            cookies[f[5]] = f[6]
        }
        return cookies
    }

    /// 본 영상을 내 계정 시청 기록에 남기기
    func markWatched(_ t: Track) async {
        guard connected else { return }
        history.removeAll { $0.id == t.id }
        history.insert(t, at: 0)
        await InnerTube.markWatched(videoID: t.id, cookies: cookieValues)
    }

    @ObservationIgnored private var lastHistory = Date.distantPast
    /// 새로 받은 시청 기록을 보관함 '최근 재생'에 합치는 함수 (앱이 정해 준다)
    @ObservationIgnored var onHistory: (([Track]) -> Void)?

    /// 시청 기록만 새로 받기. minGap 안에 이미 받았으면 건너뛴다 (브라우저에서 방금 본 영상이 바로 보이도록 화면을 열 때마다 부른다)
    func refreshHistory(minGap: TimeInterval = 0) async {
        guard connected, !loading, Date().timeIntervalSince(lastHistory) >= minGap else { return }
        loading = true
        defer { loading = false }
        lastHistory = Date()
        // 브라우저 로그인 쿠키는 가끔 바뀐다 → 30분 넘게 묵었으면 다시 읽어 온다
        if fromBrowser,
           let m = (try? FileManager.default.attributesOfItem(atPath: Self.cookieFile.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(m) > 1800 { try? await exportBrowserCookies() }
        if let h = try? await fetch(":ythistory", limit: 100), !h.isEmpty { history = h; save(); onHistory?(h) }
        await syncResume()
    }

    /// 유튜브 앱·브라우저에서 보던 지점을 가져와 이어 보기에 합친다
    func syncResume() async {
        guard connected else { return }
        let pct = await InnerTube.historyResume(cookies: cookieValues)
        let durations = Dictionary(history.compactMap { t in t.duration.map { (t.id, $0) } }, uniquingKeysWith: { a, _ in a })
        VideoResume.mergeRemote(pct, durations: durations)
    }

    /// Haru 에서 본 지점을 내 계정에 알리기
    func reportPosition(_ id: String, _ time: Double, _ duration: Double) async {
        guard connected else { return }
        await InnerTube.reportPosition(videoID: id, position: time, duration: duration, cookies: cookieValues)
    }

    // MARK: 좋아요 → 내 유튜브 계정에 반영

    /// 내 유튜브 계정의 '좋아요 표시한 동영상'에 추가/제거 (로그인돼 있을 때만)
    func syncLike(_ t: Track, liked: Bool) async {
        guard connected, t.id.count == 11,
              let raw = try? String(contentsOf: Self.cookieFile, encoding: .utf8) else { return }
        var cookies: [String: String] = [:]
        for line in raw.split(separator: "\n") {
            var l = String(line)
            if l.hasPrefix("#HttpOnly_") { l.removeFirst(10) } else if l.hasPrefix("#") { continue }
            let f = l.components(separatedBy: "\t")
            guard f.count >= 7, f[0].contains("youtube.com") || f[0].contains("google.com") else { continue }
            cookies[f[5]] = f[6]
        }
        guard let sid = cookies["SAPISID"] ?? cookies["__Secure-3PAPISID"] else { return }
        let ts = Int(Date().timeIntervalSince1970)
        let origin = "https://www.youtube.com"
        let hash = Insecure.SHA1.hash(data: Data("\(ts) \(sid) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/like/\(liked ? "like" : "removelike")?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue(origin, forHTTPHeaderField: "X-Origin")
        req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        req.setValue(cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        let body: [String: Any] = ["context": ["client": ["clientName": "WEB", "clientVersion": "2.20250101.00.00", "hl": ytHL, "gl": "KR"]],
                                   "target": ["videoId": t.id]]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 {
            if liked { if !self.liked.contains(where: { $0.id == t.id }) { self.liked.insert(t, at: 0) } }
            else { self.liked.removeAll { $0.id == t.id } }
        }
    }
}
