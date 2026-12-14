import SwiftUI

struct HomeView: View {
    @Environment(Store.self) private var store
    @Environment(Player.self) private var player
    @State private var mixes: [Mix] = []
    @State private var artists: [ArtistEntry] = []

    @State private var spotifyLogin = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                if !store.spotifyLiked.isEmpty || SpotifyLogin.clientID != nil {
                    HStack {
                        Text(store.spotifyStatus ?? "").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            if store.spotifyLoggedIn || SpotifyLogin.clientID == nil { Task { await store.refreshSpotify() } }
                            else { spotifyLogin = true }
                        } label: {
                            if store.spotifyRefreshing { ProgressView() }
                            else if store.spotifyLoggedIn { Label(L("스포티파이 새로고침", "Refresh Spotify"), systemImage: "arrow.clockwise") }
                            else { Label(L("스포티파이 로그인", "Log in to Spotify"), systemImage: "person.crop.circle") }
                        }.font(.footnote)
                    }.padding(.horizontal, 20)
                    .sheet(isPresented: $spotifyLogin) {
                        SpotifyLoginSheet { code, verifier in Task { await store.finishSpotifyLogin(code: code, verifier: verifier) } }
                    }
                }
                // 추천 (큰 카드)
                if !mixes.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L("나를 위한 추천", "Made for You")).font(.system(size: 22, weight: .bold)).padding(.horizontal, 20)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 12) {
                                if !store.spotifyLiked.isEmpty {
                                    NavigationLink { PlaylistView(title: L("좋아요 표시한 곡", "Liked Songs"), subtitle: L("스포티파이", "Spotify"), cover: .liked, tracks: store.spotifyLiked.map(store.track(for:))) } label: {
                                        PickCard(caption: L("스포티파이에서 옮겨 온", "From Spotify"), title: L("좋아요 표시한 곡", "Liked Songs"), subtitle: L("\(store.spotifyLiked.count)곡", "\(store.spotifyLiked.count) songs"), cover: .liked)
                                    }.buttonStyle(.plain)
                                }
                                ForEach(mixes) { m in
                                    NavigationLink { PlaylistView(title: L("\(m.artist) 믹스", "\(m.artist) Mix"), subtitle: L("나를 위한 믹스", "Your Mix"), cover: .track(m.tracks[0]), tracks: m.tracks) } label: {
                                        PickCard(caption: L("나를 위한 믹스", "Your Mix"), title: L("\(m.artist) 믹스", "\(m.artist) Mix"),
                                                 subtitle: m.tracks.prefix(4).map { primaryArtist($0.artist) }.uniqued().joined(separator: ", "),
                                                 cover: .track(m.tracks[0]), collage: collage(m.tracks))
                                    }.buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 20)
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                    }
                }

                if !store.recent.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        SectionTitle(title: L("최근 재생한 항목", "Recently Played")) { PlaylistView(title: L("최근 재생", "Recently Played"), cover: .track(store.recent[0]), tracks: store.recent) }
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(Array(store.recent.prefix(20).enumerated()), id: \.offset) { i, t in
                                    Button { player.play(store.recent, at: i, context: L("최근 재생", "Recently Played")) } label: {
                                        SquareCard(cover: .track(t), title: t.title, subtitle: t.artist)
                                    }.buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                    }
                }

                let top = store.topPlayed
                if !top.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(title: L("많이 들은 노래", "Top Songs")) { PlaylistView(title: L("많이 들은 노래", "Top Songs"), cover: .track(top[0]), tracks: top) }
                        // 애플뮤직 "인기곡"처럼 4줄씩 옆으로 넘기기
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 16) {
                                ForEach(Array(stride(from: 0, to: min(top.count, 20), by: 4)), id: \.self) { s in
                                    VStack(spacing: 0) {
                                        ForEach(s..<min(s + 4, top.count), id: \.self) { i in
                                            VStack(spacing: 0) {
                                                TrackRow(track: top[i]).padding(.vertical, 6)
                                                if i < min(s + 4, top.count) - 1 { Divider().padding(.leading, 60) }
                                            }
                                            .onTapGesture { player.play(top, at: i, context: L("많이 들은 노래", "Top Songs")) }
                                        }
                                    }
                                    .containerRelativeFrame(.horizontal) { w, _ in w - 56 }
                                }
                            }
                            .padding(.horizontal, 20)
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                    }
                }

                if !artists.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        SectionTitle(title: L("즐겨 듣는 아티스트", "Favorite Artists")) { ArtistsList() }
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(artists.prefix(15)) { a in
                                    NavigationLink { ArtistView(name: a.name) } label: {
                                        VStack(spacing: 8) {
                                            Artwork(url: store.artURL(a.cover, large: true), circle: true).frame(width: 120, height: 120)
                                            Text(a.name).font(.system(size: 13)).lineLimit(1)
                                        }.frame(width: 120)
                                    }.buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                    }
                }

                if !store.spotifyPlaylists.isEmpty || !store.ytPlaylists.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        SectionTitle(title: L("내 재생목록", "My Playlists")) { PlaylistsGrid() }
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(PlaylistsGrid.all(store)) { p in
                                    NavigationLink { PlaylistView(title: p.title, subtitle: p.subtitle, cover: p.cover, tracks: p.tracks) } label: {
                                        SquareCard(cover: p.cover, title: p.title, subtitle: p.subtitle)
                                    }.buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                    }
                }

                let rec = store.ytRecommended.filter(store.isMusic)
                if !rec.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L("유튜브 추천 음악", "YouTube Picks")).font(.system(size: 22, weight: .bold)).padding(.horizontal, 20)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(Array(rec.enumerated()), id: \.offset) { i, t in
                                    Button { player.play(rec, at: i, context: L("유튜브 추천", "YouTube Picks")) } label: {
                                        SquareCard(cover: .track(t), title: t.title, subtitle: t.artist)
                                    }.buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                    }
                }
                Color.clear.frame(height: 90)
            }
            .padding(.top, 6)
        }
        .background(Color.black)
        .navigationTitle(L("홈", "Home"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Circle().fill(LinearGradient(colors: [.am, .orange], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Text(String((store.spotifyUser ?? L("나", "Me")).prefix(1)).uppercased()).font(.system(size: 14, weight: .bold)))
                    .frame(width: 32, height: 32)
            }
        }
        .refreshable { await store.refreshSpotify(); await store.syncYouTube() }
        .task { await store.refreshSpotify() }
        .task { if store.ytLiked.isEmpty { await store.syncYouTube() } }
        .onAppear {
            if mixes.isEmpty { mixes = store.mixes }
            if artists.isEmpty { artists = store.artists }
        }
    }
}

/// 애플뮤직 "추천" 큰 카드: 위 아트, 아래 색 띠
/// 믹스 표지용: 앨범아트가 서로 다른 곡 4개
@MainActor func collage(_ ts: [Track]) -> [Cover] {
    var seen = Set<URL>(), out: [Cover] = []
    for t in ts {
        guard seen.insert(Store.shared.artURL(t, large: true)).inserted else { continue }
        out.append(.track(t)); if out.count == 4 { break }
    }
    return out
}

struct PickCard: View {
    let caption: String
    let title: String
    let subtitle: String
    let cover: Cover
    /// 믹스: 서로 다른 앨범아트 4장을 2×2 로
    var collage: [Cover] = []
    private let side: CGFloat = 220
    var body: some View {
        let tint = ArtColors.shared.color(cover.url)
        VStack(alignment: .leading, spacing: 8) {
            Text(caption).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
            ZStack(alignment: .bottomLeading) {
                art
                // 아래쪽을 아트 색으로 자연스럽게 덮고 그 위에 글자
                LinearGradient(stops: [.init(color: .clear, location: 0.35), .init(color: tint.opacity(0.85), location: 0.72), .init(color: tint, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 19, weight: .bold)).lineLimit(2)
                    Text(subtitle).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.8)).lineLimit(2)
                }
                .foregroundStyle(.white)
                .padding(14)
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.08)))
            .shadow(color: tint.opacity(0.35), radius: 14, y: 6)
        }
        .frame(width: side)
    }

    @ViewBuilder private var art: some View {
        if collage.count >= 4 {
            let h = side / 2
            VStack(spacing: 0) {
                HStack(spacing: 0) { collage[0].view(radius: 0).frame(width: h, height: h).clipped(); collage[1].view(radius: 0).frame(width: h, height: h).clipped() }
                HStack(spacing: 0) { collage[2].view(radius: 0).frame(width: h, height: h).clipped(); collage[3].view(radius: 0).frame(width: h, height: h).clipped() }
            }
        } else {
            cover.view(radius: 0).frame(width: side, height: side).clipped()
        }
    }
}

/// 정사각 카드 (아트 + 두 줄)
struct SquareCard: View {
    let cover: Cover
    let title: String
    let subtitle: String
    var size: CGFloat = 160
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            cover.view(radius: 8).frame(width: size, height: size).padding(.bottom, 4)
            Text(title).font(.system(size: 13)).lineLimit(1)
            Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: size, alignment: .leading)
    }
}

extension Array where Element: Hashable {
    func uniqued() -> [Element] { var s = Set<Element>(); return filter { s.insert($0).inserted } }
}

// MARK: 모아 보기 화면들

struct PlaylistEntry: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let cover: Cover
    let tracks: [Track]
}

struct PlaylistsGrid: View {
    @Environment(Store.self) private var store
    @MainActor static func all(_ store: Store) -> [PlaylistEntry] {
        var r: [PlaylistEntry] = []
        if !store.spotifyLiked.isEmpty {
            r.append(PlaylistEntry(id: "liked", title: L("좋아요 표시한 곡", "Liked Songs"), subtitle: L("스포티파이", "Spotify"), cover: .liked, tracks: store.spotifyLiked.map(store.track(for:))))
        }
        if let f = store.favorites.first {
            r.append(PlaylistEntry(id: "fav", title: L("즐겨찾기", "Favorites"), subtitle: "Haru", cover: .track(f), tracks: store.favorites))
        }
        for p in store.spotifyPlaylists {
            if let t = store.spotifyPlaylistTracks[p.id] {
                r.append(PlaylistEntry(id: p.id, title: p.name, subtitle: p.owner ?? L("스포티파이", "Spotify"), cover: .url(p.image.flatMap(URL.init(string:))), tracks: t.map(store.track(for:))))
            }
        }
        for p in store.ytPlaylists {
            if let t = store.ytPlaylistTracks[p.id] {
                r.append(PlaylistEntry(id: p.id, title: p.title, subtitle: L("유튜브", "YouTube"), cover: .url(p.thumbnail.flatMap(URL.init(string:))), tracks: t))
            }
        }
        return r
    }
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible())], spacing: 20) {
                ForEach(Self.all(store)) { p in
                    NavigationLink { PlaylistView(title: p.title, subtitle: p.subtitle, cover: p.cover, tracks: p.tracks) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            p.cover.view(radius: 8).aspectRatio(1, contentMode: .fit).padding(.bottom, 4)
                            Text(p.title).font(.system(size: 13)).lineLimit(1)
                            Text(p.subtitle).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.buttonStyle(.plain)
                }
            }
            .padding(20)
            Color.clear.frame(height: 80)
        }
        .background(Color.black)
        .navigationTitle(L("재생목록", "Playlists"))
    }
}

struct ArtistsList: View {
    @Environment(Store.self) private var store
    @State private var artists: [ArtistEntry] = []
    var body: some View {
        List(artists) { a in
            NavigationLink { ArtistView(name: a.name) } label: {
                HStack(spacing: 14) {
                    Artwork(url: store.artURL(a.cover), circle: true).frame(width: 48, height: 48)
                    Text(a.name).font(.system(size: 17))
                }
            }
            .listRowBackground(Color.black)
        }
        .listStyle(.plain)
        .background(Color.black)
        .navigationTitle(L("아티스트", "Artists"))
        .onAppear { if artists.isEmpty { artists = store.artists } }
    }
}

struct SongsList: View {
    @Environment(Store.self) private var store
    @State private var all: [Track] = []
    var body: some View {
        PlaylistView(title: L("노래", "Songs"), cover: all.first.map { .track($0) } ?? .liked, tracks: all)
            .onAppear { if all.isEmpty { all = store.everyTrack.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } } }
    }
}
