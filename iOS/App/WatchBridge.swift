import Foundation
import WatchConnectivity
import MediaPlayer
import UIKit

/// 아이폰 ↔ 애플워치 연결: 지금 재생 상태를 보내고, 워치에서 온 조작을 처리한다.
@MainActor
final class WatchBridge: NSObject, WCSessionDelegate {
    static let shared = WatchBridge()
    private var timer: Timer?
    private var lastKey = ""
    private var artID: String?
    private var artData: Data?

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { WatchBridge.shared.push() }
        }
    }

    private func lyricLine(_ p: Player) -> String {
        guard let l = p.lyrics?.synced, !l.isEmpty else { return "" }
        let t = p.preciseTime
        return l.last(where: { $0.time <= t })?.text ?? ""
    }

    /// 워치에 보여 줄 모든 목록: 최근·좋아요·시청기록·추천·유튜브/스포티파이 재생목록
    private func sections() -> [(name: String, tracks: [Track])] {
        let st = Store.shared
        var out: [(String, [Track])] = [
            (L("최근 재생", "Recent"), Array(st.recent.prefix(30))),
            (L("좋아요", "Liked"), Array(st.favorites.prefix(40))),
            (L("유튜브 시청 기록", "YouTube History"), Array(st.ytHistory.prefix(30))),
            (L("유튜브 좋아요", "YouTube Liked"), Array(st.ytLiked.prefix(30))),
            (L("유튜브 추천", "YouTube For You"), Array(st.ytRecommended.prefix(20))),
            (L("스포티파이 좋아요", "Spotify Liked"), st.spotifyLiked.prefix(30).map { st.track(for: $0) }),
        ]
        for p in st.ytPlaylists.prefix(15) { if let t = st.ytPlaylistTracks[p.id], !t.isEmpty { out.append((p.title, Array(t.prefix(25)))) } }
        for p in st.spotifyPlaylists.prefix(10) { if let t = st.spotifyPlaylistTracks[p.id], !t.isEmpty { out.append((p.name, t.prefix(25).map { st.track(for: $0) })) } }
        return out.filter { !$0.1.isEmpty }
    }

    private func push() {
        let s = WCSession.default
        guard s.activationState == .activated, s.isPaired, s.isWatchAppInstalled else { return }
        let p = Player.shared, st = Store.shared
        var d: [String: Any] = [
            "playing": p.isPlaying,
            "pos": p.currentTime, "dur": p.duration,
            "lyric": lyricLine(p),
        ]
        if let t = p.current {
            d["id"] = t.id; d["title"] = t.title; d["artist"] = t.artist
            d["liked"] = st.isFavorite(t)
            if artID != t.id {
                artID = t.id; artData = nil
                let url = st.artURL(t), id = t.id
                Task {
                    guard let (data, _) = try? await URLSession.shared.data(from: url), let img = UIImage(data: data) else { return }
                    let side: CGFloat = 120
                    let r = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
                    let small = r.jpegData(withCompressionQuality: 0.55) { _ in
                        // 가운데 정사각형으로 자르기
                        let m = min(img.size.width, img.size.height)
                        let crop = CGRect(x: (img.size.width - m) / 2, y: (img.size.height - m) / 2, width: m, height: m)
                        if let cg = img.cgImage?.cropping(to: CGRect(x: crop.minX * img.scale, y: crop.minY * img.scale, width: m * img.scale, height: m * img.scale)) {
                            UIImage(cgImage: cg).draw(in: CGRect(x: 0, y: 0, width: side, height: side))
                        }
                    }
                    if self.artID == id { self.artData = small; self.lastKey = "" }
                }
            }
            if let a = artData { d["art"] = a }
        }
        // 다음 곡들, 좋아요한 곡 (목록은 바뀔 때만 바뀐다)
        let upcoming = p.queue.enumerated().filter { $0.offset > p.index }.prefix(15)
        d["queue"] = upcoming.map { ["i": $0.offset, "t": $0.element.title, "a": $0.element.artist] }
        d["favs"] = st.favorites.prefix(40).map { ["id": $0.id, "t": $0.title, "a": $0.artist] }
        d["saved"] = Downloads.shared.songs.map { ["id": $0.id, "t": $0.title, "a": $0.artist] }

        let secs = sections()
        let secSig = secs.map { "\($0.name)\($0.tracks.count)\($0.tracks.first?.id ?? "")" }.joined()
        let key = [secSig, d["id"] as? String ?? "", "\(d["playing"] ?? "")", d["lyric"] as? String ?? "", "\(d["liked"] ?? "")",
                   "\(artData?.count ?? 0)", "\(Int(p.currentTime) / 5)", "\(upcoming.count)", "\(st.favorites.count)", "\(Downloads.shared.songs.count)"].joined(separator: "|")
        guard key != lastKey else { return }
        lastKey = key
        if s.isReachable { s.sendMessage(d, replyHandler: nil, errorHandler: nil) }
        d["sections"] = secs.map { sec in ["n": sec.name, "items": sec.tracks.map { ["id": $0.id, "t": $0.title, "a": $0.artist] }] as [String: Any] }
        d.removeValue(forKey: "pos")
        try? s.updateApplicationContext(d)
    }

    /// 다운로드해 둔 노래를 워치로 보낸다 (워치 단독 재생용)
    func sendToWatch(_ t: Track) {
        guard WCSession.default.activationState == .activated, WCSession.default.isWatchAppInstalled,
              let url = Downloads.shared.localURL(t.id, .audio) else { return }
        if WCSession.default.outstandingFileTransfers.contains(where: { ($0.file.metadata?["id"] as? String) == t.id }) { return }
        WCSession.default.transferFile(url, metadata: ["id": t.id, "title": t.title, "artist": t.artist])
    }

    private func handle(_ m: [String: Any]) {
        let p = Player.shared, st = Store.shared
        switch m["cmd"] as? String {
        case "toggle": p.togglePlay()
        case "next": p.next()
        case "prev": p.previous()
        case "seek": if let t = m["t"] as? Double { p.seek(t) }
        case "like": if let t = p.current { st.toggleFavorite(t) }
        case "jump": if let i = m["i"] as? Int { p.jump(to: i) }
        case "playFav":
            if let i = m["i"] as? Int, st.favorites.indices.contains(i) { p.play(st.favorites, at: i, context: L("좋아요 표시한 곡", "Liked Songs")) }
        case "playSaved":
            let songs = Downloads.shared.songs
            if let i = m["i"] as? Int, songs.indices.contains(i) { p.play(songs, at: i, context: L("다운로드", "Downloads")) }
        case "volume":
            if let v = m["delta"] as? Double { Self.nudgeVolume(v) }
        case "playSec":
            let secs = sections()
            if let si = m["s"] as? Int, let i = m["i"] as? Int, secs.indices.contains(si), secs[si].tracks.indices.contains(i) {
                p.play(secs[si].tracks, at: i, context: secs[si].name)
            }
        case "sync": lastKey = ""
        default: break
        }
        lastKey = ""
    }

    private static func nudgeVolume(_ delta: Double) {
        let v = MPVolumeView(frame: .zero)
        if let slider = v.subviews.compactMap({ $0 as? UISlider }).first {
            slider.value = min(1, max(0, slider.value + Float(delta)))
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in self.handle(message) }
    }
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        // 워치가 직접 틀 유튜브 주소를 찾아 준다 (소리 또는 영상)
        if message["cmd"] as? String == "stream", let id = message["id"] as? String {
            let video = message["video"] as? Bool ?? false
            nonisolated(unsafe) let reply = replyHandler
            Task {
                var vid = id
                if id.hasPrefix("sp:"), let r = await Store.shared.resolve(Track(id: id, title: message["t"] as? String ?? "", artist: message["a"] as? String ?? "", duration: nil, channel: nil)) { vid = r.id }
                var url: URL?
                if video {
                    if let root = await InnerTube.player(videoID: vid, needHLS: true) { url = InnerTube.videoURL(root) }
                } else {
                    url = await InnerTube.hlsAudio(videoID: vid)
                    if url == nil { url = await InnerTube.audioURL(videoID: vid) }
                }
                reply(url.map { ["url": $0.absoluteString] } ?? ["error": "no-stream"])
            }
            return
        }
        Task { @MainActor in self.handle(message) }
        replyHandler([:])
    }
}
