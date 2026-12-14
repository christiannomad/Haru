import Foundation

/// 가사 DB(LRCLIB 등)에 없는 곡: 유튜브 자막으로 가사를 만든다.
/// 올린 사람이 직접 단 자막(가사 자막)만 쓴다. 자동 자막은 쓰지 않는다.
enum CaptionLyrics {
    /// 플레이어가 곡 소리를 받는 중인지 (Player 가 채운다)
    @MainActor static var playerBusy: () -> Bool = { false }

    static func fetch(for track: Track) async -> LyricsResult? {
        // 자막 찾기는 yt-dlp 를 여러 번 돌려 무겁다 → 노래가 먼저 나오도록 소리 준비가 끝날 때까지 기다렸다가 시작
        for _ in 0..<100 {
            if !(await MainActor.run { playerBusy() }) { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        var ids: [String] = []
        if track.id.count == 11 { ids.append(track.id) }
        // 같은 곡의 다른 영상 (음원 Topic 영상은 자막이 없다)
        let artist = track.artist.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? track.artist
        let title = Lyrics.cleanTitle(track.title)
        let core = flatText(title.replacingOccurrences(of: #"\s*[\(\[].*$"#, with: "", options: .regularExpression))
        if let found = try? await YTDLP.search("\(artist) \(title)") {
            for c in found where !ids.contains(c.id) && !(c.channel ?? "").hasSuffix(" - Topic") {
                guard core.isEmpty || flatText(c.title).contains(core) else { continue }
                if let d = track.duration, let cd = c.duration, abs(d - cd) > 8 { continue }   // 길이가 다르면 싱크가 안 맞는다
                if YTDLP.looksNonMusic(c.title) { continue }
                ids.append(c.id)
                if ids.count >= 3 { break }
            }
        }
        let lang = songLanguage(track)
        for id in ids {
            if let (r, _) = await captions(id, lang: lang) { return r }
        }
        return nil
    }

    /// (가사, 올린 사람이 단 자막인지)
    /// 곡 언어: 제목·가수에 한글이 있으면 ko, 가나가 있으면 ja, 모르면 nil
    static func songLanguage(_ t: Track) -> String? {
        let s = t.title + t.artist
        if s.unicodeScalars.contains(where: { (0xAC00...0xD7A3).contains($0.value) }) { return "ko" }
        if s.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) { return "ja" }
        return nil
    }

    private static func captions(_ id: String, lang: String?) async -> (LyricsResult, Bool)? {
        guard let out = await YTDLP.runRetrying(["-J", "--skip-download", "--no-warnings", "https://www.youtube.com/watch?v=\(id)"]),
              let d = out.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        func json3(_ list: Any?) -> URL? {
            guard let fs = list as? [[String: Any]],
                  let u = fs.first(where: { ($0["ext"] as? String) == "json3" })?["url"] as? String else { return nil }
            return URL(string: u)
        }
        // 1) 직접 단 자막: 한국어 > 영어 > 일본어 > 아무거나
        if let subs = root["subtitles"] as? [String: Any] {
            let keys = subs.keys.filter { $0 != "live_chat" }
            // 한국 노래에 달린 영어 자막은 번역이다 → 곡 언어를 알면 그 언어 자막만
            let order = lang.map { [$0] } ?? ["ko", "en", "ja"]
            var pick = order.compactMap { p in keys.first { $0 == p || $0.hasPrefix(p + "-") } }.first
            if pick == nil, lang == nil { pick = keys.sorted().first }
            if let k = pick, let u = json3(subs[k]), let r = await load(u), r.synced.count >= 4, matchesLanguage(r, lang) {
                var r = r; r.source = "YouTube 자막"; return (r, true)
            }
        }
        // 자동 자막(음성 인식)은 엉터리가 많아서 쓰지 않는다
        return nil
    }

    /// 자막 내용이 정말 그 언어인지 (언어 표시가 잘못 붙은 번역 자막 거르기)
    static func matchesLanguage(_ r: LyricsResult, _ lang: String?) -> Bool {
        guard let lang else { return true }
        let range: ClosedRange<UInt32> = lang == "ko" ? 0xAC00...0xD7A3 : 0x3040...0x30FF
        let hit = r.synced.filter { $0.text.unicodeScalars.contains { range.contains($0.value) } }.count
        return Double(hit) >= Double(r.synced.count) * 0.3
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
        var raw: [(start: Double, end: Double, words: [LyricWord])] = []
        for e in events {
            guard let segs = e["segs"] as? [[String: Any]], let t0 = (e["tStartMs"] as? Double) ?? (e["tStartMs"] as? Int).map(Double.init) else { continue }
            let dur = (e["dDurationMs"] as? Double) ?? (e["dDurationMs"] as? Int).map(Double.init) ?? 2000
            var ws: [(String, Double)] = []
            for s in segs {
                let txt = clean(s["utf8"] as? String ?? "")
                guard !txt.isEmpty else { continue }
                let off = (s["tOffsetMs"] as? Double) ?? (s["tOffsetMs"] as? Int).map(Double.init) ?? 0
                ws.append((txt, (t0 + off) / 1000))
            }
            guard !ws.isEmpty else { continue }
            let end = (t0 + dur) / 1000
            let words = ws.enumerated().map { i, w in
                LyricWord(text: w.0, start: w.1, end: i + 1 < ws.count ? ws[i + 1].1 : min(end, w.1 + 1.2))
            }
            raw.append((ws[0].1, end, words))
        }
        guard !raw.isEmpty else { return nil }
        raw.sort { $0.start < $1.start }
        // 자동 자막은 "Break the" / "border line." 처럼 잘게 끊긴다 → 짧은 조각은 바로 뒤 줄과 붙인다
        var merged: [(start: Double, end: Double, words: [LyricWord])] = []
        for r in raw {
            if var last = merged.last, last.words.count <= 3, r.start - last.end < 0.8 || r.start - last.words.last!.start < 1.6,
               last.words.count + r.words.count <= 10 {
                last.words += r.words; last.end = max(last.end, r.end)
                merged[merged.count - 1] = last
            } else { merged.append(r) }
        }
        raw = merged
        var lines: [LyricLine] = []
        for (i, r) in raw.enumerated() {
            let text = r.words.map(\.text).joined(separator: " ")
            let next = i + 1 < raw.count ? raw[i + 1].start : r.end
            // 단어 시각이 한 덩어리로만 오면(직접 단 자막) 줄 단위로 둔다
            let wordLevel = Set(r.words.map(\.start)).count > 1
            lines.append(LyricLine(id: i, time: r.start, text: text, end: min(r.end, next),
                                   words: wordLevel ? r.words : []))
        }
        return LyricsResult(synced: lines)
    }
}
