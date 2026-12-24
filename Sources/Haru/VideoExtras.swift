import CryptoKit
import Foundation

// MARK: SponsorBlock — 영상 속 스폰서·자체 홍보·구독 요청 구간 건너뛰기 (sponsor.ajay.app 공개 API)

struct SBSegment: Hashable {
    let start: Double
    let end: Double
    let category: String
    let uuid: String

    var label: String {
        switch category {
        case "sponsor": return "스폰서"
        case "selfpromo": return "자체 홍보"
        case "interaction": return "구독·좋아요 요청"
        default: return "광고"
        }
    }
}

enum SponsorBlock {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "sponsorBlock") as? Bool ?? true }
    static let categories = ["sponsor", "selfpromo", "interaction"]
    @Guarded private static var cache: [String: [SBSegment]] = [:]

    /// 영상 id 의 앞 4글자(해시)만 보내서, 서버가 어떤 영상을 보는지 알 수 없게 한다
    static func fetch(_ id: String) async -> [SBSegment] {
        if let c = cache[id] { return c }
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let cats = "[" + categories.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        var comps = URLComponents(string: "https://sponsor.ajay.app/api/skipSegments/\(hash.prefix(4))")!
        comps.queryItems = [URLQueryItem(name: "categories", value: cats), URLQueryItem(name: "actionTypes", value: "[\"skip\"]")]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return [] }
        // 404 = 이 해시로 올라온 구간이 없다 (정상)
        if http.statusCode == 404 { cache[id] = []; return [] }
        guard http.statusCode == 200, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [SBSegment] = []
        for v in arr where (v["videoID"] as? String) == id {
            for s in (v["segments"] as? [[String: Any]]) ?? [] {
                guard let r = s["segment"] as? [Double], r.count == 2, r[1] - r[0] > 1,
                      let cat = s["category"] as? String, (s["actionType"] as? String ?? "skip") == "skip" else { continue }
                out.append(SBSegment(start: r[0], end: r[1], category: cat, uuid: s["UUID"] as? String ?? "\(r[0])"))
            }
        }
        out.sort { $0.start < $1.start }
        cache[id] = out
        return out
    }
}

/// 재생 위치가 건너뛸 구간에 들어오면 알려 준다
@MainActor
final class SBSkipper {
    private(set) var segments: [SBSegment] = []
    private var loadedID = ""
    private var ignored = Set<String>()

    func prepare(_ id: String) {
        guard SponsorBlock.enabled, id.count == 11, id != loadedID else { return }
        loadedID = id; segments = []; ignored = []
        Task { [weak self] in
            let s = await SponsorBlock.fetch(id)
            guard let self, self.loadedID == id else { return }
            self.segments = s
        }
    }

    func reset() { loadedID = ""; segments = []; ignored = [] }

    func check(_ t: Double) -> SBSegment? {
        guard SponsorBlock.enabled else { return nil }
        return segments.first { !ignored.contains($0.uuid) && t >= $0.start && t < $0.end - 0.4 }
    }

    /// 되돌리기: 이 구간은 이번엔 건너뛰지 않는다
    func ignore(_ s: SBSegment) { ignored.insert(s.uuid) }
}

// MARK: 챕터 — 영상 설명의 "0:00 제목" 줄에서 읽는다 (유튜브와 같은 규칙)

struct Chapter: Hashable {
    let start: Double
    let title: String
}

enum Chapters {
    @Guarded private static var cache: [String: [Chapter]] = [:]

    static func parse(_ description: String) -> [Chapter] {
        let re = try! NSRegularExpression(pattern: #"^[\s\-–—•▶►\[\(]*((?:\d{1,2}:)?\d{1,2}:\d{2})[\s\]\)\-–—:|.]*(\S.*)$"#)
        var out: [Chapter] = []
        for raw in description.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            guard let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let tr = Range(m.range(at: 1), in: line), let nr = Range(m.range(at: 2), in: line) else { continue }
            let parts = line[tr].split(separator: ":").compactMap { Double($0) }
            let secs = parts.reduce(0) { $0 * 60 + $1 }
            out.append(Chapter(start: secs, title: line[nr].trimmingCharacters(in: .whitespaces)))
        }
        // 유튜브 규칙: 0:00 으로 시작, 2개 이상, 시간 순서
        guard out.count >= 2, out[0].start < 1, zip(out, out.dropFirst()).allSatisfy({ $0.start < $1.start }) else { return [] }
        return out
    }

    static func current(_ cs: [Chapter], at t: Double) -> Int? {
        cs.lastIndex { $0.start <= t + 0.2 }
    }

    static func fetch(videoID: String) async -> [Chapter] {
        if let c = cache[videoID] { return c }
        guard videoID.count == 11, let root = await InnerTube.player(videoID: videoID),
              let desc = (root["videoDetails"] as? [String: Any])?["shortDescription"] as? String else { return [] }
        let c = parse(desc)
        cache[videoID] = c
        return c
    }
}

// MARK: Return YouTube Dislike · DeArrow (공개 API)

enum YTExtras {
    struct Votes { let likes: Int; let dislikes: Int }
    @Guarded private static var votesCache: [String: Votes] = [:]
    @Guarded private static var titleCache: [String: String] = [:]

    static var dearrowEnabled: Bool { UserDefaults.standard.object(forKey: "dearrow") as? Bool ?? true }

    static func votes(_ id: String) async -> Votes? {
        if let v = votesCache[id] { return v }
        guard id.count == 11, let url = URL(string: "https://returnyoutubedislikeapi.com/votes?videoId=\(id)") else { return nil }
        var req = URLRequest(url: url); req.timeoutInterval = 8
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let l = o["likes"] as? Int, let dl = o["dislikes"] as? Int else { return nil }
        let v = Votes(likes: l, dislikes: dl)
        votesCache[id] = v
        return v
    }

    /// DeArrow: 사람들이 고쳐 쓴 제목이 있으면 그 제목 (낚시 제목 대신)
    static func betterTitle(_ id: String) async -> String? {
        guard dearrowEnabled else { return nil }
        if let t = titleCache[id] { return t.isEmpty ? nil : t }
        guard id.count == 11, let url = URL(string: "https://sponsor.ajay.app/api/branding?videoID=\(id)") else { return nil }
        var req = URLRequest(url: url); req.timeoutInterval = 8
        guard let (d, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        let titles = (o["titles"] as? [[String: Any]]) ?? []
        let pick = titles.first { ($0["original"] as? Bool) == false && (($0["locked"] as? Bool) == true || ($0["votes"] as? Int ?? 0) >= 1) }
        let t = (pick?["title"] as? String)?.replacingOccurrences(of: ">", with: "").trimmingCharacters(in: .whitespaces) ?? ""
        titleCache[id] = t
        return t.isEmpty ? nil : t
    }

    static func compact(_ n: Int) -> String {
        if n >= 100_000_000 { return String(format: "%.1f억", Double(n) / 100_000_000) }
        if n >= 10_000 { return String(format: "%.1f만", Double(n) / 10_000) }
        if n >= 1000 { return String(format: "%.1f천", Double(n) / 1000) }
        return "\(n)"
    }
}

/// 재생목록에서 본 영상 기억하기: 시청 기록에서 누르면 그 재생목록으로 이어 재생한다
enum VideoPlaylists {
    private static let key = "videoPlaylists"
    static func remember(_ ids: [String], list: String) {
        var m = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        for id in ids { m[id] = list }
        if m.count > 4000 { for k in m.keys.prefix(m.count - 4000) { m[k] = nil } }
        UserDefaults.standard.set(m, forKey: key)
    }
    static func listID(for id: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[id]
    }
}

// MARK: 눌러서 이동하는 타임스탬프 (설명·댓글의 "3:45", "1:02:10")

enum Timestamps {
    private static let re = try! NSRegularExpression(pattern: #"(?<![\d:])(?:(\d{1,2}):)?([0-5]?\d):([0-5]\d)(?![\d:])"#)

    /// 글 속의 시간 표시를 링크로 바꾼다 (누르면 haruseek://초)
    static func link(_ s: String) -> AttributedString {
        var out = AttributedString(s)
        let ns = s as NSString
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            func g(_ i: Int) -> Double { m.range(at: i).location == NSNotFound ? 0 : Double(ns.substring(with: m.range(at: i))) ?? 0 }
            let sec = g(1) * 3600 + g(2) * 60 + g(3)
            guard let r = Range(m.range, in: s), let a = AttributedString.Index(r.lowerBound, within: out),
                  let b = AttributedString.Index(r.upperBound, within: out), let url = URL(string: "haruseek://\(Int(sec))") else { continue }
            out[a..<b].link = url
            out[a..<b].foregroundColor = .init(red: 0.24, green: 0.65, blue: 1.0)
        }
        return out
    }

    static func seconds(from url: URL) -> Double? {
        guard url.scheme == "haruseek", let h = url.host, let v = Double(h) else { return nil }
        return v
    }
}
