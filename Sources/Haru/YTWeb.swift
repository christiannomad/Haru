import Foundation
import AppKit
import AVFoundation
import SwiftUI

struct YTChannel: Hashable {
    let id: String
    let name: String
    let subscribers: String?
}

// 맥용 유튜브 쇼츠 · 댓글 (유튜브 웹 내부 API, 로그인 필요 없음)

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
    var track: Track { Track(id: id, title: title, artist: "", duration: nil, channel: nil) }
}

enum YTWeb {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }()

    static func post(_ endpoint: String, _ body: [String: Any]) async -> [String: Any]? {
        var b = body
        b["context"] = ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": "ko", "gl": "KR"]]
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
    fileprivate static func token(in o: Any) -> String? {
        var t: String?
        walk(o) { d in
            if t == nil, let c = d["continuationCommand"] as? [String: Any], let s = c["token"] as? String { t = s; return true }
            return t != nil
        }
        return t
    }

    /// (댓글 개수 문구, 첫 묶음 토큰)
    static func commentsEntry(_ id: String) async -> (count: String?, token: String?) {
        guard let root = await post("next", ["videoId": id]) else { return (nil, nil) }
        var count: String?, tok: String?
        walk(root) { d in
            if d["sectionIdentifier"] as? String == "comment-item-section" || d["targetId"] as? String == "comments-section" {
                if tok == nil { tok = token(in: d) }
                return true
            }
            if let h = d["commentsEntryPointHeaderRenderer"] as? [String: Any] { count = text(h["commentCount"]) }
            return false
        }
        return (count, tok)
    }

    static func comments(token: String) async -> ([YTComment], String?) {
        guard let root = await post("next", ["continuation": token]) else { return ([], nil) }
        let muts = ((root["frameworkUpdates"] as? [String: Any])?["entityBatchUpdate"] as? [String: Any])?["mutations"] as? [[String: Any]] ?? []
        // 댓글마다 "답글 n개"를 여는 토큰
        var replyTokens: [String: String] = [:]
        walk(root) { d in
            guard let th = d["commentThreadRenderer"] as? [String: Any], let replies = th["replies"],
                  let outer = th["commentViewModel"] as? [String: Any] else { return false }
            let vm = outer["commentViewModel"] as? [String: Any] ?? outer
            if let cid = vm["commentId"] as? String, let t = YTWeb.token(in: replies) { replyTokens[cid] = t }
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
                             text: text(props["content"]) ?? "",
                             replyToken: (props["commentId"] as? String).flatMap { replyTokens[$0] })
        }
        var next: String?
        for ep in root["onResponseReceivedEndpoints"] as? [[String: Any]] ?? [] {
            let cmd = (ep["reloadContinuationItemsCommand"] ?? ep["appendContinuationItemsAction"]) as? [String: Any]
            if let items = cmd?["continuationItems"] as? [[String: Any]], let last = items.last,
               let c = last["continuationItemRenderer"] { next = YTWeb.token(in: c) }
        }
        return (list, next)
    }

    /// 영상 검색 (제목을 한국어로 받는다 — yt-dlp 검색은 제목이 영어로 번역돼 온다)
    static func videos(_ query: String) async -> [Track] { await videoPage(query: query, token: nil).0 }

    /// 검색 한 쪽과 다음 쪽 토큰 (토큰으로 이어서 더 받는다)
    static func videoPage(query: String, token: String?) async -> ([Track], String?) {
        guard let root = await post("search", token.map { ["continuation": $0] } ?? ["query": query]) else { return ([], nil) }
        var out: [Track] = []
        var next: String?
        func scan(_ o: Any) {
            if let d = o as? [String: Any] {
                if let v = d["videoRenderer"] as? [String: Any], let id = v["videoId"] as? String {
                    let ch = text(v["ownerText"]) ?? ""
                    let parts = (text(v["lengthText"]) ?? "").split(separator: ":").compactMap { Double($0) }
                    out.append(Track(id: id, title: text(v["title"]) ?? "", artist: ch.replacingOccurrences(of: " - Topic", with: ""),
                                     duration: parts.isEmpty ? nil : parts.reduce(0) { $0 * 60 + $1 }, channel: ch))
                    return
                }
                // 순서가 있는 배열만 따라가야 검색 순위가 유지된다
                for key in d.keys.sorted() { scan(d[key]!) }
            } else if let a = o as? [Any] { for v in a { scan(v) } }
        }
        // 첫 쪽은 contents, 이어받은 쪽은 onResponseReceivedCommands 안에 있다
        scan(root["contents"] ?? root["onResponseReceivedCommands"] ?? [:])
        func findToken(_ o: Any) {
            guard next == nil else { return }
            if let d = o as? [String: Any] {
                if let c = d["continuationCommand"] as? [String: Any], let t = c["token"] as? String { next = t; return }
                for v in d.values { findToken(v) }
            } else if let a = o as? [Any] { for v in a { findToken(v) } }
        }
        findToken(root["contents"] ?? root["onResponseReceivedCommands"] ?? [:])
        var seen = Set<String>()
        return (out.filter { seen.insert($0.id).inserted }, next)
    }

    /// 이 영상을 올린 채널
    static func channel(videoID: String) async -> YTChannel? {
        guard let root = await post("next", ["videoId": videoID]) else { return nil }
        var out: YTChannel?
        walk(root) { d in
            guard out == nil, let r = d["videoOwnerRenderer"] as? [String: Any],
                  let browse = (r["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any],
                  let id = browse["browseId"] as? String else { return out != nil }
            out = YTChannel(id: id, name: text(r["title"]) ?? "", subscribers: text(r["subscriberCountText"]))
            return true
        }
        return out
    }

    /// 채널의 '동영상' 탭 (최신순). token 이 있으면 그다음 묶음
    static func channelVideos(_ c: YTChannel, token: String?) async -> ([Track], String?) {
        let body: [String: Any] = token.map { ["continuation": $0] } ?? ["browseId": c.id, "params": "EgZ2aWRlb3PyBgQKAjoA"]
        guard let root = await post("browse", body) else { return ([], nil) }
        var out: [Track] = [], next: String?
        func scan(_ o: Any) {
            if let d = o as? [String: Any] {
                if let v = d["lockupViewModel"] as? [String: Any], let id = v["contentId"] as? String, id.count == 11 {
                    let title = text(((v["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any])?["title"]) ?? ""
                    var length: Double?
                    walk(v["contentImage"] ?? [:]) { b in
                        if let t = (b["thumbnailBadgeViewModel"] as? [String: Any])?["text"] as? String, t.contains(":") {
                            length = t.split(separator: ":").compactMap { Double($0) }.reduce(0) { $0 * 60 + $1 }
                        }
                        return false
                    }
                    out.append(Track(id: id, title: title, artist: c.name, duration: length, channel: c.name))
                    return
                }
                if let c = d["continuationItemRenderer"] as? [String: Any] { next = YTWeb.token(in: c); return }
                for key in d.keys.sorted() { scan(d[key]!) }
            } else if let a = o as? [Any] { for v in a { scan(v) } }
        }
        scan(root["contents"] ?? root["onResponseReceivedActions"] ?? [:])
        return (out, next)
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

// MARK: 댓글 화면

/// 댓글 목록 (재생 화면 오른쪽 패널 · 쇼츠 옆 패널 공용)
struct CommentsPanel: View {
    let videoID: String
    var onClose: (() -> Void)? = nil
    @State private var items: [YTComment] = []
    @State private var next: String?
    @State private var count: String?
    @State private var loading = false
    @State private var started = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("댓글").font(.system(size: 22, weight: .bold))
                if let count { Text(count).font(.system(size: 14)).foregroundStyle(.white.opacity(0.6)) }
                Spacer()
                if let onClose {
                    Button(action: onClose) { Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).frame(width: 28, height: 28).background(.white.opacity(0.12), in: Circle()) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(items) { c in
                        CommentRowMac(c: c)
                    }
                    if next != nil {
                        // 이 줄이 화면에 보이는 동안은 계속 다음 묶음을 불러온다
                        Color.clear.frame(height: 1).task(id: items.count) { more() }
                    }
                    if loading { HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }.padding(.vertical, 12) }
                    if started, !loading, items.isEmpty {
                        Text("댓글이 없거나 사용 중지된 영상이에요").foregroundStyle(.white.opacity(0.6)).padding(.top, 20)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 24)
            }
        }
        .task(id: videoID) {
            items = []; next = nil; count = nil; started = true; loading = true
            let e = await YTWeb.commentsEntry(videoID)
            count = e.count
            if let t = e.token { let (c, n) = await YTWeb.comments(token: t); items = c; next = n }
            loading = false
        }
    }

    private func more() {
        guard let t = next, !loading else { return }
        loading = true
        let vid = videoID
        Task {
            let (c, n) = await YTWeb.comments(token: t)
            guard vid == videoID else { return }
            let have = Set(items.map(\.id))
            items += c.filter { !have.contains($0.id) }
            next = n; loading = false
        }
    }
}

struct CommentRowMac: View {
    let c: YTComment
    var isReply = false
    @State private var open = false
    @State private var replies: [YTComment] = []
    @State private var next: String?
    @State private var loading = false
    private let blue = Color(red: 0.24, green: 0.65, blue: 1)

    private func load(_ token: String) {
        guard !loading else { return }
        loading = true
        Task {
            let (list, n) = await YTWeb.comments(token: token)
            let have = Set(replies.map(\.id))
            replies += list.filter { !have.contains($0.id) }
            // 못 불러왔으면 같은 토큰으로 다시 누를 수 있게
            next = list.isEmpty ? token : n
            loading = false
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let u = c.avatar { AsyncImage(url: u) { $0.resizable().scaledToFill() } placeholder: { Color.white.opacity(0.15) } }
                else { ChannelBadge(name: c.author.replacingOccurrences(of: "@", with: ""), size: 32) }
            }
            .frame(width: isReply ? 22 : 32, height: isReply ? 22 : 32).clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text("\(c.author) · \(c.time)").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                Text(Timestamps.link(c.text)).font(.system(size: 14)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    if !c.likes.isEmpty { Label(c.likes, systemImage: "hand.thumbsup") }
                    if !c.replies.isEmpty, c.replies != "0" {
                        Button {
                            open.toggle()
                            if open, replies.isEmpty, let t = c.replyToken { load(t) }
                        } label: {
                            Label("답글 \(c.replies)개", systemImage: open ? "chevron.up" : "chevron.down")
                                .foregroundStyle(blue).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(c.replyToken == nil)
                    }
                }
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                if open {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(replies) { r in CommentRowMac(c: r, isReply: true) }
                        if loading { ProgressView().controlSize(.small) }
                        else if let t = next {
                            Button("답글 더보기") { load(t) }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(blue)
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
    }
}

// MARK: 쇼츠

@MainActor @Observable
final class MacShortsModel {
    var items: [YTShort] = []
    var loading = false
    var currentID: String?
    var paused = false
    let av = AVPlayer()
    /// 화면에 안 보이는 중. 주소를 받아온 뒤에 혼자 재생을 시작하지 않게 막는다
    @ObservationIgnored var hidden = false
    @ObservationIgnored private var queries: [String] = []
    @ObservationIgnored private var urls: [String: URL] = [:]
    @ObservationIgnored private var loopObs: Any?

    init() {
        loopObs = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, (n.object as? AVPlayerItem) === self.av.currentItem else { return }
                self.av.seek(to: .zero); self.av.play()
            }
        }
    }

    func start(artists: [String]) {
        guard items.isEmpty else { return }
        queries = artists.prefix(16).map { "\($0) shorts" }.shuffled()
        if queries.isEmpty { queries = ["kpop shorts", "음악 shorts", "웃긴 shorts"] }
        more()
    }

    func reload(artists: [String]) {
        av.pause(); items = []; currentID = nil
        queries = []
        start(artists: artists)
    }

    func more() {
        guard !loading, !queries.isEmpty else { return }
        loading = true
        let qs = Array(queries.prefix(2)); queries.removeFirst(min(2, queries.count))
        Task {
            var got: [YTShort] = []
            for q in qs { got += await YTWeb.shorts(q) }
            let have = Set(items.map(\.id))
            items += got.filter { !have.contains($0.id) }.shuffled()
            loading = false
            if currentID == nil, let f = items.first { show(f.id) }
        }
    }

    func show(_ id: String) {
        guard currentID != id else { return }
        currentID = id; paused = false
        av.pause(); av.replaceCurrentItem(with: nil)
        Task {
            let u: URL?
            if let c = urls[id] { u = c } else {
                let root = await InnerTube.player(videoID: id)
                u = ((root?["streamingData"] as? [String: Any])?["hlsManifestUrl"] as? String).flatMap(URL.init(string:))
                urls[id] = u
            }
            guard currentID == id, let u else { return }
            av.replaceCurrentItem(with: AVPlayerItem(url: u))
            if !hidden, !paused { av.play() }
        }
        if let i = items.firstIndex(where: { $0.id == id }), i >= items.count - 4 { more() }
    }

    func togglePause() { paused.toggle(); paused ? av.pause() : av.play() }
    func stop() { hidden = true; av.pause() }
    /// 다른 화면으로 넘어갈 때 일시정지, 돌아오면 보던 것만 이어서
    func hide() { hidden = true; av.pause() }
    func unhide() { hidden = false; if !paused, av.currentItem != nil { av.play() } }
    /// 노래를 틀면: 멈추고, 쇼츠 화면으로 돌아와도 혼자 다시 시작하지 않는다
    func yield() { paused = true; av.pause() }
}

struct ShortsMacView: View {
    /// 쇼츠가 실제로 보이는 중인지 (재생 화면·하위 페이지에 가려지면 false)
    var active = true
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @State private var model = MacShortsModel()
    @State private var idx = 0
    @State private var forward = true
    @State private var commentsFor: YTShort?
    @State private var monitor: Any?
    @State private var lastFlip = Date.distantPast
    @FocusState private var focused: Bool

    /// 내 알고리즘 반영: 유튜브 계정의 추천·시청 기록·좋아요 채널 → 라이브러리 최근 아티스트 순
    private var artists: [String] {
        let acc = YouTubeAccount.shared
        // 내가 보는 채널(시청 기록·좋아요·이 앱에서 본 영상)과 유튜브 추천 채널 기준 — 음악 가수 목록이 아니라
        let src = (acc.history.prefix(40) + library.videoRecent.prefix(20) + acc.liked.prefix(20) + acc.recommended.prefix(30))
            .map { $0.channel ?? $0.artist }
        var seen = Set<String>(), out: [String] = []
        for raw in src {
            let a = raw.replacingOccurrences(of: " - Topic", with: "").trimmingCharacters(in: .whitespaces)
            if !a.isEmpty, seen.insert(a).inserted { out.append(a) }
        }
        return Array(out.prefix(24)).shuffled()
    }

    private func syncVolume() { model.av.volume = player.volume; model.av.isMuted = player.muted || player.volume == 0 }

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { geo in
                ZStack {
                    // 한 번에 영상 하나만 보여 준다 (옆 영상이 위아래로 비쳐 보이지 않게). 넘길 땐 위아래로 밀려 나간다.
                    if model.items.indices.contains(idx) {
                        let s = model.items[idx]
                        page(s, size: geo.size)
                            .id(s.id)
                            .transition(.asymmetric(
                                insertion: .move(edge: forward ? .bottom : .top).combined(with: .opacity),
                                removal: .move(edge: forward ? .top : .bottom).combined(with: .opacity)))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .overlay(alignment: .trailing) { pager }
            }
            if let s = commentsFor {
                CommentsPanel(videoID: s.id) { withAnimation(.snappy) { commentsFor = nil } }
                    .frame(width: 380)
                    .padding(.top, 16).padding(.bottom, 16)
                    .background(.black.opacity(0.35))
                    .transition(.move(edge: .trailing))
            }
        }
        .background(Color(red: 0.06, green: 0.06, blue: 0.06))
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .overlay { if model.items.isEmpty { ProgressView() } }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.downArrow) { step(1); return .handled }
        .onKeyPress(.upArrow) { step(-1); return .handled }
        .onKeyPress(.space) { model.togglePause(); return .handled }
        .onAppear {
            focused = true
            model.hidden = !active
            if player.isPlaying { player.togglePlay() }
            syncVolume()
            model.start(artists: artists)
            installScroll()
        }
        .onDisappear {
            model.stop()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        }
        .onChange(of: active) { _, a in if a { model.unhide() } else { model.hide() } }
        .onChange(of: player.isPlaying) { _, playing in if playing { model.yield() } }
        .onChange(of: player.current?.id) { _, id in if id != nil { model.yield() } }
        .onChange(of: player.volume) { _, _ in syncVolume() }
        .onChange(of: player.muted) { _, _ in syncVolume() }
        .onChange(of: model.items.count) { _, _ in
            if model.currentID == nil, let f = model.items.first { model.show(f.id) }
        }
    }

    private func step(_ d: Int) {
        let n = min(max(idx + d, 0), model.items.count - 1)
        guard n != idx, model.items.indices.contains(n) else { return }
        forward = d > 0
        let s = model.items[n]
        withAnimation(.snappy(duration: 0.32)) {
            idx = n
            if commentsFor != nil { commentsFor = s }
        }
        model.show(s.id)
    }

    /// 트랙패드·마우스 휠로 넘기기 (댓글 패널 위에서는 댓글이 스크롤되게 둔다)
    private func installScroll() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            guard abs(e.scrollingDeltaY) > 3, Date().timeIntervalSince(lastFlip) > 0.5 else { return e }
            if commentsFor != nil, let w = e.window?.contentView?.bounds.width, e.locationInWindow.x > w - 380 { return e }
            lastFlip = Date()
            step(e.scrollingDeltaY < 0 ? 1 : -1)
            return nil
        }
    }

    /// 오른쪽 가운데 위·아래 버튼
    private var pager: some View {
        VStack(spacing: 12) {
            Button { step(-1) } label: { Image(systemName: "chevron.up").frame(width: 40, height: 40).background(.white.opacity(0.14), in: Circle()) }
                .disabled(idx == 0)
            Button { step(1) } label: { Image(systemName: "chevron.down").frame(width: 40, height: 40).background(.white.opacity(0.14), in: Circle()) }
        }
        .buttonStyle(.plain).font(.system(size: 15, weight: .bold)).padding(.trailing, 18)
    }

    private func page(_ s: YTShort, size: CGSize) -> some View {
        // 위쪽 제목 막대와 아래쪽 재생 바 자리를 빼고, 옆 버튼 열(약 80pt)도 남겨 둔 안에서 9:16 으로
        let topInset: CGFloat = 8, bottomInset: CGFloat = player.isPlaying ? 8 : 12
        let availH = max(240, size.height - topInset - bottomInset - 16)
        let availW = max(200, size.width - 110 - 70)
        let h = min(availH, availW * 16 / 9)
        let w = h * 9 / 16
        return HStack(alignment: .bottom, spacing: 16) {
            ZStack {
                Color.black
                AsyncImage(url: s.thumb) { $0.resizable().scaledToFit() } placeholder: { Color.black }
                    .opacity(model.currentID == s.id ? 0 : 1)
                if model.currentID == s.id { PlayerLayerView(player: model.av) }
                Color.clear.contentShape(Rectangle()).onTapGesture { model.togglePause() }
                if model.paused, model.currentID == s.id {
                    Image(systemName: "play.fill").font(.system(size: 54)).foregroundStyle(.white.opacity(0.85)).allowsHitTesting(false)
                }
                VStack {
                    Spacer()
                    LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom).frame(height: 130).allowsHitTesting(false)
                        .overlay(alignment: .bottomLeading) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(s.title).font(.system(size: 15, weight: .semibold)).lineLimit(3)
                                Text(s.views).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                            }.padding(14)
                        }
                }
                .allowsHitTesting(false)
            }
            .frame(width: w, height: h)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            VStack(spacing: 18) {
                side("bubble.left.and.text.bubble.right.fill", "댓글") { withAnimation(.snappy) { commentsFor = commentsFor?.id == s.id ? nil : s } }
                side("arrow.down.to.line", "저장") { VideoDownloads.start(s.track) }
                side("link", "링크") { copyLink(s.track) }
                side("safari", "열기") { if let u = URL(string: "https://www.youtube.com/shorts/\(s.id)") { NSWorkspace.shared.open(u) } }
            }
            .padding(.bottom, 4)
        }
        .frame(width: size.width, height: size.height - topInset - bottomInset, alignment: .center)
        .padding(.top, topInset).padding(.bottom, bottomInset)
    }

    private func side(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 18)).frame(width: 46, height: 46).background(.white.opacity(0.14), in: Circle())
                Text(label).font(.system(size: 11, weight: .medium))
            }
        }.buttonStyle(.plain)
    }
}
