import SwiftUI
import AppKit

/// 노래 우클릭 메뉴 (스포티파이처럼). 곡 목록·대기열·아티스트·홈 어디서나 같은 메뉴.
struct TrackMenu: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @Environment(\.navigate) private var navigate
    let track: Track
    /// 목록에서 이 곡부터 재생 (없으면 이 곡만)
    var play: (() -> Void)? = nil
    /// 대기열에서 연 메뉴: 빼기 버튼
    var removeFromQueue: (() -> Void)? = nil

    private var artists: [String] { splitArtists(track.artist) }

    var body: some View {
        // Convx/Spotify 순서: 대기열 → 라디오 → 좋아요·저장 → 이동 → 공유
        Button("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") { player.playNext(track) }
        Button("대기열에 추가", systemImage: "text.append") { player.addToQueue(track) }
        if let removeFromQueue {
            Button("대기열에서 빼기", systemImage: "minus.circle") { removeFromQueue() }
        }
        Button("노래 라디오 시작", systemImage: "dot.radiowaves.left.and.right") {
            Task {
                let r = await DiscoverCache.shared.radio(track)
                player.play(r.isEmpty ? [track] : r, startAt: 0)
            }
        }
        Button("동영상으로 재생", systemImage: "play.rectangle") {
            player.mode = .video
            if let play { play() } else { player.play([track], startAt: 0) }
        }
        Divider()
        Button(library.isFavorite(track) ? "좋아요 표시한 곡에서 삭제" : "좋아요 표시한 곡에 추가",
               systemImage: library.isFavorite(track) ? "heart.slash" : "heart") { library.toggleFavorite(track) }
        if player.isDownloaded(track) {
            Button("저장 파일 삭제", systemImage: "trash", role: .destructive) { library.deleteSaved(track) }
        } else {
            Button("다운로드", systemImage: "arrow.down.circle") { player.download(track) }
        }
        Button("영상 다운로드", systemImage: "arrow.down.to.line") { VideoDownloads.start(track) }
        Divider()
        // 유튜브 영상(노래가 아닌 것)은 채널 화면으로
        if library.videoRecent.contains(where: { $0.id == track.id }) && !track.isArtTrack || Library.isVideoNotSong(track) {
            Button("채널로 이동", systemImage: "person.crop.circle") { navigate(.channel(name: track.channel ?? track.artist, videoID: track.id)) }
        } else if artists.count == 1 {
            Button("아티스트로 이동", systemImage: "music.microphone") { navigate(.artistName(artists[0])) }
        } else if artists.count > 1 {
            Menu {
                ForEach(artists, id: \.self) { a in Button(a) { navigate(.artistName(a)) } }
            } label: { Label("아티스트로 이동", systemImage: "music.microphone") }
        }
        if !artists.isEmpty && !Library.isVideoNotSong(track) {
            Button("앨범으로 이동", systemImage: "square.stack") { Task { await goToAlbum() } }
        }
        Divider()
        Menu {
            Button("노래 링크 복사", systemImage: "link") { copy(track.watchURL) }
            Button("YouTube Music 링크 복사", systemImage: "link") { copy("https://music.youtube.com/watch?v=\(track.id)") }
            Button("YouTube에서 열기", systemImage: "play.rectangle") { open(track.watchURL) }
            Button("Spotify에서 열기", systemImage: "music.note.list") { Task { await openSpotify() } }
        } label: { Label("공유", systemImage: "square.and.arrow.up") }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
    private func open(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    private func openSpotify() async {
        if let id = await SpotifyAccount.shared.spotifyID(for: track) {
            open("https://open.spotify.com/track/\(id)")
        } else {
            let q = "\(primaryArtist(track.artist)) \(Lyrics.cleanTitle(track.title))"
            open("https://open.spotify.com/search/" + (q.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? q))
        }
    }

    /// 이 곡이 들어 있는 앨범 (본인 발매 목록에서 id 또는 제목으로)
    private func goToAlbum() async {
        let cache = DiscoverCache.shared
        let key = flatText(Lyrics.cleanTitle(track.title).replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression))
        func find(_ rels: [Album]) -> Album? {
            // 정규 앨범 원본 > 다른 버전 > 싱글 순으로
            let sorted = rels.sorted { a, b in
                let av = a.title.lowercased().contains("version") || a.title.lowercased().contains("ver.")
                let bv = b.title.lowercased().contains("version") || b.title.lowercased().contains("ver.")
                if av != bv { return !av }
                return a.tracks.count > b.tracks.count
            }
            if let hit = sorted.first(where: { $0.tracks.contains { $0.id == track.id } }) { return hit }
            return sorted.first { al in al.tracks.contains { flatText($0.title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)) == key } }
        }
        for a in artists {
            if let ai = await cache.artist(a) {
                _ = await cache.officialSongs(ai)
                if let al = find(cache.releases(ai)) { navigate(.album(al)); return }
            }
        }
        // 못 찾으면 아티스트 페이지라도
        if let a = artists.first { navigate(.artistName(a)) }
    }
}

/// "A, B & C x D feat. E" → 아티스트 한 명씩
func splitArtists(_ raw: String) -> [String] {
    guard !raw.isEmpty else { return [] }
    var seen = Set<String>()
    return raw.components(separatedBy: CharacterSet(charactersIn: ",&"))
        .flatMap { $0.components(separatedBy: " x ") }
        .flatMap { $0.components(separatedBy: " feat. ") }
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
}

/// 아티스트 이름들을 쉼표로 이어 보여 주되, 이름마다 눌러서 그 아티스트 페이지로 간다
struct ArtistLinks: View {
    let artist: String
    var font: Font = .body
    var opacity: Double = 0.7
    var onSelect: (String) -> Void
    @State private var hover: String?

    var body: some View {
        let names = splitArtists(artist)
        HStack(spacing: 0) {
            ForEach(Array(names.enumerated()), id: \.offset) { i, name in
                Button { onSelect(name) } label: {
                    Text(name).underline(hover == name).lineLimit(1)
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 ? name : (hover == name ? nil : hover) }
                .help("\(name) 페이지로 이동")
                if i < names.count - 1 { Text(", ") }
            }
        }
        .font(font)
        .opacity(opacity)
        .lineLimit(1)
    }
}
