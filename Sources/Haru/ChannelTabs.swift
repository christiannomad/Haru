import Foundation

/// 채널의 탭(동영상·Shorts·라이브·재생목록·게시물 …)을 유튜브가 주는 그대로 읽는다. 맥·아이폰 공용, 로그인 없음.
struct ChTab: Identifiable, Hashable {
    let title: String
    let params: String
    var id: String { params }
}

struct ChList: Identifiable, Hashable {
    let id: String
    let title: String
    let thumb: URL?
    let count: String
}

struct ChShort: Identifiable, Hashable {
    let id: String
    let title: String
    let views: String
    var thumb: URL? { URL(string: "https://i.ytimg.com/vi/\(id)/oardefault.jpg") }
}

struct ChPost: Identifiable, Hashable {
    let id: String
    var author = ""
    var avatar: URL?
    var time = ""
    var text = ""
    var images: [URL] = []
    var poll: [String] = []
    var likes = ""
    var comments = ""
    var video: Track?
}

struct ChPage {
    var videos: [Track] = []
    /// 영상 id → "조회수 · 날짜"
    var meta: [String: String] = [:]
    var shorts: [ChShort] = []
    var lists: [ChList] = []
    var posts: [ChPost] = []
    var next: String?

    var isEmpty: Bool { videos.isEmpty && shorts.isEmpty && lists.isEmpty && posts.isEmpty }

    mutating func append(_ p: ChPage) {
        let v = Set(videos.map(\.id)), s = Set(shorts.map(\.id)), l = Set(lists.map(\.id)), o = Set(posts.map(\.id))
        videos += p.videos.filter { !v.contains($0.id) }
        shorts += p.shorts.filter { !s.contains($0.id) }
        lists += p.lists.filter { !l.contains($0.id) }
        posts += p.posts.filter { !o.contains($0.id) }
        meta.merge(p.meta) { a, _ in a }
        next = p.isEmpty ? nil : p.next
    }
}

/// 유튜브 탭에 고정으로 두는 채널
enum PinnedChannels {
    static let list: [(name: String, id: String)] = [
        ("윤가놈", "UC20DvGobETQDG_JG048JWAw"),
        ("근가놈", "UCEWqfxUKLIpqyMzebADGUlg"),
    ]
    /// 채널의 "동영상" 탭 최신 영상 (두세 쪽)
    static func videos(_ id: String, name: String, pages: Int = 3) async -> [Track] {
        let tabs = await ChannelAPI.tabs(id)
        guard let tab = tabs.first(where: { ["동영상", "videos"].contains($0.title.lowercased()) }) ?? tabs.first else { return [] }
        var page = await ChannelAPI.page(id, tab, channel: name)
        var all = page.videos
        var n = 1
        while let t = page.next, n < pages {
            n += 1
            let p = await ChannelAPI.more(t, channel: name)
            if p.isEmpty { break }
            page = p
            all += p.videos
        }
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }
    }
}

enum ChannelAPI {
    /// 홈·검색을 뺀 이 채널의 탭 목록
    static func tabs(_ channelID: String) async -> [ChTab] {
        guard let root = await post(["browseId": channelID]) else { return [] }
        var out: [ChTab] = []
        walk(root) { d in
            guard let t = d["tabRenderer"] as? [String: Any] else { return false }
            if let title = t["title"] as? String,
               let p = ((t["endpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any])?["params"] as? String,
               !p.hasPrefix("EghmZWF0dXJlZ"), !p.hasPrefix("EgZzZWFyY2") {
                out.append(ChTab(title: title, params: p))
            }
            return true
        }
        return out
    }

    static func page(_ channelID: String, _ tab: ChTab, channel: String) async -> ChPage {
        guard let root = await post(["browseId": channelID, "params": tab.params]) else { return ChPage() }
        return parse(root, channel: channel)
    }

    static func more(_ token: String, channel: String) async -> ChPage {
        guard let root = await post(["continuation": token]) else { return ChPage() }
        return parse(root, channel: channel)
    }

    /// 재생목록의 영상 (올린 순서 그대로)
    static func playlist(_ id: String) async -> [Track] {
        guard var root = await post(["browseId": "VL" + id]) else { return [] }
        var all = parse(root, channel: "")
        var rounds = 0
        while let t = all.next, rounds < 8 {
            rounds += 1
            guard let r = await post(["continuation": t]) else { break }
            root = r
            all.append(parse(root, channel: ""))
        }
        return all.videos
    }

    // MARK: 읽기

    private static func post(_ body: [String: Any]) async -> [String: Any]? {
        var b = body
        b["context"] = ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": "ko", "gl": "KR"]]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    private static func walk(_ o: Any, _ f: ([String: Any]) -> Bool) {
        if let d = o as? [String: Any] {
            if f(d) { return }
            for v in d.values { walk(v, f) }
        } else if let a = o as? [Any] { for v in a { walk(v, f) } }
    }

    private static func text(_ o: Any?) -> String {
        guard let o = o as? [String: Any] else { return "" }
        if let s = o["simpleText"] as? String { return s }
        if let s = o["content"] as? String { return s }
        return (o["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
    }

    private static func first(_ o: Any, _ key: String) -> Any? {
        var out: Any?
        walk(o) { d in
            if out == nil, let v = d[key] { out = v }
            return out != nil
        }
        return out
    }

    private static func url(_ o: Any?) -> URL? {
        guard let a = (o as? [String: Any]).flatMap({ ($0["thumbnails"] ?? $0["sources"]) as? [[String: Any]] }),
              let u = a.last?["url"] as? String else { return nil }
        return URL(string: u.hasPrefix("//") ? "https:" + u : u)
    }

    private static func seconds(_ s: String) -> Double? {
        let p = s.split(separator: ":").map { Double($0) }
        guard p.count > 1, !p.contains(nil) else { return nil }
        return p.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    private static func track(_ id: String, _ title: String, _ channel: String, _ length: String) -> Track {
        Track(id: id, title: title, artist: channel, duration: seconds(length), channel: channel)
    }

    private static func parse(_ root: Any, channel: String) -> ChPage {
        var page = ChPage()
        var seen = Set<String>()
        walk(root) { d in
            if let l = d["lockupViewModel"] as? [String: Any], let id = l["contentId"] as? String {
                let m = (l["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
                let title = text(m?["title"])
                let rows = ((m?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any])?["metadataRows"] as? [[String: Any]] ?? []
                let parts = rows.map { ($0["metadataParts"] as? [[String: Any]] ?? []).map { text($0["text"]) }.filter { !$0.isEmpty } }
                var badges: [String] = []
                walk(l["contentImage"] ?? [:]) { x in
                    if let b = x["thumbnailBadgeViewModel"] as? [String: Any], let t = b["text"] as? String { badges.append(t) }
                    return false
                }
                if (l["contentType"] as? String ?? "").contains("VIDEO") {
                    guard seen.insert(id).inserted else { return true }
                    // 재생목록 안에서는 첫 줄이 올린 사람, 채널 탭에서는 조회수·날짜
                    let owner = channel.isEmpty ? (parts.first?.first ?? "") : channel
                    page.videos.append(track(id, title, owner, badges.first { $0.contains(":") } ?? ""))
                    let info = channel.isEmpty ? Array(parts.dropFirst().joined()) : Array(parts.joined())
                    page.meta[id] = info.joined(separator: " · ")
                } else {
                    let thumb = url(first(l["contentImage"] ?? [:], "image"))
                    page.lists.append(ChList(id: id, title: title, thumb: thumb, count: badges.first ?? ""))
                }
                return true
            }
            if let v = d["playlistVideoRenderer"] as? [String: Any], let id = v["videoId"] as? String {
                if seen.insert(id).inserted { page.videos.append(track(id, text(v["title"]), text(v["shortBylineText"]), text(v["lengthText"]))) }
                return true
            }
            if let p = (d["gridPlaylistRenderer"] ?? d["playlistRenderer"]) as? [String: Any], let id = p["playlistId"] as? String {
                page.lists.append(ChList(id: id, title: text(p["title"]), thumb: url(first(p, "thumbnail") ?? [:]),
                                         count: text(p["videoCountText"] ?? p["videoCountShortText"])))
                return true
            }
            if let s = d["shortsLockupViewModel"] as? [String: Any] {
                let o = s["overlayMetadata"] as? [String: Any]
                if let id = first(s["onTap"] ?? [:], "videoId") as? String, seen.insert(id).inserted {
                    page.shorts.append(ChShort(id: id, title: text(o?["primaryText"]), views: text(o?["secondaryText"])))
                }
                return true
            }
            if let p = d["backstagePostRenderer"] as? [String: Any], let id = p["postId"] as? String {
                var post = ChPost(id: id)
                post.author = text(p["authorText"])
                post.avatar = url(p["authorThumbnail"])
                post.time = text(p["publishedTimeText"])
                post.text = text(p["contentText"])
                post.likes = text(p["voteCount"])
                if let r = first(p["actionButtons"] ?? [:], "replyButton"), let t = first(r, "text") { post.comments = text(t) }
                let a = p["backstageAttachment"] as? [String: Any] ?? [:]
                walk(a) { x in
                    if let i = x["backstageImageRenderer"] as? [String: Any], let u = url(i["image"]) { post.images.append(u); return true }
                    if let v = x["videoRenderer"] as? [String: Any], let vid = v["videoId"] as? String {
                        post.video = track(vid, text(v["title"]), text(v["ownerText"] ?? v["shortBylineText"]), text(v["lengthText"]))
                        return true
                    }
                    if let q = x["pollRenderer"] as? [String: Any], let c = q["choices"] as? [[String: Any]] {
                        post.poll = c.map { text($0["text"]) }
                        return true
                    }
                    return false
                }
                page.posts.append(post)
                return true
            }
            if let c = d["continuationItemRenderer"] as? [String: Any] {
                page.next = first(c, "token") as? String ?? page.next
                return true
            }
            return false
        }
        return page
    }
}
