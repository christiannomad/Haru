import SwiftUI
import AVKit
import MediaPlayer

extension Color {
    static let ytBG = Color(red: 0.06, green: 0.06, blue: 0.06)
    static let ytChip = Color(white: 0.15)
    static let ytGray = Color(white: 0.67)
    static let ytRed = Color(red: 1, green: 0, blue: 0)
}

func koreanCount(_ n: Int) -> String {
    if uiEnglish {
        func f(_ v: Double, _ u: String) -> String { String(format: "%.1f", v).replacingOccurrences(of: ".0", with: "") + u }
        switch n {
        case 1_000_000_000...: return f(Double(n) / 1e9, "B")
        case 1_000_000...: return f(Double(n) / 1e6, "M")
        case 1_000...: return f(Double(n) / 1e3, "K")
        default: return "\(n)"
        }
    }
    switch n {
    case 100_000_000...: return String(format: "%.1f억", Double(n) / 1e8).replacingOccurrences(of: ".0억", with: "억")
    case 10_000...: return n >= 100_000 ? "\(n / 10_000)만" : String(format: "%.1f만", Double(n) / 1e4).replacingOccurrences(of: ".0만", with: "만")
    case 1_000...: return String(format: "%.1f천", Double(n) / 1e3).replacingOccurrences(of: ".0천", with: "천")
    default: return "\(n)"
    }
}

/// 화면 방향 고정 (영상 전체화면 때만 가로)
enum Orientation {
    @MainActor static var mask: UIInterfaceOrientationMask = .portrait
    @MainActor static func set(landscape: Bool) {
        mask = landscape ? .landscape : .portrait
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeRight : .portrait)) { _ in }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Orientation.mask }
    }
}

/// 채널 동그라미: 사진이 있으면 사진, 없으면 첫 글자
struct ChannelAvatar: View {
    let name: String
    var url: URL? = nil
    var size: CGFloat = 36
    @State private var found: URL?
    var body: some View {
        let shown = url ?? found ?? YTMeta.avatarByName[name]
        let h = Double(name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % 360) / 360
        Circle().fill(Color(hue: h, saturation: 0.55, brightness: 0.7))
            .overlay(Text(String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                .font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white))
            .overlay {
                // 프로필 사진은 주소의 크기(=s88)를 화면에 맞게 키워 받는다
                let big = shown.flatMap { URL(string: $0.absoluteString.replacingOccurrences(of: #"=s\d+"#, with: "=s\(Int(size * 3))", options: .regularExpression)) }
                if let big { AsyncImage(url: big) { i in i.resizable().scaledToFill() } placeholder: { Color.clear } }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .task(id: name) {
                // 사진 주소를 모르면(기록·좋아요 목록 등) 채널 이름으로 검색해서 찾는다
                let key = name.trimmingCharacters(in: .whitespaces)
                guard url == nil, !key.isEmpty, !YTMeta.avatarMissing.contains(key), !YTMeta.avatarBusy.contains(key) else { return }
                YTMeta.avatarBusy.insert(key)
                defer { YTMeta.avatarBusy.remove(key) }
                let hits = await YTAPI.searchAll(key).channels
                let hit = hits.first(where: { $0.name == key }) ?? hits.first(where: { $0.name.lowercased().contains(key.lowercased()) })
                if let a = hit?.avatar { YTMeta.avatarByName[key] = a; found = a } else { YTMeta.avatarMissing.insert(key) }
            }
    }
}

/// 크게 보이는 썸네일용 고화질 그림. 화면에 필요한 크기로 줄여 두어 메모리를 아낀다
enum SharpThumb {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>(); c.totalCostLimit = 48 << 20; return c
    }()
    static func cached(_ id: String) -> UIImage? { cache.object(forKey: id as NSString) }
    static func load(_ id: String, pixels: CGFloat) async -> UIImage? {
        if let c = cached(id) { return c }
        // hq720 = 1280×720. 없는 영상은 maxres 를 한 번 더 보고, 그것도 없으면 기본 화질 그대로
        for name in ["hq720", "maxresdefault"] {
            guard !Task.isCancelled, let u = URL(string: "https://i.ytimg.com/vi/\(id)/\(name).jpg"),
                  let (d, r) = try? await URLSession.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200,
                  let raw = UIImage(data: d), raw.size.width > 480 else { continue }
            let w = min(pixels, raw.size.width)
            let img = await raw.byPreparingThumbnail(ofSize: CGSize(width: w, height: w * raw.size.height / raw.size.width)) ?? raw
            cache.setObject(img, forKey: id as NSString, cost: (img.cgImage?.bytesPerRow ?? 0) * (img.cgImage?.height ?? 0))
            return img
        }
        return nil
    }
}

/// 16:9 썸네일 + 길이 배지
struct VideoThumb: View {
    @Environment(\.displayScale) private var scale
    @State private var width: CGFloat = 0
    @State private var sharp: (id: String, image: UIImage)?
    let track: Track
    var radius: CGFloat = 0
    var body: some View {
        Color.ytChip
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                AsyncImage(url: track.fallbackThumbnailURL, transaction: Transaction(animation: .easeOut(duration: 0.2))) { ph in
                    if let i = ph.image { i.resizable().scaledToFill() }
                }
            }
            // 기본 화질을 먼저 보여 주고, 크게 보이는 칸만 고화질로 덮는다
            .overlay {
                if let i = SharpThumb.cached(track.id) ?? (sharp?.id == track.id ? sharp?.image : nil) {
                    Image(uiImage: i).resizable().scaledToFill()
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .task(id: "\(track.id) \(width * scale > 520)") {
                guard width * scale > 520, let i = await SharpThumb.load(track.id, pixels: width * scale) else { return }
                sharp = (track.id, i)
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if let p = VideoResume.progress(track.id) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.35))
                            Rectangle().fill(Color.ytRed).frame(width: g.size.width * p)
                        }
                        .frame(height: 3).frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !track.durationText.isEmpty {
                    Text(track.durationText).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
                        .padding(8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: radius))
    }
}

/// 피드 한 칸 (유튜브 홈처럼). 채널 사진을 누르면 채널로.
struct VideoCard: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    let track: Track
    var showAvatar = true
    let onTap: () -> Void
    var onChannel: (() -> Void)? = nil
    var body: some View {
        let ch = track.channel ?? track.artist
        let meta = YTMeta.line[track.id]
        VStack(alignment: .leading, spacing: 0) {
            VideoThumb(track: track, radius: UIDevice.current.userInterfaceIdiom == .pad ? 12 : 0).contentShape(Rectangle()).onTapGesture(perform: onTap)
            HStack(alignment: .top, spacing: 12) {
                if showAvatar {
                    Button { onChannel?() } label: { ChannelAvatar(name: ch, url: YTMeta.avatar[track.id]) }.buttonStyle(.plain)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title).font(.system(size: 15, weight: .medium)).lineLimit(2).foregroundStyle(.white)
                        .multilineTextAlignment(.leading)
                    Text([ch, meta].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 12)).foregroundStyle(Color.ytGray).lineLimit(2)
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: onTap)
                Spacer(minLength: 0)
                Menu {
                    Button { player.addToQueue(track) } label: { Label(L("대기열에 추가", "Add to Queue"), systemImage: "text.badge.plus") }
                    Button { player.play([track], at: 0, context: "YouTube") } label: { Label(L("음악으로 듣기", "Listen as Music"), systemImage: "music.note") }
                    Button { store.toggleFavorite(track) } label: {
                        Label(store.isFavorite(track) ? L("좋아요 취소", "Remove Like") : L("좋아요", "Like"), systemImage: store.isFavorite(track) ? "hand.thumbsup.fill" : "hand.thumbsup")
                    }
                    let d = Downloads.shared
                    Button { if !d.has(track, .video) { d.download(track, .video) } } label: {
                        Label(d.has(track, .video) ? L("저장됨", "Saved") : L("동영상 저장", "Save Video"), systemImage: d.has(track, .video) ? "checkmark.circle" : "arrow.down.to.line")
                    }
                    Button { if !d.has(track, .audio) { d.download(track, .audio) } } label: {
                        Label(d.has(track, .audio) ? L("노래 저장됨", "Song Saved") : L("노래 저장", "Save Song"), systemImage: d.has(track, .audio) ? "checkmark.circle" : "arrow.down.circle")
                    }
                    ShareLink(item: URL(string: track.watchURL)!) { Label(L("공유", "Share"), systemImage: "arrowshape.turn.up.right") }
                    if let onChannel { Button(action: onChannel) { Label(L("채널로 이동", "Go to Channel"), systemImage: "person.crop.circle") } }
                } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }
                .padding(.top, -8).padding(.trailing, -8)
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 22)
        }
    }
}

/// 구독 버튼. 채널 열기 버튼과 따로 눌린다
struct SubscribeButton: View {
    /// 영상 화면에서는 videoID, 채널 화면에서는 channelID 만 준다
    var videoID: String? = nil
    var channelID: String? = nil
    var wide = false
    @State private var on = false
    @State private var busy = false
    var body: some View {
        Button(action: toggle) {
            Text(on ? L("구독중", "Subscribed") : L("구독", "Subscribe")).font(.system(size: 14, weight: .semibold))
                .foregroundStyle(on ? .white : .black)
                .frame(maxWidth: wide ? .infinity : nil)
                .padding(.horizontal, 14).padding(.vertical, wide ? 9 : 8)
                .background(on ? Color.ytChip : Color.white, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .task(id: videoID ?? channelID) {
            on = false
            let state = videoID.map { ("next", ["videoId": $0]) } ?? channelID.map { ("browse", ["browseId": $0]) }
            if let state, let v = await YTAccount.isSubscribed(state.0, state.1), !Task.isCancelled { on = v }
        }
    }
    private func toggle() {
        busy = true
        let want = !on
        Task {
            defer { busy = false }
            var id = channelID
            if id == nil, let v = videoID { id = await YTAPI.channelID(forVideo: v) }
            if let id, await YTAccount.setSubscribed(want, channelID: id) { on = want }
            else { Downloads.shared.lastError = L("구독을 바꾸지 못했어요. 유튜브 로그인을 확인해 주세요", "Couldn't change subscription. Check your YouTube sign-in") }
        }
    }
}

/// 영상 목록: 아이패드는 유튜브 앱처럼 폭에 맞춰 2~3칸, 폰은 한 줄에 하나
struct VideoGrid<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .top)], spacing: 4) { content }
                .padding(.horizontal, 12)
        } else {
            LazyVStack(spacing: 0) { content }
        }
    }
}

/// series = 재생목록에서 연 것: 한 편이 끝나면 다음 편으로
struct WatchItem: Identifiable { let id = UUID(); let track: Track; let list: [Track]; var series = false }

/// 유튜브 탭
struct YouTubeHome: View {
    @State private var watching: WatchItem?
    @State private var channel: String?
    var body: some View {
        ScrollView {
            YouTubeFeed(onWatch: { t, l in watching = WatchItem(track: t, list: l) }, onChannel: openChannel)
                .padding(.top, 4)
        }
        .refreshable { await Store.shared.refreshFresh(force: true) }
        .task { await Store.shared.refreshFresh() }
        .background(Color.ytBG.ignoresSafeArea())
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                HStack(spacing: 4) {
                    Image(systemName: "play.rectangle.fill").foregroundStyle(Color.ytRed).font(.system(size: 22))
                    Text("YouTube").font(.system(size: 20, weight: .bold)).foregroundStyle(.white).kerning(-0.8)
                }
                .fixedSize()
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { YTSearchView() } label: { Image(systemName: "magnifyingglass") }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $channel) { ChannelView(channelID: $0) }
        .watchOverlay($watching)
    }

    private func openChannel(_ t: Track) {
        Task { if let c = await YTAPI.channelID(forVideo: t.id) { channel = c } }
    }
}

/// 유튜브 탭 피드 내용
struct YouTubeFeed: View {
    @Environment(Store.self) private var store
    let onWatch: (Track, [Track]) -> Void
    let onChannel: (Track) -> Void
    @State private var chip = 0
    @State private var shorts = false
    @State private var pinned: [Int: [Track]] = [:]

    private let chips = [L("전체", "All"), "Shorts", L("음악", "Music"), L("시청 기록", "History"), L("좋아요 표시한 동영상", "Liked Videos"), L("재생목록", "Playlists"), L("오프라인 저장", "Downloads"), "먹방", "윤가놈", "근가놈"]

    private var feed: [Track] {
        switch chip {
        case 2: return (store.ytRecommended + store.ytLiked + store.ytHistory).filter(store.isMusic).uniquedByID()
        // 계정 기록이 앞: 다른 기기에서 본 것도 본 순서대로 나온다
        case 3: return (store.ytHistory + store.videoRecent).uniquedByID()
        case 4: return store.ytLiked
        case 6: return Downloads.shared.videos
        case 7, 8, 9: return pinned[chip] ?? []
        default: return (store.ytFresh + store.ytRecommended + store.ytHistory.prefix(20)).uniquedByID()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(chips.enumerated()), id: \.offset) { i, c in
                        Button { if i == 1 { shorts = true } else { withAnimation(.snappy) { chip = i } } } label: {
                            Text(c).font(.system(size: 14, weight: .medium))
                                .foregroundStyle(chip == i ? .black : .white)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(chip == i ? Color.white : Color.ytChip, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }
            .padding(.bottom, 12)

            if chip == 5 {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(store.ytPlaylists) { p in
                        if let t = store.ytPlaylistTracks[p.id], let first = t.first {
                            NavigationLink { YTPlaylistView(title: p.title, tracks: t) } label: {
                                PlaylistRow(thumb: first.fallbackThumbnailURL, title: p.title, subtitle: L("재생목록", "Playlist"), badge: "\(t.count)")
                            }.buttonStyle(.plain)
                        }
                    }
                }
            } else {
                if chip == 6 { DownloadingRows(kind: .video) }
                let f = feed
                // 폰은 2개, 아이패드는 6개(2·3칸에 딱 맞게) 뒤에 쇼츠 줄
                let head = chip == 0 ? (UIDevice.current.userInterfaceIdiom == .pad ? 6 : 2) : f.count
                VideoGrid {
                    ForEach(f.prefix(head)) { t in VideoCard(track: t, onTap: { onWatch(t, f) }, onChannel: { onChannel(t) }) }
                }
                if chip == 0, f.count >= 2 {
                    ShortsShelf()
                    VideoGrid {
                        ForEach(f.dropFirst(head)) { t in VideoCard(track: t, onTap: { onWatch(t, f) }, onChannel: { onChannel(t) }) }
                    }
                }
                if f.isEmpty { Text(chip == 6 ? L("받은 동영상이 없어요. 영상 화면에서 '동영상 저장'을 눌러 보세요", "No downloads yet. Tap 'Save Video' on a video") : L("동영상이 없어요", "No videos")).foregroundStyle(Color.ytGray).frame(maxWidth: .infinity).padding(40) }
            }
            Color.clear.frame(height: 80)
        }
        .fullScreenCover(isPresented: $shorts) { ShortsView() }
        .task(id: chip) {
            if chip == 3 { await store.refreshHistory() }
            guard (7...9).contains(chip), pinned[chip] == nil else { return }
            var v: [Track] = []
            if chip == 7 { v = await YouTubeSearch.search("먹방") }
            else { let c = PinnedChannels.list[chip - 8]; v = await PinnedChannels.videos(c.id, name: c.name) }
            if !v.isEmpty { pinned[chip] = v }
        }
        // 컴퓨터 브라우저에서 본 영상이 바로 시청 기록에 오도록: 화면을 열 때, 앱으로 돌아올 때마다 (1분 안엔 건너뜀)
        .task { await store.refreshHistory(minGap: 60) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            Task { await store.refreshHistory(minGap: 60) }
        }
    }
}

extension Array where Element == Track {
    func uniquedByID() -> [Track] { var s = Set<String>(); return filter { s.insert($0.id).inserted } }
}

// MARK: 유튜브 검색

struct YTSearchView: View {
    @State private var query = ""
    @State private var channels: [YTChannelHit] = []
    @State private var videos: [Track] = []
    @State private var next: String?
    @State private var searched = ""
    @State private var loading = false
    @State private var watching: WatchItem?
    @State private var channel: String?
    @State private var recent: [String] = UserDefaults.standard.stringArray(forKey: "ytRecentSearches") ?? []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if videos.isEmpty && channels.isEmpty && !loading {
                    ForEach(recent, id: \.self) { q in
                        HStack(spacing: 16) {
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(Color.ytGray)
                            Text(q)
                            Spacer()
                            Image(systemName: "arrow.up.left").foregroundStyle(Color.ytGray)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .contentShape(Rectangle())
                        .onTapGesture { query = q; run() }
                    }
                }
                ForEach(channels) { c in
                    Button { channel = c.id } label: {
                        HStack(spacing: 16) {
                            ChannelAvatar(name: c.name, url: c.avatar, size: 80)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(c.name).font(.system(size: 16, weight: .semibold))
                                Text(c.subs).font(.system(size: 12)).foregroundStyle(Color.ytGray)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 24).padding(.vertical, 12)
                    }.buttonStyle(.plain)
                }
                VideoGrid {
                    ForEach(videos) { t in
                        VideoCard(track: t, onTap: { watching = WatchItem(track: t, list: videos) },
                                  onChannel: { if let c = YTMeta.channelID[t.id] { channel = c } })
                    }
                }
                // 여기까지 내려오면 다음 묶음
                if next != nil, !videos.isEmpty, !loading {
                    ProgressView().frame(maxWidth: .infinity).padding().id(videos.count).task { await more() }
                }
                Color.clear.frame(height: 80)
            }
        }
        .overlay { if loading { ProgressView() } }
        .background(Color.ytBG.ignoresSafeArea())
        .navigationTitle(L("YouTube 검색", "Search YouTube"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(L("YouTube 검색", "Search YouTube")))
        .onSubmit(of: .search) { run() }
        .navigationDestination(item: $channel) { ChannelView(channelID: $0) }
        .watchOverlay($watching)
    }

    private func run() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        recent.removeAll { $0 == q }; recent.insert(q, at: 0)
        UserDefaults.standard.set(Array(recent.prefix(20)), forKey: "ytRecentSearches")
        loading = true
        searched = q; next = nil
        Task {
            let r = await YTAPI.searchAll(q)
            guard searched == q else { return }
            channels = Array(r.channels.prefix(2)); videos = r.videos; next = r.next
            loading = false
        }
    }

    /// 한 묶음이 쇼츠·중복뿐일 수 있어 새 영상이 나올 때까지 몇 번 더 받는다
    private func more() async {
        let q = searched
        for _ in 0..<4 {
            guard let token = next else { return }
            let r = await YTAPI.searchMore(token)
            guard searched == q, !Task.isCancelled else { return }
            let have = Set(videos.map(\.id))
            let new = r.videos.filter { !have.contains($0.id) }
            next = r.next
            if !new.isEmpty { videos += new; return }
            if r.next == token { return }
        }
        next = nil
    }
}

// MARK: 채널


// MARK: 영상 재생 모델

@MainActor @Observable
final class VideoModel {
    let av = AVPlayer()
    var views: Int?
    var uploaded: String?
    var description = ""
    /// 설명에서 읽은 챕터 · 스폰서 구간 건너뛰기
    var chapters: [Chapter] = []
    let sb = SBSkipper()
    var skipNote: (seg: SBSegment, from: Double, id: UUID)?
    var dislikes: Int?
    var betterTitle: String?
    var currentChapter: Chapter? { Chapters.current(chapters, at: time).map { chapters[$0] } }
    func undoSkip() {
        guard let n = skipNote else { return }
        sb.ignore(n.seg); skipNote = nil
        seek(n.from)
    }
    var failed = false
    var loading = false
    var time: Double = 0
    var duration: Double = 0
    var playing = false
    /// HLS 에 들어 있는 화질들 (세로 픽셀)
    var qualities: [Int] = []
    var audioTracks: [MediaTrack] = []
    var subtitles: [MediaTrack] = []
    /// 고른 음성(nil = 원본)·자막(nil = 끔) 언어. 다음 영상에도 그대로
    var audioLang: String? = UserDefaults.standard.string(forKey: "ytAudioLang") {
        didSet { UserDefaults.standard.set(audioLang, forKey: "ytAudioLang"); reselect() }
    }
    var subLang: String? = UserDefaults.standard.string(forKey: "ytSubLang") {
        didSet { UserDefaults.standard.set(subLang, forKey: "ytSubLang"); reselect() }
    }
    private func reselect() {
        guard let item = av.currentItem else { return }
        Task { await InnerTube.applyTracks(item, audio: audioLang, subtitle: subLang) }
    }
    /// nil = 자동
    var maxHeight: Int? = UserDefaults.standard.object(forKey: "ytMaxHeight") as? Int {
        didSet { UserDefaults.standard.set(maxHeight, forKey: "ytMaxHeight"); if oldValue != maxHeight { Task { await applyQuality() } } }
    }
    var speed: Float = 1 { didSet { av.defaultRate = speed; if playing { av.rate = speed } } }
    /// 지금 실제로 나오는 화질
    var currentHeight: Int?
    @ObservationIgnored private var obs: Any?
    @ObservationIgnored private var stall: StallWatch?
    @ObservationIgnored private var awake: NSKeyValueObservation?
    @ObservationIgnored private var videoID: String?
    /// 닫힌 영상. 불러오던 작업이 나중에 끝나도 재생하지 않는다
    @ObservationIgnored private var closed = false
    func shutDown() { closed = true; av.pause(); av.replaceCurrentItem(with: nil); stopWeb() }

    /// 유튜브가 거절해서 웹 플레이어로 트는 중 (YTPlayer·작은 창이 이 뷰를 보여준다)
    var webMode = false
    @ObservationIgnored private(set) var web: WebPlayer?
    var isActive: Bool { webMode ? playing : av.timeControlStatus != .paused }
    func pause() {
        if webMode { web?.pause(); playing = false } else { av.pause() }
    }
    func resume() {
        if webMode { web?.play(); playing = true } else { av.play(); if speed != 1 { av.rate = speed } }
    }
    private func startWeb(_ id: String) {
        let w = web ?? WebPlayer()
        web = w; webMode = true
        w.onState = { [weak self] s in
            guard let self, !closed, videoID == id else { return }
            if s.started { loading = false }
            if !s.ad { time = s.time; if s.duration > 0 { duration = s.duration } }
            playing = !s.paused
            UIApplication.shared.isIdleTimerDisabled = playing
            if playing, Date().timeIntervalSince(lastSave) > 3 { lastSave = Date(); saveResume() }
            VideoRemote.update(self)
        }
        w.load(id, at: VideoResume.position(id) ?? 0)
    }
    private func stopWeb() {
        guard webMode else { return }
        web?.stop(); webMode = false; playing = false
        UIApplication.shared.isIdleTimerDisabled = false
    }
    @ObservationIgnored private var lastSave = Date.distantPast

    /// 지금 위치를 이어 보기용으로 저장
    func saveResume() {
        guard let id = videoID, duration > 0 else { return }
        VideoResume.save(id, time: time, duration: duration)
    }

    init() {
        awake = KeepAwake.watch(av)
        NotificationCenter.default.addObserver(forName: InnerTube.networkChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.reconnect() } }
        }
        stall = StallWatch(av) { [weak self] in
            guard let self, !self.webMode else { return }
            Diag.log("video stall → 스트림 새로 받기")
            Task { await self.reconnect(play: true) }
        }
        av.appliesMediaSelectionCriteriaAutomatically = false   // 음성·자막은 applyTracks 로 고른다
        obs = av.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.time = t.seconds.isFinite ? t.seconds : 0
                if let d = self.av.currentItem?.duration.seconds, d.isFinite { self.duration = d }
                self.playing = self.av.timeControlStatus != .paused
                if self.playing, !self.webMode, let s = self.sb.check(self.time) {
                    let id = UUID()
                    self.skipNote = (s, s.start, id)
                    self.seek(s.end)
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(6))
                        if self.skipNote?.id == id { self.skipNote = nil }
                    }
                }
                if let h = self.av.currentItem?.presentationSize.height, h > 0 { self.currentHeight = Int(h.rounded()) }
                if self.playing, Date().timeIntervalSince(self.lastSave) > 3 { self.lastSave = Date(); self.saveResume() }
                VideoRemote.update(self)
            }
        }
    }

    /// 지금 영상의 HLS 원본 주소 (받아 둔 파일이면 nil)
    @ObservationIgnored private var hls: URL?

    /// 화질을 골랐으면 그 화질 하나만 담은 목록으로 튼다. 상한만 거는 방식은 눈에 띄게 안 바뀐다
    private func makeItem(_ u: URL) async -> AVPlayerItem {
        let item: AVPlayerItem
        if let h = maxHeight { item = HLSMaster.shared.item(for: await InnerTube.bestHLS(u, maxHeight: h)) }
        else { item = AVPlayerItem(url: u) }
        let tracks = await InnerTube.applyTracks(item, audio: audioLang, subtitle: subLang)
        audioTracks = tracks.audio; subtitles = tracks.subtitles
        return item
    }

    /// 보던 위치·재생 상태를 지키며 화질 바꾸기
    private func applyQuality() async {
        guard var u = hls, let old = av.currentItem else { return }
        let id = videoID, want = maxHeight
        let pos = av.currentTime()
        let resume = av.timeControlStatus != .paused
        loading = true
        defer { if videoID == id { loading = false } }
        // 10초 안에 안 열리면 주소를 새로 받아 한 번 더, 그래도 안 되면 원래 화질로 되돌린다
        let tol = CMTime(seconds: 1, preferredTimescale: 600)
        for attempt in 0..<2 {
            let item = await makeItem(u)
            guard !closed, videoID == id, maxHeight == want else { return }
            av.replaceCurrentItem(with: item)
            currentHeight = nil
            av.seek(to: pos, toleranceBefore: tol, toleranceAfter: tol) { _ in }
            var ok = false
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !closed, videoID == id, maxHeight == want, av.currentItem === item else { return }
                if item.status == .readyToPlay { ok = true; break }
                if item.status == .failed { break }
            }
            if ok {
                if resume { av.play(); if speed != 1 { av.rate = speed } }
                return
            }
            Diag.log("quality change not ready → attempt \(attempt + 1) \(Diag.describe(item.error))")
            if attempt == 0, let vid = id, let root = await InnerTube.player(videoID: vid, needHLS: true), let nu = InnerTube.videoURL(root) { u = nu; hls = nu } else { break }
        }
        guard !closed, videoID == id, maxHeight == want else { return }
        av.replaceCurrentItem(with: old)
        await av.seek(to: pos, toleranceBefore: tol, toleranceAfter: tol)
        if resume { av.play(); if speed != 1 { av.rate = speed } }
    }

    /// 마스터 재생목록에서 화질 목록 읽기
    private func readQualities(_ url: URL) async {
        guard let (d, _) = try? await URLSession.shared.data(from: url), let txt = String(data: d, encoding: .utf8) else { return }
        var hs = Set<Int>()
        for m in txt.matches(of: /RESOLUTION=(\d+)x(\d+)/) {
            if let w = Int(m.1), let h = Int(m.2) { hs.insert(min(w, h)) }
        }
        qualities = hs.sorted(by: >)
    }

    func load(_ t: Track) {
        saveResume()
        videoID = t.id
        Store.shared.addVideoRecent(t)
        av.pause()
        av.replaceCurrentItem(with: nil)
        stopWeb()
        hls = nil
        chapters = []; skipNote = nil; sb.prepare(t.id)
        dislikes = nil; betterTitle = nil
        Task {
            let v = await YTExtras.votes(t.id)
            if videoID == t.id { dislikes = v?.dislikes }
            let b = await YTExtras.betterTitle(t.id)
            if videoID == t.id { betterTitle = b }
        }
        views = nil; description = ""; audioTracks = []; subtitles = []; failed = false; loading = true; time = 0; duration = t.duration ?? 0
        Task {
            if let local = Downloads.shared.localURL(t.id, .video) {
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                av.replaceCurrentItem(with: AVPlayerItem(url: local))
                if let p = VideoResume.position(t.id) { time = p; await av.seek(to: CMTime(seconds: p, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
                av.defaultRate = speed
                av.play()
                if speed != 1 { av.rate = speed }
                loading = false
                return
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            let gotRoot = await InnerTube.player(videoID: t.id, needHLS: true)
            Diag.log("video player() \(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - t0))s \(t.id) status=\((gotRoot?["playabilityStatus"] as? [String: Any])?["status"] as? String ?? "nil") reason=\(InnerTube.lastReason ?? "-")")
            guard let root = gotRoot,
                  let u = InnerTube.videoURL(root) else {
                guard !closed, videoID == t.id else { return }
                Diag.log("video FAILED no stream url refused=\(InnerTube.refused)")
                if InnerTube.refused { startWeb(t.id) } else { failed = true; loading = false }
                return
            }
            guard !closed, videoID == t.id else { return }
            let d = root["videoDetails"] as? [String: Any]
            views = (d?["viewCount"] as? String).flatMap(Int.init)
            Task { let up = await InnerTube.uploadText(videoID: t.id); if videoID == t.id { uploaded = up } }   // 재생을 기다리게 하지 않는다
            description = d?["shortDescription"] as? String ?? ""
            chapters = Chapters.parse(description)
            if let c = d?["channelId"] as? String { YTMeta.channelID[t.id] = c }
            guard !closed, videoID == t.id else { return }
            Diag.log("video url kind=\(u.pathExtension == "m3u8" || u.absoluteString.contains("manifest") ? "HLS" : "progressive") host=\(u.host ?? "")")
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            let item = await makeItem(u)
            guard !closed, videoID == t.id else { return }
            hls = u
            if maxHeight == nil {
                // 유튜브처럼 낮은 화질로 먼저 시작하고 재생이 자리 잡으면 화질을 올린다
                item.preferredMaximumResolution = CGSize(width: 640, height: 360)
                Task {
                    for _ in 0..<60 {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard av.currentItem === item else { return }
                        if item.status == .readyToPlay, av.currentTime().seconds > 2 { break }
                    }
                    if av.currentItem === item, maxHeight == nil { item.preferredMaximumResolution = .zero }
                }
            }
            av.replaceCurrentItem(with: item)
            Task {
                var logged = false
                for _ in 0..<160 {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard videoID == t.id, av.currentItem === item else { return }
                    if let ev = item.accessLog()?.events.last, !logged, ev.numberOfBytesTransferred > 0 {
                        logged = true
                        Diag.log("first bytes +\(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - t0))s startup=\(ev.startupTime)s bitrate=\(Int(ev.indicatedBitrate / 1000))k observed=\(Int(ev.observedBitrate / 1000))k uri=\(ev.uri?.suffix(60) ?? "")")
                    }
                    if item.status == .readyToPlay { Diag.log("video ready +\(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - t0))s"); return }
                    if item.status == .failed { Diag.log("video FAILED \(Diag.describe(item.error)) \(item.errorLog()?.events.last.map { "http=\($0.errorStatusCode) \($0.errorComment ?? "")" } ?? "")"); return }
                }
            }
            if let p = VideoResume.position(t.id) {
                time = p
                await av.seek(to: CMTime(seconds: p, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            guard !closed, videoID == t.id else { return }
            av.defaultRate = speed
            av.play()
            if speed != 1 { av.rate = speed }
            loading = false
            await readQualities(u)
        }
    }

    /// 네트워크가 바뀌었거나 재생이 실패했을 때: 주소를 새로 받아 보던 곳부터
    private func reconnect(play: Bool? = nil) async {
        guard !closed, !loading, !webMode, let id = videoID, Downloads.shared.localURL(id, .video) == nil else { return }
        let resume = play ?? (failed || av.timeControlStatus != .paused)
        let at = time
        guard let root = await InnerTube.player(videoID: id, needHLS: true), let u = InnerTube.videoURL(root) else { return }
        let item = await makeItem(u)
        guard !closed, videoID == id else { return }
        hls = u; failed = false
        av.replaceCurrentItem(with: item)
        await av.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        guard !closed, videoID == id, resume else { return }
        av.play()
        if speed != 1 { av.rate = speed }
    }

    func toggle() {
        if webMode { playing ? pause() : resume(); return }
        if av.currentItem?.status == .failed { Task { await reconnect(play: true) }; return }
        if av.timeControlStatus == .paused { av.play(); if speed != 1 { av.rate = speed } } else { av.pause(); saveResume() }
        playing = av.timeControlStatus != .paused
    }
    func seek(_ t: Double) { time = t; if webMode { web?.seek(t); return }; av.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600)) }
}

// MARK: 영상 플레이어 (유튜브처럼: 위로 밀면 전체화면, 아래로 밀면 원래대로/닫기)

struct YTPlayer: View {
    @Bindable var model: VideoModel
    @Binding var fullscreen: Bool
    let onClose: () -> Void
    @State private var controls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrub: Double?
    @State private var grab = false
    @State private var lastX: CGFloat = 0
    @State private var lastChapter = -1
    /// 손을 떼거나 시스템이 손짓을 가로채면(제어센터) 저절로 0 으로 돌아온다
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.3))) private var drag: CGFloat = 0
    @State private var skipFlash: (left: Bool, n: Int, id: UUID)?
    @State private var showSettings = false
    /// 길게 누르고 있는 동안 2배속 (손을 떼면 저절로 false)
    @GestureState private var holding = false

    var body: some View {
        if model.webMode, let web = model.web { webBody(web) } else { nativeBody }
    }

    /// 웹 플레이어로 틀 때: 조작은 유튜브 화면의 것을 쓰고, 내리기 버튼만 얹는다
    private func webBody(_ web: WebPlayer) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black
            WebVideoView(player: web, active: !WatchState.shared.minimized)
            if model.loading { ProgressView().tint(.white).controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity) }
            Button { fullscreen ? setFull(false) : onClose() } label: {
                Image(systemName: "chevron.down").font(.system(size: 17, weight: .semibold))
                    .frame(width: 34, height: 34).background(.black.opacity(0.55), in: Circle()).padding(6)
            }
            .buttonStyle(.plain).foregroundStyle(.white)
        }
    }

    private var nativeBody: some View {
        ZStack {
            Color.black
            VideoLayer(player: model.av, fill: false, autoPiP: !WatchState.shared.minimized)
            if model.loading { ProgressView().tint(.white).controlSize(.large) }
            if let n = model.skipNote {
                VStack {
                    HStack(spacing: 10) {
                        Text(L("\(n.seg.label) 구간을 건너뛰었어요", "Skipped a sponsor segment")).font(.system(size: 13, weight: .semibold))
                        Button(L("되돌리기", "Undo")) { model.undoSkip() }.font(.system(size: 13, weight: .bold)).foregroundStyle(.yellow)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.black.opacity(0.75), in: Capsule())
                    .padding(.top, 56)
                    Spacer()
                }
            }
            if model.failed { Text(L("이 영상은 재생할 수 없어요", "This video can't be played")).font(.footnote).foregroundStyle(.white) }

            GeometryReader { g in
                Color.clear.contentShape(Rectangle())
                    // 두 번 탭: 왼쪽 반은 5초 뒤로, 오른쪽 반은 5초 앞으로
                    .onTapGesture(count: 2, coordinateSpace: .local) { loc in
                        let left = loc.x < g.size.width / 2
                        model.seek(model.time + (left ? -5 : 5))
                        let n = (skipFlash?.left == left ? skipFlash!.n : 0) + 5
                        let id = UUID()
                        withAnimation(.easeOut(duration: 0.15)) { skipFlash = (left, n, id) }
                        Task {
                            try? await Task.sleep(for: .seconds(0.8))
                            if skipFlash?.id == id { withAnimation(.easeIn(duration: 0.3)) { skipFlash = nil } }
                        }
                    }
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { controls.toggle() }; scheduleHide() }
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.4).sequenced(before: DragGesture(minimumDistance: 0))
                            .updating($holding) { v, on, _ in if case .second = v { on = true } }
                    )
            }

            if holding {
                Label(L("2배속", "2x speed"), systemImage: "forward.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.6), in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 10)
                    .allowsHitTesting(false)
            }

            if let f = skipFlash {
                GeometryReader { g in
                    ZStack {
                        Ellipse().fill(.white.opacity(0.15))
                            .frame(width: g.size.width * 0.9, height: g.size.height * 1.6)
                            .offset(x: f.left ? -g.size.width * 0.55 : g.size.width * 0.55)
                        VStack(spacing: 4) {
                            Image(systemName: f.left ? "backward.fill" : "forward.fill").font(.system(size: 18))
                            Text(L("\(f.n)초", "\(f.n) sec")).font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .offset(x: f.left ? -g.size.width * 0.3 : g.size.width * 0.3)
                    }
                    .frame(width: g.size.width, height: g.size.height)
                    .clipped()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
            if controls { overlay.transition(.opacity) }
            else {
                // 컨트롤이 숨었을 때 아래 얇은 빨간 진행선
                GeometryReader { g in
                    Rectangle().fill(Color.ytRed).frame(width: g.size.width * progress, height: 2)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
            }
        }
        .offset(y: drag)
        .simultaneousGesture(
            DragGesture(minimumDistance: 20)
                .updating($drag) { v, drag, _ in
                    // 전체화면에서 맨 위에서 시작한 건 제어센터·알림을 여는 손짓
                    guard !(fullscreen && v.startLocation.y < 44),
                          abs(v.translation.height) > abs(v.translation.width) else { return }
                    drag = fullscreen ? max(0, v.translation.height) * 0.4 : (v.translation.height > 0 ? v.translation.height * 0.5 : 0)
                }
                .onEnded { v in
                    guard !(fullscreen && v.startLocation.y < 44),
                          abs(v.translation.height) > abs(v.translation.width) else { return }
                    if v.translation.height < -50, !fullscreen { setFull(true) }
                    else if v.translation.height > 60 { if fullscreen { setFull(false) } else { onClose() } }
                }
        )
        .onAppear { scheduleHide() }
        .onChange(of: holding) { _, on in
            guard model.av.timeControlStatus != .paused else { return }
            model.av.rate = on ? 2 : model.speed
            if on { withAnimation { controls = false } }
        }
        .sheet(isPresented: $showSettings, onDismiss: scheduleHide) { QualitySheet(model: model).presentationDetents([.medium, .large]) }
        .statusBarHidden(fullscreen)
        .persistentSystemOverlays(fullscreen ? .hidden : .automatic)
    }

    private var progress: Double { min(1, (scrub ?? model.time) / max(model.duration, 1)) }

    private var overlay: some View {
        ZStack {
            Color.black.opacity(0.4).allowsHitTesting(false)
            VStack {
                HStack {
                    Button { fullscreen ? setFull(false) : onClose() } label: {
                        Image(systemName: "chevron.down").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
                    }
                    Spacer()
                    Button { PiPHub.shared.start(model.av) } label: {
                        Image(systemName: "pip.enter").font(.system(size: 19, weight: .semibold)).frame(width: 44, height: 44)
                    }
                    Button { showSettings = true; hideTask?.cancel() } label: {
                        Image(systemName: "gearshape").font(.system(size: 19, weight: .semibold)).frame(width: 44, height: 44)
                    }
                }
                .padding(.horizontal, fullscreen ? 20 : 4)
                Spacer()
                HStack(alignment: .center, spacing: 8) {
                    Text("\(formatTime(scrub ?? model.time)) / \(formatTime(model.duration))")
                        .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    if let c = Chapters.current(model.chapters, at: scrub ?? model.time).map({ model.chapters[$0] }) {
                        Text("· \(c.title)").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    }
                    Spacer()
                    Button { setFull(!fullscreen) } label: {
                        Image(systemName: fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 17, weight: .semibold)).frame(width: 40, height: 36)
                    }
                }
                .padding(.horizontal, fullscreen ? 24 : 12)
                // 진행 바: 유튜브 앱처럼 아무 데나 눌러도 이동하고, 끌면서 위로 올리면 정밀 이동.
                GeometryReader { g in
                    let thumbX = g.size.width * progress
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.3)).frame(height: grab ? 5 : 3)
                        Capsule().fill(Color.ytRed).frame(width: thumbX, height: grab ? 5 : 3)
                        ForEach(model.chapters.dropFirst(), id: \.self) { c in
                            Rectangle().fill(.black.opacity(0.75)).frame(width: 2, height: grab ? 5 : 3)
                                .offset(x: g.size.width * CGFloat(c.start / max(model.duration, 1)) - 1)
                        }
                        Circle().fill(Color.ytRed).frame(width: grab ? 22 : 13, height: grab ? 22 : 13)
                            .offset(x: thumbX - (grab ? 11 : 6.5))
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .animation(.easeOut(duration: 0.12), value: grab)
                    // 유튜브 앱처럼: 바 아무 데나 눌러도 그 위치로 가고, 끌면 따라간다.
                    // 끌면서 손가락을 위로 올릴수록 천천히(정밀하게) 움직인다.
                    .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                        let w = max(g.size.width, 1)
                        if !grab {
                            grab = true
                            lastX = v.startLocation.x
                            scrub = min(model.duration, max(0, Double(v.startLocation.x / w) * model.duration))
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                        hideTask?.cancel()
                        let up = max(0, -v.translation.height)
                        let slow: Double = up < 50 ? 1 : up < 120 ? 0.5 : up < 200 ? 0.25 : 0.1
                        let dx = v.location.x - lastX
                        lastX = v.location.x
                        if slow == 1, up < 50, let s0 = scrub, abs(v.location.x / w * CGFloat(model.duration) - CGFloat(s0)) > 0 {
                            // 평소엔 손가락 위치 그대로
                            scrub = min(model.duration, max(0, Double(v.location.x / w) * model.duration))
                        } else if let s0 = scrub {
                            scrub = min(model.duration, max(0, s0 + Double(dx / w) * model.duration * slow))
                        }
                        // 챕터 경계를 지날 때 가볍게 톡
                        if let t = scrub, let c = Chapters.current(model.chapters, at: t), c != lastChapter {
                            if lastChapter >= 0 { UISelectionFeedbackGenerator().selectionChanged() }
                            lastChapter = c
                        }
                    }.onEnded { _ in
                        if grab, let s = scrub { model.seek(s) }
                        grab = false; scrub = nil; lastChapter = -1; scheduleHide()
                    })
                }
                .frame(height: 52)
                .padding(.horizontal, fullscreen ? 36 : 16)
                .padding(.bottom, fullscreen ? 34 : 14)
            }
            if grab, let t = scrub {
                VStack(spacing: 6) {
                    Text(formatTime(t)).font(.system(size: 34, weight: .semibold)).monospacedDigit()
                    if let c = Chapters.current(model.chapters, at: t).map({ model.chapters[$0] }) {
                        Text(c.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    }
                    Text(L("위로 올리면 더 정밀하게", "Slide up for finer control")).font(.system(size: 11)).opacity(0.7)
                }
                .shadow(radius: 6)
                .allowsHitTesting(false)
            }
            HStack(spacing: 56) {
                Button { model.seek(model.time - 5); scheduleHide() } label: { Image(systemName: "gobackward.5").font(.system(size: 26)) }
                Button { model.toggle(); scheduleHide() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 40))
                        .frame(width: 64, height: 64).contentTransition(.symbolEffect(.replace))
                }
                Button { model.seek(model.time + 5); scheduleHide() } label: { Image(systemName: "goforward.5").font(.system(size: 26)) }
            }
            .opacity(grab ? 0 : 1)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private func setFull(_ on: Bool) {
        withAnimation(.easeInOut(duration: 0.25)) { fullscreen = on }
        Orientation.set(landscape: on)
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, model.playing, scrub == nil { withAnimation(.easeInOut(duration: 0.3)) { controls = false } }
        }
    }
}

// MARK: 영상 시청 화면

/// 유튜브처럼: 영상을 아래로 내리면 작은 창으로 계속 재생하면서 앱을 둘러볼 수 있다
@MainActor @Observable
final class WatchState {
    static let shared = WatchState()
    var item: WatchItem?
    var minimized = false
    var model = VideoModel()
    var title = ""
    var channel = ""
    func open(_ w: WatchItem) {
        // 재생목록에서 보던 영상이면 그 재생목록을 이어서 (시청 기록 등에서 눌렀을 때)
        if !w.series, let lid = VideoPlaylists.listID(for: w.track.id) {
            Task {
                let l = await ChannelAPI.playlist(lid)
                if l.contains(where: { $0.id == w.track.id }) { open(WatchItem(track: w.track, list: l, series: true)) }
                else { open(WatchItem(track: w.track, list: w.list, series: true)) }
            }
            return
        }
        if item != nil { model.saveResume() }
        model.shutDown()
        model = VideoModel()
        persist(w)
        title = w.track.title; channel = w.track.channel ?? w.track.artist
        withAnimation(.spring(duration: 0.35)) { item = w; minimized = false }
        VideoRemote.sync()
    }
    func minimize() { withAnimation(.spring(duration: 0.35)) { minimized = true } }
    func expand() { withAnimation(.spring(duration: 0.35)) { minimized = false } }
    // MARK: 앱을 껐다 켜도 보던 영상 화면으로 돌아오기
    private struct Saved: Codable { var track: Track; var list: [Track]; var series: Bool }
    private static let savedKey = "lastWatchItem"
    @ObservationIgnored private var restored = false
    private func persist(_ w: WatchItem) {
        let s = Saved(track: w.track, list: Array(w.list.prefix(30)), series: w.series)
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: Self.savedKey) }
    }
    /// 마지막으로 보던 영상을 작은 창으로 다시 띄운다 (소리는 멈춘 채로, 위치는 이어 보기 기록에서)
    func restoreLast() {
        guard !restored, item == nil, let d = UserDefaults.standard.data(forKey: Self.savedKey),
              let s = try? JSONDecoder().decode(Saved.self, from: d) else { return }
        restored = true
        open(WatchItem(track: s.track, list: s.list, series: s.series))
        minimized = true
        Task { @MainActor in
            // 영상이 열려서 재생이 시작되면 바로 멈춘다 (켜자마자 소리가 나지 않게)
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(250))
                if model.playing { model.pause(); break }
            }
        }
    }
    func close() { UserDefaults.standard.removeObject(forKey: Self.savedKey); model.saveResume(); model.shutDown(); withAnimation(.spring(duration: 0.3)) { item = nil; minimized = false }; VideoRemote.sync() }
}

extension View {
    /// 예전 fullScreenCover 자리: 영상 열기를 앱 전체 시청 화면에 넘긴다
    func watchOverlay(_ w: Binding<WatchItem?>) -> some View {
        onChange(of: w.wrappedValue?.id) { _, new in
            if new != nil, let item = w.wrappedValue { WatchState.shared.open(item); w.wrappedValue = nil }
        }
    }
}

/// 앱 맨 위에 얹는 시청 화면 (전체 · 작은 창)
struct WatchHost: View {
    @Environment(\.horizontalSizeClass) private var width
    /// 작은 창 아래 여백. 아이패드는 탭이 위에 있고, 노래 바는 곡이 있을 때만 있다
    private var miniBottom: CGFloat {
        let music = Player.shared.current != nil
        if UIDevice.current.userInterfaceIdiom == .pad, width == .regular { return music ? 56 : 8 }
        return music ? 128 : 66
    }
    var body: some View {
        let s = WatchState.shared
        if let item = s.item {
            ZStack(alignment: .bottom) {
                WatchContainer(start: item.track, list: item.list)
                    .id(item.id)
                    .opacity(s.minimized ? 0 : 1)
                    .offset(y: s.minimized ? 900 : 0)
                    .allowsHitTesting(!s.minimized)
                if s.minimized { MiniVideo(bottom: miniBottom).transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity)) }
            }
        }
    }
}

/// 작은 창: 유튜브 앱처럼 화면 위에 떠 있는 영상. 끌어서 모서리로 옮기고, 누르면 다시 크게, 바깥으로 밀면 닫기
struct MiniVideo: View {
    /// 아래 모서리에 있을 때 탭 바·노래 바를 피하는 여백
    let bottom: CGFloat
    @State private var drag: CGSize = .zero
    @AppStorage("miniLeft") private var left = false
    @AppStorage("miniTop") private var top = false

    private var corner: Alignment { top ? (left ? .topLeading : .topTrailing) : (left ? .bottomLeading : .bottomTrailing) }

    var body: some View {
        let s = WatchState.shared
        let w: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 380 : 220
        Group {
            if s.model.webMode, let web = s.model.web { WebVideoView(player: web).allowsHitTesting(false) }
            else { VideoLayer(player: s.model.av, fill: false) }
        }
            .frame(width: w, height: w * 9 / 16)
            .background(Color.black)
            .overlay {
                Button { s.model.playing ? s.model.pause() : s.model.resume() } label: {
                    Image(systemName: s.model.playing ? "pause.fill" : "play.fill").font(.system(size: 22))
                        .frame(width: 48, height: 48).background(.black.opacity(0.45), in: Circle())
                }
            }
            .overlay(alignment: .topTrailing) {
                Button { s.close() } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .bold))
                        .frame(width: 30, height: 30).background(.black.opacity(0.55), in: Circle()).padding(4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Rectangle().fill(Color.ytRed).frame(width: w * (s.model.duration > 0 ? min(1, s.model.time / s.model.duration) : 0), height: 3)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.55), radius: 14, y: 6)
            .contentShape(Rectangle())
            .onTapGesture { s.expand() }
            // 창이 손가락을 따라 움직이므로 화면 기준 좌표로 잰다
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { v in drag = v.translation }
                .onEnded { v in
                    let dx = v.translation.width, dy = v.translation.height
                    let out = (left ? -dx : dx) > 90 || (!top && dy > 70)
                    withAnimation(.spring(duration: 0.3)) {
                        drag = .zero
                        if out { return }
                        if abs(dx) > 70 { left = dx < 0 }
                        if abs(dy) > 120 { top = dy < 0 }
                    }
                    if out { s.close() }
                })
            .offset(drag)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner)
    }
}

/// 채널로 들어갈 수 있게 시청 화면을 내비게이션으로 감싼다
struct WatchContainer: View {
    let start: Track
    let list: [Track]
    var body: some View {
        NavigationStack { VideoWatchView(start: start, list: list).toolbar(.hidden, for: .navigationBar) }
    }
}

struct VideoWatchView: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let start: Track
    @State var list: [Track]
    @State private var current: Track?
    @State private var related: [Track] = []
    @State private var relatedNext: String?
    private let model: VideoModel
    @State private var showDesc = false
    @State private var showChapters = false
    @State private var info = YTWatchInfo()
    @State private var firstComment: YTComment?
    @State private var showComments = false
    @State private var origTitle: [String: String] = [:]
    @State private var fullscreen = false
    @State private var channel: String?
    /// 처음 영상을 이미 불렀는지. 채널 화면에서 돌아올 때도 onAppear 가 다시 온다
    @State private var started = false
    @State private var wasPlaying = false

    init(start: Track, list: [Track]) {
        self.start = start
        self.model = WatchState.shared.model
        _list = State(initialValue: list)
    }

    var body: some View {
        let t = current ?? start
        Group {
            if fullscreen {
                GeometryReader { g in
                    YTPlayer(model: model, fullscreen: $fullscreen, onClose: close)
                        .frame(width: g.size.width, height: g.size.height)
                }
                .ignoresSafeArea(.all)
                .background(Color.black.ignoresSafeArea())
            } else {
                GeometryReader { g in
                    if UIDevice.current.userInterfaceIdiom == .pad, g.size.width > g.size.height {
                        // 아이패드 가로: 왼쪽에 영상+정보, 오른쪽에 관련 영상(댓글을 열면 그 자리에 댓글)
                        HStack(spacing: 0) {
                            VStack(spacing: 0) {
                                YTPlayer(model: model, fullscreen: $fullscreen, onClose: close)
                                    .aspectRatio(16 / 9, contentMode: .fit)
                                details(t, showRelated: false)
                            }
                            .frame(width: g.size.width * 0.68)
                            Group {
                                if showComments {
                                    CommentsPanel(videoID: t.id, countText: info.commentCount, onClose: { withAnimation(.snappy) { showComments = false } })
                                } else { relatedColumn(t) }
                            }
                            .frame(maxWidth: .infinity)
                        }
                    } else {
                        VStack(spacing: 0) {
                            YTPlayer(model: model, fullscreen: $fullscreen, onClose: close)
                                .aspectRatio(16 / 9, contentMode: .fit)
                            if showComments {
                                // 시트로 덮지 않고 영상 아래 칸에서만 열어서 영상이 계속 보인다
                                CommentsPanel(videoID: t.id, countText: info.commentCount, onClose: { withAnimation(.snappy) { showComments = false } })
                            } else { details(t) }
                        }
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .background((fullscreen ? Color.black : Color.ytBG).ignoresSafeArea())
        .statusBarHidden(fullscreen)
        .persistentSystemOverlays(fullscreen ? .hidden : .automatic)
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $channel) { id in
            ChannelView(channelID: id, onPlay: { n, l in channel = nil; list = l; switchTo(n) })
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { note in
            guard WatchState.shared.item?.series == true, (note.object as? AVPlayerItem) === model.av.currentItem,
                  let i = list.firstIndex(where: { $0.id == (current ?? start).id }), i + 1 < list.count else { return }
            // 정말 끝까지 봤을 때만 (불러오다 끝났다고 알리는 경우엔 건너뛰지 않는다)
            let at = model.av.currentTime().seconds, total = model.av.currentItem?.duration.seconds ?? 0
            guard at > 5, !total.isFinite || at >= total - 5 else { return }
            switchTo(list[i + 1])
        }
        .environment(\.openURL, OpenURLAction { url in
            if let s = Timestamps.seconds(from: url) { model.seek(s); return .handled }
            return .systemAction
        })
        .task(id: t.id) {
            related = []; relatedNext = nil
            let r = await YTAPI.related(t.id)
            guard !Task.isCancelled else { return }
            related = r.videos; relatedNext = r.next
        }
        .task(id: t.id) {
            info = YTWatchInfo(); firstComment = nil
            let i = await YTAPI.watchInfo(t.id)
            info = i
            if let tok = i.commentsToken { firstComment = await YTAPI.comments(token: tok).0.first }
        }
        .onAppear {
            if player.isPlaying { player.togglePlay() }
            if !started {
                started = true
                model.load(start)
                store.recordVideo(start)
            } else if wasPlaying {
                model.resume()
            }
        }
        .onDisappear {
            wasPlaying = model.isActive
            model.saveResume()
            model.pause()
            Orientation.set(landscape: false)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        }
    }

    private func close() {
        if fullscreen { fullscreen = false; Orientation.set(landscape: false) }
        WatchState.shared.minimize()
    }

    private func details(_ t: Track, showRelated: Bool = true) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.betterTitle ?? origTitle[t.id] ?? t.title).font(.system(size: 18, weight: .bold)).lineLimit(showDesc ? nil : 2)
                    HStack(spacing: 4) {
                        if let v = model.views { Text(L("조회수 \(koreanCount(v))회", "\(koreanCount(v)) views")) }
                        if let d = model.dislikes { Text("· 👎 \(YTExtras.compact(d))") }
                        if let u = model.uploaded { Text(u.components(separatedBy: " · ").first ?? u) } else if let m = YTMeta.line[t.id], let time = m.components(separatedBy: " · ").last, !time.contains("조회수"), !time.contains("views") { Text(time) }
                        Text(L("...더보기", "...more")).fontWeight(.semibold).foregroundStyle(.white)
                    }
                    .font(.system(size: 12)).foregroundStyle(Color.ytGray)
                }
                .padding(12)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { showDesc.toggle() } }

                HStack(spacing: 10) {
                Button { openChannel(t) } label: {
                    HStack(spacing: 10) {
                        ChannelAvatar(name: t.channel ?? t.artist, url: info.ownerAvatar ?? YTMeta.avatar[t.id], size: 36)
                        Text(t.channel ?? t.artist).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                        if let s = info.subscribers { Text(s).font(.system(size: 12)).foregroundStyle(Color.ytGray).lineLimit(1) }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                SubscribeButton(videoID: t.id)
                }
                .padding(.horizontal, 12)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        pill(store.isFavorite(t) ? "hand.thumbsup.fill" : "hand.thumbsup", L("좋아요", "Like")) { store.toggleFavorite(t) }
                        pill("music.note", L("음악으로 듣기", "Listen as Music")) {
                            model.pause()
                            player.play([t], at: 0, context: "YouTube")
                            WatchState.shared.close()
                        }
                        pill("text.badge.plus", L("대기열에 추가", "Add to Queue")) { player.addToQueue(t) }
                        DownloadPill(track: t, kind: .video)
                        DownloadPill(track: t, kind: .audio)
                        ShareLink(item: URL(string: t.watchURL)!) {
                            Label(L("공유", "Share"), systemImage: "arrowshape.turn.up.right").font(.system(size: 14, weight: .medium))
                                .padding(.horizontal, 12).padding(.vertical, 8).background(Color.ytChip, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .padding(.vertical, 12)

                Button { showComments = true } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text(L("댓글", "Comments")).font(.system(size: 14, weight: .semibold))
                            if let c = info.commentCount { Text(c).font(.system(size: 13)).foregroundStyle(Color.ytGray) }
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 12)).foregroundStyle(Color.ytGray)
                        }
                        if let c = firstComment {
                            HStack(spacing: 8) {
                                AsyncImage(url: c.avatar) { i in i.resizable().scaledToFill() } placeholder: { Color.ytChip }
                                    .frame(width: 24, height: 24).clipShape(Circle())
                                Text(c.text).font(.system(size: 13)).lineLimit(2).multilineTextAlignment(.leading)
                            }
                        }
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.ytChip, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12).padding(.bottom, 12)

                if !model.chapters.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Button { withAnimation(.snappy) { showChapters.toggle() } } label: {
                            HStack {
                                Image(systemName: "list.bullet.indent")
                                Text(L("챕터", "Chapters")).font(.system(size: 14, weight: .semibold))
                                Text(model.currentChapter?.title ?? "").font(.system(size: 13)).foregroundStyle(Color.ytGray).lineLimit(1)
                                Spacer()
                                Image(systemName: showChapters ? "chevron.up" : "chevron.down").font(.system(size: 12)).foregroundStyle(Color.ytGray)
                            }
                            .padding(12).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if showChapters {
                            ForEach(Array(model.chapters.enumerated()), id: \.offset) { i, c in
                                Button { model.seek(c.start) } label: {
                                    HStack(spacing: 10) {
                                        Text(formatTime(c.start)).font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(Color.ytRed).frame(width: 52, alignment: .leading)
                                        Text(c.title).font(.system(size: 14, weight: Chapters.current(model.chapters, at: model.time) == i ? .bold : .regular)).lineLimit(2).multilineTextAlignment(.leading)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .background(Color.ytChip, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 12).padding(.bottom, 12)
                }

                if showDesc, !model.description.isEmpty {
                    Text(Timestamps.link(model.description)).font(.system(size: 13)).foregroundStyle(.white.opacity(0.9))
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.ytChip, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 12).padding(.bottom, 12)
                }

                if showRelated {
                    VideoGrid {
                        // 관련 영상을 못 받으면 들어온 목록이라도 보여 준다
                        ForEach(related.isEmpty ? list.filter { $0.id != t.id } : related) { n in
                            VideoCard(track: n, onTap: { switchTo(n) }, onChannel: { openChannel(n) })
                        }
                    }
                    if relatedNext != nil, !related.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding().id(related.count).task { await moreRelated(t.id) }
                    }
                }
            }
        }
        .task(id: t.id) {
            if origTitle[t.id] == nil, let o = await InnerTube.originalTitle(videoID: t.id) { origTitle[t.id] = o }
        }
    }

    /// 아이패드 가로 오른쪽 칸: 유튜브 앱처럼 작은 썸네일 + 제목 목록
    private func relatedColumn(_ t: Track) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(related.isEmpty ? list.filter { $0.id != t.id } : related) { n in
                    HStack(alignment: .top, spacing: 10) {
                        AsyncImage(url: n.fallbackThumbnailURL) { i in i.resizable().scaledToFill() } placeholder: { Color.ytChip }
                            .frame(width: 168, height: 94).clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(alignment: .bottomTrailing) {
                                if let d = n.duration, d > 0 {
                                    Text(formatTime(d)).font(.system(size: 11, weight: .semibold)).padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4)).padding(4)
                                }
                            }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(n.title).font(.system(size: 14, weight: .medium)).lineLimit(3).multilineTextAlignment(.leading)
                            Text([n.channel ?? n.artist, YTMeta.line[n.id]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 12)).foregroundStyle(Color.ytGray).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { switchTo(n) }
                }
                if relatedNext != nil, !related.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding().id(related.count).task { await moreRelated(t.id) }
                }
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 80)
        }
    }

    private func moreRelated(_ id: String) async {
        guard let token = relatedNext else { return }
        let r = await YTAPI.related(id, token: token)
        guard (current ?? start).id == id, !Task.isCancelled else { return }
        let have = Set(related.map(\.id))
        let new = r.videos.filter { !have.contains($0.id) }
        related += new
        relatedNext = new.isEmpty ? nil : r.next
    }

    private func openChannel(_ t: Track) {
        Task { if let c = await YTAPI.channelID(forVideo: t.id) { channel = c } }
    }

    private func switchTo(_ n: Track) {
        current = n; showDesc = false
        model.load(n)
        store.recordVideo(n)
    }

    private func pill(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 14, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 8).background(Color.ytChip, in: Capsule())
        }.buttonStyle(.plain)
    }
}

/// 화질 · 재생 속도 (유튜브 설정 시트처럼)
struct QualitySheet: View {
    @Bindable var model: VideoModel
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0   // 0 메인 · 1 화질 · 2 속도 · 3 음성 · 4 자막

    var body: some View {
        NavigationStack {
            List {
                switch page {
                case 1:
                    row(L("자동", "Auto") + (model.currentHeight.map { " (\($0)p)" } ?? ""), selected: model.maxHeight == nil) { model.maxHeight = nil; dismiss() }
                    ForEach(model.qualities, id: \.self) { h in
                        row(label(h), selected: model.maxHeight == h) { model.maxHeight = h; dismiss() }
                    }
                    if model.qualities.isEmpty { Text(L("화질 정보를 불러오는 중…", "Loading quality options…")).foregroundStyle(Color.ytGray) }
                case 2:
                    ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2] as [Float], id: \.self) { r in
                        row(r == 1 ? L("보통", "Normal") : String(format: "%gx", r), selected: model.speed == r) { model.speed = r; dismiss() }
                    }
                case 3:
                    ForEach(model.audioTracks) { t in
                        row(audioName(t), selected: model.audioLang.map { $0 == t.id } ?? t.original) { model.audioLang = t.original ? nil : t.id; dismiss() }
                    }
                case 4:
                    row(L("끄기", "Off"), selected: model.subLang == nil) { model.subLang = nil; dismiss() }
                    ForEach(model.subtitles) { t in
                        row(t.name, selected: model.subLang == t.id) { model.subLang = t.id; dismiss() }
                    }
                default:
                    Button { page = 1 } label: {
                        HStack {
                            Label(L("화질", "Quality"), systemImage: "slider.horizontal.3")
                            Spacer()
                            Text(model.maxHeight.map(label) ?? (L("자동", "Auto") + (model.currentHeight.map { " (\($0)p)" } ?? "")))
                                .foregroundStyle(Color.ytGray)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.ytGray)
                        }
                    }
                    Button { page = 2 } label: {
                        HStack {
                            Label(L("재생 속도", "Playback Speed"), systemImage: "gauge.with.dots.needle.33percent")
                            Spacer()
                            Text(model.speed == 1 ? L("보통", "Normal") : String(format: "%gx", model.speed)).foregroundStyle(Color.ytGray)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.ytGray)
                        }
                    }
                    menu(3, L("음성 (번역)", "Audio Track"), "waveform",
                         model.audioTracks.count < 2 ? L("원본", "Original") : (model.audioTracks.first { $0.id == model.audioLang }.map(audioName) ?? L("원본", "Original")),
                         enabled: model.audioTracks.count > 1)
                    menu(4, L("자막", "Captions"), "captions.bubble",
                         model.subtitles.isEmpty ? L("없음", "None") : (model.subtitles.first { $0.id == model.subLang }?.name ?? L("끄기", "Off")),
                         enabled: !model.subtitles.isEmpty)
                }
            }
            .foregroundStyle(.white)
            .navigationTitle([L("설정", "Settings"), L("동영상 화질", "Video Quality"), L("재생 속도", "Playback Speed"), L("음성 (번역)", "Audio Track"), L("자막", "Captions")][page])
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if page != 0 {
                    ToolbarItem(placement: .topBarLeading) { Button { page = 0 } label: { Image(systemName: "chevron.left") } }
                }
            }
        }
    }

    private func audioName(_ t: MediaTrack) -> String {
        t.name + (t.original ? L(" (원본)", " (original)") : L(" (AI 더빙)", " (dubbed)"))
    }

    private func menu(_ to: Int, _ title: String, _ icon: String, _ value: String, enabled: Bool) -> some View {
        Button { page = to } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                Text(value).foregroundStyle(Color.ytGray).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.ytGray)
            }
        }
        .disabled(!enabled)
    }

    private func label(_ h: Int) -> String {
        h >= 2160 ? "\(h)p 4K" : h >= 1440 ? "\(h)p HD" : h >= 720 ? "\(h)p HD" : "\(h)p"
    }

    private func row(_ title: String, selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: "checkmark").opacity(selected ? 1 : 0).frame(width: 24)
                Text(title)
                Spacer()
            }
        }
    }
}


/// 유튜브 영상을 볼 때 잠금 화면·제어 센터가 음악이 아니라 그 영상(썸네일·제목·채널·타임라인·10초 이동)을 보여 주게 한다
@MainActor enum VideoRemote {
    /// 영상이 열려 있고, 음악이 따로 재생 중이 아닐 때만 영상이 잠금 화면을 차지한다
    static var active: Bool { WatchState.shared.item != nil && (WatchState.shared.model.playing || !Player.shared.isPlaying) }
    private static var model: VideoModel { WatchState.shared.model }
    private static var artID: String?
    private static var artwork: MPMediaItemArtwork?
    private static var lastUpdate = Date.distantPast
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        let c = MPRemoteCommandCenter.shared()
        c.skipForwardCommand.preferredIntervals = [10]
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.addTarget { _ in MainActor.assumeIsolated { handle(.skip(10)) ? .success : .commandFailed } }
        c.skipBackwardCommand.addTarget { _ in MainActor.assumeIsolated { handle(.skip(-10)) ? .success : .commandFailed } }
        // 여기서 sync() 를 부르면 아직 만들어지는 중인 Player.shared 를 다시 읽어 앱이 멈춘다
        c.skipForwardCommand.isEnabled = false
        c.skipBackwardCommand.isEnabled = false
    }

    enum Cmd { case play, pause, toggle, skip(Double), seek(Double) }

    /// 영상이 열려 있으면 영상을 조작하고 true (음악 쪽은 건드리지 않는다)
    @discardableResult
    static func handle(_ cmd: Cmd) -> Bool {
        guard active else { return false }
        if model.webMode {
            switch cmd {
            case .play: model.resume()
            case .pause: model.pause()
            case .toggle: model.playing ? model.pause() : model.resume()
            case .skip(let d): model.seek(max(0, model.time + d))
            case .seek(let t): model.seek(t)
            }
            lastUpdate = .distantPast
            return true
        }
        let av = model.av
        switch cmd {
        case .play: av.play(); if model.speed != 1 { av.rate = model.speed }
        case .pause: av.pause()
        case .toggle: if av.timeControlStatus == .paused { av.play(); if model.speed != 1 { av.rate = model.speed } } else { av.pause() }
        case .skip(let d):
            let t = max(0, min(max(model.duration - 0.5, 0), av.currentTime().seconds + d))
            av.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        case .seek(let t): av.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        lastUpdate = .distantPast
        return true
    }

    /// 영상이 열리고 닫힐 때 버튼 구성을 바꾸고, 닫히면 음악 정보로 되돌린다
    static func sync() {
        let c = MPRemoteCommandCenter.shared()
        c.skipForwardCommand.isEnabled = active
        c.skipBackwardCommand.isEnabled = active
        c.nextTrackCommand.isEnabled = !active
        c.previousTrackCommand.isEnabled = !active
        if active { artID = nil; artwork = nil; lastUpdate = .distantPast } else { Player.shared.refreshNowPlaying() }
    }

    static func update(_ m: VideoModel) {
        guard active, m === model, Date().timeIntervalSince(lastUpdate) > 1 else { return }
        lastUpdate = Date()
        let ws = WatchState.shared
        guard let id = ws.item?.track.id else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: ws.title,
            MPMediaItemPropertyArtist: ws.channel,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: m.time,
            MPNowPlayingInfoPropertyPlaybackRate: m.playing ? Double(m.speed) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(m.speed),
        ]
        if m.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = m.duration }
        if artID == id, let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        guard artID != id else { return }
        artID = id; artwork = nil
        Task.detached {
            // 유튜브 앱처럼 영상 썸네일 (큰 것부터)
            for name in ["maxresdefault", "hqdefault"] {
                guard let u = URL(string: "https://i.ytimg.com/vi/\(id)/\(name).jpg"),
                      let (d, r) = try? await URLSession.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200,
                      let img = UIImage(data: d) else { continue }
                let aw = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                await MainActor.run {
                    guard artID == id else { return }
                    artwork = aw
                    var i = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                    i[MPMediaItemPropertyArtwork] = aw
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = i
                }
                return
            }
        }
    }
}
