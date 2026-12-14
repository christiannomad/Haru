import AppKit
import AVFoundation
import CoreAudio
import SwiftUI

/// MusicGlass 전용 터치바.
/// 기본: [앨범아트·제목·이퀄라이저] [⏮ ⏯ ⏭] [진행 바] [♡] [가사] [🔊]
/// 재생 화면에서 가사를 보고 있으면 지금 부르는 가사 한 줄, 영상이면 10초 이동·자막·전체 화면·화질,
/// 아티스트·앨범 페이지면 재생·셔플 버튼이 붙는다.
@MainActor
final class TouchBarController: NSObject, NSTouchBarDelegate {
    static let shared = TouchBarController()

    private var player: Player!
    private var library: Library!
    private let bar = NSTouchBar()

    // 메인 창(ContentView)이 알려 주는 상태
    var nowPlayingShown = false { didSet { refreshLayout() } }
    var openNowPlaying: () -> Void = {}
    var toggleLyrics: () -> Void = {}
    /// 아티스트·앨범 페이지에 들어가 있으면 그 곡들 (재생·셔플 버튼용)
    var pageTracks: [Track]? { didSet { refreshLayout() } }

    private enum ID {
        static let page = NSTouchBarItem.Identifier("mg.page")
        static let nowPlaying = NSTouchBarItem.Identifier("mg.nowPlaying")
        static let artOnly = NSTouchBarItem.Identifier("mg.artOnly")
        static let transport = NSTouchBarItem.Identifier("mg.transport")
        static let back10 = NSTouchBarItem.Identifier("mg.back10")
        static let fwd10 = NSTouchBarItem.Identifier("mg.fwd10")
        static let scrubber = NSTouchBarItem.Identifier("mg.scrubber")
        static let lyricLine = NSTouchBarItem.Identifier("mg.lyricLine")
        static let heart = NSTouchBarItem.Identifier("mg.heart")
        static let lyrics = NSTouchBarItem.Identifier("mg.lyrics")
        static let captions = NSTouchBarItem.Identifier("mg.captions")
        static let fullscreen = NSTouchBarItem.Identifier("mg.fullscreen")
        static let appVolume = NSTouchBarItem.Identifier("mg.appVolume")
        static let quality = NSTouchBarItem.Identifier("mg.quality")
        static let volume = NSTouchBarItem.Identifier("mg.volume")
        static let volumeSlider = NSTouchBarItem.Identifier("mg.volumeSlider")
        static let closePanel = NSTouchBarItem.Identifier("mg.closePanel")
        static let qualityChoices = NSTouchBarItem.Identifier("mg.qualityChoicesInline")
        static let miniNow = NSTouchBarItem.Identifier("mg.miniNow")
        static let miniLyric = NSTouchBarItem.Identifier("mg.miniLyric")
    }

    // 계속 갱신하는 뷰들
    private let artButton = NSButton()
    /// 가사 모드용: 제목 없이 앨범아트 + 이퀄라이저만
    private let artOnlyButton = NSButton()
    private let eqSmall = TouchBarEqualizer()
    private let eqMini = TouchBarEqualizer()
    private let eq = TouchBarEqualizer()
    private let playButton = NSButton()
    private let heartButton = NSButton()
    private let lyricTicker = LyricTicker()
    private let captionButton = NSButton()
    private var scrubberItem: NSSliderTouchBarItem?
    private var volumeSliderItem: NSSliderTouchBarItem?
    private var dragUntil = Date.distantPast
    private var lyricTime: Double?
    private var trackID: String?
    private var accent = NSColor.white
    private var timer: Timer?
    private var eqTimer: Timer?

    // 다른 앱을 쓰는 동안 보이는 작은 터치바: [앨범아트·제목] [가사 한 줄] + 오른쪽 시스템 버튼(밝기·음량 등)은 그대로
    private let miniBar = NSTouchBar()
    private let miniArt = NSButton()
    private let miniTitle = NSTextField(labelWithString: "")
    private let miniTicker = LyricTicker()
    private var miniShown = false
    private var pausedSince: Date?

    func setup(player: Player, library: Library) {
        guard self.player == nil else { return }
        self.player = player
        self.library = library
        bar.delegate = self
        refreshLayout()
        miniBar.delegate = self
        miniBar.defaultItemIdentifiers = [ID.miniNow, ID.miniLyric]

        // 메인 창이 생기거나 앞으로 오면 터치바를 붙인다 (아일랜드 패널은 제외)
        // 같은 터치바를 창과 전체 폭(시스템 모달) 두 곳에 붙이면 버튼 뷰가 한쪽에만 그려져 빈칸이 생긴다.
        // 전체 폭을 쓸 수 있으면 그쪽에만, 못 쓰면 창에 붙인다.
        if !Self.fullWidthSupported {
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { n in
                MainActor.assumeIsolated {
                    guard let w = n.object as? NSWindow, !(w is NSPanel) else { return }
                    if w.touchBar !== self.bar { w.touchBar = self.bar }
                }
            }
            for w in NSApp.windows where w.canBecomeMain && !(w is NSPanel) { w.touchBar = bar }
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.dismissMini(); self.presentFullWidth() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                self.dismissFullWidth()
                // 바로 띄우면 방금 내린 터치바와 겹쳐 무시될 때가 있어 잠깐 뒤에
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.updateMini() }
            }
        }
        if NSApp.isActive { presentFullWidth() }

        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { self.tick() }
        }
        eqTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            MainActor.assumeIsolated { self.eqTick() }
        }
    }

    // MARK: 배치

    private var lyricsMode: Bool {
        // 곡마다 가사 유무로 바뀌면 들쭉날쭉해서, "재생 화면 + 가사 탭"이면 항상 가사 칸을 둔다 (없으면 안내 문구)
        // 노래를 듣는 중이면 홈·검색 등 일반 화면에서도 가사 한 줄을 띄운다.
        // 재생 화면에서 '다음 트랙' 탭을 볼 때와 아티스트·앨범 페이지(재생·셔플 버튼 자리 필요)에서는 진행 바.
        guard player.mode == .audio, player.current != nil else { return false }
        if nowPlayingShown { return player.sidePanel == .lyrics }
        return pageTracks == nil
    }

    private func layout() -> [NSTouchBarItem.Identifier] {
        guard let player else { return [] }
        // 팝오버는 터치바 전체 모드에서 안 열려서, 음량·화질은 터치바 자체를 잠깐 바꿔 보여 준다
        switch inline {
        case .volume: return [ID.closePanel, ID.volumeSlider]
        case .quality: return [ID.closePanel, ID.qualityChoices, .flexibleSpace]
        case .none: break
        }
        var ids: [NSTouchBarItem.Identifier] = []
        if let t = pageTracks, !t.isEmpty, !nowPlayingShown { ids.append(ID.page) }
        if player.current == nil {
            return ids + [ID.nowPlaying, .flexibleSpace, ID.volume]
        }
        if player.mode == .video {
            ids += [ID.nowPlaying, ID.back10, ID.transport, ID.fwd10, ID.scrubber, ID.captions, ID.quality, ID.volume, ID.appVolume]
        } else if lyricsMode {
            ids += [ID.artOnly, ID.transport, ID.lyricLine, ID.heart, ID.lyrics, ID.volume, ID.appVolume]
        } else {
            ids += [ID.nowPlaying, ID.transport, ID.scrubber, ID.heart, ID.lyrics, ID.volume, ID.appVolume]
        }
        return ids
    }

    private func refreshLayout() {
        let ids = layout()
        if bar.defaultItemIdentifiers != ids { bar.defaultItemIdentifiers = ids }
    }

    // MARK: 항목 만들기

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        switch id {
        case ID.miniNow:
            miniArt.isBordered = false
            miniArt.imagePosition = .imageOnly
            miniArt.imageScaling = .scaleProportionallyDown
            miniArt.target = self
            miniArt.action = #selector(miniTapped)
            miniArtWidth = miniArt.widthAnchor.constraint(equalToConstant: artWidth)
            miniArtWidth?.isActive = true
            miniTitle.font = .systemFont(ofSize: 12, weight: .semibold)
            miniTitle.textColor = .white
            miniTitle.lineBreakMode = .byTruncatingTail
            miniTitle.cell?.wraps = true
            miniTitle.cell?.truncatesLastVisibleLine = true
            miniTitle.usesSingleLineMode = false
            // 제목이 길어도 가사 자리를 밀어내지 않게 폭을 고정
            miniTitleWidth = miniTitle.widthAnchor.constraint(equalToConstant: miniTitleSize)
            miniTitleWidth?.isActive = true
            miniTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            miniTitle.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let click = NSClickGestureRecognizer(target: self, action: #selector(miniTapped))
            click.allowedTouchTypes = .direct
            miniTitle.addGestureRecognizer(click)
            eqMini.widthAnchor.constraint(equalToConstant: 30).isActive = true
            eqMini.heightAnchor.constraint(equalToConstant: 22).isActive = true
            let item = custom(id, stack([miniArt, eqMini, miniTitle], spacing: 6))
            item.visibilityPriority = .high
            return item

        case ID.miniLyric:
            miniTicker.onTap = { [weak self] in self?.player.togglePlay() }
            miniTicker.onSwipe = { [weak self] d in self?.skip5(d) }
            miniTicker.widthAnchor.constraint(equalToConstant: Self.miniLyricWidth).isActive = true
            miniTicker.heightAnchor.constraint(equalToConstant: 30).isActive = true
            let item = custom(id, miniTicker)
            item.visibilityPriority = .high   // 자리가 모자라면 제목보다 가사를 남긴다
            return item

        case ID.page:
            let play = symbolButton("play.fill", title: "재생", #selector(pagePlay))
            let shuffle = symbolButton("shuffle", title: "셔플", #selector(pageShuffle))
            return custom(id, stack([play, shuffle], spacing: 6))

        case ID.nowPlaying:
            artButton.isBordered = false
            artButton.imagePosition = .imageLeading
            artButton.imageScaling = .scaleProportionallyDown
            artButton.lineBreakMode = .byTruncatingTail
            artButton.target = self
            artButton.action = #selector(openNowPlayingTapped)
            artButton.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
            eq.widthAnchor.constraint(equalToConstant: 36).isActive = true
            eq.heightAnchor.constraint(equalToConstant: 22).isActive = true
            let item = custom(id, stack([artButton, eq], spacing: 6))
            item.visibilityPriority = .high
            return item

        case ID.artOnly:
            artOnlyButton.isBordered = false
            artOnlyButton.imagePosition = .imageOnly
            artOnlyButton.target = self
            artOnlyButton.action = #selector(openNowPlayingTapped)
            artOnlyButton.widthAnchor.constraint(equalToConstant: 30).isActive = true
            eqSmall.widthAnchor.constraint(equalToConstant: 28).isActive = true
            eqSmall.heightAnchor.constraint(equalToConstant: 22).isActive = true
            let item = custom(id, stack([artOnlyButton, eqSmall], spacing: 4))
            item.visibilityPriority = .high
            return item

        case ID.transport:
            playButton.image = sym("play.fill")
            playButton.target = self
            playButton.action = #selector(togglePlay)
            playButton.bezelStyle = .rounded
            playButton.widthAnchor.constraint(equalToConstant: 52).isActive = true
            let prev = symbolButton("backward.fill", title: nil, #selector(prev))
            let next = symbolButton("forward.fill", title: nil, #selector(next))
            let item = custom(id, stack([prev, playButton, next], spacing: 4))
            item.visibilityPriority = .high
            return item

        case ID.back10:
            return custom(id, symbolButton("gobackward.10", title: nil, #selector(back10)))
        case ID.fwd10:
            return custom(id, symbolButton("goforward.10", title: nil, #selector(fwd10)))

        case ID.scrubber:
            let item = NSSliderTouchBarItem(identifier: id)
            item.slider.minValue = 0
            item.slider.maxValue = 1
            item.slider.isContinuous = true
            item.slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            item.target = self
            item.action = #selector(scrubbed(_:))
            item.visibilityPriority = .low
            scrubberItem = item
            return item

        case ID.lyricLine:
            lyricTicker.onTap = { [weak self] in self?.player.togglePlay() }
            lyricTicker.onSwipe = { [weak self] d in self?.skip5(d) }
            // 폭을 고정해서 가사가 길어도 하트·가사·음량 버튼이 밀려나지 않게 (대신 글자를 줄인다)
            lyricTicker.widthAnchor.constraint(equalToConstant: Self.lyricWidth).isActive = true
            lyricTicker.heightAnchor.constraint(equalToConstant: 30).isActive = true
            return custom(id, lyricTicker)

        case ID.heart:
            heartButton.target = self
            heartButton.action = #selector(toggleHeart)
            heartButton.image = sym("heart")
            heartButton.widthAnchor.constraint(equalToConstant: 46).isActive = true
            return custom(id, heartButton)

        case ID.lyrics:
            return custom(id, symbolButton("quote.bubble", title: nil, #selector(lyricsTapped)))

        case ID.captions:
            captionButton.image = sym("captions.bubble")
            captionButton.target = self
            captionButton.action = #selector(captionsTapped)
            captionButton.widthAnchor.constraint(equalToConstant: 46).isActive = true
            return custom(id, captionButton)

        case ID.fullscreen:
            return custom(id, symbolButton("arrow.up.left.and.arrow.down.right", title: nil, #selector(fullscreenTapped)))

        case ID.quality:
            return custom(id, symbolButton("slider.horizontal.3", title: nil, #selector(openQuality)))

        case ID.appVolume:
            // 앱 음량: 꾹 누른 채 좌우로 밀면 조절, 톡 누르면 음소거 (오른쪽 🔊 는 맥 시스템 음량)
            let v = TouchBarVolumeKnob()
            v.appStyle = true
            v.getVolume = { [weak self] in (self?.player.muted ?? false) ? 0 : Double(self?.player.volume ?? 0) }
            v.setVolume = { [weak self] x in self?.player.muted = false; self?.player.volume = Float(x) }
            v.onTap = { [weak self] in self?.player.muted.toggle() }
            return custom(id, v)

        case ID.volume:
            // 톡 누르면 음량 막대가 열리고, 꾹 누른 채 좌우로 밀면 그 자리에서 바로 음량 조절 (시스템 터치바처럼)
            let v = TouchBarVolumeKnob()
            v.getVolume = { SystemVolume.volume }
            v.setVolume = { x in SystemVolume.volume = x }
            v.onTap = { [weak self] in self?.openVolume() }
            return custom(id, v)

        case ID.closePanel:
            return custom(id, symbolButton("xmark", title: nil, #selector(closeInline)))

        case ID.qualityChoices:
            let choices: [Int?] = [nil] + qualityChoices.map { Optional($0) }
            let labels = choices.map { $0.map { "\($0)p" } ?? "자동" }
            let seg = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: self, action: #selector(qualityPicked(_:)))
            seg.selectedSegment = choices.firstIndex(where: { $0 == currentQuality }) ?? 0
            return custom(id, seg)

        case ID.volumeSlider:
            let item = NSSliderTouchBarItem(identifier: id)
            item.slider.minValue = 0
            item.slider.maxValue = 1
            item.slider.doubleValue = SystemVolume.volume
            item.slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 600).isActive = true
            item.minimumValueAccessory = NSSliderAccessory(image: sym("speaker.fill"))
            item.maximumValueAccessory = NSSliderAccessory(image: sym("speaker.wave.3.fill"))
            item.target = self
            item.action = #selector(volumeChanged(_:))
            volumeSliderItem = item
            return item

        default:
            return nil
        }
    }

    // MARK: 갱신

    private func tick() {
        guard let player else { return }
        // 앱 전환 알림이 빠지는 경우가 있어, 지금 앞에 있는 앱을 직접 보고 맞춘다
        if NSApp.isActive {
            if miniShown { dismissMini() }
            if !modalShown { presentFullWidth() }
        } else if modalShown {
            dismissFullWidth()
            return   // 작은 터치바는 다음 틱에 (바로 띄우면 방금 내린 것과 겹쳐 무시될 수 있다)
        }
        if inline != .none, Date() > inlineUntil { inline = .none }
        refreshLayout()
        guard let t = player.current else {
            artButton.image = sym("music.note")
            artButton.title = "재생 중인 곡 없음"
            return
        }
        // 유튜브 영상은 직사각형(16:9) 썸네일, 노래는 정사각 앨범아트
        let video = player.videoSession && player.mode == .video
        if trackID != t.id || videoArt != video {
            trackID = t.id
            videoArt = video
            miniArtWidth?.constant = artWidth
            artButton.title = t.artist.isEmpty ? t.title : "\(t.title) · \(t.artist)"
            artButton.image = sym("music.note")
            artOnlyButton.image = sym("music.note")
            miniArt.image = sym("music.note")
            // X 로 닫아 둔 경우에도 다음 곡이 나오면 다시 띄운다
            if miniShown { present(miniBar, placement: 0) }
            styleMini(t)
            Task { await loadArt(for: t) }
        }
        playButton.image = sym(player.isPlaying ? "pause.fill" : "play.fill")

        let fav = library.isFavorite(t)
        heartButton.image = sym(fav ? "heart.fill" : "heart")
        heartButton.bezelColor = fav ? .systemPink : nil

        captionButton.bezelColor = player.subtitle != nil ? accent.withAlphaComponent(0.8) : nil

        if let s = scrubberItem, Date() > dragUntil, player.duration > 0 {
            s.slider.doubleValue = min(1, player.currentTime / player.duration)
        }
        if let v = volumeSliderItem { v.slider.doubleValue = SystemVolume.volume }

        if lyricsMode || miniShown {
            let (text, time) = currentLyric(player)
            lyricTime = time
            if lyricsMode, lyricTicker.text != text {
                lyricTicker.show(text, font: .systemFont(ofSize: Self.fittedSize(text, width: Self.lyricWidth - 16), weight: .semibold))
            }
            if miniShown, miniTicker.text != text {
                miniTicker.show(text, font: .systemFont(ofSize: Self.fittedSize(text, width: Self.miniLyricWidth - 16), weight: .semibold))
            }
        }
        updateMini()
    }

    /// 지금 부르는 줄 (조금 일찍 넘겨서 따라 부르기 쉽게)
    private func currentLyric(_ player: Player) -> (String, Double?) {
        if player.mode == .video { return (player.current?.title ?? "", nil) }
        let now = player.currentTime + 0.3
        let synced = player.lyrics.synced
        let line = synced.last { $0.time <= now } ?? synced.first
        if !synced.isEmpty { return ((line?.text.isEmpty ?? true) ? "♪" : line!.text, line?.time) }
        if player.lyricsLoading { return ("가사 불러오는 중…", nil) }
        if player.lyrics.plain != nil { return ("이 곡은 시간이 맞춰진 가사가 없어요", nil) }
        return ("가사를 찾지 못했어요", nil)
    }

    // MARK: 다른 앱을 쓸 때의 작은 터치바

    /// 앱이 뒤에 있고 노래가 나오는 중(또는 멈춘 지 1분 안)이면 띄우고, 아니면 내려서 그 앱의 터치바가 보이게
    private func updateMini() {
        guard let player else { return }
        if player.isPlaying { pausedSince = nil } else if pausedSince == nil { pausedSince = Date() }
        let recent = pausedSince.map { Date().timeIntervalSince($0) < 60 } ?? true
        let want = !NSApp.isActive && player.current != nil && recent
        if want, !miniShown {
            miniShown = true
            if let t = player.current {
                styleMini(t)
                miniArt.image = artOnlyButton.image ?? sym("music.note")
            }
            present(miniBar, placement: 0)
        } else if !want, miniShown {
            dismissMini()
        }
    }

    private func dismissMini() {
        guard miniShown else { return }
        miniShown = false
        dismiss(miniBar)
    }

    @objc private func miniTapped() {
        NSApp.activate(ignoringOtherApps: true)
        if player.current != nil { openNowPlaying() }
    }
    /// 가사를 좌우로 밀면 5초 앞/뒤로
    private func skip5(_ dir: Int) {
        guard player.current != nil else { return }
        player.seek(to: min(max(player.duration - 0.5, 0), max(0, player.currentTime + Double(dir) * 5)))
    }
    private func miniLyricTapped() { if let t = lyricTime { player.seek(to: t) } }

    private static let miniLyricWidth: CGFloat = 280
    private var miniTitleWidth: NSLayoutConstraint?
    private var miniTitleSize: CGFloat { videoArt ? 540 : 100 }

    /// 영상은 가사 칸 없이 "제목  채널" 한 줄. 노래는 작은 제목 옆에 가사.
    private func styleMini(_ t: Track) {
        let ids = videoArt ? [ID.miniNow] : [ID.miniNow, ID.miniLyric]
        if miniBar.defaultItemIdentifiers != ids { miniBar.defaultItemIdentifiers = ids }
        miniTitleWidth?.constant = miniTitleSize
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        let titleSize: CGFloat = videoArt ? 14 : t.artist.isEmpty ? 12 : 10.5
        let text = NSMutableAttributedString(string: t.title, attributes: [
            .font: NSFont.systemFont(ofSize: titleSize, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: p])
        if !t.artist.isEmpty {
            text.append(NSAttributedString(string: (videoArt ? "   " : "\n") + t.artist, attributes: [
                .font: NSFont.systemFont(ofSize: videoArt ? 12 : 10.5, weight: videoArt ? .regular : .semibold),
                .foregroundColor: videoArt ? NSColor(white: 0.65, alpha: 1) : .white, .paragraphStyle: p]))
        }
        miniTitle.usesSingleLineMode = videoArt
        miniTitle.maximumNumberOfLines = videoArt ? 1 : 2
        miniTitle.attributedStringValue = text
    }

    private func eqTick() {
        eqLevelsTick()
        var w = player.mode == .audio ? AudioMeter.shared.wave : nil
        // 영상(HLS)은 이 앱의 출력 소리를 따로 받아서 잰다. 아직 못 받으면(허용 전·거부) 움직이는 물결만.
        let videoPlaying = player.mode == .video && player.current != nil && player.isPlaying
        // HLS 로 트는 노래도 곡에는 탭이 안 붙어서 같은 방법으로 잰다
        let hlsSong = player.mode == .audio && player.current != nil && player.isPlaying
            && (player.avPlayer.currentItem?.asset as? AVURLAsset)?.url.path.contains(".m3u8") == true
        let needsTap = videoPlaying || hlsSong
        if needsTap { VideoAudioTap.shared.playerVolume = player.volume; VideoAudioTap.shared.start() } else { VideoAudioTap.shared.stop() }
        if needsTap, VideoAudioTap.shared.working {
            w = AudioMeter.shared.wave
        } else if needsTap {
            let t = Date().timeIntervalSinceReferenceDate
            w = (0..<64).map { k in
                let x = Double(k) / 63
                return Float(0.45 * sin(x * 14 - t * 6) * (0.6 + 0.4 * sin(t * 2.3)) + 0.25 * sin(x * 31 + t * 9))
            }
        }
        eq.wave = w; eqSmall.wave = w; eqMini.wave = w
        eqSmall.levels = eq.levels
        if miniShown { eqMini.levels = eq.levels }
    }

    private func eqLevelsTick() {
        guard let player, player.current != nil else { eq.levels = [0, 0, 0, 0, 0]; return }
        if let lv = AudioMeter.shared.levels, player.mode == .audio, player.isPlaying {
            eq.levels = lv.map(Double.init)
        } else if player.isPlaying {
            let t = Date().timeIntervalSinceReferenceDate
            eq.levels = (0..<5).map { i in 0.35 + 0.3 * sin(t * (5 + Double(i) * 1.7) + Double(i)) }
        } else {
            eq.levels = [0.1, 0.1, 0.1, 0.1, 0.1]
        }
    }

    /// 지금 터치바에 영상 썸네일(직사각형)을 띄우는 중인지
    private var videoArt = false
    private var miniArtWidth: NSLayoutConstraint?
    private var artWidth: CGFloat { videoArt ? 50 : 30 }

    private func loadArt(for t: Track) async {
        let video = videoArt
        var img: NSImage?
        // 앨범아트 대신 영상 썸네일 원본 (16:9)
        if video, let (data, _) = try? await URLSession.shared.data(from: t.thumbnailURL) { img = NSImage(data: data) }
        if img != nil {}
        else if let c = ArtworkLoader.shared.cached(for: t, large: false) { img = c }
        else { img = await ArtworkLoader.shared.image(for: t, large: false) }
        guard trackID == t.id, videoArt == video, let img else { return }
        artButton.image = rounded(img, width: video ? 48 : 26, height: video ? 27 : 26)
        artOnlyButton.image = artButton.image
        miniArt.image = artButton.image
        let palette = artworkPalette(img).map { NSColor($0) }
        accent = palette.first ?? .white
        eq.colors = palette.isEmpty ? [.white] : palette
        eqSmall.colors = eq.colors
        eqMini.colors = eq.colors
        // 곡마다 모양이 바뀐다 (곡 id 로 정해서 같은 곡은 늘 같은 모양)
        let st = Int(t.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }) % 4
        eq.style = st; eqSmall.style = st; eqMini.style = st
        scrubberItem?.slider.trackFillColor = accent
    }

    private static let lyricWidth: CGFloat = 520

    /// 한 줄에 들어가도록 15pt에서 10pt까지 글자를 줄인다 (그래도 길면 끝을 …로)
    private static func fittedSize(_ text: String, width: CGFloat) -> CGFloat {
        var size: CGFloat = 15
        while size > 10 {
            let w = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width
            if w <= width { break }
            size -= 0.5
        }
        return size
    }

    // MARK: 터치바 전체 사용 (Control Strip 숨기기)
    // 앱이 앞에 있을 때는 Spotify처럼 시스템 버튼 영역(밝기·음량 등)까지 이 앱 터치바로 덮는다.
    // 공개 API가 없어서 시스템 모달 터치바(비공개)를 쓴다. 없으면 보통 터치바로 남는다.
    private var modalShown = false

    static var fullWidthSupported: Bool {
        let cls: AnyClass = NSTouchBar.self
        return class_getClassMethod(cls, NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")) != nil
            || class_getClassMethod(cls, NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")) != nil
    }

    private func presentFullWidth() {
        guard !modalShown else { return }
        modalShown = present(bar, placement: 1)
    }

    /// placement 1: 터치바 전체를 덮는다 / 0: 오른쪽 시스템 버튼(Control Strip)은 남긴다
    @discardableResult
    private func present(_ bar: NSTouchBar, placement: Int64) -> Bool {
        let cls: AnyClass = NSTouchBar.self
        let sel3 = NSSelectorFromString("presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
        let sel2 = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
        if let m = class_getClassMethod(cls, sel3) {
            typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, Int64, NSString?) -> Void
            unsafeBitCast(method_getImplementation(m), to: F.self)(cls, sel3, bar, placement, nil)
            return true
        } else if let m = class_getClassMethod(cls, sel2) {
            typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, NSString?) -> Void
            unsafeBitCast(method_getImplementation(m), to: F.self)(cls, sel2, bar, nil)
            return true
        }
        return false
    }

    private func dismissFullWidth() {
        guard modalShown else { return }
        modalShown = false
        dismiss(bar)
    }

    private func dismiss(_ bar: NSTouchBar) {
        let cls: AnyClass = NSTouchBar.self
        for name in ["dismissSystemModalTouchBar:", "minimizeSystemModalTouchBar:"] {
            let sel = NSSelectorFromString(name)
            if let m = class_getClassMethod(cls, sel) {
                typealias F = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
                unsafeBitCast(method_getImplementation(m), to: F.self)(cls, sel, bar)
                return
            }
        }
    }

    // MARK: 동작

    @objc private func openNowPlayingTapped() { if player.current != nil { openNowPlaying() } }
    @objc private func togglePlay() { player.togglePlay() }
    @objc private func prev() { player.previous() }
    @objc private func next() { player.next() }
    @objc private func back10() { player.seek(to: max(0, player.currentTime - 10)) }
    @objc private func fwd10() { player.seek(to: min(max(player.duration - 0.5, 0), player.currentTime + 10)) }
    @objc private func scrubbed(_ item: NSSliderTouchBarItem) {
        dragUntil = Date().addingTimeInterval(0.6)
        guard player.duration > 0 else { return }
        player.seek(to: item.slider.doubleValue * player.duration)
    }
    @objc private func volumeChanged(_ item: NSSliderTouchBarItem) {
        SystemVolume.volume = item.slider.doubleValue
        inlineUntil = Date().addingTimeInterval(4)
    }

    private enum Inline { case none, volume, quality }
    private var inline: Inline = .none
    /// 음량·화질 화면은 손을 떼고 4초 지나면 저절로 닫힌다
    private var inlineUntil = Date.distantPast
    @objc private func openVolume() { inline = .volume; inlineUntil = Date().addingTimeInterval(4); refreshLayout() }
    @objc private func openQuality() { inline = .quality; inlineUntil = Date().addingTimeInterval(6); refreshLayout() }
    @objc private func closeInline() { inline = .none; refreshLayout() }
    @objc private func qualityPicked(_ seg: NSSegmentedControl) {
        let choices: [Int?] = [nil] + qualityChoices.map { Optional($0) }
        if choices.indices.contains(seg.selectedSegment) { player.quality = choices[seg.selectedSegment] }
        inline = .none
        refreshLayout()
    }
    @objc private func toggleHeart() { if let t = player.current { library.toggleFavorite(t); tick() } }
    @objc private func lyricsTapped() { toggleLyrics() }
    private func lyricTapped() { if let t = lyricTime { player.seek(to: t) } }
    @objc private func captionsTapped() { player.toggleCaptions() }
    @objc private func fullscreenTapped() { player.toggleVideoFullscreen() }
    @objc private func pagePlay() { if let t = pageTracks, !t.isEmpty { player.play(t, startAt: 0) } }
    @objc private func pageShuffle() { if let t = pageTracks, !t.isEmpty { player.play(t.shuffled(), startAt: 0) } }

    fileprivate var qualityChoices: [Int] { player?.video?.heights.sorted(by: >) ?? [] }
    fileprivate var currentQuality: Int? { player?.quality }

    // MARK: 도우미

    private func sym(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
    }

    private func symbolButton(_ symbol: String, title: String?, _ action: Selector) -> NSButton {
        let b: NSButton
        if let title { b = NSButton(title: title, image: sym(symbol), target: self, action: action); b.imagePosition = .imageLeading }
        else {
            b = NSButton(image: sym(symbol), target: self, action: action)
            b.widthAnchor.constraint(equalToConstant: 46).isActive = true   // 기본 폭(72pt)이면 진행 바가 밀려난다
        }
        return b
    }

    private func stack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = spacing
        return s
    }

    private func custom(_ id: NSTouchBarItem.Identifier, _ view: NSView) -> NSCustomTouchBarItem {
        let item = NSCustomTouchBarItem(identifier: id)
        item.view = view
        return item
    }

    private func rounded(_ img: NSImage, width: CGFloat, height: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: width, height: height), flipped: false) { r in
            NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).addClip()
            img.draw(in: r)
            return true
        }
    }
}

/// 앨범아트 색으로 춤추는 이퀄라이저: 막대 9개가 제각각 다른 높이로 튀고, 꼭대기에 점이 남았다가 천천히 떨어진다
final class TouchBarEqualizer: NSView {
    var levels: [Double] = [0, 0, 0, 0, 0] {
        didSet { step() }
    }
    var colors: [NSColor] = [.white] { didSet { needsDisplay = true } }
    /// 곡마다 다른 모양: 0 막대 · 1 가운데 대칭 · 2 물결선 · 3 통통 튀는 점
    var style = 0 { didSet { needsDisplay = true } }
    private var phase = 0.0
    /// 실제 재생 파형 (-1...1, 64점). 없으면 일자
    var wave: [Float]?
    private var wshown = [Double](repeating: 0, count: 64)
    private static let n = 9
    private var shown = [Double](repeating: 0.05, count: n)
    private var peaks = [Double](repeating: 0.05, count: n)
    private var vel = [Double](repeating: 0, count: n)
    private var lastSum = 0.0

    private func step() {
        let n = Self.n
        let t = Date().timeIntervalSinceReferenceDate
        let base = levels.isEmpty ? 0 : levels.reduce(0, +) / Double(levels.count)
        // 소리가 갑자기 커지면(박자) 막대마다 다른 세기로 튀어 오른다
        let kick = max(0, base - lastSum)
        lastSum = base * 0.5 + lastSum * 0.5
        for i in 0..<n {
            // 5개 대역을 9개 막대로 펴고, 막대마다 다른 속도로 출렁이게 한다
            let pos = Double(i) / Double(n - 1) * Double(max(1, levels.count - 1))
            let lo = Int(pos), hi = min(levels.count - 1, lo + 1)
            let band = levels.isEmpty ? 0 : levels[lo] * (1 - (pos - Double(lo))) + levels[hi] * (pos - Double(lo))
            let wob = 0.5 + 0.5 * sin(t * (4.0 + Double(i) * 1.37) + Double(i) * 1.9)
            let target = min(1, band * (0.45 + 0.75 * wob) + (band > 0.15 ? 0.12 * wob : 0))
            if kick > 0.04 { vel[i] += kick * (0.6 + 0.8 * Double((i * 7) % 5) / 4) }
            let cur = shown[i]
            let up = target > cur
            shown[i] = min(1, max(0.06, cur + (target - cur) * (up ? 0.32 : 0.10) + vel[i] * 0.5))
            vel[i] *= 0.5
            peaks[i] = max(shown[i], peaks[i] - 0.025)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) { drawWave() }

    private func color(_ i: Int) -> NSColor { colors[min(colors.count - 1, max(0, i * colors.count / Self.n))] }

    private func drawBars() {
        let n = Self.n
        let gap: CGFloat = 1.5
        let w = (bounds.width - gap * CGFloat(n - 1)) / CGFloat(n)
        for i in 0..<n {
            let h = max(3, (bounds.height - 4) * CGFloat(shown[i]))
            let x = CGFloat(i) * (w + gap)
            let c = color(i)
            let r = NSRect(x: x, y: 1, width: w, height: h)
            c.withAlphaComponent(0.55 + 0.45 * CGFloat(shown[i])).setFill()
            NSBezierPath(roundedRect: r, xRadius: w / 2, yRadius: w / 2).fill()
            if peaks[i] > shown[i] + 0.04 {
                c.setFill()
                let py = min(bounds.height - w, 1 + (bounds.height - 4) * CGFloat(peaks[i]) + 2)
                NSBezierPath(ovalIn: NSRect(x: x, y: py, width: w, height: w)).fill()
            }
        }
    }

    /// 가운데에서 위아래로 퍼지는 대칭 막대
    private func drawMirror() {
        let n = Self.n
        let gap: CGFloat = 1.5
        let w = (bounds.width - gap * CGFloat(n - 1)) / CGFloat(n)
        for i in 0..<n {
            // 가운데가 가장 크고 가장자리는 작게
            let d = abs(Double(i) - Double(n - 1) / 2) / (Double(n - 1) / 2)
            let v = shown[i] * (1 - 0.45 * d)
            let h = max(3, bounds.height * CGFloat(v))
            let r = NSRect(x: CGFloat(i) * (w + gap), y: (bounds.height - h) / 2, width: w, height: h)
            color(i).withAlphaComponent(0.6 + 0.4 * CGFloat(v)).setFill()
            NSBezierPath(roundedRect: r, xRadius: w / 2, yRadius: w / 2).fill()
        }
    }

    /// 노래 소리에 맞춰 출렁이는 부드러운 물결: 겹친 물결 3줄, 진폭은 대역별 소리 크기를 부드럽게 이어서 사용
    private func drawWave() {
        // 실제 파형을 부드럽게 따라가고, 소리가 없으면 일자로 가라앉는다
        for k in 0..<64 {
            let target = Double(wave?[k] ?? 0)
            wshown[k] += (target - wshown[k]) * 0.65
        }
        let mid = bounds.height / 2
        let half = bounds.height * 0.46
        var pts: [NSPoint] = []
        for k in 0..<64 {
            let u = CGFloat(k) / 63
            pts.append(NSPoint(x: bounds.width * u, y: mid + CGFloat(wshown[k]) * half * CGFloat(sin(Double(u) * .pi).squareRoot())))
        }
        for (w, a) in [(CGFloat(5), CGFloat(0.18)), (CGFloat(2.2), CGFloat(1))] {
            let path = NSBezierPath()
            path.lineWidth = w
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: pts[0])
            for k in 1..<pts.count - 1 {
                let m = NSPoint(x: (pts[k].x + pts[k + 1].x) / 2, y: (pts[k].y + pts[k + 1].y) / 2)
                path.curve(to: m,
                           controlPoint1: NSPoint(x: (path.currentPoint.x + pts[k].x * 2) / 3, y: (path.currentPoint.y + pts[k].y * 2) / 3),
                           controlPoint2: NSPoint(x: (m.x + pts[k].x * 2) / 3, y: (m.y + pts[k].y * 2) / 3))
            }
            path.line(to: pts[pts.count - 1])
            color(Self.n / 2).withAlphaComponent(a).setStroke()
            path.stroke()
        }
    }

    /// 열마다 통통 튀는 점
    private func drawDots() {
        let n = Self.n
        let d = max(3, bounds.width / CGFloat(n) - 1.5)
        for i in 0..<n {
            let x = CGFloat(i) * (bounds.width - d) / CGFloat(n - 1)
            let y = 1 + (bounds.height - d - 2) * CGFloat(shown[i])
            color(i).setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: y, width: d, height: d)).fill()
            color(i).withAlphaComponent(0.25).setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: 1, width: d, height: max(d * 0.6, y - 1))).fill()
        }
    }
}

/// 가사 한 줄: 줄이 바뀌면 이전 줄은 위로 밀려 올라가고 다음 줄이 아래에서 올라온다
final class LyricTicker: NSView {
    private(set) var text = ""
    var onTap: () -> Void = {}
    /// 좌우로 밀기: +1 오른쪽(앞으로), -1 왼쪽(뒤로)
    var onSwipe: (Int) -> Void = { _ in }
    private var label: NSTextField?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
        let pan = NSPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.allowedTouchTypes = .direct
        addGestureRecognizer(pan)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapped() { onTap() }
    @objc private func panned(_ g: NSPanGestureRecognizer) {
        guard g.state == .ended else { return }
        let dx = g.translation(in: self).x
        if dx > 25 { onSwipe(1) } else if dx < -25 { onSwipe(-1) }
    }

    private func makeLabel(_ s: String, font: NSFont) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = font
        l.textColor = .white
        l.lineBreakMode = .byTruncatingTail
        l.alignment = .left
        return l
    }

    /// 가운데 줄 자리
    private func restFrame(for l: NSTextField) -> NSRect {
        let h = l.intrinsicContentSize.height
        return NSRect(x: 8, y: (bounds.height - h) / 2, width: bounds.width - 16, height: h)
    }

    override func layout() {
        super.layout()
        if let label { label.frame = restFrame(for: label) }
        // 애니메이션 도중 다시 그려지면 빠져나가던 줄이 중간에 멈춰 남을 수 있다 → 지금 줄 말고는 치운다
        for v in subviews where v !== label { v.removeFromSuperview() }
    }

    func show(_ s: String, font: NSFont) {
        guard s != text else { return }
        text = s
        // 줄이 빠르게 연달아 바뀌면 아직 빠져나가던 예전 줄들이 남는다 → 바로 직전 줄만 남기고 치운다
        for v in subviews where v !== label { v.removeFromSuperview() }
        let new = makeLabel(s, font: font)
        addSubview(new)
        let rest = restFrame(for: new)
        guard let old = label, bounds.height > 0 else {
            new.frame = rest
            label = new
            return
        }
        label = new
        new.frame = rest.offsetBy(dx: 0, dy: -bounds.height)   // 아래에서 시작
        new.alphaValue = 0
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            new.animator().frame = rest
            new.animator().alphaValue = 1
            old.animator().frame = old.frame.offsetBy(dx: 0, dy: bounds.height)   // 위로 밀려 올라감
            old.animator().alphaValue = 0
        }, completionHandler: {
            old.removeFromSuperview()
        })
    }
}


/// 터치바 음량 버튼: 탭 → 음량 막대 열기 / 누른 채 좌우로 밀기 → 바로 음량 조절
final class TouchBarVolumeKnob: NSView {
    var getVolume: () -> Double = { 0 }
    var setVolume: (Double) -> Void = { _ in }
    var onTap: () -> Void = {}
    /// 앱 음량용 모양 (원 안의 스피커)
    var appStyle = false

    private var startX: CGFloat = 0
    private var startVolume: Double = 0
    private var startTime = Date()
    private var dragging = false
    private var touching = false
    private var holdTimer: Timer?
    /// 손가락을 이만큼(pt) 밀면 0 → 100%
    private let travel: CGFloat = 260

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 64).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 64, height: 30) }

    override func touchesBegan(with event: NSEvent) {
        guard let t = event.touches(matching: .began, in: self).first else { return }
        startX = t.location(in: self).x
        startVolume = getVolume()
        startTime = Date()
        dragging = false
        touching = true
        // 꾹 누르고 있으면(0.25초) 움직이지 않아도 조절 모드로 들어가 막대를 보여 준다
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            guard let self, self.touching else { return }
            self.dragging = true
            self.needsDisplay = true
        }
        needsDisplay = true
    }

    override func touchesMoved(with event: NSEvent) {
        guard let t = event.touches(matching: .moved, in: self).first else { return }
        let dx = t.location(in: self).x - startX
        if !dragging, abs(dx) > 5 { dragging = true }
        guard dragging else { return }
        setVolume(min(1, max(0, startVolume + Double(dx / travel))))
        needsDisplay = true
    }

    override func touchesEnded(with event: NSEvent) {
        holdTimer?.invalidate()
        let wasTap = !dragging && Date().timeIntervalSince(startTime) < 0.25
        touching = false
        dragging = false
        needsDisplay = true
        if wasTap { onTap() }
    }

    override func touchesCancelled(with event: NSEvent) {
        holdTimer?.invalidate()
        touching = false
        dragging = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let bg = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        NSColor(white: touching ? 0.36 : 0.24, alpha: 1).setFill()
        bg.fill()
        let v = getVolume()
        if dragging {
            // 음량만큼 채운 막대
            NSGraphicsContext.saveGraphicsState()
            bg.addClip()
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSRect(x: r.minX, y: r.minY, width: r.width * CGFloat(v), height: r.height).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        let name = appStyle ? (v == 0 ? "speaker.slash.circle.fill" : "speaker.wave.2.circle.fill") : (v == 0 ? "speaker.slash.fill" : v < 0.34 ? "speaker.wave.1.fill" : v < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill")
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            let tint = NSImage(size: img.size, flipped: false) { rect in
                img.draw(in: rect)
                (self.dragging && v > 0.45 ? NSColor.black : NSColor.white).set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let s = tint.size
            tint.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }
}

/// 맥북 자체(시스템) 출력 음량 읽기·쓰기
enum SystemVolume {
    private static func device() -> AudioDeviceID {
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }
    private static func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }
    private static func hasHardwareVolume() -> Bool {
        var a = addr(AudioObjectPropertySelector(0x766D7663))
        return AudioObjectHasProperty(device(), &a)
    }
    /// 가상 출력 장치(Boom 등)는 CoreAudio 음량이 없어서 시스템 설정 스크립트로 읽고 쓴다
    nonisolated(unsafe) private static var scriptValue: Double = 0.5
    nonisolated(unsafe) private static var scriptRead = Date.distantPast
    private static let queue = DispatchQueue(label: "mg.sysvolume")
    static var volume: Double {
        get {
            if !hasHardwareVolume() {
                if Date().timeIntervalSince(scriptRead) > 1 {
                    scriptRead = Date()
                    queue.async {
                        var err: NSDictionary?
                        if let r = NSAppleScript(source: "output volume of (get volume settings)")?.executeAndReturnError(&err), err == nil {
                            scriptValue = Double(r.int32Value) / 100
                        }
                    }
                }
                return scriptValue
            }
            var v = Float32(0), size = UInt32(4), a = addr(AudioObjectPropertySelector(0x766D7663))
            AudioObjectGetPropertyData(device(), &a, 0, nil, &size, &v)
            return Double(v)
        }
        set {
            let x = min(1, max(0, newValue))
            if !hasHardwareVolume() {
                scriptValue = x; scriptRead = Date()
                queue.async {
                    var err: NSDictionary?
                    _ = NSAppleScript(source: "set volume output volume \(Int((x * 100).rounded())) --\(x)")?.executeAndReturnError(&err)
                }
                return
            }
            var v = Float32(x), a = addr(AudioObjectPropertySelector(0x766D7663))
            AudioObjectSetPropertyData(device(), &a, 0, nil, 4, &v)
            var m = UInt32(v == 0 ? 1 : 0), ma = addr(kAudioDevicePropertyMute)
            if AudioObjectHasProperty(device(), &ma) { AudioObjectSetPropertyData(device(), &ma, 0, nil, 4, &m) }
        }
    }
}
