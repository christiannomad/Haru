import Foundation

/// 유튜브 내부 API로 검색 (yt-dlp 없이)
enum YouTubeSearch {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 8
        return URLSession(configuration: c)
    }()

    /// 마지막 검색이 실패한 이유 (결과가 없는 것과 연결 실패를 구분해서 보여 주려고)
    nonisolated(unsafe) static var lastError: String?

    static func search(_ q: String) async -> [Track] {
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": ytHL, "gl": "KR"]],
            "query": q,
        ]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: req) }
        catch {
            lastError = (error as NSError).code == NSURLErrorNotConnectedToInternet
                ? L("인터넷에 연결돼 있지 않아요", "No internet connection")
                : L("유튜브에 연결할 수 없어요 (\((error as NSError).code)). VPN이 켜져 있는지 확인해 주세요", "Can't reach YouTube (\((error as NSError).code)). Check your VPN")
            return []
        }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let root = try? JSONSerialization.jsonObject(with: data) else {
            lastError = L("유튜브가 응답을 거절했어요 (HTTP \(status)). 잠시 뒤 다시 시도하거나 VPN 지역을 바꿔 보세요", "YouTube refused the request (HTTP \(status)). Try again or change VPN region")
            return []
        }
        lastError = nil
        let d = data
        _ = d
        var out: [Track] = []
        func text(_ o: Any?) -> String {
            guard let o = o as? [String: Any] else { return "" }
            if let s = o["simpleText"] as? String { return s }
            return (o["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        }
        func walk(_ o: Any) {
            if let dct = o as? [String: Any] {
                if let v = dct["videoRenderer"] as? [String: Any], let id = v["videoId"] as? String {
                    let ch = text(v["ownerText"])
                    let len = text(v["lengthText"])
                    guard !len.isEmpty else { return }   // 라이브 방송 제외
                    let artist = ch.hasSuffix(" - Topic") ? String(ch.dropLast(8)) : ch
                    out.append(Track(id: id, title: text(v["title"]), artist: artist, duration: parseLength(len), channel: ch))
                    return
                }
                dct.values.forEach(walk)
            } else if let arr = o as? [Any] { arr.forEach(walk) }
        }
        walk(root)
        var seen = Set<String>()
        return out.filter { seen.insert($0.id).inserted }
    }

    // MARK: YouTube Music 앨범

    static func albumTrack(title: String, artist: String, duration: Double?) async -> Track? {
        let name = primaryArtist(artist), art = flatText(name)
        let core = flatText(Lyrics.cleanTitle(title).replacingOccurrences(of: #"\s*[\(\[].*$"#, with: "", options: .regularExpression))
        guard !art.isEmpty, !core.isEmpty, let found = await music("search", ["query": "\(name) \(Lyrics.cleanTitle(title))"]) else { return nil }
        var albums: [String] = []
        each(found, "browseId") { if let id = $0 as? String, id.hasPrefix("MPRE"), !albums.contains(id) { albums.append(id) } }
        for album in albums.prefix(3) {
            guard let page = await music("browse", ["browseId": album]) else { continue }
            var byArtist = false
            each(page, "musicResponsiveHeaderRenderer") { h in
                each(h, "text") { if let s = $0 as? String, flatText(s).contains(art) { byArtist = true } }
            }
            guard byArtist else { continue }
            var hit: Track?
            each(page, "musicResponsiveListItemRenderer") { o in
                guard hit == nil, let r = o as? [String: Any], let id = (r["playlistItemData"] as? [String: Any])?["videoId"] as? String else { return }
                var cols: [String] = [], length = ""
                each(r["flexColumns"] ?? [], "runs") { cols.append((($0 as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()) }
                each(r["fixedColumns"] ?? [], "runs") { length = (($0 as? [[String: Any]])?.first?["text"] as? String) ?? "" }
                let d = parseLength(length)
                guard let t = cols.first, flatText(t).contains(core) else { return }
                let junk = #"(?i)\binst\.?(?:\)|\]|$|\s)|\(inst|\[inst|instrumental|karaoke|\bcover\b|커버|반주|노래방|off vocal|\bmr\b"#
                if t.range(of: junk, options: .regularExpression) != nil, title.range(of: junk, options: .regularExpression) == nil { return }
                if let want = duration { guard let d, abs(d - want) <= 8 else { return } } else { guard flatText(t) == core else { return } }
                hit = Track(id: id, title: t, artist: name, duration: d, channel: "\(name) - Topic")
            }
            if let hit { return hit }
        }
        return nil
    }

    private static func music(_ endpoint: String, _ body: [String: Any]) async -> Any? {
        var b = body
        b["context"] = ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20251201.01.00", "hl": ytHL, "gl": "KR"]]
        var req = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await session.data(for: req) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    /// JSON 안에서 key 를 가진 값을 순서대로 모두
    private static func each(_ o: Any, _ key: String, _ f: (Any) -> Void) {
        if let d = o as? [String: Any] {
            if let v = d[key] { f(v) }
            for (k, v) in d where k != key { each(v, key, f) }
        } else if let a = o as? [Any] { for v in a { each(v, key, f) } }
    }

    static func parseLength(_ s: String) -> Double? {
        let parts = s.split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    /// 곡 이름·가수·길이로 공식 음원(가능하면 "- Topic") 찾기
    /// 제목만 같은 남의 노래를 거른다: 가수가 맞거나 길이가 거의 같아야 같은 곡으로 본다
    static func sameSong(title: String, artist: String, duration: Double?, _ c: Track) -> Bool {
        let art = flatText(primaryArtist(artist)), by = flatText(c.artist), ch = flatText(c.channel ?? "")
        if !art.isEmpty, ch.contains(art) || by.contains(art) { return true }
        // 뮤비는 올린 채널이 가수가 아닐 수 있어 제목에 가수 이름이 있는지도 본다
        if !by.isEmpty, art.contains(by) || flatText(title).contains(by) { return true }
        if let d = duration, let cd = c.duration { return abs(d - cd) <= 8 }
        return false
    }

    static func findOfficial(title: String, artist: String, duration: Double?) async -> Track? {
        let core = flatText(Lyrics.cleanTitle(title).replacingOccurrences(of: #"\s*[\(\[].*$"#, with: "", options: .regularExpression))
        let art = primaryArtist(artist)
        let found = await search("\(art) \(Lyrics.cleanTitle(title)) topic")
        func score(_ c: Track) -> Int {
            var s = 0
            let ft = flatText(c.title)
            if c.isArtTrack { s += 10 }
            if !core.isEmpty, ft.contains(core) { s += 5 } else { s -= 6 }
            if flatText(c.channel ?? "").contains(flatText(art)) || flatText(art).contains(flatText(c.artist)) { s += 2 }
            if let d = duration, let cd = c.duration {
                let diff = abs(d - cd)
                s += diff <= 4 ? 4 : diff <= 12 ? 1 : -6
            }
            if !c.isArtTrack, looksNonMusic(c.title) { s -= 8 }
            if (c.duration ?? 0) > 900 { s -= 10 }
            // 일본어 버전 음원 (원래 제목에 가나가 없으면)
            func kana(_ x: String) -> Bool { x.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) } }
            if kana(c.title), !kana(title) { s -= 5 }
            // 노래방·커버 음원 ("TAXI (By Jo Yuri)", "(Melody Karaoke Version)")
            let karaoke = #"(?i)\(by |\(originally|karaoke|originally perf|made famous|in the style of|tribute to|instrumental|\binst\.?(?:\)|\]|$|\s)|\(inst|\[inst|\bmr\b|melody ver|반주|무반주|노래방|male key|female key|music box|오르골|lullaby|\bcover\b|커버|off vocal|カラオケ|オフボーカル|backing track|piano ver|nightcore|8d audio|연주곡"#
            if c.title.range(of: karaoke, options: .regularExpression) != nil, title.range(of: karaoke, options: .regularExpression) == nil { s -= 30 }   // 일본 노래면 후보가 다 가나라 순위가 안 바뀐다
            return s
        }
        let best = found.prefix(12).filter { sameSong(title: title, artist: artist, duration: duration, $0) }.map { ($0, score($0)) }.max { $0.1 < $1.1 }
        if let best, best.1 >= 6, best.0.isArtTrack, best.0.channel != "Release - Topic" { return best.0 }
        // 일반 검색에 음원(Topic)이 안 나오는 새 앨범이 있다 → YouTube Music 앨범 수록곡에서 찾는다
        if let t = await albumTrack(title: title, artist: artist, duration: duration) { return t }
        if let best, best.1 >= 6 { return best.0 }
        // 음원(Topic)이 아직 없는 곡: 가수 채널·제목·길이가 모두 맞는 뮤비라도 튼다
        guard let d = duration, !art.isEmpty, !core.isEmpty else { return nil }
        let other = #"(?i)instrumental|karaoke|\binst\b|\blive\b|teaser|cover|반주|노래방|라이브|커버|티저"#
        return found.prefix(12).first { c in
            flatText(c.channel ?? "").contains(flatText(art)) && flatText(c.title).contains(core)
                && c.duration.map { abs($0 - d) <= 8 } == true
                && (c.title.range(of: other, options: .regularExpression) == nil || title.range(of: other, options: .regularExpression) != nil)
        }
    }
}

/// 가사 DB에 없는 곡: 올린 사람이 직접 단 유튜브 자막만 쓴다 (자동 자막은 쓰지 않음)
enum CaptionLyrics {
    static func fetch(for track: Track) async -> LyricsResult? {
        guard track.id.count == 11, let root = await InnerTube.player(videoID: track.id),
              let caps = ((root["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any])?["captionTracks"] as? [[String: Any]]
        else { return nil }
        let manual = caps.filter { ($0["kind"] as? String) != "asr" }
        func lang(_ c: [String: Any]) -> String { c["languageCode"] as? String ?? "" }
        // 한국 노래에 달린 영어 자막은 번역이다 → 곡 언어(제목·가수의 한글/가나)를 알면 그 언어 자막만
        let s = track.title + track.artist
        let song: String? = s.unicodeScalars.contains(where: { (0xAC00...0xD7A3).contains($0.value) }) ? "ko"
            : s.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) ? "ja" : nil
        let order = song.map { [$0] } ?? ["ko", "en", "ja"]
        var pick = order.compactMap { p in manual.first { lang($0) == p || lang($0).hasPrefix(p + "-") } }.first
        if pick == nil, song == nil { pick = manual.first }
        guard let base = pick?["baseUrl"] as? String, let url = URL(string: base + "&fmt=json3"),
              var r = await load(url), r.synced.count >= 4 else { return nil }
        if let song {
            let range: ClosedRange<UInt32> = song == "ko" ? 0xAC00...0xD7A3 : 0x3040...0x30FF
            let hit = r.synced.filter { $0.text.unicodeScalars.contains { range.contains($0.value) } }.count
            guard Double(hit) >= Double(r.synced.count) * 0.3 else { return nil }
        }
        r.source = L("YouTube 자막", "YouTube captions")
        return r
    }

    private static func load(_ url: URL) async -> LyricsResult? {
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = root["events"] as? [[String: Any]] else { return nil }
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: #"\[[^\]]*\]|♪|>>|&gt;&gt;"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func num(_ v: Any?) -> Double? { (v as? Double) ?? (v as? Int).map(Double.init) }
        var raw: [(start: Double, end: Double, text: String)] = []
        for e in events {
            guard let segs = e["segs"] as? [[String: Any]], let t0 = num(e["tStartMs"]) else { continue }
            let dur = num(e["dDurationMs"]) ?? 2000
            let txt = clean(segs.compactMap { $0["utf8"] as? String }.joined())
            guard !txt.isEmpty else { continue }
            raw.append((t0 / 1000, (t0 + dur) / 1000, txt))
        }
        guard !raw.isEmpty else { return nil }
        raw.sort { $0.start < $1.start }
        let lines = raw.enumerated().map { i, r in
            LyricLine(id: i, time: r.start, text: r.text, end: min(r.end, i + 1 < raw.count ? raw[i + 1].start : r.end))
        }
        return LyricsResult(synced: lines)
    }
}
