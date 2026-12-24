import Foundation
import Observation

/// 맥에서 옮겨 온 데이터 + 아이폰에서 쌓이는 기록
@MainActor @Observable
final class Store {
    static let shared = Store()

    // 보관함 (맥 library.json 과 같은 모양으로 저장)
    var favorites: [Track] = []
    var recent: [Track] = []
    var plays: [String: Int] = [:]
    private var saved: [Track] = []
    private(set) var videoRecent: [Track] = []
    /// 이 앱에서 본 영상 기록 (최근 것이 앞)
    func addVideoRecent(_ t: Track) {
        videoRecent.removeAll { $0.id == t.id }
        videoRecent.insert(t, at: 0)
        if videoRecent.count > 200 { videoRecent.removeLast(videoRecent.count - 200) }
        saveLibrary()
        Task { await YTAccount.markWatched(t.id) }
    }

    // 스포티파이 (옮겨 온 것)
    var spotifyUser: String?
    var spotifyLiked: [SPTrack] = []
    var spotifyPlaylists: [SPPlaylist] = []
    var spotifyPlaylistTracks: [String: [SPTrack]] = [:]

    // 유튜브 계정 (옮겨 온 것)
    var ytRecommended: [Track] = []
    var ytFresh: [Track] = []          // 열 때마다 새로 받는 영상 (저장 안 함)
    var ytFreshLoading = false
    @ObservationIgnored private var ytFreshAt = Date.distantPast
    var ytHistory: [Track] = []
    var ytLiked: [Track] = []
    var ytPlaylists: [YTPlaylist] = []
    var ytPlaylistTracks: [String: [Track]] = [:]

    @ObservationIgnored var matches: [String: Track] = [:] {      // 스포티파이 id → 유튜브 음원
        didSet { InnerTube.noHistory = Set(matches.values.map(\.id)) }   // 스포티파이로 들은 곡은 유튜브 시청 기록에 남기지 않는다
    }
    @ObservationIgnored var swaps: [String: Track] = [:]          // 뮤비 id → 공식 음원
    @ObservationIgnored var art: [String: String] = [:]           // 유튜브 id → 앨범 아트
    /// 앨범아트를 새로 찾을 때마다 올려서 화면이 다시 그려지게 한다
    var artFound = 0
    @ObservationIgnored private var artAsked = Set<String>()
    @ObservationIgnored private var spImage: [String: String] = [:]
    @ObservationIgnored private var reverse: [String: String] = [:]

    private var dir: URL { AppPaths.support }
    private func url(_ n: String) -> URL { dir.appendingPathComponent(n) }

    private struct Lib: Codable {
        var favorites: [Track]; var recent: [Track]; var saved: [Track]
        var plays: [String: Int]?; var videoRecent: [Track]?
    }
    private struct SPCache: Codable { var userName: String?; var playlists: [SPPlaylist]; var liked: [SPTrack] }
    private struct YTCache: Codable {
        var recommended: [Track]?; var history: [Track]?; var liked: [Track]?; var playlists: [YTPlaylist]?
    }
    private struct Export: Codable {
        struct SP: Codable { let playlist: SPPlaylist; let tracks: [SPTrack] }
        struct YT: Codable { let playlist: YTPlaylist; let tracks: [Track] }
        var spotify: [SP]; var youtube: [YT]
    }

    init() {
        InnerTube.resumePusher = { id, t, d in await YTAccount.reportPosition(id, t, d) }
        importBundledData()
        refreshBundledSpotify()
        load()
    }

    /// 처음 켤 때 앱에 담아 온 맥 데이터를 데이터 폴더로 복사
    private func importBundledData() {
        let fm = FileManager.default
        guard !UserDefaults.standard.bool(forKey: "importedFromMac1"),
              let src = Bundle.main.url(forResource: "Data", withExtension: nil),
              let items = try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let dst = dir.appendingPathComponent(item.lastPathComponent)
            try? fm.removeItem(at: dst)
            try? fm.copyItem(at: item, to: dst)
        }
        UserDefaults.standard.set(true, forKey: "importedFromMac1")
    }

    /// 맥에서 새로 받은 스포티파이 좋아요 목록으로 한 번 갈아끼우기
    private func refreshBundledSpotify() {
        guard !UserDefaults.standard.bool(forKey: "removedMacData"), !UserDefaults.standard.bool(forKey: "spotifySnapshot2"),
              let src = Bundle.main.url(forResource: "Data", withExtension: nil)?.appendingPathComponent("spotify.json"),
              (try? Data(contentsOf: src)) != nil else { return }
        let dst = url("spotify.json")
        try? FileManager.default.removeItem(at: dst)
        try? FileManager.default.copyItem(at: src, to: dst)
        UserDefaults.standard.set(true, forKey: "spotifySnapshot2")
    }

    var spotifyRefreshing = false
    var spotifyStatus: String?

    /// 이 기기에서 로그인해 둔 토큰이 있는지 (없으면 새로고침 대신 로그인 버튼)
    var spotifyLoggedIn = false

    private struct SpotifyAuth: Codable { var client: String; var refresh: String }

    /// 로그인 화면에서 받은 코드를 이 기기의 토큰으로 바꾸고 바로 목록을 받는다
    func finishSpotifyLogin(code: String, verifier: String) async {
        guard let client = SpotifyLogin.clientID else { return }
        var form = URLComponents()
        form.queryItems = [.init(name: "grant_type", value: "authorization_code"), .init(name: "code", value: code),
                           .init(name: "redirect_uri", value: SpotifyLogin.redirectURI),
                           .init(name: "client_id", value: client), .init(name: "code_verifier", value: verifier)]
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let refresh = obj["refresh_token"] as? String,
              let data = try? JSONEncoder().encode(SpotifyAuth(client: client, refresh: refresh)),
              (try? data.write(to: url("spotify_auth.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
        else { spotifyStatus = L("로그인하지 못했어요. 다시 시도해 주세요", "Login failed, try again"); return }
        spotifyLoggedIn = true
        await refreshSpotify()
    }

    /// 스포티파이에서 좋아요 목록 다시 받기 (앱 데이터 폴더의 spotify_auth.json 필요)
    func refreshSpotify() async {
        guard !spotifyRefreshing else { return }
        spotifyRefreshing = true; defer { spotifyRefreshing = false }
        do {
            typealias Auth = SpotifyAuth
            let authURL = url("spotify_auth.json")
            var auth: Auth
            if let d = try? Data(contentsOf: authURL), let a = try? JSONDecoder().decode(Auth.self, from: d) { auth = a }
            else if let b = Bundle.main.url(forResource: "Data", withExtension: nil)?.appendingPathComponent("spotify_auth.json"),
                    let d = try? Data(contentsOf: b), let a = try? JSONDecoder().decode(Auth.self, from: d) { auth = a }
            else { spotifyLoggedIn = false; spotifyStatus = L("새로고침하려면 로그인해 주세요", "Log in to refresh"); return }
            spotifyLoggedIn = true
            var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = "grant_type=refresh_token&refresh_token=\(auth.refresh)&client_id=\(auth.client)".data(using: .utf8)
            let (d, _) = try await URLSession.shared.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
            guard let access = obj["access_token"] as? String else {
                if obj["error"] as? String == "invalid_grant" { try? FileManager.default.removeItem(at: authURL); spotifyLoggedIn = false }
                spotifyStatus = L("로그인이 만료됐어요", "Login expired"); return
            }
            if let r = obj["refresh_token"] as? String { auth.refresh = r; try? JSONEncoder().encode(auth).write(to: authURL, options: .atomic) }
            var out: [SPTrack] = []
            var next: String? = "https://api.spotify.com/v1/me/tracks?limit=50"
            while let n = next, out.count < 5000 {
                var r = URLRequest(url: URL(string: n)!, timeoutInterval: 20)
                r.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
                let (dd, resp) = try await URLSession.shared.data(for: r)
                guard (resp as? HTTPURLResponse)?.statusCode == 200,
                      let j = (try? JSONSerialization.jsonObject(with: dd)) as? [String: Any] else { spotifyStatus = L("불러오지 못했어요", "Fetch failed"); return }
                for it in j["items"] as? [[String: Any]] ?? [] { if let t = Self.parseSP(it["track"]) { out.append(t) } }
                next = j["next"] as? String
            }
            spotifyLiked = out
            for t in out { if let i = t.image { spImage[t.id] = i } }
            let c = SPCache(userName: spotifyUser, playlists: spotifyPlaylists, liked: out)
            try? JSONEncoder().encode(c).write(to: url("spotify.json"), options: .atomic)
            spotifyStatus = L("좋아요 \(out.count)곡 반영됨", "\(out.count) liked songs synced")
        } catch { spotifyStatus = L("네트워크 오류", "Network error") }
    }

    private static func parseSP(_ any: Any?) -> SPTrack? {
        guard let t = any as? [String: Any], (t["type"] as? String ?? "track") == "track",
              let id = t["id"] as? String, let name = t["name"] as? String else { return nil }
        let artists = (t["artists"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let album = t["album"] as? [String: Any]
        let images = album?["images"] as? [[String: Any]] ?? []
        let img = images.sorted { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }
            .first { ($0["width"] as? Int ?? 0) >= 280 }?["url"] as? String ?? images.first?["url"] as? String
        return SPTrack(id: id, name: name, artists: artists, album: album?["name"] as? String ?? "",
                       durationMs: t["duration_ms"] as? Int ?? 0, image: img)
    }

    private func decode<T: Decodable>(_ t: T.Type, _ name: String) -> T? {
        guard let d = try? Data(contentsOf: url(name)) else { return nil }
        let dec = JSONDecoder()
        if let v = try? dec.decode(T.self, from: d) { return v }
        dec.dateDecodingStrategy = .secondsSince1970
        return try? dec.decode(T.self, from: d)
    }

    private func load() {
        if let l = decode(Lib.self, "library.json") {
            favorites = l.favorites; recent = l.recent; saved = l.saved
            plays = l.plays ?? [:]; videoRecent = l.videoRecent ?? []
        }
        if let s = decode(SPCache.self, "spotify.json") {
            spotifyUser = s.userName; spotifyLiked = s.liked; spotifyPlaylists = s.playlists
        }
        if let y = decode(YTCache.self, "youtube_account.json") {
            ytRecommended = y.recommended ?? []; ytHistory = y.history ?? []
            ytLiked = y.liked ?? []; ytPlaylists = y.playlists ?? []
        }
        if let e = decode(Export.self, "playlists_export.json") {
            for p in e.spotify { spotifyPlaylistTracks[p.playlist.id] = p.tracks }
            for p in e.youtube { ytPlaylistTracks[p.playlist.id] = p.tracks }
        }
        matches = decode([String: Track].self, "spotify_matches.json") ?? [:]
        // 음원을 못 찾아 뮤비로 잡아 둔 것은 한 번 지워서 다시 찾는다 (맥에서 옮겨 온 것은 그대로)
        if !UserDefaults.standard.bool(forKey: "rematchedMV1") {
            let bundled = Bundle.main.url(forResource: "Data", withExtension: nil)
                .flatMap { try? Data(contentsOf: $0.appendingPathComponent("spotify_matches.json")) }
                .flatMap { try? JSONDecoder().decode([String: Track].self, from: $0) } ?? [:]
            matches = matches.filter { $0.value.isArtTrack || bundled[$0.key]?.id == $0.value.id }
            UserDefaults.standard.set(true, forKey: "rematchedMV1")
        }
        swaps = decode([String: Track].self, "official_swaps.json") ?? [:]
        // 무대·라이브 영상이 음원으로 잘못 잡힌 곡 바로잡기 (영상 id → 앨범 음원)
        if let u = Bundle.main.url(forResource: "Data", withExtension: nil)?.appendingPathComponent("match_fixes.json"),
           let d = try? Data(contentsOf: u), let fix = try? JSONDecoder().decode([String: Track].self, from: d) {
            fixes = fix
            matches = matches.mapValues { fix[$0.id] ?? $0 }
            swaps = swaps.mapValues { fix[$0.id] ?? $0 }
            recent = recent.map { fix[$0.id] ?? $0 }
            favorites = favorites.map { fix[$0.id] ?? $0 }
        }
        art = decode([String: String].self, "albumart3.json") ?? [:]
        // 한 번만: 일본어 버전으로 잘못 맞춰진 곡 (Pinball, Next Level) 지우기 → 다음에 틀 때 다시 찾는다
        if !UserDefaults.standard.bool(forKey: "fixJapaneseMatches1") {
            UserDefaults.standard.set(true, forKey: "fixJapaneseMatches1")
            matches["7FzDMnwPhj6qdTT2PRaSYi"] = nil
            matches["2zrhoHlFKxFTRF5aMyxMoQ"] = nil
            swaps["Cz-msuk8oqM"] = nil
            saveMatches(); saveSwaps()
        }
        // 한 번만: 노래방·커버 음원("(By 가수)", "Melody Karaoke Version")으로 잘못 맞춰진 45곡 지우기
        if !UserDefaults.standard.bool(forKey: "fixKaraokeMatches1") {
            UserDefaults.standard.set(true, forKey: "fixKaraokeMatches1")
            for id in ["6Tw2x3wavaWsboio2Cy44I", "6cY7uaDDtEZzBEZcC0ZGdq", "1PSBzsahR2AKwLJgx8ehBj", "26YNVqHuwAPeBVfDscTPds", "39gaUtq2z4ejJbno7tWHbL", "0YRuXgAFpfsIx8GgsJBJu3", "0o420trQgUtPnbMgCEAEKi", "3eZuMMTctRIgyHQyy89Xnm", "3U5ti2dwp5FA70lZPrhv9l", "4pryE6cN2gFL1FVF5fYINl", "6JjydtOl3rysvM2prpCBaf", "6Yj8kVuVR3UPxx9r5eFEoV", "0rqCoWrvQaEqa0yMLzweSD", "00vy9aiFjxMfnKniQAYzrC", "3uFDwY5EPKxnVhfjKHhnCP", "4KZRjOEqgMzgFW9NXj13XH", "6ZiEWet0uFRwWBCEKCQ8rY", "0utN0m9bi6E5oqZz7cK4QD", "3Nf7atCcjy48RcIaFGIeRq", "245onUPHGD1DYuiacxTuW0", "5mdWIwsJAzR97ShGkt8gcR", "2Rrzw66hEnTj6LM9WQDAQ1", "1wEJEnDfVCNtrQ0KJou1eo", "2JnoEe1OdMLj7YTTBnQFAo", "25qp5LiSuet6rvl950jrGD", "5gklZRmeV20l6cRdHBZBwW", "1JJwRy1BpK6SFvd1InC6xt", "6VTPnqwtoRpLAMeks5slpp", "6oNLSQX8bcAdbCElZYju3v", "6HXigoM9rxAM6WYupzBUQy", "58q2HKrzhC3ozto2nDdN4z", "4DzJl3Pi6H7oOyinUwWDfr", "626C6JMdKevCTv10pLeHJf", "1Oda9YbX3UIA8De6GhQN8M", "0LMqywHzZAAwSPWCfyfz9t", "4pftaoQbbheCXSdleWIeDK", "3XTcTwWPQZg9Ob0u4RBIfP", "3zNqNoFNpPoXYrYJzCedzv", "2s0UNcumDtAj7rKPZ4zjeO", "00Mb3DuaIH1kjrwOku9CGU", "5RlAm0tddHnmhhV4bCPeQq", "4YvtgtEH5E1pahZu9uzKRy", "53Hz9bD45MzeIRHqaBIctp", "4lIAPwAU6R8PAy2WhykC4i", "0B0tYbVp7pDQAqKDhgMeaL"] { matches[id] = nil }
            saveMatches()
        }
        for (sid, t) in matches { reverse[t.id] = sid }
        for t in spotifyLiked + spotifyPlaylistTracks.values.flatMap({ $0 }) { if let i = t.image { spImage[t.id] = i } }
    }

    func spotifyID(forYouTube id: String) -> String? { reverse[id] }

    // MARK: 유튜브 계정 (앱에서 로그인)

    var ytSyncing = false
    var ytStatus: String?
    var hasMacData: Bool { !UserDefaults.standard.bool(forKey: "removedMacData") && Bundle.main.url(forResource: "Data", withExtension: nil) != nil }

    func syncYouTube() async {
        guard YTAccount.loggedIn, !ytSyncing else { return }
        ytSyncing = true; defer { ytSyncing = false }
        ytStatus = L("가져오는 중이에요", "Syncing")
        guard let s = await YTAccount.fetch() else {
            ytStatus = L("못 가져왔어요. 로그아웃 후 다시 로그인해 보세요", "Sync failed. Sign out and in again"); return
        }
        guard YTAccount.loggedIn else { return }
        ytRecommended = s.recommended; ytHistory = s.history; ytLiked = s.liked
        ytPlaylists = s.playlists; ytPlaylistTracks = s.tracks; ytFresh = []
        saveYouTube()
        ytStatus = L("좋아요 \(s.liked.count)개, 재생목록 \(s.playlists.count)개 가져옴", "\(s.liked.count) likes, \(s.playlists.count) playlists synced")
    }

    func clearYouTube() {
        ytRecommended = []; ytHistory = []; ytLiked = []; ytPlaylists = []; ytPlaylistTracks = [:]; ytFresh = []; ytStatus = nil
        saveYouTube()
    }

    private func saveYouTube() {
        let c = YTCache(recommended: ytRecommended, history: ytHistory, liked: ytLiked, playlists: ytPlaylists)
        try? JSONEncoder().encode(c).write(to: url("youtube_account.json"), options: .atomic)
        let e = Export(spotify: spotifyPlaylists.compactMap { p in spotifyPlaylistTracks[p.id].map { .init(playlist: p, tracks: $0) } },
                       youtube: ytPlaylists.compactMap { p in ytPlaylistTracks[p.id].map { .init(playlist: p, tracks: $0) } })
        try? JSONEncoder().encode(e).write(to: url("playlists_export.json"), options: .atomic)
    }

    /// 맥에서 담아 온 것만 지운다 (이 폰에서 직접 추가한 즐겨찾기·기록은 남긴다)
    func removeMacData() {
        let src = Bundle.main.url(forResource: "Data", withExtension: nil)
        if let d = src.flatMap({ try? Data(contentsOf: $0.appendingPathComponent("library.json")) }),
           let l = (try? JSONDecoder().decode(Lib.self, from: d)) ?? { let x = JSONDecoder(); x.dateDecodingStrategy = .secondsSince1970; return try? x.decode(Lib.self, from: d) }() {
            let fav = Set(l.favorites.map(\.id)), rec = Set(l.recent.map(\.id)), sav = Set(l.saved.map(\.id)), vid = Set((l.videoRecent ?? []).map(\.id))
            favorites.removeAll { fav.contains($0.id) }
            recent.removeAll { rec.contains($0.id) }
            saved.removeAll { sav.contains($0.id) }
            videoRecent.removeAll { vid.contains($0.id) }
            for (id, n) in l.plays ?? [:] { if let c = plays[id] { plays[id] = c > n ? c - n : nil } }
        }
        spotifyUser = nil; spotifyLiked = []; spotifyPlaylists = []; spotifyPlaylistTracks = [:]
        matches = [:]; swaps = [:]; reverse = [:]; spImage = [:]
        for n in ["spotify.json", "spotify_matches.json", "spotify_reverse.json", "official_swaps.json", "session.json", "spotify_auth.json"] {
            try? FileManager.default.removeItem(at: url(n))
        }
        UserDefaults.standard.set(true, forKey: "removedMacData")
        saveLibrary()
        clearYouTube()
    }

    // MARK: 저장

    func saveLibrary() {
        let l = Lib(favorites: favorites, recent: recent, saved: saved, plays: plays, videoRecent: videoRecent)
        if let d = try? JSONEncoder().encode(l) { try? d.write(to: url("library.json"), options: .atomic) }
    }
    private func saveMatches() {
        if let d = try? JSONEncoder().encode(matches) { try? d.write(to: url("spotify_matches.json"), options: .atomic) }
    }
    private func saveSwaps() {
        if let d = try? JSONEncoder().encode(swaps) { try? d.write(to: url("official_swaps.json"), options: .atomic) }
    }

    func isFavorite(_ t: Track) -> Bool { favorites.contains { $0.id == t.id } }
    func toggleFavorite(_ t: Track) {
        guard !t.id.hasPrefix("sp:") else { return }
        if let i = favorites.firstIndex(where: { $0.id == t.id }) { favorites.remove(at: i) } else { favorites.insert(t, at: 0) }
        saveLibrary()
    }
    /// 유튜브 탭에서 본 영상은 시청 기록 맨 위로
    /// 유튜브 탭을 열 때마다 새 영상 받기 (30초 안에는 다시 안 받음)
    func refreshFresh(force: Bool = false) async {
        guard !ytFreshLoading else { return }
        if !force, Date().timeIntervalSince(ytFreshAt) < 8, !ytFresh.isEmpty { return }
        ytFreshLoading = true
        defer { ytFreshLoading = false }
        var seeds: [String] = []
        for t in (ytHistory.prefix(40) + ytLiked.prefix(40) + ytRecommended.prefix(30) + recent.prefix(30)) {
            let c = (t.channel ?? t.artist)
            seeds.append(c.hasSuffix(" - Topic") ? String(c.dropLast(8)) : c)
        }
        // 들어올 때마다 다른 채널들로 찾아서 영상이 바뀌게
        seeds = Array(Set(seeds)).shuffled()
        if seeds.isEmpty { seeds = ["music", "kpop", "trending"] }
        let watched = Set(ytHistory.map(\.id))
        let r = await YTAPI.freshFeed(seeds: seeds, exclude: watched)
        if !r.isEmpty { ytFresh = r.shuffled(); ytFreshAt = Date() }
    }

    /// 다른 기기에서 본 것까지 받아 오기
    @ObservationIgnored private var lastHistory = Date.distantPast
    func refreshHistory(minGap: TimeInterval = 0) async {
        guard YTAccount.loggedIn, Date().timeIntervalSince(lastHistory) >= minGap else { return }
        lastHistory = Date()
        guard let h = await YTAccount.history(), !h.isEmpty, YTAccount.loggedIn else { return }
        ytHistory = h
        mergeRemoteRecent(h)
        saveYouTube()
    }

    func recordVideo(_ t: Track) {
        ytHistory.removeAll { $0.id == t.id }
        ytHistory.insert(t, at: 0)
    }
    /// 다른 기기에서 들은 노래를 최근 재생 맨 앞에 합친다
    func mergeRemoteRecent(_ remote: [Track]) {
        let known = Set(recent.map(\.id))
        var fresh: [Track] = []
        for t in remote {
            if known.contains(t.id) { break }
            if (t.duration ?? 0) > 600 || t.id.count != 11 { continue }
            fresh.append(t)
        }
        guard !fresh.isEmpty else { return }
        recent = fresh + recent
        if recent.count > 300 { recent.removeLast(recent.count - 300) }
        saveLibrary()
    }

    func didPlay(_ t: Track) {
        if YTAccount.loggedIn { Task { await YTAccount.markWatched(t.id) } }
        recent.removeAll { $0.id == t.id }
        recent.insert(t, at: 0)
        if recent.count > 300 { recent.removeLast(recent.count - 300) }
        plays[t.id, default: 0] += 1
        saveLibrary()
    }

    // MARK: 스포티파이 곡 → 유튜브 음원

    /// 아직 음원을 못 정한 스포티파이 곡은 "sp:<id>" 자리표시로 큐에 넣는다
    func track(for s: SPTrack) -> Track {
        if let m = matches[s.id] { return m }
        return Track(id: "sp:" + s.id, title: s.name, artist: s.artistText, duration: Double(s.durationMs) / 1000, channel: nil)
    }

    /// 라이브·뮤비로 잘못 잡혔던 영상 → 앨범 음원 (대기열에도 쓴다)
    @ObservationIgnored private(set) var fixes: [String: Track] = [:]

    func resolve(_ t: Track) async -> Track? {
        if t.id.hasPrefix("sp:") {
            let sid = String(t.id.dropFirst(3))
            if let m = matches[sid] { return m }
            guard let f = await YouTubeSearch.findOfficial(title: t.title, artist: t.artist, duration: t.duration) else { return nil }
            let r = Track(id: f.id, title: t.title, artist: t.artist, duration: f.duration ?? t.duration, channel: f.channel)
            matches[sid] = r; reverse[r.id] = sid
            if art[r.id] == nil, let i = spImage[sid] { art[r.id] = i }
            saveMatches()
            return r
        }
        if let s = swaps[t.id] {
            if YouTubeSearch.sameSong(title: t.title, artist: t.artist, duration: t.duration, s) { return s }
            swaps[t.id] = nil; saveSwaps()   // 예전에 남의 노래로 잘못 바꿔 둔 것
        }
        return t
    }

    /// 뮤비·무대 영상이면 공식 음원으로 바꿔 둔다 (다음부터 바로)
    func officialSwap(for t: Track) async -> Track? {
        guard !t.isArtTrack, swaps[t.id] == nil, (t.duration ?? 0) < 900 else { return nil }
        guard let f = await YouTubeSearch.findOfficial(title: t.title, artist: t.artist, duration: t.duration), f.isArtTrack, f.id != t.id
        else { return nil }
        swaps[t.id] = f
        saveSwaps()
        return f
    }

    // MARK: 아트워크

    private func findArt(_ t: Track) {
        guard !t.artist.isEmpty, artAsked.insert(t.id).inserted else { return }
        Task {
            // 스포티파이 좋아요에 같은 곡이 있으면 그 커버, 없으면 Apple Music 검색
            let title = normalizeForMatch(Lyrics.cleanTitle(t.title)), who = normalizeForMatch(t.artist)
            var found = spotifyLiked.first { s in
                normalizeForMatch(s.name) == title && s.artists.contains { let a = normalizeForMatch($0); return !a.isEmpty && who.contains(a) }
            }?.image
            // 유튜브 뮤직이 이 음원에 붙여 둔 커버 (버전별 앨범도 그 버전 그대로)
            if found == nil, t.isArtTrack, let u = await YTMusicArt.url(t.id) {
                found = u.absoluteString.replacingOccurrences(of: #"=w\d+-h\d+[^"]*$"#, with: "=w600-h600", options: .regularExpression)
            }
            if found == nil { found = await AlbumArt.shared.url(for: t, size: 100)?.absoluteString }
            guard let found else { return }
            art[t.id] = found
            artFound += 1
        }
    }

    func artURL(_ t: Track, large: Bool = false) -> URL {
        var s: String?
        if t.id.hasPrefix("sp:") { s = spImage[String(t.id.dropFirst(3))] }
        // 스포티파이에서 온 곡이면 스포티파이 앨범아트가 가장 정확하다 (애플 뮤직 검색은 동명곡을 잘못 잡기도 한다)
        else { s = reverse[t.id].flatMap { spImage[$0] } ?? (art[t.id].flatMap { $0.isEmpty ? nil : $0 }) }
        _ = artFound
        // 앨범아트를 모르는 곡은 한 번 찾아 본다 (못 찾으면 썸네일 그대로)
        if s == nil, !t.id.hasPrefix("sp:") { findArt(t) }
        if var s {
            if s.contains("mzstatic.com") {
                s = s.replacingOccurrences(of: #"/\d+x\d+bb"#, with: large ? "/1200x1200bb" : "/300x300bb", options: .regularExpression)
            } else if s.contains("i.scdn.co/image/"), large {
                s = s.replacingOccurrences(of: "ab67616d00001e02", with: "ab67616d0000b273")
            }
            if let u = URL(string: s) { return u }
        }
        return large ? t.fallbackThumbnailURL : t.thumbnailURL
    }
    func spURL(_ s: SPTrack) -> URL? { s.image.flatMap(URL.init(string:)) }
}

// MARK: 믹스 · 아티스트 (가지고 있는 기록으로 만든다)

struct Mix: Identifiable, Hashable {
    let id: String
    let artist: String
    let tracks: [Track]
}

struct ArtistEntry: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let count: Int
    let cover: Track
}

extension Store {
    /// 모든 출처의 곡 (스포티파이 곡은 연결된 음원 또는 자리표시)
    var everyTrack: [Track] {
        var all = favorites + recent
        all += spotifyLiked.map(track(for:))
        all += spotifyPlaylistTracks.values.flatMap { $0.map(track(for:)) }
        all += ytLiked.filter(isMusic) + ytPlaylistTracks.values.flatMap { $0.filter(isMusic) }
        var seen = Set<String>()
        return all.filter { seen.insert(flatText($0.title) + "|" + flatText(primaryArtist($0.artist))).inserted }
    }

    func isMusic(_ t: Track) -> Bool {
        if t.isArtTrack || t.id.hasPrefix("sp:") { return true }
        guard let d = t.duration else { return true }
        return d >= 60 && d <= 480
    }

    var artists: [ArtistEntry] {
        var count: [String: Int] = [:]
        var cover: [String: Track] = [:]
        var display: [String: String] = [:]
        for t in everyTrack {
            for name in t.artist.components(separatedBy: ",").map({ primaryArtist($0) }) where !name.isEmpty {
                let k = flatText(name)
                guard !k.isEmpty else { continue }
                count[k, default: 0] += 1 + (plays[t.id] ?? 0)
                if cover[k] == nil { cover[k] = t; display[k] = name }
            }
        }
        return count.sorted { $0.value > $1.value }.prefix(40).compactMap { k, c in
            guard let cv = cover[k], let n = display[k] else { return nil }
            return ArtistEntry(name: n, count: c, cover: cv)
        }
    }

    func tracks(ofArtist name: String) -> [Track] {
        let k = flatText(name)
        return everyTrack.filter { t in t.artist.components(separatedBy: ",").contains { flatText(primaryArtist($0)) == k } }
            .sorted { (plays[$0.id] ?? 0) > (plays[$1.id] ?? 0) }
    }

    /// 많이 들은 가수마다 하나씩: 그 가수 곡 + 비슷하게 자주 듣는 곡을 섞는다
    var mixes: [Mix] {
        let top = artists.prefix(8)
        let pool = everyTrack
        return top.enumerated().compactMap { i, a in
            let own = tracks(ofArtist: a.name)
            guard own.count >= 2 else { return nil }
            var rng = SeededRandom(seed: a.name.unicodeScalars.reduce(UInt64(7)) { $0 &* 31 &+ UInt64($1.value) } &+ UInt64(Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0))
            let others = pool.filter { t in !own.contains(t) }.shuffled(using: &rng).prefix(max(10, 30 - own.count))
            return Mix(id: "mix\(i)", artist: a.name, tracks: (own + others).shuffled(using: &rng))
        }
    }

    var topPlayed: [Track] {
        let byID = Dictionary((recent + favorites).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return plays.sorted { $0.value > $1.value }.compactMap { byID[$0.key] }.prefix(30).map { $0 }
    }

    var recentSearches: [String] {
        get { UserDefaults.standard.stringArray(forKey: "recentSearches") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(15)), forKey: "recentSearches") }
    }
}

/// 날마다 같은 순서가 나오도록 (믹스가 화면 바뀔 때마다 섞이지 않게)
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
}
