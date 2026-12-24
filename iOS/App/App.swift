import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import MediaPlayer
import AVKit

@main
struct MusicGlassApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    init() {
        URLCache.shared = URLCache(memoryCapacity: 80 << 20, diskCapacity: 400 << 20)
        DispatchQueue.main.async { WatchBridge.shared.start() }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await Store.shared.refreshHistory(minGap: 60) }
        }
    }
    var body: some Scene {
        WindowGroup {
            RootView().preferredColorScheme(.dark)
        }
    }
}

extension Color {
    /// 애플뮤직 분홍
    static let am = Color(red: 0.98, green: 0.18, blue: 0.33)
    static let amCard = Color(white: 0.11)
    static let amSecondary = Color.white.opacity(0.6)
    // 예전 이름 (다른 파일에서 씀)
    static let spGreen = am
    static let spBG = Color.black
    static let spCard = Color(white: 0.13)
    static let spGray = Color.white.opacity(0.6)
}

struct RootView: View {
    @State private var player = Player.shared
    @State private var store = Store.shared
    @State private var showNowPlaying = false
    @State private var tab = 0
    @Namespace private var ns

    var body: some View {
        TabView(selection: $tab) {
            Tab(L("홈", "Home"), systemImage: "house.fill", value: 0) { NavigationStack { HomeView() } }
            Tab("YouTube", systemImage: "play.rectangle.fill", value: 1) { NavigationStack { YouTubeHome() } }
            Tab("Shorts", systemImage: "play.square.stack.fill", value: 2) { ShortsView(embedded: true) }
            Tab(L("보관함", "Library"), systemImage: "square.stack.fill", value: 3) { NavigationStack { LibraryView() } }
            Tab(value: 4, role: .search) { NavigationStack { SearchView() } }
        }
        .tint(.am)
        .modifier(MiniAccessory(show: tab != 2 && player.current != nil, open: { showNowPlaying = true }, ns: ns))
        .tabBarMinimizeBehavior(.onScrollDown)
        .fullScreenCover(isPresented: $showNowPlaying) {
            NavigationStack { NowPlayingView().toolbar(.hidden, for: .navigationBar) }
                .navigationTransition(.zoom(sourceID: "np", in: ns))
        }
        .overlay { WatchHost() }
        .onAppear { WatchState.shared.restoreLast() }
        .background { TranslationHost() }
        .alert(Downloads.shared.lastError ?? "", isPresented: Binding(get: { Downloads.shared.lastError != nil }, set: { if !$0 { Downloads.shared.lastError = nil } })) { Button("OK") {} }
        .environment(player)
        .environment(store)
    }
}

// MARK: 공통 부품

/// 정해 준 칸 안에서만 그린다 (이미지 원래 크기로 넘치지 않게)
struct Artwork: View {
    let url: URL?
    var radius: CGFloat = 6
    var circle = false
    var body: some View {
        Color.amCard
            .overlay {
                AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.2))) { ph in
                    // 유튜브 hqdefault 는 위아래 검은 띠(4:3)와 좌우 여백이 있다 → 가운데 정사각형(앨범아트)만 보이게 키운다
                    if let img = ph.image { img.resizable().scaledToFill().scaleEffect(url?.lastPathComponent == "hqdefault.jpg" ? 4.0 / 3 : 1) }
                    else { Image(systemName: "music.note").font(.title2).foregroundStyle(.white.opacity(0.25)) }
                }
            }
            .clipShape(circle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous)))
            .overlay {
                (circle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous)))
                    .stroke(.white.opacity(0.08), lineWidth: 0.5)
            }
    }
}

/// "좋아요 표시한 곡" 타일
struct LikedCover: View {
    var radius: CGFloat = 6
    var body: some View {
        LinearGradient(colors: [Color(red: 1, green: 0.35, blue: 0.45), Color(red: 0.85, green: 0.1, blue: 0.3)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay { GeometryReader { g in Image(systemName: "star.fill").font(.system(size: g.size.width * 0.36)).foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity) } }
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

enum Cover: Hashable {
    case url(URL?)
    case liked
    case track(Track)
    @MainActor @ViewBuilder func view(radius: CGFloat = 6) -> some View {
        switch self {
        case .url(let u): Artwork(url: u, radius: radius)
        case .liked: LikedCover(radius: radius)
        case .track(let t): Artwork(url: Store.shared.artURL(t, large: true), radius: radius)
        }
    }
    @MainActor var url: URL? {
        switch self {
        case .url(let u): u
        case .liked: nil
        case .track(let t): Store.shared.artURL(t, large: true)
        }
    }
}

/// 앨범아트 평균 색 (배경 색칠용)
@MainActor @Observable
final class ArtColors {
    static let shared = ArtColors()
    private(set) var colors: [URL: Color] = [:]
    @ObservationIgnored private var pending = Set<URL>()
    static let fallback = Color(white: 0.22)

    func color(_ url: URL?) -> Color {
        guard let url else { return Color(red: 0.6, green: 0.12, blue: 0.22) }
        if let c = colors[url] { return c }
        if pending.insert(url).inserted {
            Task.detached {
                let c = await Self.compute(url)
                await MainActor.run { ArtColors.shared.colors[url] = c ?? Self.fallback }
            }
        }
        return Self.fallback
    }

    nonisolated private static func compute(_ url: URL) async -> Color? {
        guard let (d, _) = try? await URLSession.shared.data(from: url), let ui = UIImage(data: d), let ci = CIImage(image: ui) else { return nil }
        let f = CIFilter.areaAverage()
        f.inputImage = ci
        f.extent = ci.extent
        guard let out = f.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        CIContext().render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let u = UIColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        u.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(hue: Double(h), saturation: Double(min(1, s * 1.3)), brightness: Double(min(max(b, 0.28), 0.5)))
    }
}

func isSame(_ a: Track?, _ b: Track) -> Bool {
    guard let a else { return false }
    return a.id == b.id || (a.title == b.title && a.artist == b.artist)
}

/// 섹션 제목 (애플뮤직처럼 굵게 + ›)
struct SectionTitle<Dest: View>: View {
    let title: String
    @ViewBuilder var destination: () -> Dest
    var body: some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 22, weight: .bold))
                Image(systemName: "chevron.right").font(.system(size: 16, weight: .bold)).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
    }
}

/// 곡 한 줄 (애플뮤직 목록처럼)
struct TrackRow: View {
    @Environment(Store.self) private var store
    @Environment(Player.self) private var player
    let track: Track
    var index: Int? = nil
    var showArt = true
    var body: some View {
        let playing = isSame(player.current, track)
        HStack(spacing: 12) {
            if let index { Text("\(index)").font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 22) }
            if showArt {
                Artwork(url: store.artURL(track), radius: 5).frame(width: 48, height: 48)
                    .overlay {
                        if playing {
                            RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.45))
                            Image(systemName: "waveform").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                                .symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                        }
                    }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(track.title).font(.system(size: 16)).lineLimit(1).foregroundStyle(playing && !showArt ? Color.am : .white)
                    if store.isFavorite(track) { Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(Color.am) }
                }
                Text(track.artist).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            TrackMenu(track: track) {
                Image(systemName: "ellipsis").foregroundStyle(.white).frame(width: 32, height: 40).contentShape(Rectangle())
            }
        }
        .contentShape(Rectangle())
    }
}

struct TrackMenu<Label: View>: View {
    @Environment(Store.self) private var store
    @Environment(Player.self) private var player
    let track: Track
    @ViewBuilder let label: () -> Label
    var body: some View {
        Menu {
            if !track.id.hasPrefix("sp:") {
                Button { store.toggleFavorite(track) } label: {
                    store.isFavorite(track) ? SwiftUI.Label(L("즐겨찾기 해제", "Remove from Favorites"), systemImage: "star.slash") : SwiftUI.Label(L("즐겨찾기", "Add to Favorites"), systemImage: "star")
                }
            }
            Button { player.playNext(track) } label: { SwiftUI.Label(L("다음에 재생", "Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button { player.addToQueue(track) } label: { SwiftUI.Label(L("마지막에 재생", "Play Last"), systemImage: "text.line.last.and.arrowtriangle.forward") }
            DownloadMenuItems(track: track)
            NavigationLink { ArtistView(name: primaryArtist(track.artist)) } label: { SwiftUI.Label(L("아티스트로 이동", "Go to Artist"), systemImage: "music.mic") }
            if !track.id.hasPrefix("sp:") {
                ShareLink(item: URL(string: track.watchURL)!) { SwiftUI.Label(L("공유하기", "Share"), systemImage: "square.and.arrow.up") }
            }
        } label: { label() }
    }
}

/// 재생 · 임의 재생 버튼 한 쌍 (리퀴드 글라스)
struct PlayShuffleButtons: View {
    @Environment(Player.self) private var player
    let tracks: [Track]
    let context: String
    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                Button { player.shuffle = false; player.play(tracks, at: 0, context: context) } label: {
                    Label(L("재생", "Play"), systemImage: "play.fill").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.am)
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                Button { player.playShuffled(tracks, context: context) } label: {
                    Label(L("임의 재생", "Shuffle"), systemImage: "shuffle").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.am)
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(tracks.isEmpty)
        }
    }
}

/// 재생목록 · 믹스 화면 (애플뮤직 앨범 화면 모양)
struct PlaylistView: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    let title: String
    var subtitle: String = ""
    let cover: Cover
    let tracks: [Track]
    @State private var filter = ""

    var shown: [Track] {
        let f = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !f.isEmpty else { return tracks }
        return tracks.filter { $0.title.lowercased().contains(f) || $0.artist.lowercased().contains(f) }
    }

    var body: some View {
        let tint = ArtColors.shared.color(cover.url)
        ScrollView {
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    cover.view(radius: 10)
                        .frame(width: 270, height: 270)
                        .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
                        .padding(.bottom, 14)
                    Text(title).font(.system(size: 22, weight: .bold)).multilineTextAlignment(.center).lineLimit(2)
                    if !subtitle.isEmpty { Text(subtitle).font(.system(size: 20)).foregroundStyle(Color.am).lineLimit(1) }
                    Text(L("\(tracks.count)곡 · \(totalTime)", "\(tracks.count) songs · \(totalTime)")).font(.system(size: 13)).foregroundStyle(.secondary)
                    PlayShuffleButtons(tracks: tracks, context: title).padding(.top, 14)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 18)

                LazyVStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, t in
                        VStack(spacing: 0) {
                            TrackRow(track: t).padding(.horizontal, 20).padding(.vertical, 6)
                            Divider().padding(.leading, 80)
                        }
                        .onTapGesture { if let i = tracks.firstIndex(of: t) { player.play(tracks, at: i, context: title) } }
                    }
                }
                if tracks.isEmpty {
                    Text(L("곡이 없어요", "No songs")).foregroundStyle(.secondary).padding(.top, 40)
                }
                Color.clear.frame(height: 100)
            }
        }
        .background {
            LinearGradient(colors: [tint.opacity(0.55), .black], startPoint: .top, endPoint: .init(x: 0.5, y: 0.45)).ignoresSafeArea()
        }
        .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .automatic), prompt: Text(L("재생목록에서 찾기", "Find in Playlist")))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { for t in tracks { player.addToQueue(t) } } label: { Label(L("마지막에 재생", "Play Last"), systemImage: "text.line.last.and.arrowtriangle.forward") }
                } label: { Image(systemName: "ellipsis") }
            }
        }
    }

    private var totalTime: String {
        let s = Int(tracks.compactMap(\.duration).reduce(0, +))
        return s >= 3600 ? L("\(s / 3600)시간 \(s % 3600 / 60)분", "\(s / 3600) hr \(s % 3600 / 60) min") : L("\(s / 60)분", "\(s / 60) min")
    }
}

/// 아티스트 화면
struct ArtistView: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    let name: String
    @State private var more: [Track] = []
    @State private var albums: [DiscAlbum] = []
    @State private var albumsLoading = true

    private func mine0() -> [Track] { store.tracks(ofArtist: name) }

    var body: some View {
        let mine = store.tracks(ofArtist: name)
        let all = mine + more.filter { m in !mine.contains { flatText($0.title) == flatText(m.title) } }
        let cover = all.first.map { store.artURL($0, large: true) }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                GeometryReader { g in
                    let y = g.frame(in: .scrollView).minY
                    Artwork(url: cover, radius: 0)
                        .frame(width: g.size.width, height: 380 + max(0, y))
                        .offset(y: -max(0, y))
                        .overlay(alignment: .bottom) {
                            LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .center, endPoint: .bottom)
                        }
                        .overlay(alignment: .bottomLeading) {
                            HStack(alignment: .bottom) {
                                Text(name).font(.system(size: 36, weight: .heavy)).lineLimit(2).minimumScaleFactor(0.5)
                                Spacer()
                                Button {
                                    if player.contextName == name { player.togglePlay() } else { player.play(all, at: 0, context: name) }
                                } label: {
                                    Image(systemName: player.contextName == name && player.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 22, weight: .bold)).foregroundStyle(.white).frame(width: 52, height: 52)
                                }
                                .glassEffect(.regular.tint(.am).interactive(), in: Circle())
                            }
                            .padding(20)
                        }
                }
                .frame(height: 380)

                if !albums.isEmpty || albumsLoading {
                    Text(L("앨범 · 싱글", "Albums & Singles")).font(.system(size: 22, weight: .bold)).padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 8)
                    if albums.isEmpty { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 20) }
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(albums) { a in
                                NavigationLink { YTPlaylistView(title: a.title, playlistID: a.id) } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Artwork(url: a.thumb, radius: 8).frame(width: 140, height: 140)
                                        Text(a.title).font(.system(size: 13, weight: .semibold)).lineLimit(2).multilineTextAlignment(.leading)
                                    }
                                    .frame(width: 140, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                Text(L("인기곡", "Top Songs")).font(.system(size: 22, weight: .bold)).padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 8)
                LazyVStack(spacing: 0) {
                    ForEach(Array(all.enumerated()), id: \.offset) { i, t in
                        VStack(spacing: 0) {
                            TrackRow(track: t).padding(.horizontal, 20).padding(.vertical, 6)
                            Divider().padding(.leading, 80)
                        }
                        .onTapGesture { player.play(all, at: i, context: name) }
                    }
                }
                Color.clear.frame(height: 100)
            }
        }
        .ignoresSafeArea(edges: .top)
        .background(Color.black)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { player.playShuffled(all, context: name) } label: { Image(systemName: "shuffle") }
            }
        }
        .task(id: name) {
            let r = await YouTubeSearch.search("\(name) topic")
            more = r.filter { $0.isArtTrack && (flatText($0.artist).contains(flatText(name)) || flatText(name).contains(flatText($0.artist))) }
        }
        .task(id: name) {
            albumsLoading = true
            albums = await Discography.albums(for: name)
            albumsLoading = false
            // 모든 앨범의 곡을 모아 곡 목록에도 넣는다 (같은 제목은 한 번만)
            var seen = Set((mine0() + more).map { flatText($0.title) })
            var collected: [Track] = []
            for a in albums.prefix(40) {
                let t = await ChannelAPI.playlist(a.id)
                for x in t where (x.duration ?? 0) < 600 && seen.insert(flatText(x.title)).inserted {
                    collected.append(Track(id: x.id, title: x.title, artist: name, duration: x.duration, channel: x.channel))
                }
                more += collected; collected = []
            }
        }
    }
}

// MARK: 시스템 부품

struct VolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: .zero)
        v.showsVolumeSlider = true
        v.tintColor = .white
        return v
    }
    func updateUIView(_ v: MPVolumeView, context: Context) {}
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = UIColor.white.withAlphaComponent(0.7)
        v.activeTintColor = UIColor(Color.am)
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}


/// 쇼츠 탭에서는 아래 노래 바를 없앤다 (iOS 26.1+ 는 아예 끄고, 그 전 버전은 내용만 비운다)
struct MiniAccessory: ViewModifier {
    let show: Bool
    let open: () -> Void
    let ns: Namespace.ID
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: show) { bar }
        } else {
            content.tabViewBottomAccessory { if show { bar } }
        }
    }
    private var bar: some View {
        MiniPlayer().contentShape(Rectangle()).onTapGesture(perform: open).matchedTransitionSource(id: "np", in: ns)
    }
}
