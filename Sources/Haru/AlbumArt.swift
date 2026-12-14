import Foundation

/// Apple Music(iTunes Search API, 키 불필요)에서 곡의 실제 앨범아트 주소를 찾는다. 결과는 디스크에 캐시.
@MainActor
final class AlbumArt {
    static let shared = AlbumArt()
    private var map: [String: String] = [:]   // id → artworkUrl100 ("" = 못 찾음)
    private var inflight: [String: Task<String, Never>] = [:]
    private let file = AppPaths.support.appendingPathComponent("albumart3.json")
    // iTunes 검색은 한꺼번에 많이 보내면 느려지거나 막혀서 동시에 2개까지만
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private func acquire() async {
        if running < 2 { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 6
        c.timeoutIntervalForResource = 10
        return URLSession(configuration: c)
    }()

    init() {
        if let d = try? Data(contentsOf: file), let m = try? JSONDecoder().decode([String: String].self, from: d) { map = m }
        else if let d = try? Data(contentsOf: AppPaths.support.appendingPathComponent("albumart.json")),
                let m = try? JSONDecoder().decode([String: String].self, from: d) {
            // 예전(iTunes 검색) 캐시: 찾은 것만 가져오고 "못 찾음"은 버려서 다시 찾게 한다
            map = m.filter { !$0.value.isEmpty }
        }
    }

    /// 원래 곡에서 찾은 앨범아트를 바꿔 트는 음원에도 쓴다 (바뀐 쪽 제목이 지저분해 못 찾을 때 대비)
    func carry(from a: String, to b: String) {
        guard let u = map[a], !u.isEmpty, (map[b] ?? "").isEmpty else { return }
        map[b] = u
        if let d = try? JSONEncoder().encode(map) { try? d.write(to: file, options: .atomic) }
    }

    func url(for track: Track, size: Int) async -> URL? {
        guard !track.artist.isEmpty else { return nil }
        let base: String
        if let cached = map[track.id] {
            base = cached
        } else if let t = inflight[track.id] {
            base = await t.value
        } else {
            let t = Task { () -> String in
                await acquire()
                defer { release() }
                return await Self.search(track) ?? "?"
            }
            inflight[track.id] = t
            let r = await t.value
            inflight[track.id] = nil
            guard r != "?" else { return nil }   // 네트워크 오류·제한: 저장하지 않고 다음에 다시 시도
            base = r
            map[track.id] = base
            if let d = try? JSONEncoder().encode(map) { try? d.write(to: file, options: .atomic) }
        }
        guard !base.isEmpty else { return nil }
        return URL(string: base.replacingOccurrences(of: "100x100bb", with: "\(size)x\(size)bb"))
    }

    private struct Response: Decodable { let results: [Item] }
    private struct Item: Decodable {
        let artistName: String
        let trackName: String?
        let collectionName: String?
        let artworkUrl100: String?
    }

    // iTunes 검색은 1분에 20번 정도만 허용하고 넘으면 403을 준다. 간격을 두고, 막히면 잠시 쉬었다 다시 시도한다.
    private static var nextSlot = Date.distantPast
    private static var blockedUntil = Date.distantPast
    private static func throttledGet(_ req: URLRequest) async -> Data? {
        for _ in 0..<4 {
            let now = Date()
            let start = max(now, nextSlot, blockedUntil)
            nextSlot = start.addingTimeInterval(0.6)
            let wait = start.timeIntervalSince(now)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            if Task.isCancelled { return nil }
            guard let (data, resp) = try? await session.data(for: req) else { return nil }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { return data }
            if code == 403 || code == 429 {
                blockedUntil = Date().addingTimeInterval(60)
                continue
            }
            return nil
        }
        return nil
    }

    /// 찾으면 주소, 확실히 없으면 "", 네트워크 문제면 nil
    private static func search(_ track: Track) async -> String? {
        // iTunes 검색 API는 요청이 많으면 오래 막힌다(403). Apple Music 웹 검색 결과 페이지에 담긴 데이터를 쓴다.
        let firstArtist = track.artist.components(separatedBy: ",").first ?? track.artist
        let plainArtist = firstArtist.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let title = Lyrics.cleanTitle(track.title)
        // "체포하겠어 (You're Under Arrest)" → 전체 / 바깥 / 괄호 안 제목 모두 후보
        var wants = [normalizeForMatch(title)]
        let outside = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        wants.append(normalizeForMatch(outside))
        let parenRE = try! NSRegularExpression(pattern: #"[\(\[]([^\)\]]+)[\)\]]"#)
        for m in parenRE.matches(in: title, range: NSRange(title.startIndex..., in: title)) {
            guard let r = Range(m.range(at: 1), in: title) else { continue }
            let inner = String(title[r])
            let low = inner.lowercased()
            if !low.hasPrefix("feat"), !low.hasPrefix("prod"), !low.hasPrefix("with") { wants.append(normalizeForMatch(inner)) }
        }
        wants = wants.filter { $0.count >= 2 }
        guard !wants.isEmpty, !plainArtist.isEmpty else { return "" }

        let artistKeys = firstArtist.lowercased()
            .components(separatedBy: CharacterSet(charactersIn: "()[]"))
            .map(normalizeForMatch).filter { !$0.isEmpty }
        let core = outside.isEmpty ? title : outside
        // 한국 스토어(한글 제목·한글 가수명) → 못 찾으면 미국 스토어(영문 제목·영문 가수명)
        for store in ["kr", "us"] {
            var c = URLComponents(string: "https://music.apple.com/\(store)/search")!
            c.queryItems = [.init(name: "term", value: "\(plainArtist) \(core)")]
            guard let url = c.url else { continue }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
            req.setValue(store == "kr" ? "ko-KR,ko;q=0.9" : "en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            guard let data = await throttledGet(req) else { return nil }
            let page = await Task.detached { appleMusicSongs(data) }.value
            // 가수가 맞아야 한다: 영문 이름 그대로, 또는 검색 1위 아티스트(현지화된 이름, 예: AKMU → 악뮤)
            var okArtists = Set(artistKeys)
            // 단, 영문↔한글처럼 글자가 다를 때만 (같은 영문이면 "MilliMax Zombie" → 1위 The Cranberries 처럼 엉뚱한 가수가 된다)
            func hangul(_ x: String) -> Bool { x.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) } }
            if let top = page.artists.first.map(normalizeForMatch), !top.isEmpty, hangul(top) != hangul(plainArtist) { okArtists.insert(top) }
            func artistOK(_ a: String) -> Bool {
                let k = normalizeForMatch(a)
                guard !k.isEmpty else { return false }
                return okArtists.contains { $0 == k || ($0.count >= 3 && k.contains($0)) || (k.count >= 3 && $0.contains(k)) }
            }
            // 제목: 같거나, 한쪽이 다른 쪽의 대부분(70% 이상)을 차지할 때만
            func titleOK(_ t: String) -> Bool {
                let k = normalizeForMatch(t)
                guard !k.isEmpty else { return false }
                return wants.contains { w in
                    if w == k { return true }
                    let (short, long) = w.count < k.count ? (w, k) : (k, w)
                    return long.contains(short) && Double(short.count) >= Double(long.count) * 0.7
                }
            }
            let variant = #"(?i)(remix|sped|slowed|inst\b|instrumental|live|acoustic|karaoke)"#
            let wantsVariant = title.range(of: variant, options: .regularExpression) != nil
            let hit = page.songs.first { s in
                artistOK(s.artist) && titleOK(s.title) && (wantsVariant || s.title.range(of: variant, options: .regularExpression) == nil)
            }
            if let art = hit?.art {
                return art.replacingOccurrences(of: "{w}x{h}bb.{f}", with: "100x100bb.jpg")
                    .replacingOccurrences(of: "{w}x{h}cc.{f}", with: "100x100bb.jpg")
            }
        }
        return ""
    }

    /// Apple Music 검색 페이지의 serialized-server-data 에서 노래(제목·아트워크 주소)만 뽑는다
    nonisolated private static func appleMusicSongs(_ data: Data) -> (songs: [(title: String, artist: String, art: String)], artists: [String]) {
        guard let html = String(data: data, encoding: .utf8),
              let r1 = html.range(of: #"<script type="application/json" id="serialized-server-data">"#),
              let r2 = html.range(of: "</script>", range: r1.upperBound..<html.endIndex),
              let json = try? JSONSerialization.jsonObject(with: Data(html[r1.upperBound..<r2.lowerBound].utf8)) else { return ([], []) }
        var songs: [(title: String, artist: String, art: String)] = []
        var artists: [String] = []
        func walk(_ o: Any) {
            if let d = o as? [String: Any] {
                let kind = (d["contentDescriptor"] as? [String: Any])?["kind"] as? String
                if kind == "song", let t = d["title"] as? String,
                   let url = ((d["artwork"] as? [String: Any])?["dictionary"] as? [String: Any])?["url"] as? String {
                    // "노래 · 악뮤" 또는 subtitleLinks [{title: "악뮤"}]
                    var artist = ""
                    if let sub = d["subtitle"] as? String, let r = sub.range(of: "·") {
                        artist = sub[r.upperBound...].trimmingCharacters(in: .whitespaces)
                    } else if let links = d["subtitleLinks"] as? [[String: Any]] {
                        artist = links.compactMap { $0["title"] as? String }.joined(separator: ", ")
                    }
                    songs.append((t, artist, url))
                } else if kind == "artist", let t = d["title"] as? String, !artists.contains(t) {
                    artists.append(t)
                }
                for v in d.values { walk(v) }
            } else if let a = o as? [Any] {
                for v in a { walk(v) }
            }
        }
        walk(json)
        return (songs, artists)
    }
}
