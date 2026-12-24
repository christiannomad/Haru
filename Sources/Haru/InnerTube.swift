import Foundation

/// 여러 스레드가 함께 읽고 쓰는 전역 캐시용 자물쇠 래퍼.
/// 딕셔너리를 자물쇠 없이 동시에 바꾸면 메모리가 깨져 앱이 이상하게 죽는다.
@propertyWrapper
final class Guarded<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(wrappedValue: Value) { value = wrappedValue }
    var wrappedValue: Value {
        get { lock.lock(); defer { lock.unlock() }; return value }
        _modify { lock.lock(); defer { lock.unlock() }; yield &value }
    }
}
import AVFoundation
import VideoToolbox
import CryptoKit
import Network

/// 유튜브 내부 API(InnerTube)로 음원 주소를 바로 받는다. yt-dlp(3~5초)보다 빠르다(1초 안팎).
/// visionOS 앱처럼 요청하고, 유튜브 첫 접속 때 주는 익명 방문자 토큰(visitorData)을 붙인다.
/// 막히거나 형식이 바뀌면 nil → 호출한 쪽이 yt-dlp 로 돌아간다.
enum InnerTube {
    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 6
        c.timeoutIntervalForResource = 8
        c.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: c)
    }()

    private actor Visitor {
        var value: String?
        var fetching: Task<String?, Never>?
        func get(refresh: Bool = false) async -> String? {
            if refresh { value = nil }
            if let value { return value }
            if let fetching { return await fetching.value }
            let t = Task<String?, Never> {
                var req = URLRequest(url: URL(string: "https://www.youtube.com/sw.js_data")!)
                req.setValue(InnerTube.ua, forHTTPHeaderField: "User-Agent")
                guard let (d, _) = try? await InnerTube.session.data(for: req),
                      let s = String(data: d, encoding: .utf8),
                      let r = s.range(of: #""(Cg[A-Za-z0-9_%\-]{20,})""#, options: .regularExpression) else { return nil }
                return String(s[r].dropFirst().dropLast())
            }
            fetching = t
            let v = await t.value
            fetching = nil
            value = v
            return v
        }
        func reset() { value = nil; fetching = nil }
    }
    private static let visitor = Visitor()

    /// 유튜브에 묻는 앱 종류. 앞의 것이 거절당하면(VPN 주소에서 흔하다) 다음 것으로 묻는다.
    private struct Client { let name, id, version, ua: String; let extra: [String: Any] }
    nonisolated(unsafe) private static let clients: [Client] = [
        Client(name: "VISIONOS", id: "101", version: "1.02", ua: ua,
               extra: ["deviceMake": "Apple", "deviceModel": "RealityDevice17,1", "osName": "visionOS", "osVersion": "26.5.23O471"]),
        Client(name: "IOS", id: "5", version: "20.10.4", ua: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
               extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"]),
        Client(name: "ANDROID_VR", id: "28", version: "1.65.10", ua: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
               extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "osName": "Android", "osVersion": "12L", "androidSdkVersion": 32]),
    ]
    /// 마지막으로 거절당한 이유 (재생 실패 안내에 붙인다)
    nonisolated(unsafe) static var lastReason: String?
    /// 방금 요청을 유튜브가 거절했는지 (네트워크 오류와 구분 — 거절이면 웹 플레이어로 튼다)
    nonisolated(unsafe) static var refused = false

    /// 네트워크(와이파이·VPN)가 바뀌면 알린다. 유튜브가 준 재생 주소는 받을 때의 IP 에서만 열리기 때문.
    static let networkChanged = Notification.Name("mg.networkChanged")
    private static let watcher: NWPathMonitor = {
        let monitor = NWPathMonitor()
        nonisolated(unsafe) var last: String?   // 아래 큐에서만 읽고 쓴다
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            let now = path.availableInterfaces.map(\.name).joined(separator: ",") + "|" + path.gateways.map { "\($0)" }.joined(separator: ",")
            defer { last = now }
            guard let old = last, old != now else { return }
            session.flush {}
            URLSession.shared.flush {}
            candLock.withLock { cands.removeAll() }
            Task {
                await visitor.reset()
                await MainActor.run { NotificationCenter.default.post(name: networkChanged, object: nil) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "mg.network"))
        return monitor
    }()

    /// 유튜브가 지금 접속을 어느 나라로 보는지 (VPN 서버 위치와 다를 수 있다). 10분 동안 기억.
    @Guarded private static var regionCache: (String, Date)?
    static func detectedRegion() async -> String? {
        if let (r, d) = regionCache, Date().timeIntervalSince(d) < 600 { return r }
        var req = URLRequest(url: URL(string: "https://www.youtube.com/")!)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 6
        guard let (d, _) = try? await session.data(for: req), let s = String(data: d, encoding: .utf8),
              let r = s.range(of: #""GL":"([A-Z]{2})""#, options: .regularExpression) else { return nil }
        let code = String(s[r].dropFirst(6).prefix(2))
        regionCache = (code, Date())
        return code
    }

    /// 앱 시작 때 미리 받아 두면 첫 곡도 빠르다
    static func prewarm() { _ = watcher; Task { _ = await visitor.get() } }

    /// 후보 주소 기억 (재생이 막히면 다음 후보를 쓰려고)
    private static let candLock = NSLock()
    nonisolated(unsafe) private static var cands: [String: [URL]] = [:]

    static func audioURL(videoID: String) async -> URL? {
        await audioCandidates(videoID: videoID).first
    }

    /// 재생 가능한 소리 주소를 좋은 순서로: itag 140(128k) > 141(256k) > 그 밖의 audio/mp4
    static func audioCandidates(videoID: String) async -> [URL] {
        let fs = (await player(videoID: videoID)?["streamingData"] as? [String: Any])?["adaptiveFormats"] as? [[String: Any]]
        let list = m4a(fs ?? [])
        candLock.withLock { cands[videoID] = list }
        return list
    }

    /// 지금 쓰던 주소(excluding)가 막혔을 때 다음 후보 (없으면 nil)
    static func alternateAudio(videoID: String, excluding: URL?) -> URL? {
        candLock.lock(); defer { candLock.unlock() }
        let list = cands[videoID] ?? []
        guard let ex = excluding else { return list.first }
        return list.first { $0 != ex }
    }

    /// 노래용 HLS 소리 주소. m4a 직접 주소는 소리가 나기까지 9~23초 걸리는데 이건 2~4초면 난다.
    /// 막힐 때 갈아탈 m4a 후보도 같은 응답에서 함께 챙겨 둔다.
    static func hlsAudio(videoID: String) async -> URL? {
        guard let root = await player(videoID: videoID, needHLS: true),
              let sd = root["streamingData"] as? [String: Any],
              let m = sd["hlsManifestUrl"] as? String, let master = URL(string: m) else { return nil }
        let direct = m4a(sd["adaptiveFormats"] as? [[String: Any]] ?? [])
        candLock.withLock { cands[videoID] = direct }
        var req = URLRequest(url: master, timeoutInterval: 4)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: req) else { return nil }
        let lines = String(decoding: d, as: UTF8.self).split(separator: "\n")
            .filter { $0.hasPrefix("#EXT-X-MEDIA") && $0.contains("TYPE=AUDIO") && $0.contains("GROUP-ID=\"234\"") }
        // 더빙이 여러 개인 영상은 원래 소리를 고른다
        guard let line = lines.first(where: { $0.lowercased().contains("original") })
                ?? lines.first(where: { $0.contains("DEFAULT=YES") }) ?? lines.first,
              let r = line.range(of: "URI=\""), let end = line[r.upperBound...].firstIndex(of: "\"") else { return nil }
        return URL(string: String(line[r.upperBound..<end]))
    }

    /// 플레이어 응답 전체 (자막 목록 등). 거절당하면 토큰을 새로 받고, 그래도 안 되면 다른 앱 종류로 묻는다.
    /// needHLS 면 HLS 주소를 주는 응답을 먼저 찾는다 (없으면 주는 것 아무거나).
    static func player(videoID: String, needHLS: Bool = false) async -> [String: Any]? {
        var fallback: [String: Any]?
        refused = false
        for (i, client) in clients.enumerated() {
            var root = await playerJSON(videoID, client, refresh: false)
            if root == nil, i == 0 { root = await playerJSON(videoID, client, refresh: true) }
            guard let root else { continue }
            let sd = root["streamingData"] as? [String: Any]
            if !needHLS || sd?["hlsManifestUrl"] != nil { return root }
            if fallback == nil || muxed(sd) != nil { fallback = root }
        }
        return fallback
    }

    /// 영상 주소: HLS, 없으면 소리까지 든 mp4 (360p)
    static func videoURL(_ root: [String: Any]) -> URL? {
        let sd = root["streamingData"] as? [String: Any]
        return (sd?["hlsManifestUrl"] as? String).flatMap(URL.init(string:)) ?? muxed(sd)
    }

    private static func muxed(_ sd: [String: Any]?) -> URL? {
        let fs = sd?["formats"] as? [[String: Any]] ?? []
        return fs.first { $0["itag"] as? Int == 18 && $0["url"] is String }.flatMap { URL(string: $0["url"] as! String) }
    }

    /// 영상 재생용 HLS 주소 (yt-dlp 를 거치지 않고 바로, 보통 1초 안쪽)
    static func videoStream(videoID: String) async -> (hls: URL, title: String)? {
        guard let root = await player(videoID: videoID, needHLS: true),
              let sd = root["streamingData"] as? [String: Any],
              let m = sd["hlsManifestUrl"] as? String, let url = URL(string: m) else { return nil }
        let title = ((root["videoDetails"] as? [String: Any])?["title"] as? String) ?? ""
        return (url, title)
    }

    private static func m4a(_ fs: [[String: Any]]) -> [URL] {
        let audio = fs.filter { ($0["mimeType"] as? String ?? "").hasPrefix("audio/mp4") && $0["url"] is String }
        func rank(_ f: [String: Any]) -> Int { switch f["itag"] as? Int { case 140: return 0; case 141: return 1; default: return 2 } }
        let sorted = audio.sorted { rank($0) < rank($1) }
        // 풀어야 하는 값(n)이 붙어 오는 주소는 yt-dlp 에 맡긴다
        return sorted.compactMap { f -> URL? in
            guard let s = f["url"] as? String, !s.contains("&n="), !s.contains("?n=") else { return nil }
            return URL(string: s)
        }
    }

    private static func playerJSON(_ id: String, _ client: Client, refresh: Bool) async -> [String: Any]? {
        let vd = await visitor.get(refresh: refresh)
        var info: [String: Any] = client.extra
        info["clientName"] = client.name; info["clientVersion"] = client.version
        info["hl"] = ytHL; info["gl"] = "KR"
        if let vd { info["visitorData"] = vd }
        let body: [String: Any] = ["context": ["client": info], "videoId": id, "contentCheckOk": true, "racyCheckOk": true]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(client.ua, forHTTPHeaderField: "User-Agent")
        req.setValue(client.id, forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(client.version, forHTTPHeaderField: "X-YouTube-Client-Version")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        if let vd { req.setValue(vd, forHTTPHeaderField: "X-Goog-Visitor-Id") }
        guard let (d, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        let status = root["playabilityStatus"] as? [String: Any]
        guard status?["status"] as? String == "OK" else {
            lastReason = status?["reason"] as? String
            refused = true
            return nil
        }
        lastReason = nil
        refused = false
        return root
    }
}

extension InnerTube {
    /// 업로드 날짜 ("2024년 3월 5일 · 8개월 전"). 못 찾으면 nil.
    static func uploadText(videoID: String) async -> String? {
        if let c = uploadCache[videoID] { return c }
        // 로그인 없는 player 응답엔 날짜가 빠져 있다 → 영상 페이지 정보(next)에서 읽는다
        if let p = await primaryInfo(videoID: videoID),
           let date = (p["dateText"] as? [String: Any])?["simpleText"] as? String {
            let rel = (p["relativeDateText"] as? [String: Any])?["simpleText"] as? String
            let out = [date, rel].compactMap { $0 }.joined(separator: " · ")
            uploadCache[videoID] = out
            return out
        }
        guard let root = await player(videoID: videoID),
              let mf = (root["microformat"] as? [String: Any])?["playerMicroformatRenderer"] as? [String: Any],
              let raw = (mf["publishDate"] ?? mf["uploadDate"]) as? String else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime, .withTimeZone]
        let d = iso.date(from: raw) ?? { () -> Date? in let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.date(from: String(raw.prefix(10))) }()
        guard let d else { return nil }
        let f = DateFormatter(); f.dateStyle = .long; f.locale = Locale(identifier: ytHL == "en" ? "en_US" : "ko_KR")
        let r = RelativeDateTimeFormatter(); r.unitsStyle = .full; r.locale = f.locale
        let out = f.string(from: d) + " · " + r.localizedString(for: d, relativeTo: Date())
        uploadCache[videoID] = out
        return out
    }
    @Guarded private static var uploadCache: [String: String] = [:]

    private static func primaryInfo(videoID: String) async -> [String: Any]? {
        let body: [String: Any] = ["context": ["client": ["clientName": "WEB", "clientVersion": "2.20260701.00.00", "hl": ytHL, "gl": "KR"]], "videoId": videoID]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) else { return nil }
        func find(_ o: Any) -> [String: Any]? {
            if let d = o as? [String: Any] {
                if let r = d["videoPrimaryInfoRenderer"] as? [String: Any] { return r }
                for v in d.values { if let r = find(v) { return r } }
            } else if let a = o as? [Any] {
                for v in a { if let r = find(v) { return r } }
            }
            return nil
        }
        return find(root)
    }
}

extension InnerTube {
    /// "조회수 12만회 · 3개월 전" 한 줄 (카드용). 못 찾으면 nil.
    static func metaLine(videoID: String) async -> String? {
        if let c = metaCache[videoID] { return c }
        await metaGate.enter(); defer { Task { await metaGate.leave() } }
        guard let root = await player(videoID: videoID) else { return nil }
        var parts: [String] = []
        if let v = ((root["videoDetails"] as? [String: Any])?["viewCount"] as? String).flatMap(Int.init) { parts.append(countText(v)) }
        if let u = await uploadText(videoID: videoID), let rel = u.components(separatedBy: " · ").last { parts.append(rel) }
        guard !parts.isEmpty else { return nil }
        let out = parts.joined(separator: " · ")
        metaCache[videoID] = out
        return out
    }
    private static func countText(_ n: Int) -> String {
        if ytHL == "en" {
            if n >= 1_000_000 { return String(format: "%.1fM views", Double(n) / 1e6) }
            if n >= 1000 { return String(format: "%.1fK views", Double(n) / 1e3) }
            return "\(n) views"
        }
        if n >= 100_000_000 { return String(format: "조회수 %.1f억회", Double(n) / 1e8) }
        if n >= 10_000 { return "조회수 \(n >= 1_000_000 ? "\(n / 10_000)" : String(format: "%.1f", Double(n) / 1e4))만회" }
        if n >= 1000 { return String(format: "조회수 %.1f천회", Double(n) / 1e3) }
        return "조회수 \(n)회"
    }
    @Guarded private static var metaCache: [String: String] = [:]
}

extension InnerTube {
    @Guarded private static var origTitles: [String: String] = [:]
    /// 올린 사람이 붙인 원래 제목. 검색·목록의 제목은 기기 언어(영어)로 번역돼 오는 일이 있어서 플레이어 응답의 것을 쓴다.
    static func originalTitle(videoID: String) async -> String? {
        if let t = origTitles[videoID] { return t }
        guard let root = await player(videoID: videoID),
              let t = (root["videoDetails"] as? [String: Any])?["title"] as? String, !t.isEmpty else { return nil }
        origTitles[videoID] = t
        return t
    }
    static func rememberOriginalTitle(_ root: [String: Any]?, videoID: String) {
        if let t = (root?["videoDetails"] as? [String: Any])?["title"] as? String, !t.isEmpty { origTitles[videoID] = t }
    }

    /// 채널 프로필 사진. 영상 페이지 정보(로그인 없이)에서 읽고 채널 이름별로 저장해 둔다. 못 찾으면 nil.
    static func channelAvatar(videoID: String, channel: String) async -> URL? {
        let key = channel.isEmpty ? videoID : channel
        if let u = savedAvatar(key) { return u }
        guard videoID.count == 11 else { return nil }
        await avatarGate.enter(); defer { Task { await avatarGate.leave() } }
        if let u = savedAvatar(key) { return u }   // 기다리는 동안 같은 채널을 받아 왔으면
        guard !Task.isCancelled else { return nil }
        let body: [String: Any] = ["context": ["client": ["clientName": "WEB", "clientVersion": "2.20260701.00.00", "hl": ytHL, "gl": "KR"]], "videoId": videoID]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d),
              let u = ownerAvatar(root) else { return nil }
        var all = UserDefaults.standard.dictionary(forKey: "channelAvatars") as? [String: String] ?? [:]
        all[key] = u.absoluteString
        UserDefaults.standard.set(all, forKey: "channelAvatars")
        return u
    }
    static func savedAvatar(_ key: String) -> URL? {
        (UserDefaults.standard.dictionary(forKey: "channelAvatars")?[key] as? String).flatMap(URL.init(string:))
    }
    private static func ownerAvatar(_ o: Any) -> URL? {
        if let d = o as? [String: Any] {
            if let r = d["videoOwnerRenderer"] as? [String: Any],
               let list = (r["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]],
               let s = list.last?["url"] as? String { return URL(string: s) }
            for v in d.values { if let u = ownerAvatar(v) { return u } }
        } else if let a = o as? [Any] {
            for v in a { if let u = ownerAvatar(v) { return u } }
        }
        return nil
    }
}
private let avatarGate = MetaGate()

extension InnerTube {
    /// 이 곡과 비슷한 곡들 (유튜브 "믹스", 로그인 없이). 대기열이 끝날 때 이어 붙인다.
    static func similarTracks(videoID: String) async -> [Track] {
        let body: [String: Any] = ["context": ["client": ["clientName": "WEB", "clientVersion": "2.20260701.00.00", "hl": ytHL, "gl": "KR"]],
                                   "videoId": videoID, "playlistId": "RD" + videoID]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpShouldHandleCookies = false
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) else { return [] }
        var out: [Track] = []
        mixEntries(root, into: &out)
        return out
    }
    private static func mixEntries(_ o: Any, into out: inout [Track]) {
        if let d = o as? [String: Any] {
            if let r = d["playlistPanelVideoRenderer"] as? [String: Any] {
                let length = (r["lengthText"] as? [String: Any])?["simpleText"] as? String ?? ""
                let seconds = length.split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) }
                // 노래 길이인 것만 (모음·라이브 방송 제외)
                if let id = r["videoId"] as? String, seconds >= 60, seconds <= 600,
                   let title = (r["title"] as? [String: Any])?["simpleText"] as? String {
                    let by = (((r["longBylineText"] as? [String: Any])?["runs"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
                    let artist = by.replacingOccurrences(of: " - Topic", with: "")
                    out.append(Track(id: id, title: title, artist: artist, duration: Double(seconds), channel: by))
                }
                return
            }
            // 목록 순서를 지키려고 재생목록 칸을 따라간다
            for v in d.values { mixEntries(v, into: &out) }
        } else if let a = o as? [Any] {
            for v in a { mixEntries(v, into: &out) }
        }
    }
}

/// 카드 정보 요청이 한꺼번에 몰리지 않게 동시에 2개까지만
actor MetaGate {
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        if running >= 2 { await withCheckedContinuation { waiters.append($0) } } else { running += 1 }
    }
    func leave() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}
let metaGate = MetaGate()

/// 화질 하나만 남긴 재생 목록을 AVPlayer 에 직접 건네주는 로더 (안의 주소들은 AVPlayer 가 바로 받는다)
final class HLSMaster: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = HLSMaster()
    private let lock = NSLock()
    private var texts: [URL: Data] = [:]
    private let queue = DispatchQueue(label: "mg.hlsmaster")

    func register(_ text: String) -> URL {
        let u = URL(string: "mghls://master/\(UUID().uuidString).m3u8")!
        lock.withLock { texts[u] = Data(text.utf8) }
        return u
    }

    func item(for url: URL) -> AVPlayerItem {
        guard url.scheme == "mghls" else { return AVPlayerItem(url: url) }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return AVPlayerItem(asset: asset)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard let u = request.request.url, let data = lock.withLock({ texts[u] }) else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = "public.m3u-playlist"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
        }
        if let want = request.dataRequest {
            let start = min(Int(want.requestedOffset), data.count)
            let end = min(start + want.requestedLength, data.count)
            want.respond(with: data.subdata(in: start..<end))
        }
        request.finishLoading()
        return true
    }
}

extension InnerTube {
    /// VP9 (유튜브의 1440p·4K) 를 이 기기가 하드웨어로 풀 수 있는지
    static let vp9OK: Bool = {
        #if os(macOS)
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
        #else
        return false
        #endif
    }()

    /// 분리형 HLS 목록에서 AVPlayer 가 틀 수 있는(H.264/HEVC) 화질 하나만 남긴 목록을 만들어 그 화질로 바로 튼다.
    /// maxHeight 가 없으면 가장 높은 화질, 있으면 그 이하 중 가장 높은 화질. 실패하면 원래 주소 그대로.
    static func bestHLS(_ url: URL, maxHeight: Int? = nil) async -> URL {
        await masterInfo(url, rewrite: true, maxHeight: maxHeight).url
    }

    /// 마스터 목록을 **한 번만** 받아서: (재생에 쓸 주소, 고를 수 있는 화질들).
    /// rewrite 가 true 면 최고 화질(또는 maxHeight 이하 최고)만 남긴 목록으로 바꾼 주소, false 면 원래 주소.
    static func masterInfo(_ url: URL, rewrite: Bool, maxHeight: Int? = nil) async -> (url: URL, heights: [Int]) {
        guard url.pathExtension == "m3u8" else { return (url, []) }
        var req = URLRequest(url: url); req.timeoutInterval = 4   // 느리면 원래 주소로(AVPlayer 가 알아서 고름)
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let text = String(data: d, encoding: .utf8), text.hasPrefix("#EXTM3U") else { return (url, []) }
        let lines = text.components(separatedBy: "\n")
        struct V { var info: String; var uri: String; var h: Int; var bw: Int }
        var variants: [V] = [], head: [String] = []
        var i = 0
        while i < lines.count {
            let l = lines[i]
            if l.hasPrefix("#EXT-X-STREAM-INF"), i + 1 < lines.count {
                let c = l.lowercased()
                let ok = c.contains("avc1") || c.contains("hvc1") || c.contains("hev1") || (vp9OK && c.contains("vp09"))
                var h = 0, bw = 0
                if let r = l.range(of: #"RESOLUTION=\d+x(\d+)"#, options: .regularExpression) { h = l[r].dropFirst(11).split(separator: "x").compactMap { Int($0) }.min() ?? 0 }   // 세로 영상도 짧은 변 기준
                if let r = l.range(of: #"[,:]BANDWIDTH=\d+"#, options: .regularExpression) { bw = Int(l[r].split(separator: "=").last ?? "") ?? 0 }
                if ok { variants.append(V(info: l, uri: lines[i + 1], h: h, bw: bw)) }
                i += 2; continue
            }
            if l.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") { i += 1; continue }
            head.append(l); i += 1
        }
        let heights = variants.map(\.h).filter { $0 > 0 }
        let choices = Array(Set(heights)).sorted(by: >)
        guard rewrite, !heights.isEmpty else { return (url, choices) }
        let target: Int
        if let m = maxHeight { target = heights.filter { $0 <= m + 1 }.max() ?? heights.min()! } else { target = heights.max()! }
        // 같은 화질이면 일반(SDR) > HDR, 그리고 1080p 이하는 가벼운 H.264 우선
        func rank(_ v: V) -> Int {
            let c = v.info.lowercased()
            return (c.contains("video-range=pq") || c.contains("video-range=hlg") ? 0 : 2) + (v.h <= 1080 && c.contains("avc1") ? 1 : 0)
        }
        guard let best = variants.filter({ $0.h == target }).max(by: { (rank($0), $0.bw) < (rank($1), $1.bw) }) else { return (url, choices) }
        let out = (head.filter { !$0.isEmpty } + [best.info, best.uri]).joined(separator: "\n") + "\n"
        // 로컬 파일 목록은 AVPlayer 가 못 여는 경우가 많아, 앱이 직접 건네준다 (HLSMaster.item 으로 틀 것)
        return (HLSMaster.shared.register(out), choices)
    }
    /// 이 영상에서 고를 수 있는 화질(세로 픽셀) 목록
    static func heights(of url: URL) async -> [Int] {
        guard url.pathExtension == "m3u8", let (d, _) = try? await URLSession.shared.data(from: url), let t = String(data: d, encoding: .utf8) else { return [] }
        var hs = Set<Int>()
        for l in t.components(separatedBy: "\n") where l.hasPrefix("#EXT-X-STREAM-INF") {
            let c = l.lowercased()
            guard c.contains("avc1") || c.contains("hvc1") || c.contains("hev1"),
                  let r = l.range(of: #"RESOLUTION=\d+x(\d+)"#, options: .regularExpression), let h = l[r].dropFirst(11).split(separator: "x").compactMap({ Int($0) }).min() else { continue }
            hs.insert(h)
        }
        return hs.sorted(by: >)
    }
}

extension InnerTube {
    /// 본 영상을 내 유튜브 계정의 시청 기록에 남긴다. 맥·아이폰·아이패드(와 유튜브 앱)가 이 기록 하나를 같이 본다.
    /// 브라우저처럼 영상 정보를 받아, 거기 든 재생 보고 주소를 한 번 불러 준다.
    static func markWatched(videoID: String, cookies: [String: String]) async {
        guard videoID.count == 11, !noHistory.contains(videoID), let sid = cookies["SAPISID"] ?? cookies["__Secure-3PAPISID"] else { return }
        let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        let cookie = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        func request(_ url: URL) -> URLRequest {
            var r = URLRequest(url: url)
            r.setValue(ua, forHTTPHeaderField: "User-Agent")
            r.setValue(cookie, forHTTPHeaderField: "Cookie")
            r.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
            return r
        }
        func playbackURL(_ root: Any?) -> String? {
            (((root as? [String: Any])?["playbackTracking"] as? [String: Any])?["videostatsPlaybackUrl"] as? [String: Any])?["baseUrl"] as? String
        }
        // 1) 가벼운 player 요청
        let origin = "https://www.youtube.com"
        let ts = Int(Date().timeIntervalSince1970)
        let hash = Insecure.SHA1.hash(data: Data("\(ts) \(sid) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
        var post = request(URL(string: "\(origin)/youtubei/v1/player?prettyPrint=false")!)
        post.httpMethod = "POST"
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
        post.setValue(origin, forHTTPHeaderField: "Origin")
        post.setValue(origin, forHTTPHeaderField: "X-Origin")
        post.httpBody = try? JSONSerialization.data(withJSONObject: ["videoId": videoID, "context": ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": "ko", "gl": "KR"]]])
        var tracking: String?
        if let (d, _) = try? await session.data(for: post) { tracking = playbackURL(try? JSONSerialization.jsonObject(with: d)) }
        // 2) 안 주면 시청 페이지에서 (브라우저가 받는 것과 같다)
        if tracking == nil, let (d, _) = try? await session.data(for: request(URL(string: "\(origin)/watch?v=\(videoID)")!)),
           let html = String(data: d, encoding: .utf8),
           let r = html.range(of: #""videostatsPlaybackUrl":\{"baseUrl":"[^"]+""#, options: .regularExpression),
           let start = html[r].range(of: "https:") {
            let raw = String(html[r][start.lowerBound...].dropLast())
            tracking = raw.replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "\\/", with: "/")
        }
        let cpn = cpnFor(videoID)
        defer { pinged.insert(videoID) }
        guard let tracking, var c = URLComponents(string: tracking), c.host?.hasSuffix("youtube.com") == true else { return }
        c.queryItems = (c.queryItems ?? []).filter { $0.name != "ver" && $0.name != "cpn" } + [URLQueryItem(name: "ver", value: "2"), URLQueryItem(name: "cpn", value: cpn)]
        if let u = c.url { _ = try? await session.data(for: request(u)) }
    }
}

/// HLS 에 든 음성(AI 더빙)·자막 고르기. 그냥 두면 AVPlayer 가 기기 언어를 보고 더빙을 틀어 버린다.
struct MediaTrack: Identifiable, Hashable {
    let id: String      // 언어 코드 (ko, en-US …)
    let name: String
    let original: Bool
}

extension InnerTube {
    private static func title(_ o: AVMediaSelectionOption) async -> String {
        for m in o.commonMetadata where m.commonKey == .commonKeyTitle {
            if let s = try? await m.load(.stringValue) { return s }
        }
        return o.displayName
    }

    /// 음성은 고른 언어(없으면 원본), 자막은 고른 언어(없으면 끔)로 맞추고 고를 수 있는 목록을 돌려준다
    @discardableResult
    static func applyTracks(_ item: AVPlayerItem, audio: String? = nil, subtitle: String? = nil) async -> (audio: [MediaTrack], subtitles: [MediaTrack]) {
        var out: (audio: [MediaTrack], subtitles: [MediaTrack]) = ([], [])
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) {
            var pairs: [(MediaTrack, AVMediaSelectionOption)] = []
            for o in group.options {
                let name = await title(o)
                let lang = o.extendedLanguageTag ?? name
                pairs.append((MediaTrack(id: lang, name: name.components(separatedBy: " - ").first ?? name,
                                         original: name.lowercased().contains("original")), o))
            }
            out.audio = pairs.map(\.0).sorted { ($0.original ? 0 : 1, $0.name) < ($1.original ? 0 : 1, $1.name) }
            let pick = pairs.first { $0.0.id == audio } ?? pairs.first { $0.0.original }
            if let pick { await MainActor.run { item.select(pick.1, in: group) } }
        }
        if let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) {
            var pick: AVMediaSelectionOption?
            for o in group.options {
                guard let lang = o.extendedLanguageTag else { continue }
                out.subtitles.append(MediaTrack(id: lang, name: await title(o), original: false))
                if lang == subtitle { pick = o }
            }
            let chosen = pick
            await MainActor.run { item.select(chosen, in: group) }
        }
        return out
    }
}


// MARK: 시청 지점을 유튜브 계정과 맞추기

extension InnerTube {
    /// 한 영상을 보는 동안 계속 같은 값을 써야 유튜브가 한 번의 시청으로 본다
    @Guarded private static var cpns: [String: String] = [:]
    @Guarded private static var pinged = Set<String>()
    /// 스포티파이에서 들은 곡(음원 id): 유튜브 시청 기록에 남기지 않는다
    @Guarded static var noHistory = Set<String>()
    private static func cpnFor(_ id: String) -> String {
        if let c = cpns[id] { return c }
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let c = String((0..<16).map { _ in chars.randomElement()! })
        cpns[id] = c
        return c
    }

    /// 앱이 정해 주는 보내기 함수 (로그인돼 있을 때만 보낸다)
    nonisolated(unsafe) static var resumePusher: (@Sendable (String, Double, Double) async -> Void)?
    @Guarded private static var pushTokens: [String: Int] = [:]
    @Guarded private static var lastPush: [String: Date] = [:]

    /// 보던 지점이 저장될 때마다 부른다. 멈추거나 닫으면(5초 조용하면) 바로 보내고, 계속 보는 중엔 30초에 한 번.
    static func queueResumePush(id: String, time: Double, duration: Double) {
        guard let push = resumePusher, id.count == 11, !noHistory.contains(id) else { return }
        let token = (pushTokens[id] ?? 0) + 1
        pushTokens[id] = token
        let due = Date().timeIntervalSince(lastPush[id] ?? .distantPast) > 30
        Task {
            if !due {
                try? await Task.sleep(for: .seconds(5))
                guard pushTokens[id] == token else { return }
            }
            lastPush[id] = Date()
            await push(id, time, duration)
        }
    }

    private static func authed(_ url: URL, cookies: [String: String], post: [String: Any]? = nil) -> URLRequest? {
        guard let sid = cookies["SAPISID"] ?? cookies["__Secure-3PAPISID"] else { return nil }
        let origin = "https://www.youtube.com"
        let ts = Int(Date().timeIntervalSince1970)
        let hash = Insecure.SHA1.hash(data: Data("\(ts) \(sid) \(origin)".utf8)).map { String(format: "%02x", $0) }.joined()
        var r = URLRequest(url: url)
        r.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        r.setValue(cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        r.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        r.setValue("SAPISIDHASH \(ts)_\(hash)", forHTTPHeaderField: "Authorization")
        r.setValue(origin, forHTTPHeaderField: "Origin")
        r.setValue(origin, forHTTPHeaderField: "X-Origin")
        if let post {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: post)
        }
        return r
    }

    private static func ephemeral() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }

    /// 여기서 본 지점을 내 계정에 알린다 (유튜브 앱·브라우저에서 이어 볼 수 있게)
    static func reportPosition(videoID: String, position: Double, duration: Double, cookies: [String: String]) async {
        guard videoID.count == 11, !noHistory.contains(videoID), duration > 30, position >= 10 else { return }
        let session = ephemeral()
        defer { session.finishTasksAndInvalidate() }
        if !pinged.contains(videoID) { await markWatched(videoID: videoID, cookies: cookies) }
        let body: [String: Any] = ["videoId": videoID, "context": ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": "ko", "gl": "KR"]]]
        guard let req = authed(URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!, cookies: cookies, post: body),
              let (d, _) = try? await session.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let base = (((root["playbackTracking"] as? [String: Any])?["videostatsWatchtimeUrl"]) as? [String: Any])?["baseUrl"] as? String,
              var c = URLComponents(string: base), c.host?.hasSuffix("youtube.com") == true else { return }
        let finished = duration - position < 20
        let pos = finished ? duration : position
        func t(_ x: Double) -> String { String(format: "%.3f", x) }
        let drop: Set<String> = ["ver", "cpn", "cmt", "st", "et", "len", "state", "final"]
        c.queryItems = (c.queryItems ?? []).filter { !drop.contains($0.name) } + [
            .init(name: "ver", value: "2"), .init(name: "cpn", value: cpnFor(videoID)),
            .init(name: "cmt", value: t(pos)), .init(name: "st", value: t(max(0, pos - 10))), .init(name: "et", value: t(pos)),
            .init(name: "len", value: t(duration)), .init(name: "state", value: finished ? "ended" : "paused"),
        ] + (finished ? [.init(name: "final", value: "1")] : [])
        if let u = c.url, let r = authed(u, cookies: cookies) { _ = try? await session.data(for: r) }
    }

    /// 응답 안의 영상별 '본 비율'(0~100)
    static func resumePercents(in root: Any) -> [String: Double] {
        var out: [String: Double] = [:]
        func percent(_ o: Any) -> Double? {
            if let d = o as? [String: Any] {
                for key in ["percentDurationWatched", "startPercent"] {
                    if let p = d[key] as? Double { return p }
                    if let p = d[key] as? Int { return Double(p) }
                }
                for v in d.values { if let p = percent(v) { return p } }
            } else if let a = o as? [Any] {
                for v in a { if let p = percent(v) { return p } }
            }
            return nil
        }
        func walk(_ o: Any) {
            if let d = o as? [String: Any] {
                if let v = (d["videoRenderer"] ?? d["compactVideoRenderer"] ?? d["gridVideoRenderer"] ?? d["playlistVideoRenderer"]) as? [String: Any],
                   let id = v["videoId"] as? String {
                    if let p = percent(v) { out[id] = p }
                    return
                }
                if let l = d["lockupViewModel"] as? [String: Any], let id = l["contentId"] as? String {
                    if let p = percent(l) { out[id] = p }
                    return
                }
                for v in d.values { walk(v) }
            } else if let a = o as? [Any] { a.forEach(walk) }
        }
        walk(root)
        return out
    }

    /// 내 시청 기록의 영상별 본 비율 (맥용: 로그인 쿠키로 직접 받는다)
    static func historyResume(cookies: [String: String]) async -> [String: Double] {
        let session = ephemeral()
        defer { session.finishTasksAndInvalidate() }
        let ctx: [String: Any] = ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": "ko", "gl": "KR"]]
        var body: [String: Any] = ["context": ctx, "browseId": "FEhistory"]
        var out: [String: Double] = [:]
        for _ in 0..<3 {
            guard let req = authed(URL(string: "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false")!, cookies: cookies, post: body),
                  let (d, _) = try? await session.data(for: req),
                  let root = try? JSONSerialization.jsonObject(with: d) else { break }
            out.merge(resumePercents(in: root)) { a, _ in a }
            func token(_ o: Any) -> String? {
                if let d = o as? [String: Any] {
                    if let c = d["continuationItemRenderer"] as? [String: Any] {
                        func find(_ x: Any) -> String? {
                            if let dd = x as? [String: Any] { if let t = dd["token"] as? String { return t }; for v in dd.values { if let t = find(v) { return t } } }
                            else if let a = x as? [Any] { for v in a { if let t = find(v) { return t } } }
                            return nil
                        }
                        return find(c)
                    }
                    for v in d.values { if let t = token(v) { return t } }
                } else if let a = o as? [Any] { for v in a { if let t = token(v) { return t } } }
                return nil
            }
            guard let next = token(root) else { break }
            body = ["context": ctx, "continuation": next]
        }
        return out
    }
}
