import SwiftUI
import AVFoundation
import AppKit

/// 사이드바 "YouTube": 일반 유튜브 영상 전용 공간.
/// 여기서 본 영상은 음악 기록(최근 재생·믹스·아티스트)에 남지 않고 "최근 본 영상"에만 남는다.
struct YouTubeView: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @State private var query = ""
    @State private var lastQuery = ""
    @State private var searchNext: String?
    @State private var loadingMore = false
    @State private var results: [Track] = []
    @State private var loading = false
    @State private var error: String?
    @State private var importing = false
    @State private var openPlaylist: YTPlaylist?
    @State private var playlistItems: [Track] = []
    private var account: YouTubeAccount { YouTubeAccount.shared }

    private let columns = [GridItem(.adaptive(minimum: 290, maximum: 420), spacing: 16, alignment: .top)]

    /// 유튜브 사이트처럼 위쪽 칩으로 고르는 목록
    enum Chip: String, CaseIterable, Identifiable {
        case all = "전체", recommended = "추천", history = "시청 기록", liked = "좋아요 표시한 동영상", playlists = "재생목록", local = "이 앱에서 본 영상", mukbang = "먹방", yoon = "윤가놈", geun = "근가놈"
        var id: String { rawValue }
    }
    @State private var chip: Chip = .all
    @State private var pinned: [String: [Track]] = [:]
    @State private var mixSeed = UInt64.random(in: 1...UInt64.max)
    /// 시스템 밝기에 따라 바뀌는 색 (어두울 때 / 밝을 때)
    static func dyn(_ dark: CGFloat, _ light: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: dark, alpha: 1) : NSColor(white: light, alpha: 1)
        })
    }
    static let bg = dyn(0.06, 1.0)
    static let chipBG = dyn(0.153, 0.94)

    private var feed: [Track] {
        switch chip {
        case .all:
            // 열 때마다 다른 순서가 되도록 (화면이 다시 그려질 때는 그대로)
            var g = SeededGen(seed: mixSeed)
            // 시청 기록의 최근 것은 맨 위에 (브라우저에서 방금 본 영상)
            // 추천은 내가 실제로 보는 채널(시청 기록·좋아요·이 앱에서 본 영상)의 영상만. 관련 없는 영상은 뺀다.
            let known = Set((account.history + account.liked + library.videoRecent).compactMap { $0.channel ?? $0.artist })
            let mine = account.recommended.filter { known.contains($0.channel ?? $0.artist) }
            let rest = (mine + account.liked.shuffled(using: &g).prefix(12) + library.videoRecent.prefix(12)).shuffled(using: &g)
            return (account.history.prefix(8) + rest).uniquedByIDMac()
        case .recommended: return account.recommended
        case .history: return (account.history + library.videoRecent).uniquedByIDMac()
        case .liked: return account.liked
        case .local: return library.videoRecent
        case .mukbang, .yoon, .geun: return pinned[chip.rawValue] ?? []
        case .playlists: return playlistItems
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                if !lastQuery.isEmpty {
                    // 검색 결과: 홈과 같은 격자
                    HStack {
                        Text("‘\(lastQuery)’ 검색 결과").font(.title3.weight(.bold))
                        if loading { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("검색 닫기") { query = ""; lastQuery = ""; results = [] }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    if results.isEmpty && !loading { Text("영상을 찾지 못했어요.").foregroundStyle(.secondary) }
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 34) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { i, t in
                            VideoCard(track: t) { player.playVideos(results, startAt: i) }
                                .contextMenu { videoMenu(t, list: results, i: i) }
                                // 끝에서 몇 번째 카드가 보이면 다음 쪽을 더 받는다
                                .onAppear { if i >= results.count - 6 { Task { await loadMoreResults() } } }
                        }
                    }
                    if loadingMore { ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 12) }
                } else {
                    if !account.connected || account.error != nil { accountBar }
                    if chip == .playlists && openPlaylist == nil {
                        playlistGrid
                    } else {
                        if chip == .playlists, let p = openPlaylist {
                            HStack {
                                Button { openPlaylist = nil } label: { Label("재생목록", systemImage: "chevron.left") }.buttonStyle(.plain)
                                Text(p.title).font(.title3.weight(.bold))
                            }
                        }
                        let f = feed
                        if f.isEmpty {
                            Text(account.loading ? "불러오는 중…" : "영상이 없어요.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
                        }
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 34) {
                            ForEach(Array(f.enumerated()), id: \.element.id) { i, t in
                                VideoCard(track: t) {
                                    // 재생목록에서 보던 영상이면 그 재생목록을 이어서 재생
                                    if let lid = VideoPlaylists.listID(for: t.id) {
                                        Task {
                                            let l = await ChannelAPI.playlist(lid)
                                            if let k = l.firstIndex(where: { $0.id == t.id }) { player.playVideos(l, startAt: k) }
                                            else { player.playVideos(f, startAt: i) }
                                        }
                                    } else { player.playVideos(f, startAt: i) }
                                }
                                    .contextMenu {
                                        videoMenu(t, list: f, i: i)
                                        if chip == .local {
                                            Divider()
                                            Button("기록에서 지우기", role: .destructive) { library.removeVideoRecent(t) }
                                        }
                                    }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .background(Self.bg)
        .scrollContentBackground(.hidden)
        // 검색창·칩은 고정 머리: 썸네일은 이 경계에서 잘린다
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .text, .data]) { r in
            if case .success(let url) = r {
                do { try account.connect(from: url) } catch { account.error = error.localizedDescription }
            }
        }
        .task { await account.refresh(); await account.refreshHome() }
        .task(id: chip) {
            if chip == .history { await account.refreshHistory() }
            let key = chip.rawValue
            guard [Chip.mukbang, .yoon, .geun].contains(chip), pinned[key] == nil else { return }
            var v: [Track] = []
            if chip == .mukbang {
                v = await YTWeb.videos("먹방")
                if v.isEmpty { v = (try? await YTDLP.search("먹방")) ?? [] }
            } else if let c = PinnedChannels.list.first(where: { $0.name == key }) {
                v = await PinnedChannels.videos(c.id, name: c.name)
            }
            if !v.isEmpty { pinned[key] = v }
        }
        // 브라우저에서 본 영상이 바로 시청 기록에 오도록: 화면을 열 때, 앱으로 돌아올 때마다 (1분 안엔 건너뜀)
        .onAppear { mixSeed = UInt64.random(in: 1...UInt64.max) }   // 들어올 때마다 다른 순서
        .task { await account.refreshHistory(minGap: 60) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await account.refreshHistory(minGap: 60) }
        }
        // 화면이 열릴 때 검색창이 키보드를 가져가지 않게 (스페이스 = 재생/일시정지)
        .onAppear { DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) } }
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await run(force: false)
        }
    }

    // MARK: 고정 머리

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("YouTube 영상 검색", text: $query)
                    .textFieldStyle(.plain)
                    .onSubmit {
                        Task { await run(force: true) }
                        DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) }
                    }
                if !query.isEmpty {
                    Button { query = ""; lastQuery = ""; results = [] } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("검색 지우기")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .frame(maxWidth: 560)
            .background(Self.chipBG, in: Capsule())
            if lastQuery.isEmpty { chipBar }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(Self.bg.ignoresSafeArea(edges: .top))
    }

    // MARK: 칩 · 메뉴

    private var chipBar: some View {
        // 칩은 옆으로 넘기고, 새로고침·계정 버튼은 창이 좁아도 잘리지 않게 오른쪽에 고정
        HStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Chip.allCases) { c in
                        Button { chip = c; if c != .playlists { openPlaylist = nil } } label: {
                            Text(c.rawValue).font(.system(size: 14, weight: .medium))
                                .foregroundStyle(chip == c ? Self.dyn(0.06, 1.0) : Color.primary)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(chip == c ? Self.dyn(1.0, 0.1) : Self.chipBG, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.trailing, 8)
            }
            .mask(
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 18)
                }
            )
            if account.connected {
                HStack(spacing: 10) {
                    if account.loading || account.homeLoading { ProgressView().controlSize(.small) }
                    Button { mixSeed = .random(in: 1...UInt64.max); Task { await account.refreshHome(force: true) } } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold))
                    }.buttonStyle(.plain).help("새 영상 불러오기")
                    Menu {
                        Button("새로고침") { Task { await account.refresh(force: true) } }
                        Menu("브라우저 바꾸기") {
                            ForEach(YouTubeAccount.installedBrowsers) { b in Button(b.name) { account.connect(browser: b.id) } }
                        }
                        Divider()
                        Button("연결 해제", role: .destructive) { account.disconnect(); openPlaylist = nil }
                    } label: {
                        Image(systemName: "person.crop.circle").font(.system(size: 16))
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help(account.fromBrowser ? "계정 · \(account.browserName)" : "계정")
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder private func videoMenu(_ t: Track, list: [Track], i: Int) -> some View {
        Button("재생") { player.playVideos(list, startAt: i) }
        if YTDLP.isMusic(t) { Button("노래로 재생") { let m = list.filter(YTDLP.isMusic); player.play(m, startAt: m.firstIndex(of: t) ?? 0) } }
        Button("YouTube에서 열기") { if let u = URL(string: t.watchURL) { NSWorkspace.shared.open(u) } }
        Button("링크 복사") { copyLink(t) }
        Button("영상 다운로드") { VideoDownloads.start(t) }
    }

    private var playlistGrid: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 28) {
            ForEach(account.playlists) { p in
                Button {
                    openPlaylist = p; playlistItems = []
                    Task { let items = await account.playlistTracks(p); if openPlaylist == p { playlistItems = items } }
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        ZStack(alignment: .bottomTrailing) {
                            Rectangle().fill(Self.chipBG)
                                .overlay { if let s = p.thumbnail, let u = URL(string: s) { AsyncImage(url: u) { $0.resizable().scaledToFill() } placeholder: { Color.clear } } }
                                .aspectRatio(16 / 9, contentMode: .fit).clipped()
                            Label(p.count.map { "동영상 \($0)개" } ?? "재생목록", systemImage: "list.bullet")
                                .font(.caption.weight(.semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4)).padding(8)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        Text(p.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                        Text("전체 재생목록 보기").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain)
            }
        }
    }

    // MARK: 내 계정

    @ViewBuilder private var accountBar: some View {
        if account.connected {
            HStack(spacing: 10) {
                Label(account.fromBrowser ? "내 유튜브 계정 연결됨 · \(account.browserName)" : "내 유튜브 계정 연결됨", systemImage: "person.crop.circle.badge.checkmark")
                    .font(.callout.weight(.semibold))
                if account.loading { ProgressView().controlSize(.small) }
                if let l = account.lastFetch {
                    Text(l, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await account.refresh(force: true) } } label: { Label("새로고침", systemImage: "arrow.clockwise") }
                    .disabled(account.loading)
                Menu("브라우저 바꾸기") {
                    ForEach(YouTubeAccount.installedBrowsers) { b in Button(b.name) { account.connect(browser: b.id) } }
                }.fixedSize()
                Button("연결 해제", role: .destructive) { account.disconnect(); openPlaylist = nil }
            }
            .buttonStyle(.glass)
            if let e = account.error {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Label("내 유튜브 계정 연결", systemImage: "person.crop.circle.badge.plus").font(.title3.weight(.bold))
                Text("브라우저에서 로그인한 유튜브의 추천·시청 기록·좋아요·재생목록을 여기서 볼 수 있어요. 읽기만 하고, 이 앱에서 본 건 유튜브 기록에 남지 않아요.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("평소 쓰는 브라우저에서 youtube.com 에 로그인돼 있으면, 아래에서 그 브라우저를 고르기만 하면 돼요. 앱은 그 브라우저의 유튜브·구글 로그인 쿠키만 이 맥 안에서 읽어요. 크롬·웨일·엣지 등은 처음 한 번 키체인 접근을 물어보면 ‘항상 허용’, Safari 는 전체 디스크 접근 권한이 필요해요.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                if let e = account.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                }
                HStack(spacing: 10) {
                    ForEach(YouTubeAccount.installedBrowsers) { b in
                        Button { account.connect(browser: b.id) } label: { Label("\(b.name)에서 연결", systemImage: "person.crop.circle.badge.plus") }
                            .buttonStyle(.glassProminent)
                    }
                    Button { importing = true } label: { Label("cookies.txt 직접 선택", systemImage: "doc.badge.plus") }
                        .buttonStyle(.glass)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
        }
    }

    /// 가로로 넘겨 보는 한 줄
    @ViewBuilder
    private func row(_ title: String, _ list: [Track], emptyText: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title2.weight(.bold))
            if list.isEmpty {
                Text(emptyText).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, t in
                            VideoCard(track: t) { player.playVideos(list, startAt: i) }
                                .frame(width: 240)
                                .contextMenu {
                                    Button("재생") { player.playVideos(list, startAt: i) }
                                    if YTDLP.isMusic(t) { Button("노래로 재생") { player.play(list.filter(YTDLP.isMusic), startAt: list.filter(YTDLP.isMusic).firstIndex(of: t) ?? 0) } }
                                    Button("YouTube에서 열기") { if let u = URL(string: t.watchURL) { NSWorkspace.shared.open(u) } }
                                    Button("링크 복사") { copyLink(t) }
                                    Button("영상 다운로드") { VideoDownloads.start(t) }
                                }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder private var playlistRow: some View {
        if !account.playlists.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("내 재생목록").font(.title2.weight(.bold))
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(account.playlists) { p in
                            Button {
                                openPlaylist = p
                                playlistItems = []
                                Task {
                                    let items = await account.playlistTracks(p)
                                    if openPlaylist == p { playlistItems = items }
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ZStack {
                                        Rectangle().fill(.quaternary)
                                        if let s = p.thumbnail, let u = URL(string: s) {
                                            AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Color.clear }
                                        }
                                        Image(systemName: "list.bullet").font(.title2).foregroundStyle(.white)
                                            .padding(8).background(.black.opacity(0.5), in: Circle())
                                    }
                                    .frame(width: 200, height: 112)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Text(p.title).font(.callout.weight(.semibold)).lineLimit(1)
                                    if let c = p.count { Text("\(c)개").font(.caption).foregroundStyle(.secondary) }
                                }
                                .frame(width: 200, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ list: [Track], emptyText: String, removable: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.bold))
            if list.isEmpty {
                Text(emptyText).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, t in
                        VideoCard(track: t) { player.playVideos(list, startAt: i) }
                            .contextMenu {
                                Button("재생") { player.playVideos(list, startAt: i) }
                                Button("YouTube에서 열기") {
                                    if let u = URL(string: t.watchURL) { NSWorkspace.shared.open(u) }
                                }
                                Button("링크 복사") { copyLink(t) }
                                    Button("영상 다운로드") { VideoDownloads.start(t) }
                                if removable {
                                    Divider()
                                    Button("기록에서 지우기", role: .destructive) { library.removeVideoRecent(t) }
                                }
                            }
                    }
                }
            }
        }
    }

    private func loadMoreResults() async {
        guard let token = searchNext, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let q = lastQuery
        let (more, next) = await YTWeb.videoPage(query: q, token: token)
        guard q == lastQuery else { return }
        let have = Set(results.map(\.id))
        results += more.filter { !have.contains($0.id) }
        searchNext = more.isEmpty || next == token ? nil : next
    }

    private func run(force: Bool) async {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { if !force { lastQuery = ""; results = [] }; return }
        guard force || q != lastQuery || error != nil else { return }
        lastQuery = q
        loading = true
        error = nil
        defer { loading = false }
        do {
            var (found, next) = await YTWeb.videoPage(query: q, token: nil)
            if found.isEmpty { found = try await YTDLP.search(q); next = nil }
            guard q == lastQuery else { return }
            results = found
            searchNext = next
        } catch {
            guard q == lastQuery else { return }
            self.error = error.localizedDescription
        }
    }
}

struct VideoCard: View {
    let track: Track
    var opensChannel = true
    let action: () -> Void
    @Environment(\.navigate) private var navigate
    @Environment(Player.self) private var player
    @State private var hover = false
    @State private var meta: String?

    var body: some View {
        // 채널 동그라미는 따로 누를 수 있어야 해서 버튼을 나눈다
        VStack(alignment: .leading, spacing: 12) {
            Button(action: action) { VideoThumbFramed(track: track, radius: hover ? 0 : 12).contentShape(Rectangle()) }
                .buttonStyle(.plain)
            HStack(alignment: .top, spacing: 12) {
                let channel = track.channel ?? track.artist
                Button {
                    if opensChannel, track.id.count == 11 { navigate(.channel(name: channel, videoID: track.id)) } else { action() }
                } label: {
                    ChannelBadge(name: channel, videoID: track.id, size: 36).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(opensChannel ? "\(cleanChannel(channel)) 채널 보기" : "재생")
                Button(action: action) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                            .multilineTextAlignment(.leading).foregroundStyle(Color.primary)
                        Text(cleanChannel(channel)).font(.system(size: 13)).foregroundStyle(Color.secondary).lineLimit(1)
                        if let m = meta { Text(m).font(.system(size: 13)).foregroundStyle(Color.secondary).lineLimit(1) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.2), value: hover)
        .task(id: track.id) {
            // 스크롤로 휙 지나가는 카드는 요청하지 않는다 (0.5초 이상 화면에 있을 때만)
            guard track.id.count == 11 else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            meta = await InnerTube.metaLine(videoID: track.id)
        }
    }
}

/// 썸네일 + 길이 + 본 만큼 빨간 줄
struct VideoThumbFramed: View {
    let track: Track
    var radius: CGFloat = 12
    @Environment(Player.self) private var player
    var body: some View {
        VideoThumb(track: track)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay(alignment: .bottomLeading) {
                if let p = VideoResume.progress(track.id) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.35))
                            Rectangle().fill(.red).frame(width: g.size.width * p)
                        }
                        .frame(height: 4).frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if track.duration != nil {
                    Text(track.durationText)
                        .font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4)).padding(6)
                }
            }
            .overlay {
                if player.current?.id == track.id {
                    RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(Color.red, lineWidth: 2.5)
                }
            }
    }
}

/// 채널 동그라미: 프로필 사진. 받기 전이나 못 받으면 첫 글자 + 이름에서 뽑은 색
struct ChannelBadge: View {
    let name: String
    var videoID: String = ""
    var size: CGFloat = 36
    @State private var avatar: URL?
    var body: some View {
        let n = cleanChannel(name)
        let hue = Double(n.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 360 }) / 360
        Circle().fill(Color(hue: hue, saturation: 0.55, brightness: 0.65))
            .frame(width: size, height: size)
            .overlay(Text(String(n.prefix(1)).uppercased()).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white))
            .overlay {
                if let avatar {
                    AsyncImage(url: avatar) { $0.resizable().scaledToFill() } placeholder: { Color.clear }
                        .clipShape(Circle())
                }
            }
            .task(id: videoID) {
                let key = name.isEmpty ? videoID : name
                avatar = InnerTube.savedAvatar(key)
                guard avatar == nil else { return }
                // 스크롤로 휙 지나가는 카드는 요청하지 않는다
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                avatar = await InnerTube.channelAvatar(videoID: videoID, channel: name)
            }
    }
}

struct SeededGen: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func cleanChannel(_ s: String) -> String { s.hasSuffix(" - Topic") ? String(s.dropLast(8)) : s }

extension Array where Element == Track {
    func uniquedByIDMac() -> [Track] { var s = Set<String>(); return filter { s.insert($0.id).inserted } }
}

/// 16:9 영상 썸네일 (디코딩은 메인 스레드 밖에서)
struct VideoThumb: View {
    let track: Track
    @State private var image: NSImage?

    var body: some View {
        Rectangle().fill(.quaternary)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "play.rectangle").font(.title).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .task(id: track.id) {
                let url = track.thumbnailURL
                guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
                image = await Task.detached { decodeImage(data, maxPixel: 480) }.value
            }
    }
}

/// 영상을 다운로드 폴더에 저장하고, 끝나면 Finder 에서 보여 준다
/// 받는 중인 영상 (진행률을 화면에 보여 주려고 관찰 가능하게)
@MainActor @Observable final class VideoDownloadState {
    struct Active: Identifiable { let id: String; let track: Track; var progress: Double }
    var active: [Active] = []
    /// 끝나거나 취소될 때마다 올라간다 (목록을 다시 읽으라는 신호)
    var finished = 0
    @ObservationIgnored var tasks: [String: Task<Void, Never>] = [:]
}

@MainActor enum VideoDownloads {
    static let state = VideoDownloadState()
    static var busy: Set<String> = []
    struct Item: Identifiable { let id: String; let title: String; let url: URL; let date: Date; let size: Int }

    /// 다운로드 폴더에서 이 앱이 받은 영상("제목 [영상ID].mp4")을 최신순으로
    static func list() -> [Item] {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .addedToDirectoryDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
        return files.compactMap { u -> Item? in
            let name = u.lastPathComponent
            guard let r = name.range(of: #" \[[A-Za-z0-9_-]{11}\]\.mp4$"#, options: .regularExpression) else { return nil }
            let v = try? u.resourceValues(forKeys: Set(keys))
            return Item(id: String(name[r].dropFirst(2).dropLast(5)), title: String(name[..<r.lowerBound]), url: u,
                        date: v?.addedToDirectoryDate ?? v?.contentModificationDate ?? .distantPast, size: v?.fileSize ?? 0)
        }
        .sorted { $0.date > $1.date }
    }
    static func file(for id: String) -> URL? { list().first { $0.id == id }?.url }
    static func start(_ t: Track) {
        guard !busy.contains(t.id) else { return }
        busy.insert(t.id)
        state.active.append(.init(id: t.id, track: t, progress: 0))
        let id = t.id
        state.tasks[id] = Task {
            defer {
                busy.remove(id)
                state.active.removeAll { $0.id == id }
                state.tasks[id] = nil
                state.finished += 1
            }
            let report: @Sendable (Double) -> Void = { v in
                Task { @MainActor in
                    if let i = state.active.firstIndex(where: { $0.id == id }) { state.active[i].progress = v }
                }
            }
            if let u = try? await YTDLP.downloadVideo(for: t, progress: report) {
                if !Task.isCancelled { NSWorkspace.shared.activateFileViewerSelecting([u]) }
            } else if !Task.isCancelled { NSSound.beep() }
        }
    }

    /// 받는 중인 영상을 멈추고 받다 만 조각 파일을 지운다
    static func cancel(_ id: String) {
        state.tasks[id]?.cancel()
        state.active.removeAll { $0.id == id }
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        Task.detached {
            try? await Task.sleep(for: .seconds(1))   // yt-dlp 가 끝난 뒤에 지운다
            for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                let n = u.lastPathComponent
                guard n.contains("[\(id)]") else { continue }
                if n.hasSuffix(".part") || n.hasSuffix(".ytdl") || n.range(of: #"\.f\d+\."#, options: .regularExpression) != nil {
                    try? FileManager.default.removeItem(at: u)
                }
            }
        }
    }
}

/// 사이드바 "다운로드한 영상": 받아 둔 영상을 앱에서 바로 본다
struct DownloadedVideosView: View {
    @Environment(Player.self) private var player
    @State private var items: [VideoDownloads.Item] = []
    @State private var durations: [String: Double] = [:]
    private let columns = [GridItem(.adaptive(minimum: 290, maximum: 420), spacing: 16, alignment: .top)]

    private var tracks: [Track] {
        items.map { Track(id: $0.id, title: $0.title, artist: "", duration: durations[$0.id], channel: nil) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("다운로드한 영상").font(.system(size: 30, weight: .bold))
                // 받는 중인 영상: 진행 막대 + 퍼센트 + 취소
                ForEach(VideoDownloads.state.active) { a in
                    HStack(spacing: 14) {
                        VideoThumbFramed(track: a.track).frame(width: 160, height: 90).opacity(0.6)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(a.track.title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                            ProgressView(value: min(1, max(0, a.progress)))
                            Text(a.progress < 0.01 ? "준비 중…" : "받는 중 \(Int(a.progress * 100))%")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Button { VideoDownloads.cancel(a.id) } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain).help("다운로드 취소")
                    }
                    .frame(maxWidth: 560, alignment: .leading)
                }
                if items.isEmpty, VideoDownloads.state.active.isEmpty {
                    Text("영상에서 오른쪽 클릭 → \"영상 다운로드\"로 받으면 여기에 모여요.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
                }
                let list = tracks
                LazyVGrid(columns: columns, alignment: .leading, spacing: 34) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        Button { player.playVideos(list, startAt: i) } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                VideoThumbFramed(track: list[i])
                                Text(item.title).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text("\(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)) · \(item.date.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Finder에서 보기", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                            Button("휴지통으로 이동", systemImage: "trash", role: .destructive) {
                                try? FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                                reload()
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, ContentView.barSpace)
        }
        .onAppear { reload() }
        .onChange(of: VideoDownloads.state.finished) { _, _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
    }

    private func reload() {
        items = VideoDownloads.list()
        Task {
            for item in items where durations[item.id] == nil {
                if let d = try? await AVURLAsset(url: item.url).load(.duration).seconds, d.isFinite { durations[item.id] = d }
            }
        }
    }
}

/// 영상 주소를 클립보드에 (youtu.be 짧은 주소)
@MainActor func copyLink(_ t: Track) {
    let link = t.id.count == 11 ? "https://youtu.be/\(t.id)" : t.watchURL
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(link, forType: .string)
}
