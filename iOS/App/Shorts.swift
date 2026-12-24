import SwiftUI
import AVKit

// MARK: 댓글

/// 시트 대신 영상 아래(아이패드 가로는 오른쪽 칸)에 끼워 넣는 댓글 패널. 영상은 계속 보인다.
struct CommentsPanel: View {
    let videoID: String
    var countText: String? = nil
    var onClose: (() -> Void)? = nil
    @State private var items: [YTComment] = []
    @State private var next: String?
    @State private var loading = false
    @State private var started = false

    var body: some View {
        VStack(spacing: 0) {
            if let onClose {
                HStack {
                    Text(L("댓글", "Comments") + (countText.map { " \($0)" } ?? "")).font(.system(size: 16, weight: .bold))
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark").font(.system(size: 14, weight: .semibold))
                            .frame(width: 32, height: 32).background(Color.ytChip, in: Circle())
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
            List {
                ForEach(items) { c in
                    CommentRow(c: c, expandable: true).listRowBackground(Color.clear).listRowSeparator(.hidden)
                        .onAppear { if c == items.last { more() } }
                }
                if loading { HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear) }
                if started, !loading, items.isEmpty {
                    Text(L("댓글이 없거나 사용 중지된 영상이에요", "No comments, or comments are turned off")).foregroundStyle(Color.ytGray).listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .task {
            guard !started else { return }
            started = true; loading = true
            let info = await YTAPI.watchInfo(videoID)
            if let t = info.commentsToken { let (c, n) = await YTAPI.comments(token: t); items = c; next = n }
            loading = false
        }
    }

    private func more() {
        guard let t = next, !loading else { return }
        loading = true
        Task {
            let (c, n) = await YTAPI.comments(token: t)
            items += c.filter { x in !items.contains { $0.id == x.id } }
            next = n; loading = false
        }
    }
}

struct CommentsSheet: View {
    let videoID: String
    var countText: String? = nil
    var body: some View {
        NavigationStack {
            CommentsPanel(videoID: videoID)
                .navigationTitle(L("댓글", "Comments") + (countText.map { " \($0)" } ?? ""))
                .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

struct CommentRow: View {
    let c: YTComment
    var lines: Int? = nil
    var expandable = false
    var isReply = false
    @State private var open = false
    @State private var replies: [YTComment] = []
    @State private var next: String?
    @State private var loading = false
    private let blue = Color(red: 0.24, green: 0.65, blue: 1)

    private func load(_ token: String) {
        guard !loading else { return }
        loading = true
        Task {
            let (list, n) = await YTAPI.comments(token: token)
            let have = Set(replies.map(\.id))
            replies += list.filter { !have.contains($0.id) }
            next = list.isEmpty ? token : n   // 못 불러왔으면 다시 누를 수 있게
            loading = false
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: c.avatar) { i in i.resizable().scaledToFill() } placeholder: { ChannelAvatar(name: c.author.replacingOccurrences(of: "@", with: ""), size: 32) }
                .frame(width: isReply ? 24 : 32, height: isReply ? 24 : 32).clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text("\(c.author) · \(c.time)").font(.system(size: 12)).foregroundStyle(Color.ytGray)
                Text(Timestamps.link(c.text)).font(.system(size: 14)).lineLimit(lines)
                HStack(spacing: 18) {
                    Label(c.likes, systemImage: "hand.thumbsup")
                    Image(systemName: "hand.thumbsdown")
                    if !c.replies.isEmpty, c.replies != "0" {
                        if expandable {
                            Button {
                                open.toggle()
                                if open, replies.isEmpty, let t = c.replyToken { load(t) }
                            } label: {
                                Label(L("답글 \(c.replies)개", "\(c.replies) replies"), systemImage: open ? "chevron.up" : "chevron.down")
                                    .foregroundStyle(blue).padding(.vertical, 6).contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(c.replyToken == nil)
                        } else {
                            Text(L("답글 \(c.replies)개", "\(c.replies) replies")).foregroundStyle(blue)
                        }
                    }
                }
                .font(.system(size: 12)).foregroundStyle(Color.ytGray).padding(.top, 2)
                if open {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(replies) { r in CommentRow(c: r, isReply: true) }
                        if loading { ProgressView() }
                        else if let t = next {
                            Button(L("답글 더보기", "More replies")) { load(t) }.buttonStyle(.borderless).font(.system(size: 13)).foregroundStyle(blue)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: 쇼츠

/// 폰 홈 화면으로 나가도 영상이 작은 창(PiP)으로 계속 나오게 하는 관리자
@MainActor final class PiPHub: NSObject, AVPictureInPictureControllerDelegate {
    static let shared = PiPHub()
    private var layers: [WeakLayer] = []
    private struct WeakLayer { weak var v: VideoLayer.V? }
    /// 앱을 나가면서 작은 창으로 갔는지. 앱 안에서 버튼으로 켠 작은 창은 그대로 둔다
    private var leftApp = false
    /// 버튼을 눌러 켠 경우만 실패를 알린다. 자동 시도는 제어 센터·알림 센터를 열 때도 일어나고, 거기서는 iOS 가 거절하는 게 정상
    private var userRequested = false

    override init() {
        super.init()
        let nc = NotificationCenter.default
        // 홈으로 나가기 직전: 영상이 재생 중이면 PiP 로 (자동 PiP 는 조건이 까다로워서 직접 켠다)
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.startIfPlaying() }
        }
        // 백그라운드: PiP 가 아니면 화면 레이어를 떼어 소리만 계속 나오게 (레이어가 붙어 있으면 iOS 가 재생을 멈춘다)
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.leftApp = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    self?.detachIfNeeded()
                }
            }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reattach() }
        }
        // 앱으로 돌아오면 작은 창을 닫고 영상을 앱 화면으로
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.returnToApp() }
        }
    }

    func register(_ v: VideoLayer.V) { layers.removeAll { $0.v == nil }; layers.append(WeakLayer(v: v)) }
    /// 지금 화면에 실제로 보이는 영상 레이어
    private var visible: VideoLayer.V? { layers.compactMap(\.v).last { $0.window != nil && $0.alpha > 0.01 && !$0.isHidden && $0.pip != nil && $0.autoPiP } }
    var isActive: Bool { layers.compactMap(\.v).contains { $0.pip?.isPictureInPictureActive == true } }
    /// 버튼으로 바로 PiP 시작
    func start(_ player: AVPlayer) {
        reattach()
        let mine = layers.compactMap(\.v).filter { $0.window != nil && $0.pl.player === player && $0.pip != nil }
        guard let pip = (mine.last { $0.autoPiP } ?? mine.last)?.pip else {
            Downloads.shared.lastError = L("이 영상은 작은 창을 지원하지 않아요", "Picture in Picture isn't available for this video")
            return
        }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture(); return }
        leftApp = false
        userRequested = true
        Task { @MainActor in
            // 막 불러온 영상은 잠깐 뒤에야 작은 창이 가능해진다
            for _ in 0..<12 where !pip.isPictureInPicturePossible { try? await Task.sleep(for: .milliseconds(250)) }
            if pip.isPictureInPicturePossible { pip.startPictureInPicture() }
            else { Downloads.shared.lastError = L("지금은 작은 창을 켤 수 없어요", "Can't start Picture in Picture right now") }
        }
    }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error) {
        let why = error.localizedDescription
        Task { @MainActor in
            guard self.userRequested else { return }
            self.userRequested = false
            Downloads.shared.lastError = why
        }
    }

    private func startIfPlaying() {
        userRequested = false
        guard let v = visible, let p = v.pl.player, p.rate > 0, v.pip?.isPictureInPictureActive != true else { return }
        leftApp = true
        v.pip?.startPictureInPicture()
    }

    private func returnToApp() {
        guard leftApp else { return }
        leftApp = false
        reattach()
        Task { @MainActor in
            // 나갔다가 바로 돌아오면 작은 창이 아직 뜨는 중일 수 있어 한 번 더 본다
            for _ in 0..<2 {
                for v in layers.compactMap(\.v) where v.pip?.isPictureInPictureActive == true { v.pip?.stopPictureInPicture() }
                try? await Task.sleep(for: .milliseconds(700))
                guard UIApplication.shared.applicationState == .active else { return }
            }
        }
    }

    private func detachIfNeeded() {
        guard UIApplication.shared.applicationState == .background, !isActive else { return }
        for v in layers.compactMap(\.v) where v.pl.player != nil {
            let p = v.pl.player
            v.stash = p
            v.pl.player = nil
            if p?.rate == 0, p?.timeControlStatus != .paused { p?.play() }
        }
    }

    private func reattach() {
        for v in layers.compactMap(\.v) { if let p = v.stash { v.pl.player = p; v.stash = nil } }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        Task { @MainActor in if WatchState.shared.item != nil { WatchState.shared.expand() }; done(true) }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        // PiP 를 닫았는데 앱이 백그라운드면 소리는 계속 나오게
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            self.detachIfNeeded()
        }
    }
}

/// 영상이 재생되는 동안에는 화면이 꺼지지 않게 (저전력 모드는 30초면 꺼 버린다). 멈추거나 닫으면 원래대로
@MainActor enum KeepAwake {
    private static var playing = Set<ObjectIdentifier>()
    static func watch(_ p: AVPlayer) -> NSKeyValueObservation {
        p.observe(\.timeControlStatus) { p, _ in
            Task { @MainActor in
                if p.timeControlStatus == .paused { playing.remove(ObjectIdentifier(p)) } else { playing.insert(ObjectIdentifier(p)) }
                UIApplication.shared.isIdleTimerDisabled = !playing.isEmpty
            }
        }
    }
}

/// 영상 화면을 꽉 채우는 레이어 (+ 홈 화면으로 나가면 PiP)
struct VideoLayer: UIViewRepresentable {
    let player: AVPlayer
    var fill = true
    /// 앱을 나갈 때 자동으로 PiP 로 (안 보이게 숨겨 둔 레이어는 끈다)
    var autoPiP = true
    final class V: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var pl: AVPlayerLayer { layer as! AVPlayerLayer }
        var pip: AVPictureInPictureController?
        var autoPiP = true
        var stash: AVPlayer?
    }
    func makeUIView(context: Context) -> V {
        let v = V(); v.pl.player = player; v.pl.videoGravity = fill ? .resizeAspectFill : .resizeAspect; v.backgroundColor = .black
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let c = AVPictureInPictureController(playerLayer: v.pl)
            c?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
            c?.delegate = PiPHub.shared
            v.pip = c
        }
        v.autoPiP = autoPiP
        PiPHub.shared.register(v)
        return v
    }
    func updateUIView(_ v: V, context: Context) {
        if v.pl.player !== player { v.pl.player = player }
        v.autoPiP = autoPiP
        v.pip?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
    }
}

@MainActor @Observable
final class ShortsModel {
    var items: [YTShort] = []
    /// 쇼츠 id → 원래 제목 (기기 언어로 번역된 제목 대신)
    var titles: [String: String] = [:]
    var loading = false
    let av = AVPlayer()
    var currentID: String?
    var paused = false
    /// 화면에 안 보이는 중. 주소를 받아온 뒤에 혼자 재생을 시작하지 않게 막는다
    @ObservationIgnored var hidden = false
    var quality: Int? { didSet { if oldValue != quality, let id = currentID { currentID = nil; show(id) } } }
    var heights: [Int] = []
    @ObservationIgnored private var queries: [String] = []
    @ObservationIgnored private var loopObs: Any?
    @ObservationIgnored private var urls: [String: URL] = [:]

    @ObservationIgnored private var awake: NSKeyValueObservation?
    init() {
        awake = KeepAwake.watch(av)
        NotificationCenter.default.addObserver(forName: InnerTube.networkChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.urls = [:]
                if let id = self.currentID, !self.hidden, !self.paused { self.currentID = nil; self.show(id) }
            }
        }
        loopObs = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, (n.object as? AVPlayerItem) === self.av.currentItem else { return }
                self.av.seek(to: .zero); self.av.play()
            }
        }
    }

    func start(artists: [String]) {
        guard items.isEmpty else { return }
        queries = artists.prefix(16).map { "\($0) shorts" }.shuffled()
        if queries.isEmpty { queries = ["kpop shorts", "음악 shorts", "웃긴 shorts"] }
        more()
    }

    func more() {
        guard !loading, !queries.isEmpty else { return }
        loading = true
        let qs = Array(queries.prefix(2)); queries.removeFirst(min(2, queries.count))
        Task {
            var got: [YTShort] = []
            for q in qs { got += await YTAPI.shorts(q) }
            let have = Set(items.map(\.id))
            items += got.filter { !have.contains($0.id) }.shuffled()
            loading = false
            if currentID == nil, let f = items.first { show(f.id) }
        }
    }

    func show(_ id: String) {
        guard currentID != id else { return }
        currentID = id; paused = false
        av.pause(); av.replaceCurrentItem(with: nil)
        Task {
            let u: URL?
            if let c = urls[id] { u = c } else {
                let root = await InnerTube.player(videoID: id, needHLS: true)
                u = root.flatMap(InnerTube.videoURL)
                urls[id] = u
                if let t = (root?["videoDetails"] as? [String: Any])?["title"] as? String, !t.isEmpty { titles[id] = t }
            }
            guard currentID == id, let u else { return }
            let hs = await InnerTube.heights(of: u)
            let src = await InnerTube.bestHLS(u, maxHeight: quality)
            guard currentID == id, !hidden else { if currentID == id { currentID = nil }; return }
            heights = hs
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            let item = HLSMaster.shared.item(for: src)
            av.appliesMediaSelectionCriteriaAutomatically = false
            await InnerTube.applyTracks(item)   // 원본 음성
            guard currentID == id, !hidden else { if currentID == id { currentID = nil }; return }
            av.replaceCurrentItem(with: item)
            if !paused { av.play() }
            if src != u {
                // 고쳐 만든 목록이 안 열리면 원래 주소로
                for _ in 0..<40 {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard currentID == id, av.currentItem === item else { return }
                    if item.status == .readyToPlay { return }
                    if item.status == .failed { break }
                }
                guard currentID == id, av.currentItem === item, item.status != .readyToPlay else { return }
                av.replaceCurrentItem(with: AVPlayerItem(url: u))
                if !hidden, !paused { av.play() }
            }
        }
        if let i = items.firstIndex(where: { $0.id == id }), i >= items.count - 4 { more() }
    }

    func togglePause() { paused.toggle(); paused ? av.pause() : av.play() }
    func hide() { if !paused, av.rate > 0 { av.pause() } }
    func stop() { hidden = true; av.pause(); try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default) }
}

struct ShortsView: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    var embedded = false          // 탭으로 쓸 때: 뒤로가기 없음
    var seed: [YTShort] = []      // 채널에서 고른 쇼츠부터 볼 때
    @State private var model = ShortsModel()
    @State private var position: String?
    @State private var commentsFor: YTShort?
    @State private var liked = Set<String>()

    var body: some View {
        GeometryReader { g in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    ForEach(model.items) { s in
                        page(s).frame(width: g.size.width, height: g.size.height).id(s.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
            .onChange(of: position) { _, id in if let id { model.show(id) } }
        }
        .ignoresSafeArea()
        .background(.black)
        .overlay(alignment: .topLeading) {
            HStack {
                if !embedded { Button { dismiss() } label: { Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44) } }
                Text("Shorts").font(.system(size: 20, weight: .bold))
            }
            .foregroundStyle(.white).padding(.leading, embedded ? 16 : 8).padding(.top, embedded ? 50 : 0)
        }
        .overlay { if model.items.isEmpty { ProgressView().tint(.white) } }
        .sheet(item: $commentsFor) { s in CommentsSheet(videoID: s.id) }
        .onAppear {
            model.hidden = false
            if player.isPlaying { player.togglePlay() }
            if model.items.isEmpty, !seed.isEmpty { model.items = seed }
            // 주소를 받는 사이에 나갔다 돌아온 경우
            if model.currentID == nil, let f = model.items.first { model.show(f.id) }
            // 내가 보는 채널·유튜브 추천 채널 기준
            var seen = Set<String>()
            let chans = (store.ytHistory.prefix(40) + store.videoRecent.prefix(20) + store.ytLiked.prefix(20) + store.ytRecommended.prefix(30))
                .map { ($0.channel ?? $0.artist).replacingOccurrences(of: " - Topic", with: "").trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            model.start(artists: Array(chans.prefix(24)).shuffled())
        }
        .onDisappear { model.stop() }
        // 음악이나 유튜브 영상을 틀면 쇼츠는 멈춘다
        .onChange(of: player.isPlaying) { _, p in if p { model.hide(); model.paused = true } }
        .onChange(of: player.current?.id) { _, id in if id != nil { model.hide(); model.paused = true } }
        .onChange(of: WatchState.shared.item?.track.id) { _, id in if id != nil { model.hide(); model.paused = true } }
        .statusBarHidden(!embedded)
    }

    private func page(_ s: YTShort) -> some View {
        ZStack(alignment: .bottom) {
            Color.black
            // 유튜브처럼 영상 비율 그대로 (잘라내지 않고, 남는 곳은 검은색)
            AsyncImage(url: s.thumb) { ph in
                if let i = ph.image { i.resizable().scaledToFit() }
                else if ph.error != nil { AsyncImage(url: s.fallbackThumb) { i in i.resizable().scaledToFit() } placeholder: { Color.black } }
                else { Color.black }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(model.currentID == s.id ? 0 : 1)
            if model.currentID == s.id { VideoLayer(player: model.av, fill: false) }
            Color.clear.contentShape(Rectangle()).onTapGesture { model.togglePause() }
            if model.paused, model.currentID == s.id {
                Image(systemName: "play.fill").font(.system(size: 56)).foregroundStyle(.white.opacity(0.8)).frame(maxHeight: .infinity)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom).allowsHitTesting(false)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.titles[s.id] ?? s.title).font(.system(size: 15, weight: .medium)).lineLimit(3)
                    Text(s.views).font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                }
                Spacer(minLength: 20)
                VStack(spacing: 22) {
                    side(liked.contains(s.id) ? "hand.thumbsup.fill" : "hand.thumbsup", L("좋아요", "Like")) {
                        if liked.contains(s.id) { liked.remove(s.id) } else { liked.insert(s.id) }
                    }
                    side("hand.thumbsdown", L("싫어요", "Dislike")) {}
                    side("text.bubble", L("댓글", "Comments")) { commentsFor = s }
                    if model.currentID == s.id {
                        Menu {
                            Button { model.quality = nil } label: { Label(L("최고화질", "Best"), systemImage: model.quality == nil ? "checkmark" : "") }
                            ForEach(model.heights, id: \.self) { h in
                                Button { model.quality = h } label: { Label("\(h)p", systemImage: model.quality == h ? "checkmark" : "") }
                            }
                        } label: {
                            VStack(spacing: 4) { Image(systemName: "slider.horizontal.3").font(.system(size: 26)); Text(model.quality.map { "\($0)p" } ?? L("화질", "HD")).font(.system(size: 12, weight: .medium)) }
                        }
                    }
                    ShareLink(item: URL(string: "https://youtube.com/shorts/\(s.id)")!) {
                        VStack(spacing: 4) { Image(systemName: "arrowshape.turn.up.right.fill").font(.system(size: 26)); Text(L("공유", "Share")).font(.system(size: 12, weight: .medium)) }
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.bottom, embedded ? 130 : 44)
        }
    }

    private func side(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) { Image(systemName: icon).font(.system(size: 26)); Text(title).font(.system(size: 12, weight: .medium)) }
        }.buttonStyle(.plain)
    }
}

/// 유튜브 피드 사이에 끼는 쇼츠 줄
struct ShortsShelf: View {
    @Environment(Store.self) private var store
    @State private var items: [YTShort] = []
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "play.rectangle.on.rectangle.fill").foregroundStyle(.red)
                Text("Shorts").font(.system(size: 18, weight: .bold))
            }
            .padding(.horizontal, 12)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(items.prefix(12)) { s in
                        Button { open = true } label: {
                            ZStack(alignment: .bottomLeading) {
                                Color.ytChip
                                AsyncImage(url: s.fallbackThumb) { i in i.resizable().scaledToFill() } placeholder: { Color.ytChip }
                                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                                    Text(s.views).font(.system(size: 11)).opacity(0.8)
                                }
                                .padding(8)
                            }
                            .frame(width: 160, height: 284)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.bottom, 24)
        .task {
            guard items.isEmpty else { return }
            let a = store.artists.prefix(3).map(\.name)
            var got: [YTShort] = []
            for q in (a.isEmpty ? ["kpop"] : a) { got += await YTAPI.shorts("\(q) shorts") }
            items = got.shuffled()
        }
        .fullScreenCover(isPresented: $open) { ShortsView() }
    }
}
