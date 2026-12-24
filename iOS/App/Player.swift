import Foundation
import AVFoundation
import MediaPlayer
import Observation
import UIKit

@MainActor @Observable
final class Player {
    static let shared = Player()

    var queue: [Track] = []
    var index = 0
    var isPlaying = false
    var isLoading = false
    var currentTime: Double = 0
    var duration: Double = 0
    var error: String?
    var lyrics: LyricsResult?
    var lyricsLoading = false
    var translation: [Int: String] = [:]
    /// 어디서 재생 중인지 ("좋아요 표시한 곡" 등)
    var contextName = ""
    var shuffle = false { didSet { UserDefaults.standard.set(shuffle, forKey: "shuffle") } }
    /// 0 끔 · 1 전체 반복 · 2 한 곡 반복
    var repeatMode = 0 { didSet { UserDefaults.standard.set(repeatMode, forKey: "repeatMode") } }
    @ObservationIgnored private var original: [Track]?

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }

    @ObservationIgnored let av = AVPlayer()
    @ObservationIgnored private var eqObserver: NSKeyValueObservation?
    /// 유튜브가 거절해서 웹 플레이어로 트는 중
    @ObservationIgnored private var web: WebPlayer?
    @ObservationIgnored private var usingWeb = false
    private var isPaused: Bool { usingWeb ? !isPlaying : av.timeControlStatus == .paused }
    @ObservationIgnored private var loadToken = 0
    @ObservationIgnored private var urlCache: [String: (URL, Date)] = [:]
    @ObservationIgnored private var resumeTime: Double?
    @ObservationIgnored private var loadedID: String?
    @ObservationIgnored private var lastSave = Date.distantPast

    /// 화면용 정밀 시각 (관찰 안 함 — 가사 빛 효과가 매 프레임 읽는다)
    var preciseTime: Double {
        if usingWeb { return currentTime }
        let t = av.currentTime().seconds
        return t.isFinite ? t : currentTime
    }

    private struct Session: Codable { var queue: [Track]; var index: Int; var time: Double; var context: String? }
    private var sessionFile: URL { AppPaths.support.appendingPathComponent("session.json") }

    init() {
        av.automaticallyWaitsToMinimizeStalling = false
        eqObserver = av.observe(\.currentItem, options: [.new]) { p, _ in
            MainActor.assumeIsolated { EQTap.attach(to: p.currentItem) }
        }
        NotificationCenter.default.addObserver(forName: .eqChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { EQTap.attach(to: self?.av.currentItem) }
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        av.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.loadedID != nil, !self.usingWeb else { return }
                self.currentTime = t.seconds.isFinite ? t.seconds : 0
                if let d = self.av.currentItem?.duration.seconds, d.isFinite, d > 0 { self.duration = d }
                self.isPlaying = self.av.timeControlStatus != .paused
                if Date().timeIntervalSince(self.lastSave) > 5 { self.saveSession() }
            }
        }
        NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, (n.object as? AVPlayerItem) === self.av.currentItem else { return }
                self.next(auto: true)
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.handleInterruption(n) }
        }
        NotificationCenter.default.addObserver(forName: InnerTube.networkChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconnect() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSession() }
        }
        shuffle = UserDefaults.standard.bool(forKey: "shuffle")
        repeatMode = UserDefaults.standard.integer(forKey: "repeatMode")
        setupRemote()
        InnerTube.prewarm()
        restoreSession()
        stallWatch = StallWatch(av) { [weak self] in
            guard let self, WatchState.shared.item == nil, !self.usingWeb else { return }
            Diag.log("stall → 스트림 새로 받기")
            self.reconnect()
        }
    }
    @ObservationIgnored private var stallWatch: StallWatch?

    // MARK: 세션 이어 듣기

    func saveSession() {
        lastSave = Date()
        guard !queue.isEmpty else { return }
        let s = Session(queue: queue, index: index, time: loadedID == nil ? (resumeTime ?? currentTime) : currentTime, context: contextName)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: sessionFile, options: .atomic) }
    }

    private func restoreSession() {
        guard let d = try? Data(contentsOf: sessionFile), let s = try? JSONDecoder().decode(Session.self, from: d),
              s.queue.indices.contains(s.index) else { return }
        queue = s.queue.map { Store.shared.fixes[$0.id] ?? $0 }; index = s.index; contextName = s.context ?? ""
        resumeTime = s.time; currentTime = s.time
        duration = current?.duration ?? 0
        fetchLyrics()
        updateNowPlaying()
    }

    // MARK: 재생 조작

    func play(_ tracks: [Track], at i: Int, context: String = "") {
        guard tracks.indices.contains(i) else { return }
        contextName = context
        if shuffle {
            original = tracks
            var rest = tracks; let first = rest.remove(at: i)
            queue = [first] + rest.shuffled(); index = 0
        } else {
            original = nil
            queue = tracks; index = i
        }
        resumeTime = nil
        load()
    }
    /// 처음부터 섞어서
    func playShuffled(_ tracks: [Track], context: String = "") {
        guard !tracks.isEmpty else { return }
        shuffle = true
        play(tracks, at: Int.random(in: 0..<tracks.count), context: context)
    }
    func toggleShuffle() {
        shuffle.toggle()
        guard let cur = current else { return }
        if shuffle {
            original = queue
            var rest = queue; rest.remove(at: index)
            queue = [cur] + rest.shuffled(); index = 0
        } else if let o = original {
            queue = o; index = o.firstIndex { $0.id == cur.id || ($0.title == cur.title && $0.artist == cur.artist) } ?? 0
            original = nil
        }
    }
    func cycleRepeat() { repeatMode = (repeatMode + 1) % 3 }
    func playNext(_ t: Track) {
        if queue.isEmpty { play([t], at: 0); return }
        queue.insert(t, at: min(index + 1, queue.count))
    }
    func addToQueue(_ t: Track) {
        if queue.isEmpty { play([t], at: 0); return }
        queue.append(t)
    }
    func move(from: IndexSet, to: Int) {
        guard let cur = current else { return }
        queue.move(fromOffsets: from, toOffset: to)
        index = queue.firstIndex(of: cur) ?? index
    }
    func remove(at i: Int) {
        guard queue.indices.contains(i), i != index else { return }
        queue.remove(at: i)
        if i < index { index -= 1 }
    }
    func jump(to i: Int) { guard queue.indices.contains(i) else { return }; index = i; resumeTime = nil; load() }

    /// VPN·와이파이가 바뀌면 받아 둔 재생 주소는 못 쓴다 → 새로 받아 보던 곳부터
    private func reconnect() {
        urlCache = [:]
        if usingWeb { return }
        if isLoading { load(); return }
        guard loadedID != nil, let u = (av.currentItem?.asset as? AVURLAsset)?.url, !u.isFileURL else { return }
        resumeTime = preciseTime
        if isPlaying, WatchState.shared.item == nil { load() }
        else { av.replaceCurrentItem(with: nil); loadedID = nil }
    }

    func togglePlay() {
        if av.currentItem?.status == .failed, current != nil { urlCache = [:]; resumeTime = currentTime; load(); return }
        // 불러오는 중에 또 누르면 처음부터 다시 받던 문제: 받는 중이면 그대로 기다린다
        if loadedID == nil, current != nil { if !isLoading { load() }; return }
        if isPaused {
            if WatchState.shared.item != nil { WatchState.shared.close() }
            if usingWeb { web?.play() } else { av.play() }
            isPlaying = true
        } else {
            if usingWeb { web?.pause() } else { av.pause() }
            isPlaying = false; saveSession()
        }
        updateNowPlaying()
    }
    func next(auto: Bool = false) {
        guard !queue.isEmpty else { return }
        if auto, repeatMode == 2 { seek(0); if usingWeb { web?.play() } else { av.play() }; return }
        if index + 1 < queue.count { index += 1 }
        else if !auto || repeatMode == 1 { index = 0 }
        else { av.pause(); web?.pause(); isPlaying = false; seek(0); return }
        resumeTime = nil
        load()
    }
    func previous() {
        if currentTime > 4 { seek(0); return }
        guard index > 0 else { seek(0); return }
        index -= 1; resumeTime = nil
        load()
    }
    func seek(_ t: Double) {
        currentTime = t
        if loadedID == nil { resumeTime = t; return }
        if usingWeb { web?.seek(t); updateNowPlaying(); return }
        av.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlaying()
    }

    // MARK: 불러오기

    private func load() {
        guard let t = current else { return }
        if WatchState.shared.item != nil { WatchState.shared.close() }   // 노래를 틀면 영상 창은 닫는다
        loadToken += 1
        let token = loadToken
        av.pause()
        av.replaceCurrentItem(with: nil)
        stopWeb()
        loadedID = nil
        isLoading = true; error = nil
        currentTime = resumeTime ?? 0
        duration = t.duration ?? 0
        lyrics = nil; translation = [:]
        updateNowPlaying()
        let t0 = CFAbsoluteTimeGetCurrent()
        func since() -> String { String(format: "+%.2fs", CFAbsoluteTimeGetCurrent() - t0) }
        Diag.log("load \(t.id) \(t.title)")
        Task {
            // 받아 둔 곡이면 인터넷 없이 바로
            if let local = Downloads.shared.localURL(t.id, .audio) {
                fetchLyrics()
                try? AVAudioSession.sharedInstance().setActive(true)
                av.automaticallyWaitsToMinimizeStalling = false
                av.replaceCurrentItem(with: AVPlayerItem(url: local))
                loadedID = t.id
                if let r = resumeTime, r > 1 { await av.seek(to: CMTime(seconds: r, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
                resumeTime = nil
                guard token == loadToken else { return }
                av.play()
                isPlaying = true; isLoading = false
                Store.shared.didPlay(queue[index]); updateNowPlaying(); saveSession(); prefetchNext(); extendQueueIfNeeded()
                return
            }
            // 곡 찾기·공식 음원 확인과 동시에 주소부터 받아 둔다 (대부분 같은 영상이라 그대로 쓴다)
            let early: Task<URL?, Never>? = (t.id.count == 11 && Downloads.shared.localURL(t.id, .audio) == nil) ? Task { await self.streamURL(t.id) } : nil
            let tr = await Store.shared.resolve(t)
            Diag.log("resolve \(since()) → \(tr?.id ?? "nil")")
            guard var real = tr else { return fail(token, L("이 곡의 음원을 찾지 못했어요", "Couldn't find audio for this song")) }
            if !real.isArtTrack, Store.shared.swaps[real.id] == nil {
                // 뮤비·무대 영상이면 공식 음원으로 (최대 3초만 기다림)
                if let s = await withTimeout(3, { await Store.shared.officialSwap(for: real) }) ?? nil { real = s }
                Diag.log("officialSwap \(since()) → \(real.id)")
            }
            guard token == loadToken else { return }
            if real.id != t.id || real.title != t.title {
                queue[index] = Track(id: real.id, title: t.id.hasPrefix("sp:") ? t.title : real.title,
                                     artist: t.id.hasPrefix("sp:") ? t.artist : real.artist,
                                     duration: real.duration ?? t.duration, channel: real.channel)
            }
            fetchLyrics()
            var url = Downloads.shared.localURL(real.id, .audio)
            if url == nil {
                if real.id == t.id, let early { url = await early.value } else { early?.cancel(); url = await streamURL(real.id) }
            }
            Diag.log("streamURL \(since()) \(url?.host ?? "nil") reason=\(InnerTube.lastReason ?? "-")")
            guard token == loadToken else { return }
            guard let url else {
                // 로그인돼 있으면 내 계정의 웹 플레이어로. InnerTube.refused 는 다음 곡 미리 받기가 동시에 덮어써서 믿지 않는다
                let why = InnerTube.lastReason
                if await YTAccount.hasSession() { if token == loadToken { startWeb(real.id, token: token) }; return }
                return fail(token, L("재생할 수 없는 곡이에요", "This song can't be played") + (why.map { " (\($0))" } ?? "")
                            + L("\n보관함 › 유튜브 계정에서 로그아웃 후 다시 로그인해 주세요", "\nSign out and in again under Library › YouTube Account"))
            }
            try? AVAudioSession.sharedInstance().setActive(true)
            let item = AVPlayerItem(url: url)
            // 스트리밍(HLS)은 기다렸다 시작해야 한다 (안 기다리면 0초에 멈춘다)
            av.automaticallyWaitsToMinimizeStalling = !url.isFileURL
            av.replaceCurrentItem(with: item)
            if !url.isFileURL { guardStream(item, id: real.id, token: token) }
            Task {
                // 항목이 준비되거나 실패할 때까지 지켜보고 오류 코드를 남긴다
                for _ in 0..<160 {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard token == loadToken, av.currentItem === item else { return }
                    if item.status == .readyToPlay { Diag.log("ready \(since())"); return }
                    if item.status == .failed {
                        Diag.log("FAILED \(since()) \(Diag.describe(item.error)) url=\(url.host ?? "") \(item.errorLog()?.events.last.map { "http=\($0.errorStatusCode) \($0.errorComment ?? "")" } ?? "")")
                        return
                    }
                }
                Diag.log("not ready after 40s")
            }
            loadedID = real.id
            if let r = resumeTime, r > 1 {
                await av.seek(to: CMTime(seconds: r, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            resumeTime = nil
            guard token == loadToken else { return }
            av.play()
            isPlaying = true; isLoading = false
            Store.shared.didPlay(queue[index])
            updateNowPlaying()
            saveSession()
            prefetchNext()
            extendQueueIfNeeded()
        }
    }

    /// 마지막 곡을 틀면 비슷한 곡을 미리 이어 붙인다 (반복이 꺼져 있을 때). 미리 붙여서 화면이 꺼져 있어도 끊기지 않는다.
    private func extendQueueIfNeeded() {
        guard repeatMode == 0, !extending, index == queue.count - 1, let last = queue.last, last.id.count == 11 else { return }
        extending = true
        Task {
            let similar = await InnerTube.similarTracks(videoID: last.id)
            extending = false
            // 그 사이에 다른 목록을 틀었으면 붙이지 않는다
            guard queue.last?.id == last.id else { return }
            let have = Set(queue.map(\.id))
            let more = similar.filter { !have.contains($0.id) }
            guard !more.isEmpty else { return }
            queue.append(contentsOf: more)
            original?.append(contentsOf: more)
            saveSession(); prefetchNext()
        }
    }
    @ObservationIgnored private var extending = false
    /// 전화·알람 때문에 멈췄는지 (끝나면 이어서)
    @ObservationIgnored private var interruptedWhilePlaying = false

    private func handleInterruption(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            interruptedWhilePlaying = isPlaying && WatchState.shared.item == nil
            if interruptedWhilePlaying { isPlaying = false; saveSession(); updateNowPlaying() }
        } else {
            let options = AVAudioSession.InterruptionOptions(rawValue: n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            guard interruptedWhilePlaying, options.contains(.shouldResume), current != nil else { return }
            interruptedWhilePlaying = false
            try? AVAudioSession.sharedInstance().setActive(true)
            if usingWeb { web?.play() } else { av.play() }
            isPlaying = true
            updateNowPlaying()
        }
    }

    /// 유튜브 웹 플레이어(내 로그인)로 틀기
    private func startWeb(_ id: String, token: Int) {
        let w = web ?? WebPlayer()
        web = w; usingWeb = true
        av.replaceCurrentItem(with: nil)
        try? AVAudioSession.sharedInstance().setActive(true)
        let from = resumeTime ?? 0
        resumeTime = nil
        var began = false, ended = false
        w.onState = { [weak self] s in
            guard let self, token == loadToken, !ended else { return }
            if !began {
                guard s.started else { return }
                began = true; loadedID = id; isLoading = false; isPlaying = true
                Store.shared.didPlay(queue[index]); updateNowPlaying(); saveSession(); extendQueueIfNeeded()
            }
            if !s.ad {
                currentTime = s.time
                if s.duration > 0 { duration = s.duration }
            }
            if isPlaying == s.paused { isPlaying = !s.paused; updateNowPlaying() }
            if Date().timeIntervalSince(lastSave) > 5 { saveSession() }
            if s.ended { ended = true; next(auto: true) }
        }
        if let t = current {
            w.info = (t.title, t.artist, Store.shared.artURL(t, large: true).absoluteString)
        }
        w.onCommand = { [weak self] cmd, at in
            guard let self, token == loadToken else { return }
            switch cmd {
            case "play": if !isPlaying { togglePlay() }
            case "pause": if isPlaying { togglePlay() }
            case "next": next()
            case "prev": previous()
            case "seek": seek(at)
            default: break
            }
        }
        w.attachHidden()
        w.load(id, at: from)
        Task {
            try? await Task.sleep(for: .seconds(30))
            guard token == loadToken, !began else { return }
            stopWeb()
            fail(token, L("재생할 수 없는 곡이에요", "This song can't be played"))
        }
    }

    private func stopWeb() { usingWeb = false; web?.stop() }

    private func fail(_ token: Int, _ msg: String) {
        guard token == loadToken else { return }
        Diag.log("fail: \(msg)")
        isLoading = false; error = msg
        // 못 찾은 곡은 건너뛴다
        Task { try? await Task.sleep(for: .seconds(1.5)); if token == loadToken, queue.count > 1 { next() } }
    }

    private func streamURL(_ id: String) async -> URL? {
        if let (u, d) = urlCache[id], Date().timeIntervalSince(d) < 3 * 3600 { return u }
        // HLS 소리가 훨씬 빨리 시작한다 (길이도 정확). 없거나 4초 넘게 걸리면 m4a 직접 주소.
        var got = await withTimeout(4, { await InnerTube.hlsAudio(videoID: id) }) ?? nil
        if got == nil { got = await InnerTube.audioURL(videoID: id) }
        guard let u = got else { return nil }
        urlCache[id] = (u, Date())
        return u
    }

    /// 8초 안에 준비가 안 되거나 실패하면 다른 주소(m4a)로, 그것도 안 되면 주소를 새로 받아 튼다
    private func guardStream(_ item: AVPlayerItem, id: String, token: Int, tries: Int = 0) {
        Task {
            let began = Date()
            while item.status != .readyToPlay, item.status != .failed, Date().timeIntervalSince(began) < 8 {
                try? await Task.sleep(for: .milliseconds(250))
                guard token == loadToken, av.currentItem === item else { return }
            }
            guard item.status != .readyToPlay, token == loadToken, av.currentItem === item, tries < 2 else { return }
            var alt = tries == 0 ? InnerTube.alternateAudio(videoID: id, excluding: (item.asset as? AVURLAsset)?.url) : nil
            if alt == nil { urlCache[id] = nil; alt = await streamURL(id) }
            guard token == loadToken, av.currentItem === item else { return }
            guard let alt else {
                if await YTAccount.hasSession() { if token == loadToken { startWeb(id, token: token) }; return }
                return fail(token, L("재생할 수 없는 곡이에요", "This song can't be played"))
            }
            urlCache[id] = (alt, Date())
            let at = av.currentTime()
            let next = AVPlayerItem(url: alt)
            av.replaceCurrentItem(with: next)
            if at.seconds.isFinite, at.seconds > 0.5 { await av.seek(to: at) }
            if isPlaying { av.play() }
            guardStream(next, id: id, token: token, tries: tries + 1)
        }
    }

    private func prefetchNext() {
        guard index + 1 < queue.count else { return }
        let n = queue[index + 1]
        Task {
            guard let r = await Store.shared.resolve(n) else { return }
            _ = await streamURL(r.id)
        }
    }

    private func withTimeout<T: Sendable>(_ s: Double, _ op: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { g in
            g.addTask { await op() }
            g.addTask { try? await Task.sleep(for: .seconds(s)); return nil }
            let r = await g.next() ?? nil
            g.cancelAll()
            return r
        }
    }

    // MARK: 가사

    func reloadLyrics() {
        lyrics = nil; translation = [:]
        fetchLyrics()
    }

    private func fetchLyrics() {
        guard let t = current, !t.id.hasPrefix("sp:") else { return }
        let token = loadToken
        lyricsLoading = true
        Task {
            var r = await Lyrics.fetch(for: t)
            // VPN 이 잠깐 느리면 있는 가사도 빈손으로 온다 → 두 번 더 찾아 본다
            for wait in [2, 6] where r.synced.isEmpty && r.plain == nil {
                try? await Task.sleep(for: .seconds(wait))
                guard token == loadToken, current?.id == t.id else { return }
                r = await Lyrics.fetch(for: t)
            }
            guard token == loadToken, current?.id == t.id else { return }
            lyrics = r; lyricsLoading = false
            guard !r.synced.isEmpty else { return }
            let tr = await LyricsTranslator.translate(trackID: t.id, lines: r.synced)
            guard token == loadToken else { return }
            translation = tr.lines
        }
    }

    // MARK: 잠금 화면 · 제어 센터

    private func setupRemote() {
        let c = MPRemoteCommandCenter.shared()
        defer { VideoRemote.install() }
        c.playCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { if VideoRemote.handle(.play) { return }; if self?.isPaused == true { self?.togglePlay() } }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { if VideoRemote.handle(.pause) { return }; if self?.isPaused == false { self?.togglePlay() } }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { if VideoRemote.handle(.toggle) { return }; self?.togglePlay() }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.next() }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.previous() }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { MainActor.assumeIsolated { if !VideoRemote.handle(.seek(e.positionTime)) { self?.seek(e.positionTime) } } }
            return .success
        }
    }

    @ObservationIgnored private var artworkID: String?
    @ObservationIgnored private var artwork: MPMediaItemArtwork?

    func refreshNowPlaying() { updateNowPlaying() }

    private func updateNowPlaying() {
        if VideoRemote.active { return }
        guard let t = current else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if artworkID == t.id, let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        guard artworkID != t.id else { return }
        artworkID = t.id; artwork = nil
        let url = Store.shared.artURL(t, large: true)
        Task.detached {
            guard let (d, _) = try? await URLSession.shared.data(from: url), var img = UIImage(data: d) else { return }
            // 잠금 화면에도 검은 띠 없이 가운데 정사각형만
            if url.lastPathComponent == "hqdefault.jpg", let cg = img.cgImage {
                let side = cg.height * 3 / 4
                if let c = cg.cropping(to: CGRect(x: (cg.width - side) / 2, y: (cg.height - side) / 2, width: side, height: side)) { img = UIImage(cgImage: c) }
            }
            let square = img
            let aw = MPMediaItemArtwork(boundsSize: square.size) { _ in square }
            await MainActor.run {
                guard self.artworkID == t.id else { return }
                self.artwork = aw
                var i = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                i[MPMediaItemPropertyArtwork] = aw
                MPNowPlayingInfoCenter.default().nowPlayingInfo = i
            }
        }
    }
}
