import Foundation
import Observation

@MainActor @Observable
final class Library {
    var favorites: [Track] = []
    var recent: [Track] = []
    var saved: [Track] = []
    /// 곡별 재생 횟수 (추천에 쓴다)
    var plays: [String: Int] = [:]
    /// YouTube 탭에서 본 영상 (음악 기록과 따로)
    var videoRecent: [Track] = []

    private struct Stored: Codable {
        var favorites: [Track]
        var recent: [Track]
        var saved: [Track]
        var plays: [String: Int]?
        var videoRecent: [Track]?
    }

    private let file = AppPaths.support.appendingPathComponent("library.json")

    init() {
        if let data = try? Data(contentsOf: file),
           let s = try? JSONDecoder().decode(Stored.self, from: data) {
            favorites = s.favorites.map(Self.migrate)
            recent = s.recent.map(Self.migrate)
            // 파일이 지워진 곡은 저장 목록에서 뺀다.
            plays = s.plays ?? [:]
            saved = s.saved.filter { AppPaths.audioFile(for: $0.id) != nil }.map(Self.migrate)
            videoRecent = s.videoRecent ?? []
            // 예전에 음악 기록에 섞여 들어간 일반 영상(긴 영상·예능·브이로그 등)은 영상 기록으로 옮긴다
            let stray = recent.filter(Self.isVideoNotSong)
            if !stray.isEmpty {
                let ids = Set(stray.map(\.id))
                recent.removeAll { ids.contains($0.id) }
                for id in ids { plays[id] = nil }
                videoRecent += stray.filter { t in !videoRecent.contains { $0.id == t.id } }
                save()
            }
        }
    }

    /// 예전 버전이 "Release"를 아티스트로 저장한 곡은 다시 알아내도록 비운다.
    private static func migrate(_ t: Track) -> Track {
        var t = AppPaths.matchFixes[t.id] ?? t
        if t.artist == "Release" { t.artist = ""; t.channel = "Release - Topic" }
        return t
    }

    var missingArtistIDs: [String] {
        Array(Set((favorites + recent + saved).filter { $0.artist.isEmpty && $0.isArtTrack }.map(\.id)))
    }

    func updateArtists(_ map: [String: String]) {
        guard !map.isEmpty else { return }
        for i in favorites.indices { if let a = map[favorites[i].id] { favorites[i].artist = a } }
        for i in recent.indices { if let a = map[recent[i].id] { recent[i].artist = a } }
        for i in saved.indices { if let a = map[saved[i].id] { saved[i].artist = a } }
        save()
    }

    // MARK: 취향 (추천용)

    struct ArtistTaste: Hashable {
        var name: String
        var score: Int
        var tracks: [Track]   // 많이 들은 순
    }

    /// 많이 들은 아티스트 순. 재생 횟수 + 좋아요(가중치 3)
    var artistTastes: [ArtistTaste] {
        var score: [String: Int] = [:], tracks: [String: [Track]] = [:], order: [String] = []
        var seen = Set<String>()
        // 유튜브 계정에서 좋아요 표시한 노래도 취향에 넣는다 (가중치 2)
        let ytLiked = Set(YouTubeAccount.shared.likedMusic.map(\.id))
        for t in favorites + recent + YouTubeAccount.shared.likedMusic where seen.insert(t.id).inserted {
            let a = primaryArtist(t.artist)
            guard !a.isEmpty else { continue }
            if tracks[a] == nil { order.append(a) }
            tracks[a, default: []].append(t)
            score[a, default: 0] += max(1, plays[t.id] ?? 1) + (isFavorite(t) ? 3 : 0) + (ytLiked.contains(t.id) ? 2 : 0)
        }
        return order.map { a in
            ArtistTaste(name: a, score: score[a] ?? 0,
                        tracks: (tracks[a] ?? []).sorted { (plays[$0.id] ?? 0) + (isFavorite($0) ? 3 : 0) > (plays[$1.id] ?? 0) + (isFavorite($1) ? 3 : 0) })
        }
        .sorted { $0.score > $1.score }
    }

    /// 이미 아는 아티스트 (정규화한 이름)
    var knownArtistKeys: Set<String> {
        Set((favorites + recent).map { flatText(primaryArtist($0.artist)) }.filter { !$0.isEmpty })
    }

    func isFavorite(_ t: Track) -> Bool { favorites.contains { $0.id == t.id } }

    func toggleFavorite(_ t: Track) {
        let nowLiked: Bool
        if let i = favorites.firstIndex(where: { $0.id == t.id }) {
            favorites.remove(at: i)
            nowLiked = false
        } else {
            favorites.insert(t, at: 0)
            nowLiked = true
        }
        save()
        // 스포티파이 계정에도 좋아요 반영
        Task { @MainActor in
            await SpotifyAccount.shared.syncLike(t, liked: nowLiked)
            await YouTubeAccount.shared.syncLike(t, liked: nowLiked)
        }
    }

    func addRecent(_ t: Track) {
        recent.removeAll { $0.id == t.id }
        recent.insert(t, at: 0)
        plays[t.id, default: 0] += 1
        if recent.count > 200 { recent.removeLast(recent.count - 200) }
        save()
        // 노래도 내 유튜브 시청 기록에 남겨서 다른 기기(아이폰·아이패드)에서 보이게
        Task { await YouTubeAccount.shared.markWatched(t) }
    }

    /// 다른 기기에서 들은 노래를 최근 재생 맨 앞에 합친다
    func mergeRemoteRecent(_ remote: [Track]) {
        let known = Set(recent.map(\.id))
        var fresh: [Track] = []
        for t in remote {
            if known.contains(t.id) { break }
            if Self.isVideoNotSong(t) || t.id.count != 11 { continue }
            fresh.append(t)
        }
        guard !fresh.isEmpty else { return }
        recent = fresh + recent
        if recent.count > 200 { recent.removeLast(recent.count - 200) }
        save()
    }

    /// 노래가 아니라 일반 유튜브 영상으로 보이는지 (공식 음원은 절대 아님)
    static func isVideoNotSong(_ t: Track) -> Bool {
        if t.isArtTrack { return false }
        if let d = t.duration, d > 600 { return true }
        return YTDLP.looksNonMusic(t.title)
    }

    func addVideoRecent(_ t: Track) {
        videoRecent.removeAll { $0.id == t.id }
        videoRecent.insert(t, at: 0)
        if videoRecent.count > 200 { videoRecent.removeLast(videoRecent.count - 200) }
        save()
        Task { await YouTubeAccount.shared.markWatched(t) }
    }

    func removeVideoRecent(_ t: Track) {
        videoRecent.removeAll { $0.id == t.id }
        save()
    }

    func markSaved(_ t: Track) {
        guard !saved.contains(where: { $0.id == t.id }) else { return }
        saved.insert(t, at: 0)
        save()
    }

    func deleteSaved(_ t: Track) {
        if let url = AppPaths.audioFile(for: t.id) { try? FileManager.default.removeItem(at: url) }
        saved.removeAll { $0.id == t.id }
        save()
    }

    private func save() {
        let s = Stored(favorites: favorites, recent: recent, saved: saved, plays: plays, videoRecent: videoRecent)
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: file, options: .atomic) }
    }
}
