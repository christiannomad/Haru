import AppKit
import AVFoundation
import MediaPlayer
import Observation

enum RepeatMode: CaseIterable {
    case off, all, one
    var symbol: String { self == .one ? "repeat.1" : "repeat" }
}

enum PlaybackMode: String, CaseIterable, Identifiable {
    case audio = "노래"
    case video = "동영상"
    var id: String { rawValue }
}

@MainActor @Observable
final class Player {
    var queue: [Track] = []
    var index: Int?
    var isPlaying = false
    /// 가사 단어 하이라이트용: 관찰하지 않고 바로 읽는 정확한 재생 위치
    func preciseTime() -> Double {
        let t = avPlayer.currentTime().seconds
        return t.isFinite ? t : currentTime
    }
    var isLoading = false
    var currentTime: Double = 0
    var duration: Double = 0
    var errorMessage: String?
    var repeatMode: RepeatMode = .all
    var volume: Float = 0.8 { didSet { avPlayer.volume = volume } }
    var muted = false { didSet { avPlayer.isMuted = muted } }
    /// 영상만 화면 가득 (창 전체 화면 + 다른 UI 숨김)
    var videoFullscreen = false

    func toggleVideoFullscreen() {
        let win = NSApp.windows.first { $0.canBecomeMain && $0.isVisible }
        let windowFull = win?.styleMask.contains(.fullScreen) ?? false
        if videoFullscreen {
            videoFullscreen = false
            if windowFull { win?.toggleFullScreen(nil) }
        } else {
            videoFullscreen = true
            if !windowFull { win?.toggleFullScreen(nil) }
        }
    }

    func toggleCaptions() {
        guard let subs = video?.subtitles, !subs.isEmpty else { return }
        if subtitle != nil { subtitle = nil }
        else { subtitle = subs.first { $0.id.hasPrefix("ko") || $0.id == "auto-ko" } ?? subs.first }
    }
    var lyrics = LyricsResult()
    var lyricsLoading = false
    /// 가사 줄 id → 번역 (한국 노래는 영어, 해외 노래는 한국어)
    var translations: [Int: String] = [:]
    var translationNote: String?
    /// 지금 가사가 어느 곡 것인지 (뮤비 → 공식 음원으로 바뀔 때 가사를 넘겨받으려고)
    @ObservationIgnored private var lyricsFor: Track?
    @ObservationIgnored private var swappedFrom: Track?
    /// 재생 중인 음원 형식 (예: "AAC 128 kbps")
    var streamInfo: String?

    /// 유튜브 스트림 주소의 itag 로 코덱·비트레이트를 알아낸다
    static func describeStream(_ url: URL) -> String? {
        if url.isFileURL { return "AAC · 저장된 파일" }
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let itag = q.first { $0.name == "itag" }?.value ?? url.path.components(separatedBy: "/itag/").dropFirst().first?.components(separatedBy: "/").first
        switch itag {
        case "139", "233": return "AAC 48 kbps"
        case "140", "234": return "AAC 128 kbps"
        case "141": return "AAC 256 kbps"
        case "249": return "Opus 50 kbps"
        case "250": return "Opus 70 kbps"
        case "251": return "Opus 160 kbps"
        case "774": return "Opus 256 kbps"
        default:
            let mime = q.first { $0.name == "mime" }?.value ?? ""
            return mime.contains("mp4") ? "AAC" : mime.contains("webm") ? "Opus" : nil
        }
    }

    // 동영상
    var mode: PlaybackMode = .audio
    /// 재생 화면 오른쪽 패널 (다음 트랙 / 가사)
    var sidePanel: SidePanel = .upNext
    /// 재생 화면에서 대기열 패널 열기/닫기 요청 (단축키 c). 값이 바뀔 때마다 한 번 토글
    var queueToggleRequest = 0
    var video: VideoInfo?
    var videoLoading = false
    var videoError: String?
    /// nil = 자동
    var quality: Int? { didSet { if quality != oldValue { applyQuality() } } }
    var subtitle: SubtitleOption? { didSet { loadSubtitle() } }
    var cues: [Cue] = []
    var currentCaption: String? {
        guard subtitle != nil else { return nil }
        return cues.last(where: { $0.start <= currentTime && currentTime < $0.end })?.text
    }

    @ObservationIgnored let avPlayer = AVPlayer()
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var officialChecked = Set<String>()
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var inflight: [String: Task<URL, Error>] = [:]
    @ObservationIgnored private var loadToken = UUID()
    @ObservationIgnored private var artwork: MPMediaItemArtwork?
    @ObservationIgnored private var videoCache: [String: VideoInfo] = [:]
    @ObservationIgnored private let library: Library

    var current: Track? {
        guard let i = index, queue.indices.contains(i) else { return nil }
        return queue[i]
    }

    init(library: Library) {
        self.library = library
        avPlayer.volume = volume
        // 버퍼가 조금만 차도 바로 재생을 시작한다 (첫 소리까지 대기 단축).
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 복원만 해 두고 아직 안 튼 상태면 화면의 위치를 0으로 덮어쓰지 않는다
                if self.resumeIndex != nil, self.avPlayer.currentItem == nil || self.preparedAt != nil { return }
                self.currentTime = t.seconds.isFinite ? t.seconds : 0
                self.checkTrueEnd()
                if Date().timeIntervalSince(self.lastSessionSave) > 5 { self.saveSession() }
                if self.videoSession, self.mode == .video, self.avPlayer.rate > 0, let c = self.current,
                   Date().timeIntervalSince(self.lastVideoResumeSave) > 3 {
                    self.lastVideoResumeSave = Date()
                    VideoResume.save(c.id, time: self.currentTime, duration: self.duration)
                }
            }
        }
        setupRemoteCommands()
        CaptionLyrics.playerBusy = { [weak self] in self?.isLoading ?? false }
        InnerTube.prewarm()
        avPlayer.appliesMediaSelectionCriteriaAutomatically = false   // 영상 음성은 원본으로 (AI 더빙 X)
        // VPN·와이파이가 바뀌면 받아 둔 재생 주소는 못 쓴다
        NotificationCenter.default.addObserver(forName: InnerTube.networkChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.streamCache.removeAll()
                self?.videoCache.removeAll()
                YTDLP.innerDirectBad = false
            }
        }
        restoreSession()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveVideoResume(); self?.saveSession() }
        }
        // 버퍼링으로 멈추면(특히 HLS 영상) 재생 중이어야 할 때 다시 튼다.
        statusObserver = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isBuffering = p.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    if p.timeControlStatus == .paused, self.isPlaying, !self.isLoading,
                       let item = p.currentItem, item.status == .readyToPlay,
                       item.currentTime().seconds < item.duration.seconds - 0.5 || !item.duration.seconds.isFinite {
                        p.play()
                    }
                }
            }
        }
    }

    var isBuffering = false
    @ObservationIgnored private var statusObserver: NSKeyValueObservation?

    // MARK: 대기열

    func play(_ tracks: [Track], startAt i: Int) {
        guard tracks.indices.contains(i) else { return }
        resumeIndex = nil
        saveVideoResume()
        if videoSession {
            // 유튜브 영상을 보다가 음악으로 돌아오면 다시 노래 모드로
            videoSession = false
            if mode == .video { mode = .audio }
        }
        if shuffleOn {
            // 셔플 켜진 채로 목록을 틀면: 고른 곡을 맨 앞에, 나머지는 섞어서
            unshuffled = tracks
            var rest = tracks
            let first = rest.remove(at: i)
            queue = [first] + rest.shuffled()
            load(index: 0)
        } else {
            unshuffled = nil
            queue = tracks
            load(index: i)
        }
    }

    // MARK: 셔플

    var shuffleOn = UserDefaults.standard.bool(forKey: "shuffleOn") {
        didSet { UserDefaults.standard.set(shuffleOn, forKey: "shuffleOn") }
    }
    /// 셔플 전 원래 순서 (셔플을 끄면 이 순서로 되돌린다)
    @ObservationIgnored private var unshuffled: [Track]?

    /// 지금 곡은 그대로 두고 다음 곡들만 섞는다 / 끄면 원래 순서로 (지금 곡 위치에서 이어서)
    func toggleShuffle() {
        shuffleOn.toggle()
        guard let i = index, queue.indices.contains(i) else { return }
        let cur = queue[i]
        if shuffleOn {
            unshuffled = queue
            var rest = queue
            rest.remove(at: i)
            queue = [cur] + rest.shuffled()
            index = 0
        } else if let orig = unshuffled {
            // 셔플 중에 대기열에 추가된 곡은 뒤에 붙인다
            let known = Set(orig.map(\.id))
            let restored = orig + queue.filter { !known.contains($0.id) }
            queue = restored
            index = restored.firstIndex { $0.id == cur.id } ?? 0
            unshuffled = nil
        }
    }

    /// YouTube 탭에서 영상 재생: 영상 모드로 열고, 음악 기록(최근 재생·믹스·아티스트)에는 남기지 않는다.
    var videoSession = false
    @ObservationIgnored private var lastVideoResumeSave = Date.distantPast
    /// 값이 바뀌면 메인 창이 재생 화면을 연다
    var openNowPlayingRequest = 0

    func playVideos(_ tracks: [Track], startAt i: Int) {
        guard tracks.indices.contains(i) else { return }
        videoSession = true
        mode = .video
        queue = tracks
        load(index: i)
        openNowPlayingRequest += 1
    }

    func playNext(_ t: Track) {
        guard let i = index else { play([t], startAt: 0); return }
        queue.insert(t, at: i + 1)
        prefetch(t)
    }

    func addToQueue(_ t: Track) {
        if index == nil { play([t], startAt: 0); return }
        queue.append(t)
    }

    func removeFromQueue(at offset: Int) {
        guard queue.indices.contains(offset), offset != index else { return }
        queue.remove(at: offset)
        if let i = index, offset < i { index = i - 1 }
    }

    func jump(to i: Int) { load(index: i) }

    /// 대기열 끌어서 순서 바꾸기 (지금 곡은 계속 재생)
    func moveInQueue(from: IndexSet, to: Int) {
        var order = Array(queue.indices)
        order.move(fromOffsets: from, toOffset: to)
        let playing = index
        queue = order.map { queue[$0] }
        index = playing.flatMap { order.firstIndex(of: $0) }
    }

    /// 마지막 곡을 틀면 비슷한 곡을 미리 이어 붙인다 (노래만, 반복이 꺼져 있을 때)
    private func extendQueueIfNeeded() {
        guard !videoSession, repeatMode == .off, !extending, let i = index, i == queue.count - 1,
              queue[i].id.count == 11 else { return }
        let seed = queue[i].id
        extending = true
        Task {
            let similar = await InnerTube.similarTracks(videoID: seed)
            extending = false
            // 그 사이에 다른 목록을 틀었으면 붙이지 않는다
            guard !videoSession, queue.last?.id == seed else { return }
            let have = Set(queue.map(\.id))
            queue.append(contentsOf: similar.filter { !have.contains($0.id) })
        }
    }
    @ObservationIgnored private var extending = false

    /// 검색 결과 등에서 아티스트 이름이 나중에 채워졌을 때 대기열에도 반영
    func updateArtist(id: String, artist: String) {
        for i in queue.indices where queue[i].id == id && queue[i].artist.isEmpty { queue[i].artist = artist }
    }

    // MARK: 재생 제어

    func togglePlay() {
        guard current != nil else { return }
        // 앱을 다시 켠 직후, 소리를 미리 받아 둔 경우: 바로 재생
        if let at = preparedAt, let i = index, let item = avPlayer.currentItem, let track = current {
            preparedAt = nil
            // 주소가 오래됐거나 실패했으면 새로 받는다
            if item.status == .failed || Date().timeIntervalSince(at) > 3600 {
                streamCache[track.id] = nil
                load(index: i)
                return
            }
            resumeIndex = nil
            avPlayer.play(); isPlaying = true
            guardAudio(item, track: track, token: loadToken, startAt: resumeTime, attempt: 0)
            updateNowPlaying()
            return
        }
        if avPlayer.currentItem == nil, let i = index, resumeIndex == i {
            // 불러오는 중에 또 눌러도 취소되거나 처음부터 다시 받지 않는다
            if !isLoading { load(index: i) }
            return
        }
        if isPlaying { avPlayer.pause(); isPlaying = false; saveVideoResume() }
        else { avPlayer.play(); isPlaying = true }
        updateNowPlaying()
    }

    func next(auto: Bool = false) {
        guard let i = index, !queue.isEmpty else { return }
        if auto && repeatMode == .one { seek(to: 0); avPlayer.play(); return }
        resumeIndex = nil
        if i + 1 < queue.count { load(index: i + 1) }
        else if repeatMode != .off { load(index: 0) }
        else if auto { isPlaying = false; updateNowPlaying() }
    }

    func previous() {
        guard let i = index else { return }
        if currentTime > 3 || i == 0 { seek(to: 0) } else { resumeIndex = nil; load(index: i - 1) }
    }

    func seek(to t: Double) {
        if avPlayer.currentItem == nil || preparedAt != nil, resumeIndex == index {
            resumeTime = max(0, t); currentTime = max(0, t); saveSession()
            if preparedAt != nil { avPlayer.seek(to: CMTime(seconds: resumeTime, preferredTimescale: 600)) }
            return
        }
        endHandledFor = nil
        lastProgress = (max(0, t), Date())
        avPlayer.seek(to: CMTime(seconds: max(0, t), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = max(0, t)
        updateNowPlaying()
    }

    func cycleRepeat() {
        let all = RepeatMode.allCases
        repeatMode = all[(all.firstIndex(of: repeatMode)! + 1) % all.count]
    }

    // MARK: 노래 ↔ 동영상

    func setMode(_ m: PlaybackMode) {
        guard m != mode else { return }
        mode = m
        guard let track = current else { return }
        let resume = currentTime
        if m == .video {
            startVideo(for: track, at: resume)
        } else {
            subtitle = nil
            startAudio(for: track, at: resume)
        }
    }

    // MARK: 곡 길이 보정
    // 스트리밍 m4a는 AVPlayer가 길이를 두 배 가까이로 잘못 읽는 경우가 있다(예: 3:11 곡이 6:21).
    // 그러면 곡이 끝나도 "끝" 알림이 안 와서 다음 곡으로 안 넘어간다.
    // YouTube가 알려 준 실제 길이를 기준으로 표시하고, 그 시간이 지나면 직접 다음 곡으로 넘긴다.
    @ObservationIgnored private var lastProgress: (time: Double, at: Date) = (0, .distantPast)
    @ObservationIgnored private var endHandledFor: String?

    private func checkTrueEnd() {
        let itemDur = avPlayer.currentItem?.duration.seconds ?? .nan
        let known = (mode == .audio) ? (current?.duration ?? 0) : 0
        if known > 0, !itemDur.isFinite || abs(itemDur - known) > 3 {
            duration = known
        } else if itemDur.isFinite, itemDur > 0 {
            duration = itemDur
        }
        // 멈춰 있는 시간 추적 (끝에서 데이터가 끊겨 멈춘 경우)
        if abs(currentTime - lastProgress.time) > 0.05 { lastProgress = (currentTime, Date()) }
        guard isPlaying, !isLoading, let id = current?.id, endHandledFor != id, known > 0 else { return }
        let pastEnd = currentTime >= known - 0.25 && (!itemDur.isFinite || itemDur > known + 3)
        let stuckAtEnd = currentTime >= known - 6 && Date().timeIntervalSince(lastProgress.at) > 3
        if pastEnd || stuckAtEnd {
            endHandledFor = id
            next(auto: true)
        }
    }

    // MARK: 로딩

    /// 지금 보던 유튜브 영상 위치를 바로 저장 (다른 영상으로 넘어가거나 멈출 때)
    func saveVideoResume() {
        guard videoSession, mode == .video, let c = current, avPlayer.currentItem != nil else { return }
        VideoResume.save(c.id, time: currentTime, duration: duration)
        lastVideoResumeSave = Date()
    }

    private func load(index i: Int) {
        saveVideoResume()
        let track = queue[i]
        endHandledFor = nil
        lastProgress = (0, Date())
        index = i
        errorMessage = nil
        videoError = nil
        preparedAt = nil
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        currentTime = 0
        duration = track.duration ?? 0
        isPlaying = false
        if videoSession { library.addVideoRecent(track) } else { library.addRecent(track) }
        artwork = nil
        video = nil
        subtitle = nil
        cues = []
        quality = nil
        updateNowPlaying()
        loadArtwork(for: track)

        // 뮤비·가사 영상 등은 원곡과 길이가 달라서(인트로·아웃트로) 공식 음원으로 바꿔 튼다.
        if mode == .audio, !track.isArtTrack, AppPaths.audioFile(for: track.id) == nil, !officialChecked.contains(track.id),
           noOfficial.contains(track.id) {
            officialChecked.insert(track.id)          // 공식 음원 없음으로 기억된 곡: 검색 없이 바로
        }
        if mode == .audio, !track.isArtTrack, AppPaths.audioFile(for: track.id) == nil, !officialChecked.contains(track.id),
           let off = officialMap[track.id] {
            officialChecked.insert(track.id)          // 기억해 둔 공식 음원으로 바로 교체
            officialChecked.insert(off.id)
            ArtworkLoader.shared.carryAlbumArt(from: track.id, to: off.id)
            loadLyrics(for: track)
            swappedFrom = track
            queue[i] = off
            load(index: i)
            return
        }
        if mode == .audio, !track.isArtTrack, AppPaths.audioFile(for: track.id) == nil, !officialChecked.contains(track.id) {
            officialChecked.insert(track.id)
            // 공식 음원을 찾는 동안 원래 곡 주소도 같이 받아 둔다 (못 찾으면 바로 재생)
            Task { _ = try? await self.streamURL(for: track) }
            isLoading = true
            loadLyrics(for: track)
            Task {
                var off = DiscoverCache.shared.cachedOfficial(for: track)
                if off == nil {
                    off = await YTDLP.officialAudio(for: track)
                    self.rememberOfficial(track, off)
                    // 찾았으면 공식 음원 주소를 바로 받기 시작
                    if let off { Task { _ = try? await self.streamURL(for: off) } }
                }
                if off == nil, !track.artist.isEmpty {
                    // 검색에 안 걸리면 그 가수 공식 음원 목록을 뒤에서 받아 둔다 (다음 재생부터 맞는 음원으로)
                    let name = track.artist
                    Task { if let a = await DiscoverCache.shared.artist(name) { _ = await DiscoverCache.shared.officialSongs(a) } }
                }
                guard self.index == i, self.queue.indices.contains(i), self.queue[i].id == track.id else { return }
                if let off {
                    self.officialChecked.insert(off.id)
                    ArtworkLoader.shared.carryAlbumArt(from: track.id, to: off.id)
                    self.queue[i] = off
                    self.swappedFrom = track
                }
                self.load(index: i)
            }
            return
        }

        let carry = swappedFrom
        swappedFrom = nil
        Task {
            // "Release - Topic" 처럼 아티스트를 모르면 먼저 알아낸다 (가사·뮤비 찾기에 필요).
            var t = track
            if t.artist.isEmpty, t.isArtTrack {
                await YTDLP.fetchArtists(ids: [t.id]) { map in
                    if let a = map[t.id] { t.artist = a }
                }
                if !t.artist.isEmpty, self.current?.id == t.id, let i = self.index {
                    self.queue[i].artist = t.artist
                    if !self.videoSession { self.library.addRecent(self.queue[i]) }
                    self.extendQueueIfNeeded()
                    self.loadArtwork(for: self.queue[i])
                    self.updateNowPlaying()
                }
            }
            self.loadLyrics(for: t, carry: carry)
        }

        var start: Double = 0
        if resumeIndex == i { start = resumeTime; resumeIndex = nil }
        else if videoSession, mode == .video, let p = VideoResume.position(track.id) { start = p }   // 유튜브 영상: 보던 곳부터
        if mode == .video { startVideo(for: track, at: start) } else { startAudio(for: track, at: start) }
        saveSession()
    }

    // MARK: 이어 듣기 (앱을 껐다 켜도 대기열·곡·위치 그대로)

    private struct Session: Codable {
        var queue: [Track]
        var index: Int
        var time: Double
        var video: Bool?
    }
    private static let sessionFile = AppPaths.support.appendingPathComponent("session.json")
    @ObservationIgnored private var resumeIndex: Int?
    @ObservationIgnored private var resumeTime: Double = 0
    /// 지난번 곡을 멈춘 채 미리 올려 둔 시각 (재생을 누르면 nil)
    @ObservationIgnored private var preparedAt: Date?

    /// 앱을 켜자마자 지난번 곡의 소리를 멈춘 상태로 올려 둔다 → 첫 번째 누름에 바로 재생
    private func prepare(_ i: Int, _ track: Track) {
        Task {
            let url: URL
            if let file = AppPaths.audioFile(for: track.id) { url = file }
            else if let u = try? await self.streamURL(for: track) { url = u }
            else { return }
            guard self.resumeIndex == i, self.index == i, self.current?.id == track.id,
                  self.avPlayer.currentItem == nil, !self.isLoading else { return }
            self.streamInfo = Self.describeStream(url)
            self.preparedAt = Date()
            self.setItem(AVPlayerItem(url: url), at: self.resumeTime, play: false)
        }
    }
    @ObservationIgnored private var lastSessionSave = Date.distantPast

    func saveSession() {
        guard let i = index, queue.indices.contains(i) else { return }
        lastSessionSave = Date()
        let t = avPlayer.currentItem == nil || preparedAt != nil ? (resumeIndex == i ? resumeTime : 0) : currentTime
        let s = Session(queue: queue, index: i, time: t, video: videoSession && mode == .video)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: Self.sessionFile, options: .atomic) }
    }

    /// 지난번 곡을 멈춘 상태로 띄워 둔다 (스트림은 재생을 누를 때 받는다)
    private func restoreSession() {
        guard let d = try? Data(contentsOf: Self.sessionFile),
              let s = try? JSONDecoder().decode(Session.self, from: d),
              s.queue.indices.contains(s.index) else { return }
        queue = s.queue
        index = s.index
        if s.video == true { videoSession = true; mode = .video }   // 영상을 보던 중이었으면 영상으로
        let track = s.queue[s.index]
        resumeIndex = s.index
        resumeTime = s.time
        currentTime = s.time
        duration = track.duration ?? 0
        loadArtwork(for: track)
        loadLyrics(for: track)
        updateNowPlaying()
        if mode == .audio { prepare(s.index, track) }
    }

    private func startAudio(for track: Track, at time: Double) {
        isLoading = true
        let token = UUID()
        loadToken = token
        let tr = TimingLog.Trace(kind: "audio", id: track.id, note: "title=\(track.title)")
        Task {
            do {
                // 저장된 곡은 파일로, 아니면 스트리밍 (자동 저장은 하지 않는다. 저장 버튼을 누른 곡만 파일로 받는다)
                let url: URL
                if let file = AppPaths.audioFile(for: track.id) {
                    url = file
                    tr.src = "file"
                } else {
                    url = try await self.streamURL(for: track, trace: tr)
                }
                tr.lap("resolve")
                guard token == self.loadToken else { tr.finish("superseded"); return }
                self.streamInfo = Self.describeStream(url)
                let audioItem = AVPlayerItem(url: url)
                self.setItem(audioItem, at: time)
                TimingLog.watch(audioItem, player: self.avPlayer, trace: tr, startAt: time)
                self.guardAudio(audioItem, track: track, token: token, startAt: time, attempt: 0, fromInner: tr.src == "inner")
                // 다음 두 곡을 미리 준비 (공식 음원 결정까지)
                if let i = self.index {
                    for n in (i + 1)...(i + 2) where self.queue.indices.contains(n) { self.warm(self.queue[n]) }
                }
            } catch {
                tr.mark("resolve error: \(error.localizedDescription)")
                tr.finish("error")
                guard token == self.loadToken else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 소리가 안 나오고 멈춰 있으면 (6초 안에 못 틀기 / 재생 중 5초 넘게 버퍼 없음 / 실패)
    /// 캐시를 버리고 다른 후보·새 주소로 바꿔 이어서 튼다 (최대 2번).
    private func guardAudio(_ item: AVPlayerItem, track: Track, token: UUID, startAt: Double, attempt: Int, fromInner: Bool = false) {
        Task { @MainActor in
            let began = Date()
            var emptySince: Date?
            var reason: String?
            while reason == nil {
                try? await Task.sleep(for: .milliseconds(250))
                guard token == self.loadToken, self.avPlayer.currentItem === item else { return }
                if item.status == .failed { reason = "failed: \(item.error?.localizedDescription ?? "?")" }
                else if item.status != .readyToPlay {
                    if Date().timeIntervalSince(began) > (fromInner ? 3.5 : 8) { reason = "not ready in \(fromInner ? "3.5" : "8")s" }
                } else if self.isPlaying, item.isPlaybackBufferEmpty, !item.isPlaybackLikelyToKeepUp {
                    emptySince = emptySince ?? Date()
                    if Date().timeIntervalSince(emptySince!) > 5 { reason = "buffer empty 5s" }
                } else { emptySince = nil }
            }
            guard attempt < 2, let reason else { return }
            TimingLog.write("[T] audio id=\(track.id) stall (\(reason)) → retry \(attempt + 1)")
            let bad = (item.asset as? AVURLAsset)?.url
            self.streamCache[track.id] = nil
            let pos = self.avPlayer.currentTime().seconds
            let resumeAt = pos.isFinite && pos > 0.5 ? pos : startAt
            let url: URL
            if fromInner { YTDLP.innerDirectBad = true; self.streamCache.removeAll() }   // 직접 주소는 안 열린다 → 이후 yt-dlp 주소만
            if !fromInner, bad?.isFileURL != true, let alt = InnerTube.alternateAudio(videoID: track.id, excluding: bad) {
                url = alt
            } else if let fresh = try? await YTDLP.streamURL(for: track) {
                url = fresh
            } else { return }
            guard token == self.loadToken, self.avPlayer.currentItem === item else { return }
            if item.status == .readyToPlay, item.isPlaybackLikelyToKeepUp {
                TimingLog.write("[T] audio id=\(track.id) 원래 주소가 살아나서 그대로 둠")
                self.guardAudio(item, track: track, token: token, startAt: resumeAt, attempt: attempt + 1)
                return
            }
            self.streamCache[track.id] = (url, Date())
            let next = AVPlayerItem(url: url)
            self.setItem(next, at: resumeAt)
            self.guardAudio(next, track: track, token: token, startAt: resumeAt, attempt: attempt + 1, fromInner: false)
        }
    }

    /// ⌘R: 스트림 주소를 새로 받아 지금 위치부터 다시 재생
    func reloadCurrent() {
        guard let i = index, queue.indices.contains(i) else { return }
        let t = queue[i]
        videoCache[t.id] = nil
        Self.mvMap[t.id] = nil; Self.saveMVMap()   // 잘못 고른 뮤비면 ⌘R 로 다시 고르게
        resumeIndex = i
        resumeTime = max(0, avPlayer.currentItem == nil ? resumeTime : currentTime)
        load(index: i)
    }

    /// 곡 id → 고른 뮤비 id (디스크에 기억)
    private static var mvMap: [String: String] = {
        guard let d = try? Data(contentsOf: AppPaths.support.appendingPathComponent("mv_map.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: d)) ?? [:]
    }()
    private static func saveMVMap() {
        if let d = try? JSONEncoder().encode(mvMap) { try? d.write(to: AppPaths.support.appendingPathComponent("mv_map.json"), options: .atomic) }
    }

    private func startVideo(for track: Track, at time: Double) {
        isLoading = true
        videoLoading = true
        videoError = nil
        let token = UUID()
        loadToken = token
        let tr = TimingLog.Trace(kind: "video", id: track.id, note: "title=\(track.title)")
        TimingLog.currentVideo = tr
        Task {
            do {
                var t = track
                if t.artist.isEmpty, let cur = self.current, cur.id == t.id { t.artist = cur.artist }
                var info: VideoInfo
                var needDetails = false
                if self.videoSession, let file = VideoDownloads.file(for: t.id) {
                    // 받아 둔 영상은 파일로 바로 (인터넷 없이)
                    info = VideoInfo(videoId: t.id, title: t.title, hlsURL: file, heights: [], subtitles: [])
                    tr.src = "file"
                } else if let cached = self.videoCache[t.id] {
                    info = cached
                } else {
                    // 뮤비 고르기(검색)는 한 번만: 곡마다 기억해 두면 다음부터 바로
                    // 유튜브 탭에서 고른 영상은 그 영상 그대로 튼다 (뮤비를 찾지 않는다)
                    var vid = self.videoSession ? t.id : Self.mvMap[t.id]
                    if vid == nil {
                        let t1 = CFAbsoluteTimeGetCurrent()
                        vid = await YTDLP.findMusicVideo(for: t)
                        tr.stage("findMusicVideo", ok: vid != nil, since: t1)
                        Self.mvMap[t.id] = vid
                        Self.saveMVMap()
                    } else { tr.mark("mv from memory vid=\(vid ?? "?")") }
                    guard token == self.loadToken, let vid else { tr.finish("superseded"); return }
                    let t2 = CFAbsoluteTimeGetCurrent()
                    if let q = await InnerTube.videoStream(videoID: vid) {
                        tr.stage("innertube-hls", ok: true, since: t2); tr.src = "innertube"
                        // 빠른 길: 주소만 받아 바로 재생. 화질 목록·자막은 재생 시작 뒤에 채운다.
                        info = VideoInfo(videoId: vid, title: q.title, hlsURL: q.hls, heights: [], subtitles: [])
                        needDetails = true
                    } else {
                        tr.stage("innertube-hls", ok: false, since: t2)
                        let t3 = CFAbsoluteTimeGetCurrent()
                        info = try await YTDLP.videoInfo(id: vid)
                        tr.stage("ytdlp-J", ok: true, since: t3); tr.src = "ytdlp"
                    }
                    self.videoCache[t.id] = info
                }
                if tr.src == "-" { tr.src = "cache" }
                if info.heights.isEmpty && info.subtitles.isEmpty && !info.hlsURL.isFileURL { needDetails = true }   // 미리 받아 둔 것: 화질·자막은 지금부터
                tr.lap("resolve")
                guard token == self.loadToken else { return }
                self.video = info
                self.videoLoading = false
                // 화질을 따로 고르지 않았으면(자동) 처음부터 최고화질로
                // (마스터 목록은 한 번만 받아서 재생 주소와 화질 목록을 같이 만든다)
                // 자동 화질은 원래 주소 그대로(AVPlayer 가 알아서 고른다 — 임시 목록은 오히려 안 열렸다).
                // 화질을 직접 골랐을 때만 목록을 고쳐 쓴다.
                var master: (url: URL, heights: [Int]) = (info.hlsURL, info.heights)
                if self.quality != nil && !info.hlsURL.isFileURL { master = await InnerTube.masterInfo(info.hlsURL, rewrite: true, maxHeight: self.quality) }
                else if needDetails { Task { @MainActor in
                    let m = await InnerTube.masterInfo(info.hlsURL, rewrite: false)
                    guard token == self.loadToken, let cur = self.video, cur.videoId == info.videoId, cur.heights.isEmpty else { return }
                    let v = VideoInfo(videoId: cur.videoId, title: cur.title, hlsURL: cur.hlsURL, heights: m.heights, subtitles: cur.subtitles)
                    self.video = v; self.videoCache[t.id] = v
                } }
                let src = master.url
                tr.lap("bestHLS")
                guard token == self.loadToken else { tr.finish("superseded"); return }
                _ = InnerTube.vp9OK   // 원래 주소(자동)로 틀 때도 VP9 를 켜 둔다
                let item = HLSMaster.shared.item(for: src)
                self.configure(item)
                Task { await InnerTube.applyTracks(item) }
                // 느린 인터넷에서도 빨리 시작: 처음만 360p 로, 자리 잡히면 풀어 준다
                if self.quality == nil { item.preferredMaximumResolution = CGSize(width: 641, height: 361) }
                // 음원과 뮤비는 길이가 다를 수 있어서, 다른 영상이면 처음부터 튼다.
                let startAt = info.videoId == t.id ? time : 0
                self.setItem(item, at: startAt)
                tr.lap("setItem")
                TimingLog.watch(item, player: self.avPlayer, trace: tr, startAt: startAt)
                if needDetails {
                    let vid = info.videoId, base = info
                    Task { @MainActor in
                        // 화질 목록은 바로(목록 파일만 읽으면 됨), 자막은 yt-dlp 가 한가할 때
                        let hs = master.heights.isEmpty ? base.heights : master.heights
                        guard token == self.loadToken, let cur = self.video, cur.videoId == vid else { return }
                        let v1 = VideoInfo(videoId: vid, title: cur.title, hlsURL: cur.hlsURL, heights: hs, subtitles: cur.subtitles)
                        self.video = v1; self.videoCache[t.id] = v1
                        try? await Task.sleep(for: .seconds(3))
                        guard token == self.loadToken, let full = try? await YTDLP.videoInfo(id: vid),
                              token == self.loadToken, let cur2 = self.video, cur2.videoId == vid else { return }
                        let v2 = VideoInfo(videoId: vid, title: cur2.title, hlsURL: cur2.hlsURL, heights: cur2.heights.isEmpty ? full.heights : cur2.heights, subtitles: full.subtitles)
                        self.video = v2; self.videoCache[t.id] = v2
                    }
                }
                // 20초 안에 안 열리면: 고쳐 만든 목록이었으면 원래 주소로, 그래도 안 되면 노래로
                self.guardVideo(item, plainURL: src != info.hlsURL ? info.hlsURL : nil, track: track, at: startAt, token: token)
                // 다음 곡 뮤비 주소를 미리 (영상 모드에서만, 동시에 2개까지)
                if let i = self.index {
                    for n in (i + 1)...(i + 2) where self.queue.indices.contains(n) { self.prefetchVideo(self.queue[n]) }
                }
            } catch {
                tr.mark("video error: \(error.localizedDescription)")
                tr.finish("error")
                guard token == self.loadToken else { return }
                self.videoLoading = false
                self.videoError = error.localizedDescription
                // 영상이 안 되면 노래로 계속 재생
                self.mode = .audio
                self.startAudio(for: track, at: time)
            }
        }
    }

    private func guardVideo(_ item: AVPlayerItem, plainURL: URL?, track: Track, at time: Double, token: UUID) {
        Task { @MainActor in
            for _ in 0..<80 {   // 최대 20초 (로딩이 진행 중이면 계속 기다린다)
                try? await Task.sleep(for: .milliseconds(250))
                guard token == self.loadToken, self.avPlayer.currentItem === item else { return }
                if item.status == .readyToPlay || !item.loadedTimeRanges.isEmpty { return }
                if item.status == .failed { break }
            }
            guard token == self.loadToken, self.avPlayer.currentItem === item, item.status != .readyToPlay else { return }
            if let plain = plainURL {
                TimingLog.write("[T] video id=\(track.id) not ready in 20s → 원래 주소로 다시")
                let p = AVPlayerItem(url: plain)
                self.configure(p)
                Task { await InnerTube.applyTracks(p) }
                self.setItem(p, at: time)
                self.guardVideo(p, plainURL: nil, track: track, at: time, token: token)
                return
            }
            TimingLog.write("[T] video id=\(track.id) not ready in 20s → 노래로 전환")
            self.videoLoading = false
            self.videoError = "영상을 불러오지 못해 노래로 재생해요."
            self.mode = .audio
            self.startAudio(for: track, at: time)
        }
    }

    /// 영상 시작 직후에만 짧게 버퍼링하고, 재생이 자리 잡히면 기본값으로 돌린다
    private func relaxVideoBuffering(_ item: AVPlayerItem) {
        Task { @MainActor in
            for _ in 0..<80 {   // 최대 20초
                try? await Task.sleep(for: .milliseconds(250))
                guard self.avPlayer.currentItem === item else { return }
                if item.status == .readyToPlay, self.avPlayer.currentTime().seconds > 2 { break }
            }
            guard self.avPlayer.currentItem === item else { return }
            item.preferredForwardBufferDuration = 0
            self.configure(item)
            self.avPlayer.automaticallyWaitsToMinimizeStalling = true
        }
    }

    @ObservationIgnored private var videoPrefetching = Set<String>()
    /// 다음 곡의 뮤비 주소를 미리 받아 둔다 (재생 시작이 빨라지게)
    private func prefetchVideo(_ t: Track) {
        guard mode == .video, videoCache[t.id] == nil, !videoPrefetching.contains(t.id), videoPrefetching.count < 2 else { return }
        videoPrefetching.insert(t.id)
        Task {
            defer { self.videoPrefetching.remove(t.id) }
            var vid = self.videoSession ? t.id : Self.mvMap[t.id]
            if vid == nil {
                vid = await YTDLP.findMusicVideo(for: t)
                Self.mvMap[t.id] = vid; Self.saveMVMap()
            }
            guard let vid, self.videoCache[t.id] == nil, let q = await InnerTube.videoStream(videoID: vid) else { return }
            self.videoCache[t.id] = VideoInfo(videoId: vid, title: q.title, hlsURL: q.hls, heights: [], subtitles: [])
        }
    }

    private func setItem(_ item: AVPlayerItem, at time: Double, play: Bool = true) {
        if let obs = endObserver { NotificationCenter.default.removeObserver(obs) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.next(auto: true) }
        }
        // 저장한 파일만 바로 시작. 스트리밍은 기다렸다 시작해야 한다
        // (기다리지 않게 하면 준비가 끝나도 0초에 멈춘 채 안 움직였다)
        if mode == .video {
            // 첫 프레임을 빨리: 2초만 버퍼링, 자리 잡히면 기본값으로
            avPlayer.automaticallyWaitsToMinimizeStalling = true
            item.preferredForwardBufferDuration = 2
            relaxVideoBuffering(item)
        } else {
            avPlayer.automaticallyWaitsToMinimizeStalling = (item.asset as? AVURLAsset)?.url.isFileURL != true
        }
        // 노래(파일·m4a)일 때 실제 소리 크기를 재서 아일랜드 막대에 쓴다
        if mode == .audio { Task { await AudioMeter.install(on: item) } }
        avPlayer.replaceCurrentItem(with: item)
        if time > 0.5 {
            avPlayer.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        }
        if play {
            avPlayer.play()
            isPlaying = true
        }
        isLoading = false
        updateNowPlaying()
    }

    private func configure(_ item: AVPlayerItem) {
        if let q = quality {
            item.preferredMaximumResolution = CGSize(width: q * 16 / 9 + 1, height: q + 1)
        } else {
            item.preferredMaximumResolution = .zero
        }
        item.preferredPeakBitRate = 0
    }

    /// 화질을 고르면 그 화질 목록으로 갈아끼운다 (최대 해상도 제한만으로는 위 화질로 안 올라간다)
    private func applyQuality() {
        guard mode == .video, avPlayer.currentItem != nil, let info = video else { return }
        let token = loadToken, want = quality
        Task { @MainActor in
            var src = info.hlsURL
            if let want { src = await InnerTube.masterInfo(info.hlsURL, rewrite: true, maxHeight: want).url }
            guard token == self.loadToken, want == self.quality, let old = self.avPlayer.currentItem else { return }
            let wasPlaying = self.isPlaying
            let at = old.currentTime().seconds
            let item = HLSMaster.shared.item(for: src)
            self.configure(item)
            Task { await InnerTube.applyTracks(item) }
            self.setItem(item, at: at.isFinite ? at : 0)
            if !wasPlaying { self.avPlayer.pause(); self.isPlaying = false; self.updateNowPlaying() }
        }
    }

    private func loadSubtitle() {
        cues = []
        guard let s = subtitle else { return }
        Task {
            let loaded = await YTDLP.loadCues(from: s.url)
            guard self.subtitle?.id == s.id else { return }
            self.cues = loaded
        }
    }

    private func audioFile(for track: Track) async throws -> URL {
        if let task = inflight[track.id] { return try await task.value }
        let task = Task { try await YTDLP.downloadAudio(for: track) }
        inflight[track.id] = task
        downloadingIDs.insert(track.id)
        defer { inflight[track.id] = nil; downloadingIDs.remove(track.id) }
        let url = try await task.value
        var saved = track
        if let cur = queue.first(where: { $0.id == track.id }) { saved = cur }
        library.markSaved(saved)
        return url
    }

    /// 지금 받는 중인 곡 (재생 바의 저장 버튼 표시용)
    var downloadingIDs: Set<String> = []

    func isDownloaded(_ t: Track) -> Bool {
        library.saved.contains { $0.id == t.id } || AppPaths.audioFile(for: t.id) != nil
    }

    /// 저장 버튼: 아직 없으면 받는다
    func download(_ t: Track) {
        guard !isDownloaded(t), !downloadingIDs.contains(t.id) else { return }
        Task { _ = try? await audioFile(for: t) }
    }

    /// 다음 곡은 재생 주소만 미리 받아 둔다 (파일로 저장하지 않음)
    @ObservationIgnored private var streamCache: [String: (url: URL, at: Date)] = [:]
    @ObservationIgnored private var streamTasks: [String: Task<URL, Error>] = [:]

    /// 스트림 주소 (캐시 → 받는 중이면 그걸 기다림 → 새로 받기)
    private func streamURL(for t: Track, trace: TimingLog.Trace? = nil) async throws -> URL {
        if let c = streamCache[t.id], Date().timeIntervalSince(c.at) < 3000 { trace?.src = "cache"; return c.url }
        if let task = streamTasks[t.id] { trace?.src = "inflight"; return try await task.value }
        let task = Task { try await YTDLP.streamURL(for: t, trace: trace) }
        streamTasks[t.id] = task
        defer { streamTasks[t.id] = nil }
        let u = try await task.value
        streamCache[t.id] = (u, Date())
        if streamCache.count > 60 { streamCache = streamCache.filter { Date().timeIntervalSince($0.value.at) < 3600 } }
        return u
    }

    // MARK: 미리 준비 (마우스를 올린 곡 · 다음 곡)

    /// 뮤비 → 공식 음원 결정을 디스크에 기억 (다음부터 검색 없이 바로)
    @ObservationIgnored private var officialMap: [String: Track] = {
        guard let d = try? Data(contentsOf: AppPaths.support.appendingPathComponent("official_swaps.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: Track].self, from: d)) ?? [:]
    }()
    @ObservationIgnored private var noOfficial: Set<String> = {
        // 공식 음원 찾기 규칙이 바뀌면 "공식 음원 없음" 기록을 한 번 비워 다시 찾게 한다
        let ver = 4
        if UserDefaults.standard.integer(forKey: "noOfficialAudioVersion") < ver {
            UserDefaults.standard.removeObject(forKey: "noOfficialAudio")
            UserDefaults.standard.set(ver, forKey: "noOfficialAudioVersion")
        }
        return Set(UserDefaults.standard.stringArray(forKey: "noOfficialAudio") ?? [])
    }()
    private func rememberOfficial(_ from: Track, _ to: Track?) {
        if let to {
            officialMap[from.id] = to
            if let d = try? JSONEncoder().encode(officialMap) { try? d.write(to: AppPaths.support.appendingPathComponent("official_swaps.json"), options: .atomic) }
        } else {
            noOfficial.insert(from.id)
            UserDefaults.standard.set(Array(noOfficial.suffix(3000)), forKey: "noOfficialAudio")
        }
    }
    @ObservationIgnored private var warming = Set<String>()

    /// 곡에 마우스를 올리면 불러 둔다 → 누르면 바로 재생 (동시에 3곡까지만)
    func warm(_ t: Track) {
        guard mode == .audio, AppPaths.audioFile(for: t.id) == nil, current?.id != t.id,
              !warming.contains(t.id), warming.count < 3 else { return }
        warming.insert(t.id)
        Task {
            defer { self.warming.remove(t.id) }
            var target = t
            if !t.isArtTrack, !self.noOfficial.contains(t.id) {
                if let off = self.officialMap[t.id] ?? DiscoverCache.shared.cachedOfficial(for: t) { target = off }
                else if let off = await YTDLP.officialAudio(for: t) { self.rememberOfficial(t, off); target = off }
                else { self.rememberOfficial(t, nil) }
            }
            _ = try? await self.streamURL(for: target)
        }
    }

    private func prefetch(_ t: Track) {
        guard AppPaths.audioFile(for: t.id) == nil else { return }
        if let c = streamCache[t.id], Date().timeIntervalSince(c.at) < 3000 { return }
        Task {
            guard let u = try? await YTDLP.streamURL(for: t) else { return }
            self.streamCache[t.id] = (u, Date())
            if self.streamCache.count > 50 { self.streamCache = self.streamCache.filter { Date().timeIntervalSince($0.value.at) < 3600 } }
        }
    }

    func reloadLyrics(for track: Track) { loadLyrics(for: track) }

    /// 같은 곡의 버전들(뮤비 → 공식 음원) id. 이 중 어느 쪽에서 가사를 찾든 화면에 쓴다.
    @ObservationIgnored private var lyricsGroup: Set<String> = []
    @ObservationIgnored private var lyricsPending = 0

    /// carry: 같은 곡의 다른 버전(뮤비 등)에서 이미 받았거나 받는 중인 가사를 이어 쓴다.
    /// 공식 음원 쪽에서 가사를 못 찾아도 뮤비 쪽 가사가 그대로 남는다.
    private func loadLyrics(for track: Track, carry: Track? = nil) {
        if let carry, lyricsGroup.contains(carry.id) {
            lyricsGroup.insert(track.id)
        } else {
            lyricsGroup = [track.id]
            lyricsPending = 0
            lyrics = LyricsResult()
            translations = [:]
            translationNote = nil
        }
        lyricsFor = track
        lyricsPending += 1
        lyricsLoading = lyrics.synced.isEmpty && lyrics.plain == nil
        Task {
            let result = await Lyrics.fetch(for: track)
            guard self.lyricsGroup.contains(track.id) else { return }
            self.lyricsPending -= 1
            let found = !result.synced.isEmpty || result.plain != nil
            let haveNone = self.lyrics.synced.isEmpty && self.lyrics.plain == nil
            // 지금 트는 버전의 가사가 최우선, 아니면 아직 아무것도 없을 때만
            if found && (track.id == self.current?.id || haveNone) {
                self.lyrics = result
                self.translations = [:]
                self.translateLyrics(trackID: track.id)
            }
            if found || self.lyricsPending <= 0 { self.lyricsLoading = false }
        }
    }

    private func translateLyrics(trackID: String) {
        let lines = lyrics.synced
        guard !lines.isEmpty else { return }
        Task {
            let r = await LyricsTranslator.translate(trackID: trackID, lines: lines)
            guard self.lyrics.synced == lines else { return }
            self.translations = r.lines
            self.translationNote = r.note
        }
    }

    private func loadArtwork(for track: Track) {
        Task {
            guard let image = await ArtworkLoader.shared.image(for: track, large: true),
                  self.current?.id == track.id else { return }
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlaying()
        }
    }

    // MARK: 미디어 키 · 제어 센터

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { if self?.isPlaying == false { self?.togglePlay() } }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { if self?.isPlaying == true { self?.togglePlay() } }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.togglePlay() }
            return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.next() }
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.previous() }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { self?.seek(to: e.positionTime) }
            return .success
        }
    }

    private func updateNowPlaying() {
        let center = MPNowPlayingInfoCenter.default()
        guard let t = current else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }
}
