import AppKit
import SwiftUI

// MARK: 화면 이동

private struct NavigateKey: EnvironmentKey {
    static let defaultValue: @MainActor (Route) -> Void = { _ in }
}
extension EnvironmentValues {
    var navigate: @MainActor (Route) -> Void {
        get { self[NavigateKey.self] }
        set { self[NavigateKey.self] = newValue }
    }
}

// MARK: 아티스트 사진 (원형)

struct ArtistImage: View {
    let url: URL?
    var fallback: Track? = nil
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else if let fallback {
                Artwork(track: fallback, size: size, corner: 0)
            } else {
                Circle().fill(.quaternary)
                    .overlay(Image(systemName: "person.fill").font(.system(size: size * 0.4)).foregroundStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: url) {
            guard let url, let (d, _) = try? await URLSession.shared.data(from: url),
                  let img = await Task.detached(priority: .utility, operation: { decodeImage(d, maxPixel: 600) }).value else { return }
            image = img
        }
    }
}

// MARK: 검색 상단 아티스트 카드

struct ArtistCard: View {
    @Environment(\.navigate) private var navigate
    @Environment(Player.self) private var player
    let artist: ArtistInfo
    @State private var hover = false
    @State private var busy = false

    var body: some View {
        Button { navigate(Route.artist(artist)) } label: {
            HStack(spacing: 20) {
                ArtistImage(url: artist.imageURL, size: 110)
                    .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
                VStack(alignment: .leading, spacing: 6) {
                    Text("아티스트").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(artist.name).font(.system(size: 28, weight: .bold)).lineLimit(1)
                    if let f = artist.followersText {
                        Text(f).font(.callout).foregroundStyle(.secondary)
                    }
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button { Task { await playSongs(shuffle: false) } } label: {
                                Label("재생", systemImage: "play.fill").padding(.horizontal, 4)
                            }
                            .buttonStyle(.glassProminent)
                            Button { Task { await playSongs(shuffle: true) } } label: {
                                Label("셔플", systemImage: "shuffle").padding(.horizontal, 4)
                            }
                            .buttonStyle(.glass)
                            Button { Task { await playRadio() } } label: {
                                Label("라디오", systemImage: "dot.radiowaves.left.and.right").padding(.horizontal, 4)
                            }
                            .buttonStyle(.glass)
                            if busy { ProgressView().controlSize(.small) }
                        }
                    }
                    .padding(.top, 4)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.title3.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(18)
            .contentShape(Rectangle())
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
            .scaleEffect(hover ? 1.005 : 1)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }

    private func playSongs(shuffle: Bool) async {
        busy = true; defer { busy = false }
        let s = await DiscoverCache.shared.songs(artist)
        guard !s.isEmpty else { return }
        player.play(shuffle ? s.shuffled() : s, startAt: 0)
    }

    private func playRadio() async {
        busy = true; defer { busy = false }
        guard let first = await DiscoverCache.shared.songs(artist).first else { return }
        let r = await DiscoverCache.shared.radio(first)
        if !r.isEmpty { player.play(r, startAt: 0) }
    }
}

// MARK: 아티스트 페이지

struct ArtistView: View {
    @Environment(Player.self) private var player
    @State var artist: ArtistInfo?
    var name: String? = nil
    @State private var all: [OfficialSong] = []
    @State private var rels: [Album] = []
    @State private var sort: SongSort = .popular
    @State private var year: Int?
    @State private var loading = true
    @State private var notFound = false
    @State private var fullBio: String?
    @State private var bioExpanded = false

    var body: some View {
        Group {
            if let artist {
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        hero(artist)
                        if all.isEmpty && loading {
                            ProgressView("곡 불러오는 중…").frame(maxWidth: .infinity).padding(.top, 30)
                        } else {
                            popularSection
                            carousel("앨범", albums.filter { $0.kind == .album })
                            carousel("싱글 및 EP", albums.filter { $0.kind != .album })
                            VStack(alignment: .leading, spacing: 14) {
                                Text("모든 발매").font(.title2.weight(.bold))
                                sortBar
                                if sort == .popular {
                                    LazyVStack(spacing: 2) {
                                        ForEach(Array(songs.enumerated()), id: \.element.id) { i, t in songRow(t, i) }
                                    }
                                } else {
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 18)], alignment: .leading, spacing: 22) {
                                        ForEach(shownAlbums, id: \.id) { al in AlbumCard(album: al) }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 26)
                    .padding(.bottom, 120)
                }
                .scrollContentBackground(.hidden)
                .ignoresSafeArea(edges: .top)
            } else if notFound {
                ContentUnavailableView("‘\(name ?? "")’ 아티스트를 찾지 못했어요", systemImage: "person.crop.circle.badge.questionmark")
            } else {
                ProgressView("아티스트 찾는 중…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(artist?.name ?? name ?? "아티스트")
        // 터치바에 이 아티스트 곡 재생·셔플
        .onChange(of: songs.map(\.id), initial: true) { _, _ in TouchBarController.shared.pageTracks = songs.isEmpty ? nil : songs }
        .onDisappear { TouchBarController.shared.pageTracks = nil }
        .task {
            if artist == nil, let name {
                // 채널을 못 찾아도 이름으로 곡은 찾아 보여 준다.
                artist = await DiscoverCache.shared.artist(name) ?? ArtistInfo(name: name)
            }
            guard let artist else { return }
            if let short = artist.bio, short.count >= 60 || short.hasSuffix("...") || short.hasSuffix("…") {
                Task {
                    // 위키백과 → 안 되면 채널 소개글 전체 (Topic 채널 소개가 가장 길다)
                    if let w = await YTDLP.fullBio(name: artist.name, short: short) { fullBio = w; return }
                    for id in [artist.topicID, artist.channelID].compactMap({ $0 }) {
                        if let d = await YTDLP.channelDescription(id), d.count > short.count { fullBio = d; return }
                    }
                }
            }
            let off = await DiscoverCache.shared.officialSongs(artist)
            rels = DiscoverCache.shared.releases(artist)
            if off.count >= 5 {
                all = off
            } else {
                // Topic 채널이 없는 가수: 예전 방식으로 찾은 곡
                all = await DiscoverCache.shared.songs(artist).map { OfficialSong(track: $0, views: nil, released: nil, mine: true) }
            }
            loading = false
            // 발매일 모르는 곡은 하나씩 확인 (캐시)
            let cache = DiscoverCache.shared
            for i in all.indices where all[i].released == nil {
                if let d = cache.releaseDates[all[i].track.id] { all[i].released = d }
            }
            let missing = all.filter { $0.released == nil }.map(\.track.id)
            await YTDLP.fetchReleaseDates(ids: missing) { map in
                for (id, d) in map { cache.releaseDates[id] = d }
                for i in all.indices { if let d = map[all[i].track.id] { all[i].released = d } }
                // 캐시된 공식 음원 목록에도 반영
                cache.official[normalizeForMatch(artist.name)] = all
            }
        }
    }

    private var sorted: [OfficialSong] {
        switch sort {
        case .popular: return all.sorted { ($0.views ?? 0) > ($1.views ?? 0) }
        case .latest, .year:
            let list = all.sorted { ($0.released ?? "0") > ($1.released ?? "0") }
            if sort == .year, let year { return list.filter { $0.year == year } }
            return list
        }
    }
    private var songs: [Track] { sorted.map(\.track) }
    private var details: [String: String] {
        var d: [String: String] = [:]
        for s in all {
            switch sort {
            case .popular: d[s.track.id] = s.viewsText
            case .latest, .year: d[s.track.id] = s.released.map { $0.replacingOccurrences(of: "-", with: ".") }
            }
        }
        return d
    }
    private var years: [Int] { Array(Set(albums.compactMap(\.year))).sorted(by: >) }

    /// 발매 목록: 앨범 재생목록(버전별·전곡·커버)을 그대로 쓰고, 어느 앨범에도 없는 곡은 싱글로.
    private var albums: [Album] {
        guard rels.isEmpty else {
            let inRelease = Set(rels.flatMap { $0.tracks.map { flatText($0.title) } })
            let loose = all.filter { $0.mine && !inRelease.contains(flatText($0.track.title)) }.map {
                Album(id: "single-" + $0.track.id, title: $0.track.title, artist: artist?.name ?? $0.track.artist,
                      released: $0.released, tracks: [$0.track])
            }
            return (rels + loose).sorted { ($0.released ?? "0") > ($1.released ?? "0") }
        }
        return songAlbums
    }

    /// (발매 목록을 못 받은 가수) 곡들을 앨범별로 묶는다. 앨범 정보가 없는 곡은 싱글 하나로.
    private var songAlbums: [Album] {
        var order: [String] = []
        var groups: [String: [OfficialSong]] = [:]
        for s in all {
            let k = s.albumID ?? "single-" + s.track.id
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(s)
        }
        return order.compactMap { k in
            guard let list = groups[k], let first = list.first else { return nil }
            let sorted = list.sorted { ($0.trackNo ?? 0) < ($1.trackNo ?? 0) }
            return Album(id: k, title: first.album ?? first.track.title, artist: first.mine ? (artist?.name ?? first.track.artist) : first.track.artist,
                         released: list.compactMap(\.released).max(), tracks: sorted.map(\.track))
        }
        .sorted { ($0.released ?? "0") > ($1.released ?? "0") }
    }
    private var shownAlbums: [Album] {
        if sort == .year, let year { return albums.filter { $0.year == year } }
        return albums
    }

    private var sortBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("정렬", selection: $sort) {
                ForEach(SongSort.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 280)
            .onChange(of: sort) { if sort == .year && year == nil { year = years.first } }
            if sort == .year {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(years, id: \.self) { y in
                            let n = albums.filter { $0.year == y }.count
                            Button { year = y } label: {
                                Text("\(String(y))  \(n)").font(.callout.weight(.semibold)).padding(.horizontal, 4)
                            }
                            .buttonStyle(year == y ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
                        }
                        if albums.contains(where: { $0.year == nil }) {
                            Text("발매일 확인 중…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: Convx 스타일 머리말: 왼쪽 큰 사진이 배경으로 번지고, 가운데 이름과 둥근 버튼

    @State private var showBio = false

    private func hero(_ a: ArtistInfo) -> some View {
        ZStack(alignment: .topLeading) {
            if let u = a.imageURL {
                RemoteImage(url: u)
                    .frame(width: 420, height: 420)
                    .clipped()
                    .mask(
                        LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.55), .init(color: .clear, location: 1)],
                                       startPoint: .leading, endPoint: .trailing)
                    )
                    .mask(LinearGradient(colors: [.black, .black, .clear], startPoint: .top, endPoint: .bottom))
                    .padding(.leading, -26)
            }
            VStack(spacing: 10) {
                Text(a.name).font(.system(size: 52, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.5)
                if let f = a.followersText { Text(f).font(.callout).foregroundStyle(.secondary) }
                HStack(spacing: 18) {
                    circleButton("info", small: true) { showBio.toggle() }
                        .popover(isPresented: $showBio) {
                            ScrollView { Text(fullBio ?? a.bio ?? "소개 글이 없어요.").padding(18).frame(width: 420, alignment: .leading) }
                                .frame(maxHeight: 420)
                        }
                    circleButton("play.fill", small: false) { if !songs.isEmpty { player.play(songs, startAt: 0) } }
                    circleButton("shuffle", small: true) { if !songs.isEmpty { player.play(songs.shuffled(), startAt: 0) } }
                    circleButton("dot.radiowaves.left.and.right", small: true) {
                        Task {
                            guard let s = songs.first else { return }
                            let r = await DiscoverCache.shared.radio(s)
                            if !r.isEmpty { player.play(r, startAt: 0) }
                        }
                    }
                }
                .padding(.top, 6)
                if let latest = albums.first {
                    LatestReleaseCard(album: latest).padding(.top, 14)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.leading, a.imageURL == nil ? 0 : 300)
            .padding(.top, 90)
        }
        .frame(minHeight: 420, alignment: .top)
    }

    private func circleButton(_ symbol: String, small: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: small ? 17 : 26, weight: .bold))
                .foregroundStyle(small ? Color.primary : Color.black)
                .frame(width: small ? 50 : 76, height: small ? 50 : 76)
                .background(small ? AnyShapeStyle(.white.opacity(0.1)) : AnyShapeStyle(Color.white), in: Circle())
        }
        .buttonStyle(.plain)
    }

    private var popularSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("인기곡").font(.title2.weight(.bold))
            let top = all.filter(\.mine).sorted { ($0.views ?? 0) > ($1.views ?? 0) }.prefix(6).map(\.track)
            ForEach(Array(top.enumerated()), id: \.element.id) { i, t in songRow(t, i, list: Array(top)) }
        }
    }

    private func songRow(_ t: Track, _ i: Int, list: [Track]? = nil) -> some View {
        TrackRow(track: t, number: i + 1, detail: details[t.id], selected: false)
            .contentShape(Rectangle())
            .onTapGesture { let l = list ?? songs; player.play(l, startAt: l.firstIndex(of: t) ?? 0) }
            .contextMenu { TrackMenu(track: t, play: { let l = list ?? songs; player.play(l, startAt: l.firstIndex(of: t) ?? 0) }) }
    }

    @ViewBuilder private func carousel(_ title: String, _ list: [Album]) -> some View {
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.title2.weight(.bold))
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 18) {
                        ForEach(list, id: \.id) { AlbumCard(album: $0) }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private func header(_ a: ArtistInfo) -> some View {
        HStack(alignment: .center, spacing: 24) {
            ArtistImage(url: a.imageURL, fallback: all.first?.track, size: 170)
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
            VStack(alignment: .leading, spacing: 8) {
                Text("아티스트").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Text(a.name).font(.system(size: 44, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.6)
                if let f = a.followersText { Text(f).font(.callout).foregroundStyle(.secondary) }
                if let bio = fullBio ?? a.bio {
                    // 누르면 펼치기 / 접기
                    Button { withAnimation(.snappy) { bioExpanded.toggle() } } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(bio).font(.callout).foregroundStyle(.secondary)
                                .lineLimit(bioExpanded ? nil : 2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(bioExpanded ? "접기" : "더 보기").font(.caption.weight(.semibold)).foregroundStyle(.primary)
                        }
                        .frame(maxWidth: 620, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button { if !songs.isEmpty { player.play(songs, startAt: 0) } } label: {
                            Label("재생", systemImage: "play.fill").padding(.horizontal, 6)
                        }
                        .buttonStyle(.glassProminent)
                        Button { if !songs.isEmpty { player.play(songs.shuffled(), startAt: 0) } } label: {
                            Label("셔플", systemImage: "shuffle").padding(.horizontal, 6)
                        }
                        .buttonStyle(.glass)
                        Button {
                            Task {
                                guard let s = songs.first else { return }
                                let r = await DiscoverCache.shared.radio(s)
                                if !r.isEmpty { player.play(r, startAt: 0) }
                            }
                        } label: {
                            Label("라디오", systemImage: "dot.radiowaves.left.and.right").padding(.horizontal, 6)
                        }
                        .buttonStyle(.glass)
                    }
                    .controlSize(.large)
                }
                .padding(.top, 6)
            }
            Spacer()
        }
        .padding(.top, 10)
    }
}

// MARK: 믹스 페이지

struct MixView: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    let mix: Mix
    @State private var tracks: [Track] = []
    @State private var loading = true

    var body: some View {
        Group {
            if tracks.isEmpty && loading {
                ProgressView("믹스 만드는 중…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TrackListView(title: mix.title, symbol: "sparkles", subtitle: mix.subtitle, tracks: tracks,
                              empty: "믹스를 만들지 못했어요.", loading: loading,
                              top: AnyView(MixCover(mix: mix, size: 170).padding(.top, 10)))
            }
        }
        .navigationTitle(mix.title)
        .task {
            tracks = await DiscoverCache.shared.mixTracks(mix, library: library)
            loading = false
            let missing = tracks.filter { $0.artist.isEmpty }.map(\.id)
            await YTDLP.fetchArtists(ids: missing) { map in
                for i in tracks.indices { if let a = map[tracks[i].id] { tracks[i].artist = a } }
                DiscoverCache.shared.updateArtists(map)
                for (id, a) in map { player.updateArtist(id: id, artist: a) }
            }
        }
    }
}

/// 스포티파이 "데일리 믹스" 같은 표지: 앨범아트 + 색 띠 + 제목
struct MixCover: View {
    let mix: Mix
    let size: CGFloat

    private var tint: Color {
        let colors: [Color] = [.pink, .orange, .purple, .teal, .indigo, .green, .red, .cyan]
        let h = mix.seed.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        return colors[h % colors.count]
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Artwork(track: mix.seed, size: size, large: size > 200, corner: 0)
            LinearGradient(colors: [.clear, tint.opacity(0.9)], startPoint: .center, endPoint: .bottom)
            Rectangle().fill(tint).frame(height: 5).frame(maxHeight: .infinity, alignment: .bottom)
            VStack(alignment: .leading, spacing: 0) {
                Text(mix.kind == .discover ? "DISCOVER" : "MIX").font(.system(size: size * 0.07, weight: .heavy)).opacity(0.85)
                Text(mix.label).font(.system(size: size * 0.1, weight: .bold)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .shadow(radius: 4)
            .padding(size * 0.07)
            .padding(.bottom, 4)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.08, style: .continuous))
    }
}

// MARK: 홈 (스포티파이 스타일)

struct HomeView: View {
    @State private var similar: [SimilarArtist] = []
    @Environment(\.navigate) private var navigate
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library

    var body: some View {
        if library.recent.isEmpty && library.favorites.isEmpty {
            ContentUnavailableView("어서 오세요", systemImage: "house.fill",
                                   description: Text("검색에서 곡을 몇 개 들어 보면 여기에 맞춤 믹스와 아티스트가 생겨요."))
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    Text(greeting).font(.system(size: 32, weight: .bold)).padding(.top, 14)
                    quickPicks
                    if !mixes.isEmpty {
                        Shelf(title: "나를 위한 믹스", subtitle: "들을수록 믹스가 늘어나고 더 정확해져요") {
                            if let d = discoverMix { MixCard(mix: d) }
                            ForEach(mixes, id: \.self) { m in MixCard(mix: m) }
                        }
                    }
                    if !similar.isEmpty {
                        Shelf(title: "좋아할 만한 아티스트", subtitle: "자주 듣는 음악과 함께 많이 들리는 아티스트") {
                            ForEach(similar, id: \.name) { a in ArtistBubble(name: a.name, sample: a.sample) }
                        }
                    }
                    if !library.recent.isEmpty {
                        Shelf(title: "최근 재생한 곡") {
                            ForEach(Array(recentUnique.prefix(14).enumerated()), id: \.element.id) { i, t in
                                TrackCard(track: t) { player.play(Array(recentUnique.prefix(14)), startAt: i) }
                            }
                        }
                    }
                    if !artists.isEmpty {
                        Shelf(title: "자주 듣는 아티스트") {
                            ForEach(artists, id: \.name) { a in ArtistBubble(name: a.name, sample: a.sample) }
                        }
                    }
                    if !library.favorites.isEmpty {
                        Shelf(title: "다시 듣고 싶은 좋아요", subtitle: "하트를 누른 곡들") {
                            ForEach(Array(library.favorites.prefix(14).enumerated()), id: \.element.id) { i, t in
                                TrackCard(track: t) { player.play(Array(library.favorites.prefix(14)), startAt: i) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 30)
            }
            .scrollContentBackground(.hidden)
            // 취향(많이 듣는 아티스트 5명)이 바뀔 때만 다시 계산
            .task(id: library.artistTastes.prefix(5).map(\.name).joined(separator: "|")) {
                similar = await DiscoverCache.shared.similarArtists(library: library)
            }
        }
    }

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 5..<12: return "좋은 아침이에요"
        case 12..<18: return "좋은 오후예요"
        case 18..<23: return "좋은 저녁이에요"
        default: return "늦은 밤이네요"
        }
    }

    private var recentUnique: [Track] {
        var seen = Set<String>()
        return library.recent.filter { seen.insert($0.id).inserted }
    }

    /// 많이 들은 아티스트 (재생 횟수 + 좋아요)
    private var artists: [(name: String, sample: Track)] {
        library.artistTastes.prefix(12).compactMap { t in t.tracks.first.map { (t.name, $0) } }
    }

    /// 들은 아티스트가 늘수록 믹스도 늘어난다 (최대 12개). 각 믹스는 그 아티스트에서 많이 들은 곡 4개를 씨앗으로.
    private var mixes: [Mix] {
        library.artistTastes.prefix(12).compactMap { a in
            guard !a.tracks.isEmpty else { return nil }
            return Mix(kind: .artist(a.name), title: "\(a.name) 믹스", subtitle: "\(a.name) + 비슷한 아티스트",
                       label: a.name, seeds: Array(a.tracks.prefix(4)))
        }
    }

    /// 새로운 발견: 많이 듣는 아티스트 5명의 대표곡을 씨앗으로, 안 들어 본 아티스트 곡만
    private var discoverMix: Mix? {
        let seeds = library.artistTastes.prefix(5).compactMap(\.tracks.first)
        guard !seeds.isEmpty else { return nil }
        return Mix(kind: .discover, title: "새로운 발견", subtitle: "취향에 맞을 새 아티스트", label: "새로운 발견", seeds: seeds)
    }

    private var quickPicks: some View {
        let picks = Array((recentUnique + library.favorites.filter { f in !recentUnique.contains { $0.id == f.id } }).prefix(7))
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 175), spacing: 10)], spacing: 10) {
            if !library.favorites.isEmpty {
                Button { navigate(Route.favorites) } label: {
                    QuickTile(title: "좋아요 표시한 곡") {
                        LinearGradient(colors: [.indigo, .purple, .pink], startPoint: .topLeading, endPoint: .bottomTrailing)
                            .overlay(Image(systemName: "heart.fill").foregroundStyle(.white).font(.title3))
                    }
                }
                .buttonStyle(.plain)
            }
            ForEach(Array(picks.enumerated()), id: \.element.id) { i, t in
                Button { player.play(picks, startAt: i) } label: {
                    QuickTile(title: t.title, isCurrent: player.current?.id == t.id) { Artwork(track: t, size: 50, corner: 0) }
                }
                .buttonStyle(.plain)
                .contextMenu { TrackMenu(track: t, play: { player.play(picks, startAt: i) }) }
            }
        }
    }
}

/// 가로로 넘기는 선반
struct Shelf<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.bold))
                if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) { content }
                    .padding(.vertical, 4)
            }
            .scrollClipDisabled()
        }
    }
}

struct QuickTile<Thumb: View>: View {
    let title: String
    var isCurrent = false
    @ViewBuilder let thumb: Thumb
    @State private var hover = false

    var body: some View {
        HStack(spacing: 12) {
            thumb.frame(width: 50, height: 50).clipped()
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
                .foregroundStyle(isCurrent ? Color.accentColor : .primary)
            Spacer(minLength: 4)
            if hover {
                Image(systemName: "play.fill").font(.callout).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(Color.accentColor, in: Circle())
                    .padding(.trailing, 8)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(height: 50)
        .background(Color.primary.opacity(hover ? 0.12 : 0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

struct TrackCard: View {
    @Environment(Player.self) private var player
    let track: Track
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Artwork(track: track, size: 150, corner: 12)
                    .overlay(alignment: .bottomTrailing) { playBadge(hover) }
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                Text(track.title).font(.callout.weight(.semibold)).lineLimit(1)
                    .foregroundStyle(player.current?.id == track.id ? Color.accentColor : .primary)
                Text(track.artist.isEmpty ? " " : track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 150)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { TrackMenu(track: track, play: action) }
        .onHover { hover = $0 }
        .task(id: hover) {
            guard hover else { return }
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { player.warm(track) }
        }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

@ViewBuilder func playBadge(_ visible: Bool) -> some View {
    if visible {
        Image(systemName: "play.fill").font(.title3).foregroundStyle(.white)
            .frame(width: 42, height: 42)
            .glassEffect(.regular.tint(.accentColor).interactive(), in: .circle)
            .padding(8)
            .transition(.scale(scale: 0.7).combined(with: .opacity))
    }
}

struct MixCard: View {
    @Environment(Library.self) private var library
    @Environment(\.navigate) private var navigate
    @Environment(Player.self) private var player
    let mix: Mix
    @State private var hover = false
    @State private var busy = false

    var body: some View {
        Button { navigate(Route.mix(mix)) } label: {
            VStack(alignment: .leading, spacing: 8) {
                MixCover(mix: mix, size: 170)
                    .overlay(alignment: .bottomTrailing) {
                        if busy {
                            ProgressView().controlSize(.small).frame(width: 42, height: 42)
                                .glassEffect(.regular, in: .circle).padding(8)
                        } else if hover {
                            Button { Task { await playNow() } } label: { playBadge(true) }.buttonStyle(.plain)
                        }
                    }
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                Text(mix.title).font(.callout.weight(.semibold)).lineLimit(1)
                Text(mix.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 170)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }

    private func playNow() async {
        busy = true; defer { busy = false }
        let r = await DiscoverCache.shared.mixTracks(mix, library: library)
        if !r.isEmpty { player.play(r, startAt: 0) }
    }
}

struct ArtistBubble: View {
    @Environment(\.navigate) private var navigate
    let name: String
    let sample: Track
    @State private var info: ArtistInfo?
    @State private var hover = false

    var body: some View {
        Button { navigate(info.map(Route.artist) ?? Route.artistName(name)) } label: {
            VStack(spacing: 8) {
                ArtistImage(url: info?.imageURL, fallback: sample, size: 140)
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                    .scaleEffect(hover ? 1.03 : 1)
                Text(name).font(.callout.weight(.semibold)).lineLimit(1)
                Text("아티스트").font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 150)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
        .task { info = await DiscoverCache.shared.artist(name) }
    }
}

enum SongSort: String, CaseIterable, Identifiable {
    case popular = "인기순", latest = "최신순", year = "연도별"
    var id: String { rawValue }
}

/// glass / glassProminent 를 조건에 따라 바꿔 쓰기 위한 타입 지우개
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ s: S) { make = { AnyView(s.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}


struct AlbumCard: View {
    @Environment(\.navigate) private var navigate
    @Environment(Player.self) private var player
    let album: Album
    @State private var hover = false

    var body: some View {
        Button { navigate(.album(album)) } label: {
            VStack(alignment: .leading, spacing: 6) {
                if album.art != nil || !album.tracks.isEmpty {
                    AlbumCover(album: album, size: 160, corner: 10)
                        .overlay(alignment: .bottomTrailing) {
                            if hover {
                                Button { player.play(album.tracks, startAt: 0) } label: { playBadge(true) }.buttonStyle(.plain)
                            }
                        }
                        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                }
                Text(album.title).font(.callout.weight(.semibold)).lineLimit(1)
                Text([album.released.map { String($0.prefix(4)) }, album.kindText].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 160, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

struct AlbumView: View {
    @Environment(Player.self) private var player
    @Environment(\.navigate) private var navigate
    let album: Album

    var body: some View {
        TrackListView(title: "수록곡", symbol: "square.stack", tracks: album.tracks, empty: "곡이 없어요.",
                      top: AnyView(header))
            .navigationTitle(album.title)
            .onAppear { ArtworkLoader.shared.register(album, force: true); TouchBarController.shared.pageTracks = album.tracks }
            .onDisappear { TouchBarController.shared.pageTracks = nil }
    }

    private var totalMinutes: Int { Int((album.tracks.compactMap(\.duration).reduce(0, +) / 60).rounded()) }

    private var header: some View {
        HStack(alignment: .center, spacing: 34) {
            AlbumCover(album: album, size: 300, corner: 14)
                .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
            VStack(spacing: 10) {
                Button(album.artist) { navigate(.artistName(album.artist)) }
                    .buttonStyle(.plain).font(.system(size: 40, weight: .heavy))
                Text(album.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center).lineLimit(2)
                Text([album.kindText, album.released.map { String($0.prefix(4)) }, "\(album.tracks.count)곡",
                      totalMinutes > 0 ? "\(totalMinutes)분" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Button { player.play(album.tracks.shuffled(), startAt: 0) } label: {
                        Image(systemName: "shuffle").font(.system(size: 18, weight: .bold))
                            .frame(width: 54, height: 54).background(.white.opacity(0.1), in: Circle())
                    }
                    .buttonStyle(.plain)
                    Button { player.play(album.tracks, startAt: 0) } label: {
                        Label("재생", systemImage: "play.fill").font(.title3.weight(.bold)).foregroundStyle(.black)
                            .padding(.horizontal, 34).frame(height: 54).background(Color.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    Button { album.tracks.forEach { player.download($0) } } label: {
                        Image(systemName: "arrow.down.circle").font(.system(size: 20, weight: .bold))
                            .frame(width: 54, height: 54).background(.white.opacity(0.1), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("앨범 전체 저장")
                }
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 16)
        .padding(.bottom, 18)
    }
}

struct AlbumCover: View {
    let album: Album
    let size: CGFloat
    var corner: CGFloat = 10
    @State private var image: NSImage?
    @MainActor static var cache: [String: NSImage] = [:]

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            } else if album.art == nil, let t = album.tracks.first {
                Artwork(track: t, size: size, large: size > 200, corner: corner)
            } else {
                RoundedRectangle(cornerRadius: corner, style: .continuous).fill(.quaternary).frame(width: size, height: size)
            }
        }
        .task(id: album.art) {
            guard let s = album.art else { return }
            if let c = Self.cache[s] { image = c; return }
            guard let u = URL(string: s), let (d, _) = try? await URLSession.shared.data(from: u),
                  let img = await Task.detached(priority: .utility, operation: { decodeImage(d, maxPixel: 640) }).value else { return }
            Self.cache[s] = img
            image = img
        }
    }
}


/// 아티스트 머리말의 "최신 발매" 카드
struct LatestReleaseCard: View {
    @Environment(\.navigate) private var navigate
    let album: Album
    var body: some View {
        Button { navigate(.album(album)) } label: {
            HStack(spacing: 14) {
                AlbumCover(album: album, size: 84, corner: 10)
                VStack(alignment: .leading, spacing: 4) {
                    Text("최신 발매 · \(album.kindText)").font(.caption).foregroundStyle(.secondary)
                    Text(album.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                    if let r = album.released { Text(r.replacingOccurrences(of: "-", with: ".")).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(width: 440)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// 네모난 원격 이미지 (메모리 캐시)
struct RemoteImage: View {
    let url: URL
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            if let image { Image(nsImage: image).resizable().interpolation(.high).scaledToFill() }
            else { Color.clear }
        }
        .task(id: url) {
            if let c = AlbumCover.cache[url.absoluteString] { image = c; return }
            guard let (d, _) = try? await URLSession.shared.data(from: url),
                  let img = await Task.detached(priority: .utility, operation: { decodeImage(d, maxPixel: 900) }).value else { return }
            AlbumCover.cache[url.absoluteString] = img
            image = img
        }
    }
}
