import Foundation

struct YTComment: Identifiable, Hashable {
    let id: String
    let author: String
    let avatar: URL?
    let time: String
    let likes: String
    let replies: String
    let text: String
    var replyToken: String? = nil
}

struct YTShort: Identifiable, Hashable {
    let id: String
    let title: String
    let views: String
    var thumb: URL { URL(string: "https://i.ytimg.com/vi/\(id)/oardefault.jpg")! }
    var fallbackThumb: URL { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")! }
}

struct YTWatchInfo {
    var ownerAvatar: URL?
    var subscribers: String?
    var commentCount: String?
    var commentsToken: String?
}

/// 유튜브 웹 내부 API (댓글 · 쇼츠 · 영상 부가 정보)
enum YTAPI {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }()

    static func post(_ endpoint: String, _ body: [String: Any]) async -> [String: Any]? {
        var b = body
        b["context"] = ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": ytHL, "gl": "KR"]]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await session.data(for: req) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    private static func walk(_ o: Any, _ f: ([String: Any]) -> Bool) {
        if let d = o as? [String: Any] {
            if f(d) { return }
            for v in d.values { walk(v, f) }
        } else if let a = o as? [Any] { for v in a { walk(v, f) } }
    }
    private static func text(_ o: Any?) -> String? {
        guard let o = o as? [String: Any] else { return nil }
        if let s = o["simpleText"] as? String { return s }
        if let s = o["content"] as? String { return s }
        return (o["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
    }
    private static func token(in o: Any) -> String? {
        var t: String?
        walk(o) { d in
            if t == nil, let c = d["continuationCommand"] as? [String: Any], let s = c["token"] as? String { t = s; return true }
            return t != nil
        }
        return t
    }

    static func watchInfo(_ id: String) async -> YTWatchInfo {
        var info = YTWatchInfo()
        guard let root = await post("next", ["videoId": id]) else { return info }
        walk(root) { d in
            if let o = d["videoOwnerRenderer"] as? [String: Any] {
                let thumbs = (o["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]]
                info.ownerAvatar = (thumbs?.last?["url"] as? String).flatMap(URL.init(string:))
                info.subscribers = text(o["subscriberCountText"])
                return true
            }
            if d["sectionIdentifier"] as? String == "comment-item-section" || d["targetId"] as? String == "comments-section" {
                if info.commentsToken == nil { info.commentsToken = token(in: d) }
                return true
            }
            if let h = d["commentsEntryPointHeaderRenderer"] as? [String: Any] {
                info.commentCount = text(h["commentCount"])
            }
            return false
        }
        return info
    }

    /// 댓글 한 묶음 + 다음 묶음 토큰
    static func comments(token: String) async -> ([YTComment], String?) {
        guard let root = await post("next", ["continuation": token]) else { return ([], nil) }
        let muts = ((root["frameworkUpdates"] as? [String: Any])?["entityBatchUpdate"] as? [String: Any])?["mutations"] as? [[String: Any]] ?? []
        // 댓글마다 "답글 n개"를 여는 토큰
        var replyTokens: [String: String] = [:]
        walk(root) { d in
            guard let th = d["commentThreadRenderer"] as? [String: Any], let replies = th["replies"],
                  let outer = th["commentViewModel"] as? [String: Any] else { return false }
            let vm = outer["commentViewModel"] as? [String: Any] ?? outer
            if let cid = vm["commentId"] as? String, let t = Self.token(in: replies) { replyTokens[cid] = t }
            return true
        }
        let list: [YTComment] = muts.compactMap { m in
            guard let p = (m["payload"] as? [String: Any])?["commentEntityPayload"] as? [String: Any],
                  let props = p["properties"] as? [String: Any] else { return nil }
            let a = p["author"] as? [String: Any] ?? [:]
            let tb = p["toolbar"] as? [String: Any] ?? [:]
            return YTComment(id: props["commentId"] as? String ?? UUID().uuidString,
                             author: a["displayName"] as? String ?? "",
                             avatar: (a["avatarThumbnailUrl"] as? String).flatMap(URL.init(string:)),
                             time: props["publishedTime"] as? String ?? "",
                             likes: tb["likeCountNotliked"] as? String ?? "",
                             replies: tb["replyCount"] as? String ?? "",
                             text: Self.text(props["content"]) ?? "",
                             replyToken: (props["commentId"] as? String).flatMap { replyTokens[$0] })
        }
        // 다음 묶음: 마지막 continuationItemRenderer
        var next: String?
        for ep in root["onResponseReceivedEndpoints"] as? [[String: Any]] ?? [] {
            let cmd = (ep["reloadContinuationItemsCommand"] ?? ep["appendContinuationItemsAction"]) as? [String: Any]
            if let items = cmd?["continuationItems"] as? [[String: Any]], let last = items.last,
               let c = last["continuationItemRenderer"] { next = Self.token(in: c) }
        }
        return (list, next)
    }

    /// 둘러보기 카드용: YouTube Music 추천 재생목록의 곡 (영상 검색은 모음 영상이 섞여서 결과가 부실하다)
    static func playlistSongs(_ q: String) async -> [Track] {
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20251201.01.00", "hl": ytHL, "gl": "KR"]],
            "query": q, "params": "EgeKAQQoADgBahAQDhAKEAkQEBAREBUQBBAF",
        ]
        var req = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/search?prettyPrint=false")!, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) else { return [] }
        var ids: [String] = []
        walk(root) { d in
            guard let item = d["musicResponsiveListItemRenderer"] as? [String: Any],
                  let nav = item["navigationEndpoint"] as? [String: Any],
                  let browse = (nav["browseEndpoint"] as? [String: Any])?["browseId"] as? String, browse.hasPrefix("VL") else { return false }
            ids.append(String(browse.dropFirst(2)))
            return true
        }
        for id in ids.prefix(3) {
            guard let list = await post("next", ["playlistId": id]) else { continue }
            var tracks: [Track] = []
            var seen = Set<String>()
            walk(list) { d in
                guard let v = d["playlistPanelVideoRenderer"] as? [String: Any] else { return false }
                let secs = (text(v["lengthText"]) ?? "").split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
                if let vid = v["videoId"] as? String, secs >= 60, secs <= 600, seen.insert(vid).inserted {
                    let who = text(v["shortBylineText"]) ?? ""
                    tracks.append(Track(id: vid, title: text(v["title"]) ?? "", artist: who.replacingOccurrences(of: " - Topic", with: ""), duration: secs, channel: who))
                }
                return true
            }
            if tracks.count >= 5 { return tracks }
        }
        return []
    }

    static func shorts(_ query: String) async -> [YTShort] {
        guard let root = await post("search", ["query": query]) else { return [] }
        var out: [YTShort] = []
        walk(root) { d in
            guard let v = d["shortsLockupViewModel"] as? [String: Any] else { return false }
            let cmd = ((v["onTap"] as? [String: Any])?["innertubeCommand"] as? [String: Any])?["reelWatchEndpoint"] as? [String: Any]
            let meta = v["overlayMetadata"] as? [String: Any]
            if let id = cmd?["videoId"] as? String {
                out.append(YTShort(id: id, title: text(meta?["primaryText"]) ?? "", views: text(meta?["secondaryText"]) ?? ""))
            }
            return true
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.id).inserted }
    }
}

// MARK: 검색 · 채널

struct YTChannelHit: Identifiable, Hashable {
    let id: String
    let name: String
    let avatar: URL?
    let subs: String
}

struct YTChannel {
    var id: String
    var name = ""
    var handle = ""
    var subs = ""
    var videoCount = ""
    var avatar: URL?
    var banner: URL?
    var about = ""
    var videos: [Track] = []
    var next: String?
}

/// 영상마다 덧붙여 보여 줄 정보 (조회수 · 올린 시기 · 채널)
@MainActor enum YTMeta {
    static var line: [String: String] = [:]
    static var channelID: [String: String] = [:]
    static var avatar: [String: URL] = [:]
    /// 채널 이름 → 프로필 사진 (영상 목록에 사진이 안 딸려 온 경우 이름으로 찾아 둔다)
    static var avatarByName: [String: URL] = [:]
    static var avatarMissing: Set<String> = []
    static var avatarBusy: Set<String> = []
}

extension YTAPI {
    private static func str(_ o: Any?) -> String? {
        guard let o = o as? [String: Any] else { return nil }
        if let s = o["simpleText"] as? String { return s }
        if let s = o["content"] as? String { return s }
        return (o["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
    }
    private static func each(_ o: Any, _ f: ([String: Any]) -> Bool) {
        if let d = o as? [String: Any] {
            if f(d) { return }
            for v in d.values { each(v, f) }
        } else if let a = o as? [Any] { for v in a { each(v, f) } }
    }
    private static func lastThumb(_ o: Any?) -> URL? {
        let arr = ((o as? [String: Any])?["thumbnails"] as? [[String: Any]]) ?? ((o as? [String: Any])?["sources"] as? [[String: Any]])
        return (arr?.last?["url"] as? String).map { $0.hasPrefix("//") ? "https:" + $0 : $0 }.flatMap(URL.init(string:))
    }

    /// 유튜브 검색: 채널 + 영상
    static func searchAll(_ q: String) async -> (channels: [YTChannelHit], videos: [Track], next: String?) {
        await searchPage(["query": q])
    }

    /// 검색 다음 묶음
    static func searchMore(_ token: String) async -> (channels: [YTChannelHit], videos: [Track], next: String?) {
        await searchPage(["continuation": token])
    }

    private static func searchPage(_ body: [String: Any]) async -> (channels: [YTChannelHit], videos: [Track], next: String?) {
        // 실패하면 같은 토큰으로 다시 시도할 수 있게 그대로 돌려준다
        guard let root = await post("search", body) else { return ([], [], body["continuation"] as? String) }
        var chans: [YTChannelHit] = []
        var vids: [Track] = []
        var metas: [(String, String, String?, URL?)] = []
        each(root) { d in
            if let c = d["channelRenderer"] as? [String: Any], let id = c["channelId"] as? String {
                chans.append(YTChannelHit(id: id, name: str(c["title"]) ?? "", avatar: lastThumb(c["thumbnail"]),
                                          subs: str(c["videoCountText"]) ?? str(c["subscriberCountText"]) ?? ""))
                return true
            }
            if let v = d["videoRenderer"] as? [String: Any], let id = v["videoId"] as? String {
                let len = str(v["lengthText"]) ?? ""
                let ch = str(v["ownerText"]) ?? ""
                let runs = (v["ownerText"] as? [String: Any])?["runs"] as? [[String: Any]]
                let cid = ((runs?.first?["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["browseId"] as? String
                let av = lastThumb(((v["channelThumbnailSupportedRenderers"] as? [String: Any])?["channelThumbnailWithLinkRenderer"] as? [String: Any])?["thumbnail"])
                let meta = [str(v["viewCountText"]) ?? str(v["shortViewCountText"]), str(v["publishedTimeText"])].compactMap { $0 }.joined(separator: " · ")
                vids.append(Track(id: id, title: str(v["title"]) ?? "", artist: ch, duration: YouTubeSearch.parseLength(len), channel: ch))
                metas.append((id, meta, cid, av))
                return true
            }
            return false
        }
        await MainActor.run {
            for (id, m, c, a) in metas {
                YTMeta.line[id] = m
                if let c { YTMeta.channelID[id] = c }
                if let a { YTMeta.avatar[id] = a }
            }
        }
        var seen = Set<String>()
        return (chans, vids.filter { seen.insert($0.id).inserted }, nextToken(root))
    }

    /// 영상 아래 관련 영상. token 이 있으면 다음 묶음
    static func related(_ id: String, token: String? = nil) async -> (videos: [Track], next: String?) {
        guard let root = await post("next", token.map { ["continuation": $0] } ?? ["videoId": id]) else { return ([], token) }
        let items: Any
        if token == nil {
            items = ((root["contents"] as? [String: Any])?["twoColumnWatchNextResults"] as? [String: Any])?["secondaryResults"] ?? [:]
        } else {
            items = root["onResponseReceivedEndpoints"] ?? [:]
        }
        var seen: Set<String> = [id]
        let videos = await parseLockups(items, channel: "").filter { $0.duration != nil && seen.insert($0.id).inserted }
        return (videos, nextToken(items))
    }

    /// 로그인 없이 새 영상 피드: 내가 보던 채널·아티스트 몇 개를 무작위로 골라 검색한 결과를 섞는다
    static func freshFeed(seeds: [String], exclude: Set<String>) async -> [Track] {
        let picks = Array(Set(seeds.filter { !$0.isEmpty })).shuffled().prefix(6)
        var batches: [[Track]] = []
        await withTaskGroup(of: [Track].self) { g in
            for q in picks { g.addTask { await searchAll(q).videos.filter { ($0.duration ?? 0) > 60 && !exclude.contains($0.id) }.shuffled().prefix(6).map { $0 } } }
            for await b in g { batches.append(b) }
        }
        var out: [Track] = [], seen = Set<String>()
        var i = 0
        while out.count < 36, batches.contains(where: { i < $0.count }) {
            for b in batches where i < b.count { if seen.insert(b[i].id).inserted { out.append(b[i]) } }
            i += 1
        }
        return out
    }

    /// 영상의 채널 id (모르면 플레이어 응답에서)
    static func channelID(forVideo id: String) async -> String? {
        if let c = await MainActor.run(body: { YTMeta.channelID[id] }) { return c }
        let root = await InnerTube.player(videoID: id)
        let c = (root?["videoDetails"] as? [String: Any])?["channelId"] as? String
        if let c { await MainActor.run { YTMeta.channelID[id] = c } }
        return c
    }

    private static func parseLockups(_ o: Any, channel: String) async -> [Track] {
        var out: [Track] = []
        var metas: [(String, String)] = []
        var owners: [(String, String?, URL?)] = []
        each(o) { d in
            guard let l = d["lockupViewModel"] as? [String: Any], let id = l["contentId"] as? String,
                  (l["contentType"] as? String ?? "").contains("VIDEO") else { return false }
            let m = (l["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
            let title = str(m?["title"]) ?? ""
            var badge = ""
            each(l["contentImage"] ?? [:]) { x in
                if let b = x["thumbnailBadgeViewModel"] as? [String: Any], let t = b["text"] as? String { badge = t; return true }
                return false
            }
            var parts: [String] = []
            let rows = ((m?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any])?["metadataRows"] as? [[String: Any]] ?? []
            for r in rows { for p in r["metadataParts"] as? [[String: Any]] ?? [] { if let s = str(p["text"]) { parts.append(s) } } }
            // 채널 화면이 아니면(관련 영상) 첫 줄이 채널 이름
            let owner = channel.isEmpty ? (parts.first ?? "") : channel
            if channel.isEmpty {
                var cid: String?, avatar: URL?
                each(m?["image"] ?? [:]) { x in
                    if avatar == nil, let a = x["avatarViewModel"] as? [String: Any] { avatar = lastThumb(a["image"]) }
                    if cid == nil, let b = x["browseEndpoint"] as? [String: Any] { cid = b["browseId"] as? String }
                    return false
                }
                owners.append((id, cid, avatar))
            }
            out.append(Track(id: id, title: title, artist: owner, duration: YouTubeSearch.parseLength(badge), channel: owner))
            metas.append((id, parts.filter { $0 != owner && !$0.hasPrefix(owner + " ") }.joined(separator: " · ")))
            return true
        }
        await MainActor.run {
            for (id, m) in metas where !m.isEmpty { YTMeta.line[id] = m }
            for (id, c, a) in owners {
                if let c { YTMeta.channelID[id] = c }
                if let a { YTMeta.avatar[id] = a }
            }
        }
        return out
    }

    /// 채널 정보 + 최신 동영상
    static func channel(_ id: String) async -> YTChannel {
        var ch = YTChannel(id: id)
        guard let root = await post("browse", ["browseId": id, "params": "EgZ2aWRlb3PyBgQKAjoA"]) else { return ch }
        if let h = ((root["header"] as? [String: Any])?["pageHeaderRenderer"] as? [String: Any])?["content"] as? [String: Any],
           let vm = h["pageHeaderViewModel"] as? [String: Any] {
            ch.name = str((vm["title"] as? [String: Any])?["dynamicTextViewModel"].flatMap { ($0 as? [String: Any])?["text"] }) ?? ""
            each(vm["image"] ?? [:]) { d in
                if let img = d["image"] as? [String: Any], let u = lastThumb(img) { ch.avatar = u; return true }
                return false
            }
            each(vm["banner"] ?? [:]) { d in
                if let img = d["image"] as? [String: Any], let u = lastThumb(img) { ch.banner = u; return true }
                return false
            }
            var parts: [String] = []
            each(vm["metadata"] ?? [:]) { d in
                if let p = d["metadataParts"] as? [[String: Any]] { parts += p.compactMap { str($0["text"]) }; return false }
                return false
            }
            ch.handle = parts.first { $0.hasPrefix("@") } ?? ""
            ch.subs = parts.first { ($0.contains("구독자") || $0.lowercased().contains("subscriber")) } ?? ""
            ch.videoCount = parts.first { ($0.contains("동영상") || $0.lowercased().contains("video")) } ?? ""
        }
        ch.about = ((root["metadata"] as? [String: Any])?["channelMetadataRenderer"] as? [String: Any])?["description"] as? String ?? ""
        ch.videos = await parseLockups(root["contents"] ?? [:], channel: ch.name)
        ch.next = nextToken(root["contents"] ?? [:])
        return ch
    }

    static func channelMore(_ token: String, channel: String) async -> ([Track], String?) {
        guard let root = await post("browse", ["continuation": token]) else { return ([], nil) }
        let items = root["onResponseReceivedActions"] ?? [:]
        return (await parseLockups(items, channel: channel), nextToken(items))
    }

    private static func nextToken(_ o: Any) -> String? {
        var t: String?
        each(o) { d in
            if let c = d["continuationItemRenderer"] as? [String: Any] {
                each(c) { x in
                    if let cc = x["continuationCommand"] as? [String: Any], let s = cc["token"] as? String { t = s; return true }
                    return false
                }
                return true
            }
            return false
        }
        return t
    }
}
