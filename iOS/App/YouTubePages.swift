import SwiftUI

// MARK: 채널 탭 · 재생목록 데이터

struct YTChannelList: Identifiable, Hashable {
    let id: String
    let title: String
    let thumb: URL?
    let count: String
}

extension YTAPI {
    private static func deep(_ o: Any, _ f: ([String: Any]) -> Bool) {
        if let d = o as? [String: Any] {
            if f(d) { return }
            for v in d.values { deep(v, f) }
        } else if let a = o as? [Any] { for v in a { deep(v, f) } }
    }
    private static func plain(_ o: Any?) -> String {
        guard let d = o as? [String: Any] else { return "" }
        if let s = d["simpleText"] as? String ?? d["content"] as? String { return s }
        return (d["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
    }

    static func channelShorts(_ id: String) async -> [YTShort] {
        guard let root = await post("browse", ["browseId": id, "params": "EgZzaG9ydHPyBgUKA5oBAA=="]) else { return [] }
        var out: [YTShort] = [], seen = Set<String>()
        deep(root["contents"] ?? [:]) { d in
            guard let s = d["shortsLockupViewModel"] as? [String: Any] else { return false }
            var vid: String?
            deep(s["onTap"] ?? [:]) { x in
                if let w = x["reelWatchEndpoint"] as? [String: Any] { vid = w["videoId"] as? String; return true }
                return false
            }
            let m = s["overlayMetadata"] as? [String: Any]
            if let vid, seen.insert(vid).inserted {
                out.append(YTShort(id: vid, title: plain(m?["primaryText"]), views: plain(m?["secondaryText"])))
            }
            return true
        }
        return out
    }

    static func channelPlaylists(_ id: String) async -> [YTChannelList] {
        guard let root = await post("browse", ["browseId": id, "params": "EglwbGF5bGlzdHPyBgQKAkIA"]) else { return [] }
        var out: [YTChannelList] = [], seen = Set<String>()
        deep(root["contents"] ?? [:]) { d in
            guard let l = d["lockupViewModel"] as? [String: Any], let pid = l["contentId"] as? String,
                  (l["contentType"] as? String ?? "").contains("PLAYLIST") else { return false }
            var thumb: URL?, count = ""
            deep(l["contentImage"] ?? [:]) { x in
                if thumb == nil, let s = (x["image"] as? [String: Any])?["sources"] as? [[String: Any]],
                   let u = s.last?["url"] as? String { thumb = URL(string: u) }
                if let b = x["thumbnailBadgeViewModel"] as? [String: Any], let t = b["text"] as? String { count = t }
                return false
            }
            let title = plain(((l["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any])?["title"])
            if seen.insert(pid).inserted { out.append(YTChannelList(id: pid, title: title, thumb: thumb, count: count)) }
            return true
        }
        return out
    }

    /// 재생목록에 든 영상 (한 번에 200개까지 온다)
    static func playlistVideos(_ id: String) async -> [Track] {
        guard let root = await post("next", ["playlistId": id]) else { return [] }
        var out: [Track] = [], seen = Set<String>()
        deep(root) { d in
            guard let v = d["playlistPanelVideoRenderer"] as? [String: Any], let vid = v["videoId"] as? String else { return false }
            let who = plain(v["shortBylineText"])
            let secs = plain(v["lengthText"]).split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            if seen.insert(vid).inserted {
                out.append(Track(id: vid, title: plain(v["title"]), artist: who, duration: secs > 0 ? secs : nil, channel: who))
            }
            return true
        }
        return out
    }
}

// MARK: 재생목록 화면

/// 가로 한 줄: 왼쪽 썸네일 + 오른쪽 제목 (유튜브의 목록 행)
struct PlaylistRow: View {
    let thumb: URL?
    let title: String
    let subtitle: String
    var badge = ""
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Color.ytChip
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { AsyncImage(url: thumb) { i in i.resizable().scaledToFill() } placeholder: { Color.clear } }
                .overlay(alignment: .bottomTrailing) {
                    if !badge.isEmpty {
                        Label(badge, systemImage: "list.bullet").font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4)).padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(width: UIDevice.current.userInterfaceIdiom == .pad ? 220 : 160)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 15, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Color.ytGray).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

struct YTPlaylistView: View {
    let title: String
    /// 채널의 재생목록이면 id, 내 보관함 목록이면 tracks 를 바로 준다
    var playlistID: String? = nil
    @State var tracks: [Track] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let first = tracks.first {
                    VStack(alignment: .leading, spacing: 10) {
                        VideoThumb(track: first, radius: 12).onTapGesture { play(first, tracks) }
                        Text(title).font(.system(size: 22, weight: .bold))
                        Text(L("재생목록 · 동영상 \(tracks.count)개", "Playlist · \(tracks.count) videos")).font(.system(size: 13)).foregroundStyle(Color.ytGray)
                        HStack(spacing: 10) {
                            capsule(L("모두 재생", "Play all"), "play.fill", .white, .black) { play(first, tracks) }
                            capsule(L("셔플", "Shuffle"), "shuffle", Color.ytChip, .white) {
                                let s = tracks.shuffled(); play(s[0], s)
                            }
                            capsule(L("뒤집기", "Reverse"), "arrow.up.arrow.down", Color.ytChip, .white) { tracks.reverse() }
                        }
                    }
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                    .padding(12)
                    ForEach(tracks) { t in
                        Button { play(t, tracks) } label: {
                            PlaylistRow(thumb: t.fallbackThumbnailURL, title: t.title, subtitle: [t.channel ?? t.artist, t.durationText].filter { !$0.isEmpty }.joined(separator: " · "))
                        }
                        .buttonStyle(.plain)
                    }
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
                } else {
                    Text(L("동영상이 없어요", "No videos")).foregroundStyle(Color.ytGray).frame(maxWidth: .infinity).padding(.top, 120)
                }
                Color.clear.frame(height: 80)
            }
        }
        .foregroundStyle(.white)
        .background(Color.ytBG.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if tracks.isEmpty, let playlistID {
                tracks = await ChannelAPI.playlist(playlistID)
                if tracks.isEmpty { tracks = await YTAPI.playlistVideos(playlistID) }
                if !tracks.isEmpty { VideoPlaylists.remember(tracks.map(\.id), list: playlistID) }
            }
            loading = false
        }
    }

    private func play(_ t: Track, _ list: [Track]) {
        if let playlistID { VideoPlaylists.remember(list.map(\.id), list: playlistID) }
        WatchState.shared.open(WatchItem(track: t, list: list, series: true))
    }

    private func capsule(_ title: String, _ icon: String, _ bg: Color, _ fg: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(fg)
                .frame(maxWidth: .infinity).padding(.vertical, 10).background(bg, in: Capsule())
        }.buttonStyle(.plain)
    }
}

// MARK: 채널 화면

struct ChannelView: View {
    let channelID: String
    var onPlay: ((Track, [Track]) -> Void)? = nil
    @State private var ch: YTChannel?
    @State private var tabs: [ChTab] = []
    /// nil = 홈
    @State private var selected: ChTab?
    @State private var pages: [String: ChPage] = [:]
    @State private var shorts: [YTShort]?
    @State private var lists: [YTChannelList]?
    @State private var loadingMore = false
    @State private var watching: WatchItem?
    @State private var shortsStart: YTShort?
    @State private var showAbout = false

    private var pad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                if let ch {
                    header(ch)
                    Section {
                        content(ch)
                    } header: { tabBar }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 120)
                }
                Color.clear.frame(height: 80)
            }
        }
        .background(Color.ytBG.ignoresSafeArea())
        .navigationTitle(ch?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .foregroundStyle(.white)
        .task(id: channelID) {
            if ch == nil { ch = await YTAPI.channel(channelID) }
            if tabs.isEmpty { tabs = await ChannelAPI.tabs(channelID) }
            if shorts == nil { shorts = await YTAPI.channelShorts(channelID) }
            if lists == nil { lists = await YTAPI.channelPlaylists(channelID) }
        }
        .task(id: selected) {
            guard let tab = selected, pages[tab.id] == nil else { return }
            let p = await ChannelAPI.page(channelID, tab, channel: ch?.name ?? "")
            guard !Task.isCancelled else { return }
            pages[tab.id] = p
        }
        .watchOverlay($watching)
        .fullScreenCover(item: $shortsStart) { s in
            let all = shorts ?? [s]
            let i = all.firstIndex(of: s) ?? 0
            ShortsView(seed: Array(all[i...]) + Array(all[..<i]))
        }
    }

    @ViewBuilder private func header(_ ch: YTChannel) -> some View {
        if let b = ch.banner {
            Color.ytChip.aspectRatio(6.2, contentMode: .fit)
                .overlay { AsyncImage(url: b) { i in i.resizable().scaledToFill() } placeholder: { Color.ytChip } }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16).padding(.bottom, 16)
        }
        HStack(alignment: .center, spacing: 16) {
            ChannelAvatar(name: ch.name, url: ch.avatar, size: pad ? 120 : 80)
            VStack(alignment: .leading, spacing: 6) {
                Text(ch.name).font(.system(size: pad ? 30 : 22, weight: .bold)).lineLimit(2)
                Text(ch.handle).font(.system(size: 13, weight: .medium))
                Text([ch.subs, ch.videoCount].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(Color.ytGray)
            }
        }
        .padding(.horizontal, 16)
        if !ch.about.isEmpty {
            Button { withAnimation { showAbout.toggle() } } label: {
                Text(ch.about + (showAbout ? "" : L("  ...더보기", "  ...more")))
                    .font(.system(size: 13)).foregroundStyle(Color.ytGray)
                    .lineLimit(showAbout ? nil : 2).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16).padding(.top, 12)
        }
        SubscribeButton(channelID: channelID, wide: true)
            .frame(maxWidth: 480)
            .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                tabButton(L("홈", "Home"), nil)
                ForEach(tabs) { tabButton($0.title, $0) }
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5) }
        .background(Color.ytBG)
        .padding(.bottom, 10)
    }

    private func tabButton(_ title: String, _ tab: ChTab?) -> some View {
        Button { selected = tab } label: {
            VStack(spacing: 10) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(selected == tab ? .white : Color.ytGray)
                Rectangle().fill(selected == tab ? Color.white : .clear).frame(height: 2)
            }
            .padding(.horizontal, 16).padding(.top, 10)
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func content(_ ch: YTChannel) -> some View {
        if let tab = selected {
            if let p = pages[tab.id] {
                page(p, tab: tab)
            } else { empty(true) }
        } else {
            videos(ch, Array(ch.videos.prefix(pad ? 6 : 3)))
            if let s = shorts, !s.isEmpty {
                sectionTitle("Shorts")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) { ForEach(s.prefix(12)) { shortCard($0).frame(width: 150) } }.padding(.horizontal, 12)
                }
                .padding(.bottom, 20)
            }
            if let l = lists, !l.isEmpty {
                sectionTitle(L("재생목록", "Playlists"))
                ForEach(l.prefix(4)) { playlistLink($0) }
            }
        }
    }

    @ViewBuilder private func page(_ p: ChPage, tab: ChTab) -> some View {
        if p.isEmpty { empty(false) }
        if !p.videos.isEmpty {
            VideoGrid {
                ForEach(p.videos) { t in
                    VideoCard(track: t, showAvatar: false, onTap: {
                        if let onPlay { onPlay(t, p.videos) } else { watching = WatchItem(track: t, list: p.videos) }
                    })
                }
            }
        }
        if !p.shorts.isEmpty {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: pad ? 5 : 3), spacing: 4) {
                ForEach(p.shorts) { shortCard(YTShort(id: $0.id, title: $0.title, views: $0.views)) }
            }
            .padding(.horizontal, 4)
        }
        ForEach(p.lists) { l in
            NavigationLink { YTPlaylistView(title: l.title, playlistID: l.id) } label: {
                PlaylistRow(thumb: l.thumb, title: l.title, subtitle: ch?.name ?? "", badge: l.count).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        ForEach(p.posts) { postCard($0) }
        if let token = p.next {
            ProgressView().frame(maxWidth: .infinity).padding()
                .task(id: token) { await more(token, tab: tab) }
        }
    }

    private func postCard(_ p: ChPost) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ChannelAvatar(name: p.author, url: p.avatar, size: 32)
                Text(p.author).font(.system(size: 13, weight: .semibold))
                Text(p.time).font(.system(size: 12)).foregroundStyle(Color.ytGray)
            }
            if !p.text.isEmpty { Text(p.text).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true) }
            if !p.images.isEmpty {
                TabView {
                    ForEach(p.images, id: \.self) { u in
                        AsyncImage(url: u) { $0.resizable().scaledToFit() } placeholder: { ProgressView() }
                    }
                }
                .tabViewStyle(.page)
                .aspectRatio(1, contentMode: .fit)
            }
            ForEach(p.poll, id: \.self) { c in
                Text(c).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(Color.ytChip, in: RoundedRectangle(cornerRadius: 8))
            }
            if let v = p.video {
                VideoCard(track: v, showAvatar: false, onTap: {
                    if let onPlay { onPlay(v, [v]) } else { watching = WatchItem(track: v, list: [v]) }
                })
            }
            HStack(spacing: 16) {
                if !p.likes.isEmpty { Label(p.likes, systemImage: "hand.thumbsup") }
                if !p.comments.isEmpty { Label(p.comments, systemImage: "bubble.left") }
            }
            .font(.system(size: 12)).foregroundStyle(Color.ytGray)
        }
        .padding(14)
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5) }
    }

    private func videos(_ ch: YTChannel, _ list: [Track]) -> some View {
        VideoGrid {
            ForEach(list) { t in
                VideoCard(track: t, showAvatar: false, onTap: {
                    if let onPlay { onPlay(t, ch.videos) } else { watching = WatchItem(track: t, list: ch.videos) }
                })
            }
        }
    }

    private func sectionTitle(_ t: String) -> some View {
        Text(t).font(.system(size: 18, weight: .bold)).padding(.horizontal, 12).padding(.bottom, 10)
    }

    private func empty(_ loading: Bool) -> some View {
        Group {
            if loading { ProgressView() } else { Text(L("아직 없어요", "Nothing here yet")).foregroundStyle(Color.ytGray) }
        }
        .frame(maxWidth: .infinity).padding(40)
    }

    private func shortCard(_ s: YTShort) -> some View {
        Button { shortsStart = s } label: {
            Color.ytChip.aspectRatio(9 / 16, contentMode: .fit)
                .overlay { AsyncImage(url: s.fallbackThumb) { i in i.resizable().scaledToFill() } placeholder: { Color.clear } }
                .overlay { LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom) }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                        Text(s.views).font(.system(size: 11)).opacity(0.8)
                    }
                    .multilineTextAlignment(.leading).padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func playlistLink(_ p: YTChannelList) -> some View {
        NavigationLink { YTPlaylistView(title: p.title, playlistID: p.id) } label: {
            PlaylistRow(thumb: p.thumb, title: p.title, subtitle: ch?.name ?? "", badge: p.count)
        }
        .buttonStyle(.plain)
    }

    private func more(_ token: String, tab: ChTab) async {
        guard !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let p = await ChannelAPI.more(token, channel: ch?.name ?? "")
        pages[tab.id]?.append(p)
    }
}
