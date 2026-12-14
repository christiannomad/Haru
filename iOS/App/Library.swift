import SwiftUI

struct LibraryView: View {
    @Environment(Store.self) private var store
    @Environment(Player.self) private var player

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) {
                    row("music.note.list", L("재생목록", "Playlists")) { PlaylistsGrid() }
                    row("music.mic", L("아티스트", "Artists")) { ArtistsList() }
                    row("music.note", L("노래", "Songs")) { SongsList() }
                    row("star", L("즐겨찾기", "Favorites")) { PlaylistView(title: L("즐겨찾기", "Favorites"), subtitle: "Haru", cover: store.favorites.first.map { .track($0) } ?? .liked, tracks: store.favorites) }
                    row("clock", L("최근 재생", "Recently Played")) { PlaylistView(title: L("최근 재생", "Recently Played"), cover: store.recent.first.map { .track($0) } ?? .liked, tracks: store.recent) }
                    row("arrow.down.circle", L("다운로드한 노래", "Downloaded Songs")) { PlaylistView(title: L("다운로드한 노래", "Downloaded Songs"), cover: Downloads.shared.songs.first.map { .track($0) } ?? .liked, tracks: Downloads.shared.songs) }
                    row("arrow.down.to.line", L("다운로드한 동영상", "Downloaded Videos")) { DownloadedVideosView() }
                    row("person.crop.circle", L("유튜브 계정", "YouTube Account")) { YTAccountView() }
                    row("play.rectangle", L("유튜브 좋아요 표시한 동영상", "YouTube Liked Videos")) { PlaylistView(title: L("유튜브 좋아요", "YouTube Likes"), subtitle: L("유튜브", "YouTube"), cover: store.ytLiked.first.map { .track($0) } ?? .liked, tracks: store.ytLiked) }
                    row("clock.arrow.circlepath", L("유튜브 시청 기록", "YouTube History")) { PlaylistView(title: L("유튜브 시청 기록", "YouTube History"), subtitle: L("유튜브", "YouTube"), cover: store.ytHistory.first.map { .track($0) } ?? .liked, tracks: store.ytHistory) }
                }

                Text(L("최근 추가된 항목", "Recently Added")).font(.system(size: 22, weight: .bold)).padding(.horizontal, 20).padding(.top, 26).padding(.bottom, 12)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible())], spacing: 20) {
                    ForEach(PlaylistsGrid.all(store)) { p in
                        NavigationLink { PlaylistView(title: p.title, subtitle: p.subtitle, cover: p.cover, tracks: p.tracks) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                p.cover.view(radius: 8).aspectRatio(1, contentMode: .fit).padding(.bottom, 4)
                                Text(p.title).font(.system(size: 13)).lineLimit(1)
                                Text(p.subtitle).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
                Color.clear.frame(height: 90)
            }
        }
        .background(Color.black)
        .navigationTitle(L("보관함", "Library"))
    }

    private func row<D: View>(_ icon: String, _ title: String, @ViewBuilder dest: @escaping () -> D) -> some View {
        NavigationLink(destination: dest) {
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Image(systemName: icon).font(.system(size: 20)).foregroundStyle(Color.am).frame(width: 30)
                    Text(title).font(.system(size: 20))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 11)
                Divider().padding(.leading, 44)
            }
            .padding(.horizontal, 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
