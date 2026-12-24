import Foundation

struct LyricWord: Hashable {
    let text: String
    let start: Double
    let end: Double
    /// 다음 조각과 붙어 있는 음절 (띄어쓰기 없이 이어 붙인다)
    var partOfWord = false
}

struct LyricLine: Identifiable, Hashable {
    let id: Int
    let time: Double
    let text: String
    /// 줄 끝 시각 (모르면 다음 줄 시작)
    var end: Double? = nil
    /// 단어(음절) 단위 싱크. 비어 있으면 줄 단위 → 화면에서 글자 수로 나눠 흉내 낸다
    var words: [LyricWord] = []
    /// 피처링·다른 파트 가수 줄 (오른쪽 정렬)
    var opposite = false
    /// 뒤에 깔리는 코러스 (작게)
    var background: [LyricWord] = []
}

struct LyricsResult {
    var synced: [LyricLine] = []
    var plain: String?
    /// "Spicy Lyrics" / "LRCLIB" 등
    var source: String? = nil
    /// 단어 단위 싱크인지
    var wordSynced: Bool { synced.contains { !$0.words.isEmpty } }
}

/// LRCLIB(lrclib.net, 무료 공개 가사 DB)에서 싱크 가사를 가져온다.
enum Lyrics {
    private struct Item: Decodable {
        let trackName: String?
        let artistName: String?
        let duration: Double?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    static func fetch(for track: Track) async -> LyricsResult {
        if let spicy = await SpicyLyrics.fetch(for: track), !spicy.synced.isEmpty || spicy.plain != nil { return spicy }
        var r = await fetchLRCLIB(for: track)
        if !r.synced.isEmpty { r.source = "LRCLIB"; return r }
        // LRCLIB에 싱크 가사가 없으면 NetEase (국내 힙합·신곡이 더 많이 올라 있다)
        let lines = await fetchNetEase(for: track)
        if !lines.isEmpty { return LyricsResult(synced: lines, plain: nil, source: "NetEase") }
        if r.plain != nil { r.source = "LRCLIB"; return r }
        // 가사 DB에 없으면 유튜브 자막(직접 단 가사 자막 > 자동 자막)으로
        if let c = await CaptionLyrics.fetch(for: track) { return c }
        return r
    }

    static func fetchLRCLIB(for track: Track) async -> LyricsResult {
        let title = cleanTitle(track.title)
        let artist = track.artist.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? track.artist

        // "체포하겠어 (You're Under Arrest)" → 한글 제목·영어 제목으로도 따로 찾아본다 (가사 DB엔 한쪽 제목으로만 있는 경우가 많다)
        var variants = [title]
        let outside = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        variants.append(outside)
        if let r = title.range(of: #"[\(\[]([^\)\]]+)[\)\]]"#, options: .regularExpression) {
            let inner = String(title[r].dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if !inner.lowercased().hasPrefix("feat"), !inner.lowercased().hasPrefix("prod"), inner.count >= 2 { variants.append(inner) }
        }
        var seenV = Set<String>()
        variants = variants.filter { !$0.isEmpty && seenV.insert($0).inserted }

        var queries: [[URLQueryItem]] = []
        if !artist.isEmpty {
            for v in variants { queries.append([.init(name: "track_name", value: v), .init(name: "artist_name", value: artist)]) }
        }
        for v in variants { queries.append([.init(name: "q", value: "\(v) \(artist)")]) }
        // 가수 이름이 다른 표기(키드밀리 ↔ Kid Milli)로 올라 있는 경우가 있어 제목만으로도 찾는다
        for v in variants { queries.append([.init(name: "q", value: v)]) }

        // 한꺼번에 물어본다. 하나씩 차례로 물으면 VPN 에서 수십 초가 걸린다.
        // 길이까지 거의 같은 싱크 가사가 나오면 나머지는 기다리지 않는다.
        var found: [Item] = []
        await withTaskGroup(of: [Item].self) { group in
            for q in queries { group.addTask { await search(q) } }
            for await items in group {
                let ok = items.filter { closeEnough($0, track) }
                found += ok
                if ok.contains(where: { $0.syncedLyrics?.isEmpty == false && gap($0, track) <= 2 && artistMatches($0, track) }) { group.cancelAll(); break }
            }
        }
        // 가수까지 맞는 가사가 있으면 제목만 같은 것은 버린다 (다른 나라의 동명곡 가사가 붙지 않게)
        let same = found.filter { artistMatches($0, track) && ($0.syncedLyrics?.isEmpty == false || $0.plainLyrics?.isEmpty == false) }
        let ranked = (same.isEmpty ? found : same).sorted { score($0, track) > score($1, track) }
        // 길이가 비슷한 판이 여러 개면, 첫 가사가 나오는 시각이 가운데인 판 (혼자 어긋난 잘못 올라온 판을 거른다)
        let timed = ranked.filter { $0.syncedLyrics?.isEmpty == false }
        if let first = timed.first {
            let close = timed.filter { gap($0, track) <= gap(first, track) + 1 }
                .map { (item: $0, lines: parse($0.syncedLyrics ?? "")) }
                .filter { !$0.lines.isEmpty }
                .sorted { start($0.lines) < start($1.lines) }
            if !close.isEmpty {
                let pick = close[close.count / 2]
                return LyricsResult(synced: pick.lines, plain: pick.item.plainLyrics)
            }
        }
        if let plain = ranked.first(where: { $0.plainLyrics?.isEmpty == false })?.plainLyrics {
            return LyricsResult(synced: [], plain: plain)
        }
        return LyricsResult()
    }

    // MARK: NetEase (music.163.com) — 곡 제목·가수 이름만 보낸다

    private static func netEase(_ url: String) async -> [String: Any]? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10
        guard let (d, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    static func fetchNetEase(for track: Track) async -> [LyricLine] {
        let title = cleanTitle(track.title).replacingOccurrences(of: #"\s*[\(\[].*$"#, with: "", options: .regularExpression)
        let artist = track.artist.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let core = normalizeForMatch(title)
        var comps = URLComponents(string: "https://music.163.com/api/search/get")!
        comps.queryItems = [.init(name: "s", value: "\(title) \(artist)"), .init(name: "type", value: "1"), .init(name: "limit", value: "10")]
        guard !core.isEmpty, let url = comps.url, let root = await netEase(url.absoluteString),
              let songs = (root["result"] as? [String: Any])?["songs"] as? [[String: Any]] else { return [] }
        let keys = artist.components(separatedBy: CharacterSet(charactersIn: "()")).map(normalizeForMatch).filter { !$0.isEmpty }
        for song in songs {
            guard let id = song["id"] as? Int, let name = song["name"] as? String, let ms = song["duration"] as? Double,
                  normalizeForMatch(name).contains(core) else { continue }
            let diff = track.duration.map { abs(ms / 1000 - $0) } ?? 0
            let names = (song["artists"] as? [[String: Any]] ?? []).compactMap { ($0["name"] as? String).map(normalizeForMatch) }
            let sameArtist = names.contains { n in !n.isEmpty && keys.contains { n.contains($0) || $0.contains(n) } }
            // 가수 표기가 다르면 (홍다빈 ↔ DABIN) 제목이 같고 길이가 1초 안일 때만
            guard diff <= 5, sameArtist || (track.duration != nil && diff <= 1 && normalizeForMatch(name) == core) else { continue }
            guard let l = await netEase("https://music.163.com/api/song/lyric?id=\(id)&lv=1&kv=1&tv=-1"),
                  let lrc = (l["lrc"] as? [String: Any])?["lyric"] as? String else { continue }
            // "作词 : 누구" 같은 제작진 줄은 뺀다
            let body = lrc.components(separatedBy: .newlines)
                .filter { $0.range(of: #"\]\s*[\p{Han} ]{1,12}[:：]"#, options: .regularExpression) == nil && !$0.contains("纯音乐") }
                .joined(separator: "\n")
            let lines = parse(body)
            if lines.count > 5 { return lines }
        }
        return []
    }

    private static func start(_ lines: [LyricLine]) -> Double { lines.first { !$0.text.isEmpty }?.time ?? 0 }

    private static func search(_ q: [URLQueryItem]) async -> [Item] {
        var comps = URLComponents(string: "https://lrclib.net/api/search")!
        comps.queryItems = q
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.setValue("MusicGlass/1.0 (personal macOS player)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return [] }
        return (try? JSONDecoder().decode([Item].self, from: data)) ?? []
    }

    /// 가사와 곡의 길이 차이(초). 클수록 싱크가 어긋날 가능성이 크다.
    private static func gap(_ i: Item, _ t: Track) -> Double {
        guard let d = i.duration, let td = t.duration else { return 10 }
        return abs(d - td)
    }

    private static func score(_ i: Item, _ t: Track) -> Double {
        var s = 0.0
        if i.syncedLyrics?.isEmpty == false { s += 20 }
        return s - min(gap(i, t), 30)   // 길이가 가장 가까운 판을 고른다 (다른 판이면 싱크가 밀린다)
    }

    private static func artistMatches(_ i: Item, _ t: Track) -> Bool {
        let first = t.artist.components(separatedBy: ",").first ?? ""
        let key = normalizeForMatch(first), a = normalizeForMatch(i.artistName ?? "")
        if key.isEmpty { return true }
        if a.isEmpty { return false }
        // "Miiro (미로)" ↔ "Miiro" 같은 표기 차이는 허용
        let alt = first.lowercased().components(separatedBy: CharacterSet(charactersIn: "()[]")).map(normalizeForMatch).filter { !$0.isEmpty }
        return a.contains(key) || key.contains(a) || alt.contains { a.contains($0) || $0.contains(a) }
    }

    /// 곡 정보에 없는 낯선 문자(힌디·타밀·태국·아랍·키릴 등)로 된 가사인지
    private static func foreignScript(_ i: Item, _ t: Track) -> Bool {
        let ranges: [ClosedRange<UInt32>] = [0x0400...0x04FF, 0x0590...0x08FF, 0x0900...0x0DFF, 0x0E00...0x0EFF]
        func has(_ x: String, _ r: ClosedRange<UInt32>) -> Bool { x.unicodeScalars.contains { r.contains($0.value) } }
        let lyrics = i.syncedLyrics ?? i.plainLyrics ?? ""
        return ranges.contains { has(lyrics, $0) && !has(t.title + t.artist, $0) }
    }

    /// 엉뚱한 곡 가사가 붙지 않도록 제목·아티스트·길이를 모두 본다.
    private static func closeEnough(_ i: Item, _ t: Track) -> Bool {
        let want = normalizeForMatch(cleanTitle(t.title))
        let got = normalizeForMatch(i.trackName ?? "")
        // "Through the Night (밤편지)" 처럼 괄호 안에 한글 제목이 있는 경우도 같은 곡으로 본다
        let exact = !names(cleanTitle(t.title)).isDisjoint(with: names(i.trackName ?? ""))
        guard !want.isEmpty, !got.isEmpty, exact || want.contains(got) || got.contains(want) else { return false }
        if !artistMatches(i, t) {
            let a = normalizeForMatch(i.artistName ?? "")
            // 표기가 아예 다른 언어여도, 제목이 똑같고 길이가 2초 안이면 같은 곡으로 본다
            let distinct = want.count >= (want.allSatisfy(\.isASCII) ? 4 : 3)   // 너무 짧은 제목은 우연히 겹친다
            if a.isEmpty || !(exact && distinct && gap(i, t) <= 2) || foreignScript(i, t) { return false }
        }
        if let d = i.duration, let td = t.duration, abs(d - td) > 15 { return false }
        return true
    }

    /// 제목의 바깥 부분과 괄호 안 부분들
    private static func names(_ title: String) -> Set<String> {
        let inner = title.components(separatedBy: CharacterSet(charactersIn: "()[]")).dropFirst().map(normalizeForMatch)
        return Set(([normalizeForMatch(title)] + inner).filter { !$0.isEmpty && !$0.hasPrefix("feat") && !$0.hasPrefix("prod") })
    }

    /// "(Official Video)", "[MV]" 같은 꼬리표를 떼어낸다.
    static func cleanTitle(_ s: String) -> String {
        var t = s
        for pattern in [#"\s*[\(\[][^\)\]]*(official|mv|m/v|lyric|audio|video|visualizer|live|ver\.?)[^\)\]]*[\)\]]"#] {
            t = t.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    static func parse(_ lrc: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        let regex = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\]"#)
        for raw in lrc.components(separatedBy: .newlines) {
            let ns = raw as NSString
            let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let text = ns.substring(from: last.range.location + last.range.length).trimmingCharacters(in: .whitespaces)
            for m in matches {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
                lines.append(LyricLine(id: lines.count, time: min * 60 + sec, text: text))
            }
        }
        return lines.sorted { $0.time < $1.time }.enumerated().map { LyricLine(id: $0.offset, time: $0.element.time, text: $0.element.text) }
    }
}


/// Spicy Lyrics (api.spicylyrics.org): 음절 단위 싱크 · 피처링 파트 위치 · 코러스.
/// 개인 API 키가 필요하다 (developers.spicylyrics.org 에서 발급). 곡은 스포티파이 곡 id 로 찾는다.
enum SpicyLyrics {
    static var key: String {
        get { UserDefaults.standard.string(forKey: "spicyLyricsKey") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "spicyLyricsKey") }
    }
    nonisolated(unsafe) static var lastError: String?

    static func fetch(for track: Track) async -> LyricsResult? {
        let k = key
        guard !k.isEmpty else { return nil }
        guard let sid = await spotifyID(for: track, key: k) else { return nil }
        guard let data = await get("/lyrics/\(sid)", key: k),
              let any = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return parse(any)
    }

    private static func get(_ path: String, key: String) async -> Data? {
        guard let url = URL(string: "https://api.spicylyrics.org/v1" + path) else { return nil }
        for _ in 0..<2 {
            var req = URLRequest(url: url, timeoutInterval: 12)
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("MusicGlass/1.0 (personal macOS player)", forHTTPHeaderField: "User-Agent")
            guard let (d, r) = try? await URLSession.shared.data(for: req) else { return nil }
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { lastError = nil; return d }
            if code == 429, let w = Double((r as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") ?? ""), w <= 5 {
                try? await Task.sleep(for: .seconds(w)); continue
            }
            if code == 401 || code == 403 { lastError = "Spicy Lyrics 키가 거부됐어요 (\(code))." }
            return nil
        }
        return nil
    }

    /// 스포티파이 곡 id: 스포티파이 연동이 돼 있으면 거기서, 아니면 Spicy Lyrics 검색으로
    private static func spotifyID(for track: Track, key: String) async -> String? {
        if let s = await SpotifyAccount.shared.spotifyID(for: track) { return s }
        let title = Lyrics.cleanTitle(track.title).replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        let artist = primaryArtist(track.artist)
        var c = URLComponents(string: "https://x/tracks/search")!
        c.queryItems = [.init(name: "q", value: "\(title) \(artist)")]
        guard let q = c.percentEncodedQuery, let d = await get("/tracks/search?\(q)", key: key),
              let any = try? JSONSerialization.jsonObject(with: d) else { return nil }
        // 응답 모양을 모르니 트랙 같은 객체들을 훑어 이름·길이가 맞는 것의 id
        var cands: [[String: Any]] = []
        func walk(_ o: Any) {
            if let dct = o as? [String: Any] {
                if dct["id"] is String, (dct["name"] ?? dct["title"] ?? dct["Name"]) is String { cands.append(dct) }
                dct.values.forEach(walk)
            } else if let arr = o as? [Any] { arr.forEach(walk) }
        }
        walk(any)
        let want = flatText(title)
        for cnd in cands {
            let name = flatText((cnd["name"] ?? cnd["title"] ?? cnd["Name"]) as? String ?? "")
            guard !want.isEmpty, name.contains(want) || want.contains(name), !name.isEmpty else { continue }
            if let ms = (cnd["duration_ms"] ?? cnd["durationMs"] ?? cnd["duration"]) as? Double, let td = track.duration {
                let secs = ms > 10000 ? ms / 1000 : ms
                if abs(secs - td) > 6 { continue }
            }
            if let id = cnd["id"] as? String, id.count == 22 { return id }
        }
        return nil
    }

    // MARK: 해석

    static func parse(_ any: Any) -> LyricsResult? {
        guard var root = any as? [String: Any] else { return nil }
        // {"Body": {...}, "Status": 200, "Type": "object"} 꼴로 감싸여 올 수 있다
        if let b = root["Body"] as? [String: Any], root["Status"] != nil { root = b }
        if let d = root["data"] as? [String: Any] { root = d }
        let type = (root["Type"] as? String ?? "").lowercased()
        var credit = "Spicy Lyrics"
        let src = ((root["Source"] ?? root["source"] ?? root["Provider"] ?? root["provider"]) as? String ?? "").lowercased()
        if src.contains("apple") || src == "aml" || src == "am" { credit = "Apple Music, via Spicy Lyrics" }
        else if src.contains("musixmatch") || src == "mxm" { credit = "Musixmatch, via Spicy Lyrics" }
        if let by = (root["UploadedBy"] ?? root["uploadedBy"] ?? root["Author"] ?? root["uploader"]) as? String, !by.isEmpty { credit += " · uploaded by \(by)" }

        func num(_ v: Any?) -> Double? {
            if let d = v as? Double { return d }
            if let i = v as? Int { return Double(i) }
            if let s = v as? String { return Double(s) }
            return nil
        }
        // 초 단위가 기본, 큰 값이면 ms
        var msScale = false
        func t(_ v: Any?) -> Double? { num(v).map { msScale ? $0 / 1000 : $0 } }
        func syllables(_ o: Any?) -> [LyricWord] {
            guard let arr = ((o as? [String: Any])?["Syllables"] ?? o) as? [[String: Any]] else { return [] }
            return arr.compactMap { s in
                guard let text = s["Text"] as? String, let st = t(s["StartTime"]), let en = t(s["EndTime"]) else { return nil }
                return LyricWord(text: text, start: st, end: en, partOfWord: s["IsPartOfWord"] as? Bool ?? false)
            }
        }

        if type == "static" || root["Lines"] != nil && root["Content"] == nil {
            let lines = (root["Lines"] as? [[String: Any]] ?? []).compactMap { $0["Text"] as? String }
            guard !lines.isEmpty else { return nil }
            return LyricsResult(synced: [], plain: lines.joined(separator: "\n"), source: credit)
        }
        guard let content = root["Content"] as? [[String: Any]], !content.isEmpty else { return nil }
        // 단위 추정: 첫 줄 시작 시각이 1000 넘으면 ms
        let probe = content.first.flatMap { c -> Double? in
            num((c["Lead"] as? [String: Any])?["StartTime"]) ?? num(c["StartTime"])
        } ?? 0
        msScale = probe > 1000

        var out: [LyricLine] = []
        for (i, c) in content.enumerated() {
            let opp = c["OppositeAligned"] as? Bool ?? false
            if let lead = c["Lead"] as? [String: Any] {
                let ws = syllables(lead)
                guard let st = t(lead["StartTime"]) ?? ws.first?.start else { continue }
                let text = joinWords(ws)
                let bg = (c["Background"] as? [[String: Any]] ?? []).flatMap { syllables($0) }
                out.append(LyricLine(id: i, time: st, text: text, end: t(lead["EndTime"]) ?? ws.last?.end, words: ws, opposite: opp, background: bg))
            } else if let text = c["Text"] as? String, let st = t(c["StartTime"]) {
                out.append(LyricLine(id: i, time: st, text: text, end: t(c["EndTime"]), opposite: opp))
            }
        }
        guard !out.isEmpty else { return nil }
        out.sort { $0.time < $1.time }
        out = out.enumerated().map { i, l in var l = l; l = LyricLine(id: i, time: l.time, text: l.text, end: l.end, words: l.words, opposite: l.opposite, background: l.background); return l }
        _ = type
        return LyricsResult(synced: out, plain: nil, source: credit)
    }

    static func joinWords(_ ws: [LyricWord]) -> String {
        var s = ""
        for (i, w) in ws.enumerated() {
            s += w.text
            if i < ws.count - 1 && !w.partOfWord { s += " " }
        }
        return s
    }
}
