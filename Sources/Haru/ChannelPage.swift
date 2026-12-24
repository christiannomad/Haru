import SwiftUI

/// 유튜버(채널) 페이지: 그 채널에 있는 탭(동영상·Shorts·라이브·재생목록·게시물 …)을 그대로 보여 준다.
struct ChannelPage: View {
    let name: String
    let videoID: String
    @Environment(Player.self) private var player
    @Environment(\.navigate) private var navigate
    @State private var info: YTChannel?
    @State private var tabs: [ChTab] = []
    @State private var selected: ChTab?
    @State private var pages: [String: ChPage] = [:]
    @State private var loading = true
    @State private var loadingMore = false

    private let columns = [GridItem(.adaptive(minimum: 290, maximum: 420), spacing: 16, alignment: .top)]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 18) {
                    ChannelBadge(name: info?.name ?? name, videoID: videoID, size: 88)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(info?.name ?? cleanChannel(name)).font(.largeTitle.weight(.bold)).lineLimit(1)
                        if let s = info?.subscribers { Text(s).foregroundStyle(.secondary) }
                    }
                }
                tabBar
                if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(40)
                } else if let tab = selected, let page = pages[tab.id] {
                    content(page)
                    if let token = page.next {
                        ProgressView().frame(maxWidth: .infinity).padding()
                            .task(id: token) { await more(token, tab: tab) }
                    }
                } else if selected == nil {
                    Text("채널을 불러오지 못했어요.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .background(YouTubeView.bg)
        .task(id: videoID) {
            guard info == nil else { return }
            if let c = await YTWeb.channel(videoID: videoID) {
                info = c
                tabs = await ChannelAPI.tabs(c.id)
                selected = tabs.first
            }
            if selected == nil { loading = false }
        }
        .task(id: selected) {
            guard let tab = selected, let c = info, pages[tab.id] == nil else { return }
            loading = true
            let p = await ChannelAPI.page(c.id, tab, channel: c.name)
            guard !Task.isCancelled else { return }
            pages[tab.id] = p
            loading = false
        }
        .onChange(of: selected) { _, t in if let t, pages[t.id] != nil { loading = false } }
    }

    private var tabBar: some View {
        HStack(spacing: 8) {
            ForEach(tabs) { t in
                Button { selected = t } label: {
                    Text(t.title).font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(selected == t ? Color.white : Color.white.opacity(0.1), in: Capsule())
                        .foregroundStyle(selected == t ? .black : .white)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private func content(_ page: ChPage) -> some View {
        if page.isEmpty {
            Text("아직 없어요.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
        }
        if !page.videos.isEmpty {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 34) {
                ForEach(Array(page.videos.enumerated()), id: \.element.id) { i, t in
                    VideoCard(track: t, opensChannel: false) { player.playVideos(page.videos, startAt: i) }
                }
            }
        }
        if !page.shorts.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 230), spacing: 12, alignment: .top)], alignment: .leading, spacing: 18) {
                ForEach(Array(page.shorts.enumerated()), id: \.element.id) { i, s in
                    Button {
                        player.playVideos(page.shorts.map { Track(id: $0.id, title: $0.title, artist: info?.name ?? name, duration: nil, channel: info?.name ?? name) }, startAt: i)
                    } label: { shortCard(s) }.buttonStyle(.plain)
                }
            }
        }
        if !page.lists.isEmpty {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                ForEach(page.lists) { l in
                    Button { navigate(.ytPlaylist(id: l.id, title: l.title)) } label: { listCard(l) }.buttonStyle(.plain)
                }
            }
        }
        if !page.posts.isEmpty {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(page.posts) { postCard($0) }
            }
            .frame(maxWidth: 680, alignment: .leading)
        }
    }

    private func shortCard(_ s: ChShort) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.white.opacity(0.08).aspectRatio(9 / 16, contentMode: .fit)
                .overlay { AsyncImage(url: s.thumb) { $0.resizable().scaledToFill() } placeholder: { Color.clear } }
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(s.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
            Text(s.views).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    private func listCard(_ l: ChList) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.white.opacity(0.08).aspectRatio(16 / 9, contentMode: .fit)
                .overlay { AsyncImage(url: l.thumb) { $0.resizable().scaledToFill() } placeholder: { Color.clear } }
                .overlay(alignment: .bottomTrailing) {
                    if !l.count.isEmpty {
                        Text(l.count).font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4)).padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(l.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
        }
        .contentShape(Rectangle())
    }

    private func postCard(_ p: ChPost) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AsyncImage(url: p.avatar) { $0.resizable().scaledToFill() } placeholder: { Color.white.opacity(0.1) }
                    .frame(width: 34, height: 34).clipShape(Circle())
                Text(p.author).font(.system(size: 13, weight: .semibold))
                Text(p.time).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            if !p.text.isEmpty { Text(p.text).font(.system(size: 14)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            if !p.images.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(p.images, id: \.self) { u in
                            AsyncImage(url: u) { $0.resizable().scaledToFit() } placeholder: { Color.white.opacity(0.08).frame(width: 300) }
                                .frame(height: 300).clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
            ForEach(p.poll, id: \.self) { c in
                Text(c).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if let v = p.video {
                VideoCard(track: v, opensChannel: false) { player.playVideos([v], startAt: 0) }.frame(maxWidth: 360)
            }
            HStack(spacing: 16) {
                if !p.likes.isEmpty { Label(p.likes, systemImage: "hand.thumbsup") }
                if !p.comments.isEmpty { Label(p.comments, systemImage: "bubble.left") }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
    }

    private func more(_ token: String, tab: ChTab) async {
        guard let c = info, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let p = await ChannelAPI.more(token, channel: c.name)
        pages[tab.id]?.append(p)
    }
}

/// 재생목록(시리즈): 순서대로 보고, 끝나면 다음 편으로 이어진다.
struct YTPlaylistPage: View {
    let id: String
    let title: String
    @Environment(Player.self) private var player
    @State private var videos: [Track] = []
    @State private var loading = true

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                Text(title).font(.title.weight(.bold))
                HStack(spacing: 10) {
                    Button { player.playVideos(videos, startAt: 0) } label: { Label("처음부터 재생", systemImage: "play.fill") }
                    Button { videos.reverse() } label: { Label("순서 뒤집기", systemImage: "arrow.up.arrow.down") }
                    Text("동영상 \(videos.count)개").foregroundStyle(.secondary)
                }
                .disabled(videos.isEmpty)
                .padding(.bottom, 8)
                if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(40)
                } else if videos.isEmpty {
                    Text("재생목록을 불러오지 못했어요.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
                }
                ForEach(Array(videos.enumerated()), id: \.element.id) { i, t in
                    Button { player.playVideos(videos, startAt: i) } label: {
                        HStack(spacing: 12) {
                            Text("\(i + 1)").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 32, alignment: .trailing)
                            Color.white.opacity(0.08).frame(width: 160, height: 90)
                                .overlay { AsyncImage(url: t.fallbackThumbnailURL) { $0.resizable().scaledToFill() } placeholder: { Color.clear } }
                                .overlay(alignment: .bottom) {
                                    if let p = VideoResume.progress(t.id) {
                                        GeometryReader { g in Color.red.frame(width: g.size.width * p) }.frame(height: 3)
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(t.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                                Text([t.artist, t.durationText].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .background(YouTubeView.bg)
        .task(id: id) {
            videos = await ChannelAPI.playlist(id)
            if !videos.isEmpty { VideoPlaylists.remember(videos.map(\.id), list: id) }
            loading = false
        }
    }
}
