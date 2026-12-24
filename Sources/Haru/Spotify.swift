import Foundation
import Network
import CryptoKit
import AppKit
import Observation

/// 스포티파이 계정 연동 (내 재생목록 · 좋아요 표시한 곡).
/// 소리는 스포티파이가 아니라 유튜브 공식 음원으로 찾아서 튼다.
struct SPTrack: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let artists: [String]
    let album: String
    let durationMs: Int
    let image: String?

    var artistText: String { artists.joined(separator: ", ") }
    var durationText: String {
        let s = durationMs / 1000
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct SPPlaylist: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let image: String?
    let count: Int?
    let owner: String?
    /// 내가 만들었거나 공동 작업 중인 재생목록만 곡 목록을 볼 수 있다 (스포티파이 정책)
    let readable: Bool
}

enum SpotifyError: LocalizedError {
    case msg(String)
    var errorDescription: String? { if case .msg(let m) = self { return m }; return nil }
}

@MainActor @Observable
final class SpotifyAccount {
    static let shared = SpotifyAccount()

    static let port: UInt16 = 43821
    static let redirectURI = "http://127.0.0.1:43821/callback"
    static let likedID = "__liked__"
    static let scopes = "playlist-read-private playlist-read-collaborative user-library-read user-library-modify user-read-private"

    var clientID: String {
        didSet { UserDefaults.standard.set(clientID.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "spotifyClientID") }
    }
    private(set) var connected = false
    var userName: String?
    var playlists: [SPPlaylist] = []
    var liked: [SPTrack] = []
    var loading = false
    var loggingIn = false
    var error: String?
    private(set) var lastFetch: Date?

    /// 스포티파이 곡 id → 찾은 유튜브 음원 (못 찾으면 nil 로 기록)
    var matches: [String: Track] = [:]
    var missing: Set<String> = []
    @ObservationIgnored private var inflight: [String: Task<Track?, Never>] = [:]
    @ObservationIgnored private var playlistCache: [String: [SPTrack]] = [:]
    @ObservationIgnored private var resolving = 0
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []

    private struct Token: Codable { var access: String; var refresh: String; var expiry: Date; var scope: String? }
    private var token: Token?
    private let tokenFile = AppPaths.support.appendingPathComponent("spotify_token.json")
    private let cacheFile = AppPaths.support.appendingPathComponent("spotify.json")
    private let matchFile = AppPaths.support.appendingPathComponent("spotify_matches.json")

    private struct Cache: Codable { var userName: String?; var playlists: [SPPlaylist]; var liked: [SPTrack]; var lastFetch: Date? }

    private init() {
        clientID = UserDefaults.standard.string(forKey: "spotifyClientID") ?? ""
        if let d = try? Data(contentsOf: tokenFile), let t = try? JSONDecoder().decode(Token.self, from: d) {
            token = t
            connected = true
        }
        if connected, let d = try? Data(contentsOf: cacheFile), let c = try? JSONDecoder().decode(Cache.self, from: d) {
            userName = c.userName; playlists = c.playlists; liked = c.liked; lastFetch = c.lastFetch
        }
        if let d = try? Data(contentsOf: matchFile), let m = try? JSONDecoder().decode([String: Track].self, from: d) {
            let fix = AppPaths.matchFixes
            matches = m.mapValues { fix[$0.id] ?? $0 }
            // 영어 버전 음원으로 잘못 맞춰진 곡은 기억에서 지워 다시 찾게 한다
            matches = matches.filter { !["70F5Bq8kPLg"].contains($0.value.id) }
        }
        InnerTube.noHistory = Set(matches.values.map(\.id))
    }

    // MARK: 로그인 (PKCE + 127.0.0.1 콜백)

    func login() async {
        let cid = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty else { error = "Client ID를 먼저 넣어 주세요."; return }
        guard !loggingIn else { return }
        loggingIn = true
        error = nil
        defer { loggingIn = false }

        let verifier = Self.randomString(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomString(16)
        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: cid),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "state", value: state),
            .init(name: "scope", value: Self.scopes),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
        ]
        do {
            let server = CallbackServer(port: Self.port)
            try server.start()
            NSWorkspace.shared.open(c.url!)
            let query = try await server.waitForCallback(timeout: 300)
            if let e = query["error"] { throw SpotifyError.msg(e == "access_denied" ? "로그인을 취소했어요." : "스포티파이 오류: \(e)") }
            guard query["state"] == state, let code = query["code"] else { throw SpotifyError.msg("로그인 응답이 이상해요. 다시 시도해 주세요.") }
            let t = try await tokenRequest([
                "grant_type": "authorization_code", "code": code, "redirect_uri": Self.redirectURI,
                "client_id": cid, "code_verifier": verifier,
            ], oldRefresh: nil)
            token = t
            saveToken()
            connected = true
            NSApp.activate(ignoringOtherApps: true)
            await refresh(force: true)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func disconnect() {
        try? FileManager.default.removeItem(at: tokenFile)
        try? FileManager.default.removeItem(at: cacheFile)
        token = nil
        connected = false
        userName = nil; playlists = []; liked = []; lastFetch = nil; error = nil
        playlistCache = [:]
    }

    private func tokenRequest(_ form: [String: String], oldRefresh: String?) async throws -> Token {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)
        let (d, r) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        guard (r as? HTTPURLResponse)?.statusCode == 200, let access = obj["access_token"] as? String else {
            let e = obj["error"] as? String ?? "unknown"
            if e == "invalid_grant" { throw SpotifyError.msg("로그인이 만료됐어요. 다시 로그인해 주세요.") }
            if e == "invalid_client" { throw SpotifyError.msg("Client ID가 맞지 않아요.") }
            throw SpotifyError.msg("토큰을 받지 못했어요 (\(e)).")
        }
        let refresh = obj["refresh_token"] as? String ?? oldRefresh ?? ""
        let exp = (obj["expires_in"] as? Double) ?? (obj["expires_in"] as? Int).map(Double.init) ?? 3600
        return Token(access: access, refresh: refresh, expiry: Date().addingTimeInterval(exp - 60), scope: obj["scope"] as? String)
    }

    private func saveToken() {
        guard let t = token, let d = try? JSONEncoder().encode(t) else { return }
        try? FileManager.default.removeItem(at: tokenFile)
        FileManager.default.createFile(atPath: tokenFile.path, contents: d, attributes: [.posixPermissions: 0o600])
    }

    private func accessToken(forceRefresh: Bool = false) async throws -> String {
        guard var t = token else { throw SpotifyError.msg("로그인이 필요해요.") }
        if forceRefresh || t.expiry < Date() {
            do {
                t = try await tokenRequest(["grant_type": "refresh_token", "refresh_token": t.refresh, "client_id": clientID],
                                           oldRefresh: t.refresh)
            } catch {
                if error.localizedDescription.contains("만료") { disconnect() }
                throw error
            }
            if t.scope == nil { t.scope = token?.scope }
            token = t
            saveToken()
        }
        return t.access
    }

    // MARK: API

    private func get(_ url: String) async throws -> [String: Any] {
        let d = try await request("GET", url)
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
    }

    private func request(_ method: String, _ url: String) async throws -> Data {
        guard let u = URL(string: url.hasPrefix("http") ? url : "https://api.spotify.com/v1" + url) else { throw SpotifyError.msg("주소 오류") }
        for attempt in 0..<3 {
            var req = URLRequest(url: u, timeoutInterval: 20)
            req.httpMethod = method
            req.setValue("Bearer \(try await accessToken(forceRefresh: attempt == 1))", forHTTPHeaderField: "Authorization")
            let (d, r) = try await URLSession.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200, 201, 204: return d
            case 401: continue
            case 429:
                let wait = Double((r as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 3
                if wait > 10 { throw SpotifyError.msg("스포티파이 요청 한도를 넘었어요. 잠시 후 다시 시도해 주세요.") }
                try await Task.sleep(for: .seconds(wait))
            case 403: throw SpotifyError.msg("403")
            default: throw SpotifyError.msg("스포티파이 응답 오류 (\(code))")
            }
        }
        throw SpotifyError.msg("스포티파이 인증에 실패했어요. 다시 로그인해 주세요.")
    }

    /// 페이지를 따라가며 전부 (최대 maxItems)
    private func paged(_ first: String, maxItems: Int) async throws -> [[String: Any]] {
        var out: [[String: Any]] = []
        var next: String? = first
        while let n = next, out.count < maxItems {
            let page = try await get(n)
            out += page["items"] as? [[String: Any]] ?? []
            next = page["next"] as? String
        }
        return out
    }

    func refresh(force: Bool = false) async {
        guard connected, !loading else { return }
        if !force, let l = lastFetch, Date().timeIntervalSince(l) < 3 * 3600 { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let me = try await get("/me")
            let myID = me["id"] as? String ?? ""
            userName = me["display_name"] as? String ?? myID
            let pls = try await paged("/me/playlists?limit=50", maxItems: 500)
            playlists = pls.compactMap { p in
                guard let id = p["id"] as? String, let name = p["name"] as? String else { return nil }
                let owner = p["owner"] as? [String: Any]
                let ownerID = owner?["id"] as? String
                let collab = p["collaborative"] as? Bool ?? false
                let images = p["images"] as? [[String: Any]]
                let countObj = (p["items"] as? [String: Any]) ?? (p["tracks"] as? [String: Any])
                return SPPlaylist(id: id, name: name, image: images?.first?["url"] as? String,
                                  count: countObj?["total"] as? Int, owner: owner?["display_name"] as? String,
                                  readable: ownerID == myID || collab)
            }
            liked = try await paged("/me/tracks?limit=50", maxItems: 3000).compactMap { Self.parseTrack($0["track"]) }
            playlistCache = [:]
            lastFetch = Date()
            saveCache()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func tracks(of p: SPPlaylist) async throws -> [SPTrack] {
        if p.id == Self.likedID { return liked }
        if let c = playlistCache[p.id] { return c }
        do {
            let items = try await paged("/playlists/\(p.id)/items?limit=50&additional_types=track", maxItems: 5000)
            let ts = items.compactMap { Self.parseTrack($0["item"] ?? $0["track"]) }
            playlistCache[p.id] = ts
            return ts
        } catch let SpotifyError.msg(m) where m == "403" {
            throw SpotifyError.msg("다른 사람이 만든 재생목록은 스포티파이 정책상 곡 목록을 볼 수 없어요. 내 재생목록으로 복사하면 보여요.")
        }
    }

    private static func parseTrack(_ any: Any?) -> SPTrack? {
        guard let t = any as? [String: Any], (t["type"] as? String ?? "track") == "track",
              let id = t["id"] as? String, let name = t["name"] as? String else { return nil }
        let artists = (t["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let album = t["album"] as? [String: Any]
        let images = album?["images"] as? [[String: Any]] ?? []
        // 가장 작은 것 중 300px 이상
        let img = images.sorted { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }
            .first { ($0["width"] as? Int ?? 0) >= 280 }?["url"] as? String ?? images.first?["url"] as? String
        return SPTrack(id: id, name: name, artists: artists, album: album?["name"] as? String ?? "",
                       durationMs: t["duration_ms"] as? Int ?? 0, image: img)
    }

    private func saveCache() {
        let c = Cache(userName: userName, playlists: playlists, liked: liked, lastFetch: lastFetch)
        if let d = try? JSONEncoder().encode(c) { try? d.write(to: cacheFile, options: .atomic) }
    }

    // MARK: 유튜브 음원 찾기

    /// 스포티파이 곡 → 유튜브 공식 음원 (결과는 저장해 두고 다시 쓰지 않는다)
    func youtubeTrack(for s: SPTrack) async -> Track? {
        if let m = matches[s.id] { return m }
        if missing.contains(s.id) { return nil }
        if let t = inflight[s.id] { return await t.value }
        let task = Task { () -> Track? in
            await acquireSlot()
            defer { releaseSlot() }
            return await Self.match(s)
        }
        inflight[s.id] = task
        let r = await task.value
        inflight[s.id] = nil
        if let r {
            matches[s.id] = r
            InnerTube.noHistory.insert(r.id)
            if let d = try? JSONEncoder().encode(matches) { try? d.write(to: matchFile, options: .atomic) }
        } else {
            missing.insert(s.id)
        }
        return r
    }

    /// 유튜브에서 사라진 영상으로 맞춰 둔 곡은 기억을 지워 다음에 다시 찾게 한다
    func forgetMatch(videoID: String) {
        let keys = matches.filter { $0.value.id == videoID }.map(\.key)
        guard !keys.isEmpty else { return }
        keys.forEach { matches[$0] = nil }
        if let d = try? JSONEncoder().encode(matches) { try? d.write(to: matchFile, options: .atomic) }
    }

    private func acquireSlot() async {
        if resolving < 3 { resolving += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func releaseSlot() {
        if waiters.isEmpty { resolving -= 1 } else { waiters.removeFirst().resume() }
    }

    nonisolated static func match(_ s: SPTrack) async -> Track? {
        let secs = Double(s.durationMs) / 1000
        let artist = s.artists.first ?? ""
        // 음원(Topic)은 길이가 거의 같아야 같은 버전, 일반 영상은 인트로·아웃트로가 있어 조금 넉넉하게
        func exact(_ d: Double?) -> Bool { guard let d, secs > 0 else { return true }; return abs(d - secs) <= max(6, secs * 0.04) }
        func close(_ d: Double?) -> Bool { guard let d, secs > 0 else { return true }; return abs(d - secs) <= max(20, secs * 0.12) }
        // 1) 공식 음원(Topic)
        let probe = Track(id: "spotify-\(s.id)", title: s.name, artist: s.artistText, duration: secs, channel: nil)
        // 언어 버전이 다르면("English Ver." 등) 같은 곡이 아니다: 스포티파이에 그 표시가 없는데 영상에만 있으면 거른다
        func langTag(_ x: String) -> String? {
            let l = x.lowercased()
            for (k, keys) in [("en", ["english ver", "eng ver", "english version", "(english)"]), ("ko", ["korean ver", "korean version", "한국어 ver", "한국어 버전"]),
                              ("ja", ["japanese ver", "japanese version", "일본어 ver", "일본어 버전"]), ("zh", ["chinese ver", "chinese version", "중국어 ver", "중국어 버전"])]
                where keys.contains(where: l.contains) { return k }
            return nil
        }
        let wantTag = langTag(s.name)
        if let t = await YTDLP.officialAudio(for: probe), exact(t.duration), langTag(t.title) == wantTag || langTag(t.title) == nil {
            return Track(id: t.id, title: s.name, artist: s.artistText, duration: t.duration, channel: t.channel)
        }
        // 2) 일반 검색: 길이가 맞고 노래인 것
        let q = "\(artist) \(s.name)"
        guard let found = try? await YTDLP.search(q) else { return nil }
        let akey = flatText(artist)
        // "Aria - Extended Ver." 처럼 " - " 뒤 꼬리표도 뗀다
        let nkey = flatText(s.name.replacingOccurrences(of: #"\s*[\(\[].*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+-\s+.*$"#, with: "", options: .regularExpression))
        let ok = found.filter { c in
            let f = flatText(c.title + (c.channel ?? ""))
            return close(c.duration) && (nkey.isEmpty || f.contains(nkey)) && (akey.isEmpty || f.contains(akey))
                && !YTDLP.looksNonMusic(c.title)
                && !(isKaraokeTitle(c.title) && !isKaraokeTitle(s.name))   // 노래방·커버 음원
        }
        let name = s.name
        // 본인 채널(공식 음원이 Topic 대신 공식 채널에 있는 가수도 있다) > 길이 일치 > 음원 > 나머지
        func score(_ c: Track) -> Int {
            let ch = flatText(c.channel ?? ""), low = c.title.lowercased()
            var s = 0
            if !akey.isEmpty, ch.contains(akey) { s += 4 }
            if exact(c.duration) { s += 3 }
            if c.isArtTrack, c.channel != "Release - Topic" { s += 2 }
            if (c.channel ?? "").lowercased().contains("official") { s += 1 }
            // 일본어 버전·일본어 자막 영상 (일본 노래면 다들 가나라 순위가 안 바뀐다)
            // (아티스트 이름만 가타카나인 "エスパ" 정도는 봐 준다)
            if c.title.unicodeScalars.filter({ (0x3040...0x30FF).contains($0.value) }).count > 4, !hasKana(name) { s -= 5 }
            if let t = langTag(c.title), t != wantTag { s -= 10 }
            // 가사 영상은 보통 음원을 그대로 써서 소리는 깨끗하다 → 살짝만 감점
            if ["가사", "lyrics", "lyric", "mp3"].contains(where: low.contains) { s -= 1 }
            if ["dance practice", "안무", "choreo", "fancam", "직캠", "relay", "reaction", "teaser", "challenge",
                "커버", "dance cover", "홈커밍", "축제", "festival", "무대", "대학", "university", "concert", "콘서트", "stage", "@"].contains(where: low.contains) { s -= 8 }
            if ["노래방", "karaoke", "1시간", "반주", " mr", "[mr", "(mr", "inst"].contains(where: low.contains)
                || ["노래방", "karaoke"].contains(where: ch.contains) { s -= 8 }
            // 뮤비는 인트로·대사·효과음이 섞인다. 특히 드라마 OST 뮤비·팬 편집본은 배우 대사가 들어간다
            let isMV = low.range(of: #"\bm/?v\b|music video|뮤직비디오|뮤비"#, options: .regularExpression) != nil
            if isMV { s -= 2 }
            if ["드라마", "drama", "ost mv", "full ver", "fmv", "편집", "교차", "episode"].contains(where: low.contains)
                || (isMV && low.range(of: #"^\s*[\[【]"#, options: .regularExpression) != nil && !low.hasPrefix("[mv]") && !low.hasPrefix("[m/v]") && !low.hasPrefix("[official")) { s -= 8 }
            // 재녹음·리믹스·라이브 등 다른 버전 (스포티파이 곡 이름에 없으면 크게 감점)
            let sname = name.lowercased()
            if ["'s version", "’s version", "re-record", "remix", "live", "sped up", "slowed", "cover", "acoustic", "visualizer", " 20 ", "remaster"]
                .contains(where: { low.contains($0) && !sname.contains($0.trimmingCharacters(in: .whitespaces)) }) { s -= 8 }
            return s
        }
        // 점수가 같으면 스포티파이 길이에 더 가까운 것
        guard let best = ok.max(by: { (score($0), -abs(($0.duration ?? 9999) - secs)) < (score($1), -abs(($1.duration ?? 9999) - secs)) }),
              score(best) >= 0 else { return nil }   // 커버·무대 영상밖에 없으면 차라리 못 찾음으로
        return Track(id: best.id, title: s.name, artist: s.artistText, duration: best.duration, channel: best.channel)
    }

    // MARK: 좋아요 동기화 (MusicGlass 하트 → 스포티파이 좋아요)

    var likeSync: Bool {
        get { UserDefaults.standard.object(forKey: "spotifyLikeSync") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "spotifyLikeSync"); likeSyncTick += 1 }
    }
    var likeSyncTick = 0
    /// 예전 로그인은 쓰기 권한이 없어서 다시 로그인해야 한다
    var canWriteLibrary: Bool { token?.scope?.contains("user-library-modify") ?? false }
    var syncNote: String?
    @ObservationIgnored private var reverse: [String: String] = {   // 유튜브 id → 스포티파이 id
        let f = AppPaths.support.appendingPathComponent("spotify_reverse.json")
        guard let d = try? Data(contentsOf: f) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: d)) ?? [:]
    }()

    func syncLike(_ t: Track, liked isLiked: Bool) async {
        guard connected, likeSync, canWriteLibrary else { return }
        guard let sid = await spotifyID(for: t) else {
            syncNote = "‘\(t.title)’을(를) 스포티파이에서 찾지 못해 좋아요를 반영하지 못했어요."
            return
        }
        do {
            _ = try await request(isLiked ? "PUT" : "DELETE", "/me/library?uris=spotify%3Atrack%3A\(sid)")
            syncNote = nil
            if isLiked {
                if !liked.contains(where: { $0.id == sid }),
                   let tr = try? Self.parseTrack(await get("/tracks/\(sid)")) {
                    liked.insert(tr, at: 0)
                }
            } else {
                liked.removeAll { $0.id == sid }
            }
            saveCache()
        } catch {
            syncNote = "스포티파이 좋아요 반영 실패: \(error.localizedDescription == "403" ? "권한이 없어요. 다시 로그인해 주세요." : error.localizedDescription)"
        }
    }

    /// 유튜브 곡 → 스포티파이 곡 id. 스포티파이에서 불러온 곡이면 그대로, 아니면 제목·가수·길이로 검색.
    /// 스포티파이 곡 id → 앨범아트 (재생목록을 열 때 모아 둔다)
    @ObservationIgnored var spImages: [String: String] = [:]

    /// 유튜브 곡의 스포티파이 앨범아트 (스포티파이에서 온 곡이면 이게 가장 정확하다)
    func spotifyImage(forYouTube id: String) -> String? {
        guard let sid = reverse[id] ?? matches.first(where: { $0.value.id == id })?.key else { return nil }
        return spImages[sid] ?? liked.first { $0.id == sid }?.image
    }

    func spotifyID(for t: Track) async -> String? {
        if let s = matches.first(where: { $0.value.id == t.id })?.key { return s }
        if let s = reverse[t.id] { return s }
        let title = Lyrics.cleanTitle(t.title)
        let artist = primaryArtist(t.artist)
        let core = flatText(title.replacingOccurrences(of: #"\s*[\(\[].*$"#, with: "", options: .regularExpression))
        let akey = flatText(artist)
        // 괄호 안 한글/영문 제목도 후보
        var cores: Set<String> = [core]
        let re = try! NSRegularExpression(pattern: #"[\(\[]([^\)\]]*)[\)\]]"#)
        for m in re.matches(in: title, range: NSRange(title.startIndex..., in: title)) {
            let inner = flatText(String(title[Range(m.range(at: 1), in: title)!]))
            if inner.count >= 2, !inner.hasPrefix("feat"), !inner.hasPrefix("prod") { cores.insert(inner) }
        }
        cores.remove("")
        guard !cores.isEmpty else { return nil }
        let plain = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        let queries = ["track:\(plain) artist:\(artist)", "\(plain) \(artist)", plain]
        for q in queries {
            guard let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let r = try? await get("/search?type=track&limit=10&q=\(enc)"),
                  let items = (r["tracks"] as? [String: Any])?["items"] as? [[String: Any]] else { continue }
            let pick = items.first { it in
                guard let name = it["name"] as? String else { return false }
                let n = flatText(name.replacingOccurrences(of: #"\s*[\(\[].*$"#, with: "", options: .regularExpression))
                guard cores.contains(n) || cores.contains(where: { n.count >= 3 && ($0.hasPrefix(n) || n.hasPrefix($0)) }) else { return false }
                let names = (it["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.map(flatText)
                let artistOK = !akey.isEmpty && names.contains { $0.contains(akey) || akey.contains($0) }
                let ms = it["duration_ms"] as? Int ?? 0
                let durOK = t.duration.map { abs(Double(ms) / 1000 - $0) <= 3 } ?? false
                // 가수 이름이 같거나(한글/영문이 달라도) 길이가 거의 같으면
                return artistOK ? (t.duration.map { abs(Double(ms) / 1000 - $0) <= 12 } ?? true) : durOK
            }
            if let id = pick?["id"] as? String {
                reverse[t.id] = id
                if let d = try? JSONEncoder().encode(reverse) {
                    try? d.write(to: AppPaths.support.appendingPathComponent("spotify_reverse.json"), options: .atomic)
                }
                return id
            }
        }
        return nil
    }

    // MARK: 도우미

    private static func randomString(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return String((0..<n).map { _ in chars.randomElement()! })
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private extension String {
    var formEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}

/// 로그인 콜백 한 번만 받는 아주 작은 HTTP 서버 (127.0.0.1 전용)
final class CallbackServer: @unchecked Sendable {
    private let port: UInt16
    private var listener: NWListener?
    private var continuation: CheckedContinuation<[String: String], Error>?
    private let lock = NSLock()

    init(port: UInt16) { self.port = port }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        params.allowLocalEndpointReuse = true
        let l: NWListener
        do { l = try NWListener(using: params) } catch {
            throw SpotifyError.msg("로그인 창구(포트 \(port))를 열지 못했어요.")
        }
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        l.start(queue: .global())
        listener = l
    }

    func waitForCallback(timeout: Double) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<[String: String], Error>) in
            lock.lock(); continuation = c; lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(.failure(SpotifyError.msg("로그인 시간이 지났어요. 다시 시도해 주세요.")))
            }
        }
    }

    private func finish(_ r: Result<[String: String], Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        guard let c else { return }
        listener?.cancel()
        c.resume(with: r)
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global())
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8),
                  let line = req.split(separator: "\r\n").first else { conn.cancel(); return }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[1].hasPrefix("/callback"),
                  let comps = URLComponents(string: "http://127.0.0.1" + parts[1]) else {
                let r = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: r.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            var q: [String: String] = [:]
            for i in comps.queryItems ?? [] { q[i.name] = i.value ?? "" }
            let ok = q["code"] != nil
            let body = """
            <!doctype html><html lang="ko"><meta charset="utf-8"><title>Haru</title>
            <body style="font-family:-apple-system;background:#111;color:#eee;display:flex;align-items:center;justify-content:center;height:100vh;margin:0">
            <div style="text-align:center"><h2>\(ok ? "스포티파이 연결 완료" : "연결하지 못했어요")</h2>
            <p>이 탭은 닫고 Haru로 돌아가세요.</p></div></body></html>
            """
            let bytes = Data(body.utf8)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(head.utf8) + bytes, completion: .contentProcessed { _ in conn.cancel() })
            self.finish(.success(q))
        }
    }
}
