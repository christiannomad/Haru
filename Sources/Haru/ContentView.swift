import SwiftUI
import AppKit

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case home = "홈"
    case search = "검색"
    case youtube = "YouTube"
    case shorts = "Shorts"
    case spotify = "Spotify"
    case charts = "차트·신곡"
    case favorites = "좋아요"
    case recent = "최근 재생"
    case saved = "저장된 곡"
    case videos = "다운로드한 영상"
    case queue = "재생 대기열"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .youtube: return "play.rectangle.fill"
        case .shorts: return "play.square.stack.fill"
        case .spotify: return "music.note.list"
        case .charts: return "chart.bar.fill"
        case .favorites: return "heart.fill"
        case .recent: return "clock.fill"
        case .saved: return "arrow.down.circle.fill"
        case .videos: return "film.stack.fill"
        case .queue: return "list.bullet"
        }
    }
}

struct ContentView: View {
    static let barSpace: CGFloat = 112   // 마지막 줄이 플레이어 바 위에서 멈추게
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @Environment(\.colorScheme) private var scheme
    /// 쇼츠는 유튜브처럼 화면 높이를 꽉 채운다 (음악이 멈춰 있는 동안 재생 바를 숨긴다)
    private var shortsFull: Bool { selection == .shorts && path.isEmpty && !player.isPlaying }
    @State private var selection: SidebarItem? = .home
    @State private var path: [Route] = []
    @State private var forward: [Route] = []     // ⌥→ 로 다시 갈 페이지
    @State private var keyMonitor: Any?
    @State private var keyUpMonitor: Any?
    @State private var spaceDownAt = Date.distantPast
    @State private var spaceHeld = false
    @State private var clickMonitor: Any?
    @State private var showLyrics = false
    /// 영상 전체 화면에서 c 로 띄우는 대기열
    @State private var fsQueue = false
    @State private var showNowPlaying = false
    /// 사용자가 PIP 를 닫았으면 다음 영상/영상 화면 열 때까지 다시 띄우지 않는다
    @State private var pipDismissed = false

    private func goBack() {
        guard let r = path.popLast() else { return }
        forward.append(r)
    }
    private func goForward() {
        guard let r = forward.popLast() else { return }
        path.append(r)
    }

    private var pipWanted: Bool {
        player.mode == .video && player.current != nil && player.video != nil
            && !(showNowPlaying || player.videoFullscreen) && !pipDismissed
    }

    /// 스페이스/k 재생·정지, j/l 10초, m 음소거, c 자막, f 전체 화면, 0~9 위치 이동
    private func handleLetter(_ ch: String) -> Bool {
        guard player.current != nil else { return false }
        switch ch.lowercased() {
        case " ", "k": player.togglePlay()
        case "j": player.seek(to: max(0, player.currentTime - 10))
        case "l": player.seek(to: min(max(player.duration - 0.5, 0), player.currentTime + 10))
        case "m": player.muted.toggle()
        case "c":
            // 영상: 영상 위 자막 켜기/끄기 (유튜브와 같게) / 노래 재생 화면: 가사 패널 / 그 밖: 오른쪽 가사 창
            if player.mode == .video { player.toggleCaptions() }
            else if showNowPlaying {
                withAnimation(.snappy) { player.sidePanel = player.sidePanel == .lyrics ? .upNext : .lyrics }
            } else { showLyrics.toggle() }
        case "[": player.stepSpeed(-1)
        case "]": player.stepSpeed(1)
        case "-", "=", "+":
            // 자막 크기 줄이기/키우기
            guard player.mode == .video else { return false }
            let d = UserDefaults.standard
            let now = d.object(forKey: "captionScale") as? Double ?? 1
            let next = now + (ch == "-" ? -0.1 : 0.1)
            d.set(min(2.5, max(0.5, (next * 10).rounded() / 10)), forKey: "captionScale")
        case "i" where PiPWindow.shared.isShown:
            // PIP 가 떠 있을 때 i: Haru 재생 화면으로 돌아온다
            PiPWindow.shared.onReturn?()
        case "i":
            // 영상 전체 화면에서 i: 전체 화면을 풀고 바로 PIP 로 (뒤에 유튜브 목록이 보여서 다른 영상을 고를 수 있다)
            if player.videoFullscreen {
                player.toggleVideoFullscreen(keepWindow: true)   // 전체 화면 창은 끄지 않는다
                showNowPlaying = false
                pipDismissed = false
                if selection != .youtube { selection = .youtube }
                installPiPHandlers()
                if player.mode == .video, player.current != nil { PiPWindow.shared.show(player) }
            }
            else { withAnimation(.spring(duration: 0.45)) { showNowPlaying.toggle() } }
        case "p":
            // 영상 PIP 켜기/끄기
            if player.mode == .video {
                if PiPWindow.shared.isShown { pipDismissed = true; PiPWindow.shared.hide() }
                else if !showNowPlaying { pipDismissed = false; installPiPHandlers(); PiPWindow.shared.show(player) }
                else { pipDismissed = false; withAnimation(.spring(duration: 0.45)) { showNowPlaying = false } }
            } else { return false }
        case "t" where showNowPlaying:
            // 재생 화면에서 t: 지금 재생목록(다음 영상) 패널 열기/닫기 — 셔플 중에도 뭐가 나오는지 바로 보인다
            player.queueToggleRequest += 1
        case "t":
            // 가사 번역 줄 보이기/숨기기
            let d = UserDefaults.standard
            d.set(!(d.object(forKey: "lyricsShowTranslation") as? Bool ?? true), forKey: "lyricsShowTranslation")
        case "f":
            if player.mode != .video { player.setMode(.video) }
            player.toggleVideoFullscreen()
        case let d where d.count == 1 && d.first!.isNumber:
            guard player.duration > 0, let n = Int(d) else { return false }
            player.seek(to: player.duration * Double(n) / 10)
        default: return false
        }
        return true
    }

    /// 입력 소스와 상관없는 물리 키 → 영문 글자
    static let latinKey: [UInt16: String] = [
        49: " ", 17: "t", 40: "k", 38: "j", 37: "l", 46: "m", 8: "c", 3: "f", 45: "n", 35: "p",
        34: "i", 29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        27: "-", 24: "=", 78: "-", 69: "+", 33: "[", 30: "]",
    ]

    /// ←/→ 5초 이동, ⌥←/⌥→ 페이지 뒤로/앞으로, ⌥↑/⌥↓ 음량
    private func installKeys() {
        guard keyMonitor == nil else { return }
        // 다른 앱에 갔다 오면 SwiftUI가 검색창에 포커스를 넣어 버려서 i·c·f 같은 단축키가 글자로 들어간다 → 창이 다시 앞에 오면 포커스를 푼다
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { n in
            guard let w = n.object as? NSWindow, !(w is NSPanel) else { return }
            DispatchQueue.main.async { if w.firstResponder is NSText { w.makeFirstResponder(nil) } }
        }
        // 검색창 밖을 누르면 입력 포커스를 풀어 단축키가 다시 먹게 한다
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { e in
            if let win = e.window, win.firstResponder is NSText,
               let hit = win.contentView?.hitTest(e.locationInWindow),
               !(hit is NSText || hit is NSTextField || hit.superview is NSTextField) {
                DispatchQueue.main.async { win.makeFirstResponder(nil) }
            }
            return e
        }
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { e in
            guard e.keyCode == 49, spaceHeld else { return e }
            spaceHeld = false
            if player.boosting { player.endBoost() } else if player.current != nil { player.togglePlay() }
            return nil
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            // 글자 입력 중(검색창 등)에는 건드리지 않는다
            // 재생 화면(영상 포함)이 떠 있으면 검색창은 가려져 있으니 글자 입력으로 보지 않는다
            if e.window?.firstResponder is NSText, !(showNowPlaying || player.videoFullscreen) { return e }
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            // 한글 입력 상태면 c→ㅊ, f→ㄹ 처럼 글자가 바뀌므로 물리 키 위치로 판단한다
            let key = Self.latinKey[e.keyCode] ?? (e.charactersIgnoringModifiers ?? "").lowercased()
            // 스페이스: 짧게 누르면 재생·정지, 길게 누르면 2배속(떼면 원래대로)
            if e.keyCode == 49, mods.isEmpty, player.current != nil {
                if e.isARepeat {
                    if Date().timeIntervalSince(spaceDownAt) > 0.35 { player.beginBoost() }
                } else {
                    spaceDownAt = Date()
                    spaceHeld = true
                }
                return nil
            }
            switch (e.keyCode, mods) {
            // 유튜브식 단축키 (글자 키)
            case (_, []) where handleLetter(key): return nil
            case (24, .shift) where handleLetter("+"): return nil   // ⇧= 는 + 
            case (47, .shift): player.next(); return nil       // ⇧. = > 다음 곡 (키 위치라 한글 입력 중에도 된다)
            case (_, .shift) where key == "c" && player.mode == .video: player.toggleCaptions(); return nil
            case (43, .shift): player.previous(); return nil   // ⇧, = < 이전 곡
            // ⌃⌘F: 한글 입력 상태면 F가 'ㄹ'로 들어와 메뉴 단축키가 안 먹어서 키 위치로 직접 처리
            case (3, [.control, .command]):
                if player.videoFullscreen { player.toggleVideoFullscreen() } else { e.window?.toggleFullScreen(nil) }
                return nil
            case (40, .command):   // ⌘K: 검색으로
                showNowPlaying = false
                withAnimation { selection = .search }
                return nil
            case (15, .command) where player.current != nil: player.reloadCurrent(); return nil   // ⌘R: 지금 곡·영상 새로고침해서 다시 재생
            case (53, []) where player.videoFullscreen: player.toggleVideoFullscreen(); return nil   // Esc
            case (123, .option): goBack(); return nil
            case (124, .option): goForward(); return nil
            case (126, .option): player.volume = min(1, player.volume + 0.05); return nil
            case (125, .option): player.volume = max(0, player.volume - 0.05); return nil
            case (123, []) where player.current != nil: player.seek(to: max(0, player.currentTime - 5)); return nil
            case (124, []) where player.current != nil:
                let d = player.duration
                player.seek(to: d > 0 ? min(d - 0.5, player.currentTime + 5) : player.currentTime + 5); return nil
            default: return e
            }
        }
    }

    /// PIP 의 '앱에서 보기' → YouTube 칸으로 가서 재생 화면(영상 + 댓글)을 연다
    private func installPiPHandlers() {
        PiPWindow.shared.onReturn = {
            PiPWindow.shared.hide()
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            if selection != .youtube { selection = .youtube }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                withAnimation(.spring(duration: 0.45)) { showNowPlaying = true }
            }
        }
        PiPWindow.shared.onClose = { pipDismissed = true; PiPWindow.shared.hide() }
    }

    var body: some View {
        Group {
            if player.videoFullscreen && player.mode == .video {
                // 영상 전체 화면: 창 안의 다른 UI 없이 영상만 화면 가득
                // 대기열은 영상을 덮지 않고 옆에 붙는다 (재생바·버튼이 가려지지 않게)
                HStack(spacing: 0) {
                    VideoStage(theater: .constant(true), fullscreen: true)
                    if fsQueue {
                        QueueView(title: "다음 영상") { withAnimation(.snappy) { fsQueue = false } }
                            .frame(width: 380)
                            .frame(maxHeight: .infinity)
                            .background(.ultraThinMaterial)
                            .environment(\.colorScheme, .dark)
                            .transition(.move(edge: .trailing))
                    }
                }
                .ignoresSafeArea()
                .background(Color.black)
            } else {
                mainUI
            }
        }
        .onAppear {
            installKeys()
            let np = $showNowPlaying, ly = $showLyrics, p = player
            TouchBarController.shared.openNowPlaying = { withAnimation(.spring(duration: 0.45)) { np.wrappedValue = true } }
            TouchBarController.shared.toggleLyrics = {
                if np.wrappedValue { withAnimation(.snappy) { p.sidePanel = p.sidePanel == .lyrics ? .upNext : .lyrics } }
                else { ly.wrappedValue.toggle() }
            }
        }
        // 영상 재생 중인데 영상 화면을 벗어나면 떠 있는 PIP 창으로 계속 보여 준다
        .onChange(of: pipWanted, initial: true) { _, want in
            if want {
                installPiPHandlers()
                PiPWindow.shared.show(player)
            } else { PiPWindow.shared.hide() }
        }
        .onChange(of: player.current?.id) { _, _ in pipDismissed = false }
        .onChange(of: showNowPlaying) { _, v in if v { pipDismissed = false } }
        .onChange(of: showNowPlaying && player.current != nil, initial: true) { _, v in
            TouchBarController.shared.nowPlayingShown = v
            // 재생 화면이 열리면 뒤에 숨은 검색창의 입력 포커스를 풀어 스페이스·←→ 가 바로 먹게
            if v { DispatchQueue.main.async { if let w = NSApp.keyWindow, w.firstResponder is NSText { w.makeFirstResponder(nil) } } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            // 초록 버튼·Esc 로 창 전체 화면이 풀리면 영상 전체 화면도 끝
            if player.videoFullscreen { player.videoFullscreen = false }
        }
    }

    private var mainUI: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(LinearGradient(colors: [.pink, .purple, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Text("Haru").font(.title3.weight(.bold))
                }
                .padding(.horizontal, 16)
                .padding(.top, 52)   // 창 닫기·최소화 버튼 아래로
                .padding(.bottom, 10)

                // 선택 대신 버튼: 이미 고른 메뉴를 다시 눌러도 재생 화면·하위 페이지를 닫고 첫 화면으로
                List(SidebarItem.allCases) { item in
                    let on = (selection ?? .home) == item
                    Button {
                        showNowPlaying = false; path = []; forward = []
                        selection = item
                    } label: {
                        Label(item.rawValue, systemImage: item.symbol)
                            .font(.body.weight(.medium))
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background {
                                if on {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                    .listRowSeparator(.hidden)
                }
            }
            .scrollContentBackground(.hidden)
            // 사이드바가 위쪽 툴바 띠까지 이어지게 (위에 따로 박스처럼 떠 보이던 부분 없앰)
            .ignoresSafeArea(.container, edges: .top)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
            ZStack {
                // Convx 처럼 어두운 화면: 아트워크 색은 아주 살짝만 비치게
                ArtworkBackdrop()
                    .overlay((scheme == .dark ? Color.black : Color.white).opacity(showNowPlaying && player.current != nil ? 0.15 : (scheme == .dark ? 0.86 : 0.9)))
                    .animation(.easeInOut(duration: 0.4), value: showNowPlaying)
                // 재생 화면·하위 페이지를 열어도 아래 화면(검색 결과·검색창 등)은 없애지 않고 숨겨 둔다.
                // 그래야 뒤로 가면 마지막으로 보던 검색 결과가 그대로 있다.
                let nowPlayingShown = showNowPlaying && player.current != nil
                ZStack {
                    detail
                        .opacity(path.isEmpty ? 1 : 0)
                        .allowsHitTesting(path.isEmpty)
                    // NavigationStack은 macOS에서 페이지를 플레이어 바 위에 덮어 그려서 직접 만든 페이지 스택을 쓴다.
                    if let route = path.last {
                        VStack(spacing: 0) {
                            HStack(spacing: 10) {
                                Button { goBack() } label: {
                                    Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 30, height: 30)
                                }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .keyboardShortcut("[", modifiers: .command)
                                .help("뒤로 (⌘[ 또는 ⌥←)")
                                Spacer()
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 6)
                            page(for: route)
                        }
                        .id(path.count)
                        .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                    }
                }
                .safeAreaPadding(.bottom, shortsFull ? 0 : Self.barSpace)
                .animation(.snappy(duration: 0.3), value: path)
                .environment(\.navigate) { nav($0) }
                .opacity(nowPlayingShown ? 0 : 1)
                .allowsHitTesting(!nowPlayingShown)
            }
            .animation(.spring(duration: 0.45), value: showNowPlaying)
            // 어느 화면(아티스트·믹스 페이지 포함)에서도 플레이어 바가 맨 위에 떠 있게
            .overlay(alignment: .bottom) {
                if !(showNowPlaying && player.current != nil) && !shortsFull {
                    PlayerBar(showLyrics: $showLyrics, showNowPlaying: $showNowPlaying)
                        .frame(maxWidth: 1120)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                        .frame(maxWidth: .infinity)
                        // 바 뒤로 지나가는 카드는 서서히 어두워지게
                        .background(alignment: .bottom) {
                            let base: Color = scheme == .dark ? .black : .white
                            LinearGradient(colors: [base.opacity(0), base.opacity(0.92)], startPoint: .top, endPoint: .bottom)
                                .frame(height: 160)
                                .allowsHitTesting(false)
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        // 가사 번역을 시스템 번역 창구로 처리 (앱에서는 이 경로만 번역 데이터를 제대로 찾는다)
        .background { TranslationHost() }
        // 재생 화면은 사이드바까지 덮어 창 전체를 쓴다 (Convx 처럼)
        .overlay {
            if showNowPlaying && player.current != nil {
                NowPlayingView(isPresented: $showNowPlaying)
                    .environment(\.navigate) { nav($0) }
                    .padding(.leading, 0)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.45), value: showNowPlaying)
        // 툴바를 항상 숨기면 창 닫기·최소화 버튼까지 사라진다. 재생 화면에서만 숨긴다.
        .toolbar(showNowPlaying && player.current != nil ? .hidden : .automatic, for: .windowToolbar)
        .inspector(isPresented: Binding(get: { showLyrics && !showNowPlaying }, set: { showLyrics = $0 })) {
            LyricsView()
                .inspectorColumnWidth(min: 230, ideal: 300, max: 460)
        }
        // 전체 화면에서 툴바에 따로 배경 띠가 생겨 사이드바가 그 위로 튀어나와 보이지 않게
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // 본문 위에 창 제목 "Haru" 가 겹쳐 보이지 않게
        .toolbar(removing: .title)
        .onChange(of: selection) { _, _ in showNowPlaying = false; path = []; forward = [] }
        .onChange(of: path) { _, _ in showNowPlaying = false }
        .onChange(of: player.openNowPlayingRequest) { _, _ in showNowPlaying = true }
        // 보관함에 아티스트가 비어 있는 음원이 있으면 뒤에서 채운다.
        .task {
            await YTDLP.fetchArtists(ids: library.missingArtistIDs) { map in
                library.updateArtists(map)
                for (id, a) in map { player.updateArtist(id: id, artist: a) }
            }
        }
    }

    private func nav(_ route: Route) {
        var r = route
        // 유튜브 영상을 보다가 올린 사람을 누르면 음악 아티스트 화면이 아니라 유튜브 채널 화면으로
        if player.videoSession, let c = player.current {
            let name: String? = switch r {
            case .artistName(let n): n
            case .artist(let a): a.name
            default: nil
            }
            if let name, c.artist.localizedCaseInsensitiveContains(name) || (c.channel ?? "").localizedCaseInsensitiveContains(name) {
                r = .channel(name: c.channel ?? name, videoID: c.id)
            }
        }
        if case .album(let al) = r { ArtworkLoader.shared.register(al, force: true) }
        showNowPlaying = false
        forward = []; path.append(r)
    }

    @ViewBuilder private func page(for route: Route) -> some View {
        switch route {
        case .artist(let a): ArtistView(artist: a)
        case .artistName(let n): ArtistView(artist: nil, name: n)
        case .mix(let m): MixView(mix: m)
        case .album(let al): AlbumView(album: al)
        case .channel(let n, let id): ChannelPage(name: n, videoID: id)
        case .ytPlaylist(let id, let title): YTPlaylistPage(id: id, title: title)
        case .favorites:
            TrackListView(title: "좋아요 표시한 곡", symbol: "heart.fill", tracks: library.favorites, empty: "하트를 누른 곡이 여기에 모여요.")
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection ?? .home {
        case .home: HomeView()
        case .search: SearchView()
        case .youtube: YouTubeView()
        case .shorts: ShortsMacView(active: path.isEmpty && !(showNowPlaying && player.current != nil))
        case .spotify: SpotifyView()
        case .charts: ChartsView()
        case .favorites:
            TrackListView(title: "좋아요", symbol: "heart.fill", tracks: library.favorites, empty: "하트를 누른 곡이 여기에 모여요.")
        case .recent:
            TrackListView(title: "최근 재생", symbol: "clock.fill", tracks: library.recent, empty: "아직 들은 곡이 없어요.")
        case .saved:
            TrackListView(title: "저장된 곡", symbol: "arrow.down.circle.fill", tracks: library.saved, empty: "한 번 재생한 곡은 자동으로 저장돼 오프라인에서도 들을 수 있어요.", allowDelete: true)
        case .videos: DownloadedVideosView()
        case .queue: QueueView()
        }
    }
}

// MARK: 검색

struct SearchView: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @Environment(\.navigate) private var navigate
    @State private var query = ""
    @State private var music: [Track] = []
    @State private var loading = false
    @State private var error: String?
    @State private var lastQuery = ""
    @State private var artist: ArtistInfo?
    @State private var filter: SearchFilter = .all
    @State private var selected: Track.ID?
    @AppStorage("recentSearches") private var recentRaw = ""
    @FocusState private var focused: Bool

    enum SearchFilter: String, CaseIterable, Identifiable {
        case all = "전체", songs = "노래", videos = "뮤직비디오"
        var id: String { rawValue }
    }

    private var recents: [String] { recentRaw.split(separator: "\n").map(String.init) }
    private func remember(_ q: String) {
        recentRaw = ([q] + recents.filter { $0.lowercased() != q.lowercased() }).prefix(12).joined(separator: "\n")
    }

    private static func isVideo(_ t: Track) -> Bool {
        !t.isArtTrack && t.title.lowercased().range(of: #"(\bm/?v\b|music video|뮤직비디오|official video|performance)"#, options: .regularExpression) != nil
    }
    private var filtered: [Track] {
        switch filter {
        case .all: return music
        case .songs: return music.filter { !Self.isVideo($0) }
        case .videos: return music.filter(Self.isVideo)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                searchField
                if query.trimmingCharacters(in: .whitespaces).isEmpty && music.isEmpty {
                    browse
                } else if let error {
                    ContentUnavailableView("검색하지 못했어요", systemImage: "exclamationmark.triangle", description: Text(error))
                        .frame(maxWidth: .infinity).padding(.top, 60)
                } else if loading && music.isEmpty {
                    ProgressView("검색 중…").frame(maxWidth: .infinity).padding(.top, 80)
                } else if music.isEmpty {
                    if !lastQuery.isEmpty {
                        ContentUnavailableView("‘\(lastQuery)’ 결과가 없어요", systemImage: "music.magnifyingglass",
                                               description: Text("철자를 확인하거나 다른 이름으로 찾아보세요. 일반 영상은 사이드바의 YouTube 에서 찾을 수 있어요."))
                            .frame(maxWidth: .infinity).padding(.top, 60)
                    }
                } else {
                    results
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 14)
            .padding(.bottom, 24)
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("")
        .onAppear { if music.isEmpty { focused = true } }
        // 입력을 0.8초 멈추면 자동 검색
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            await run(force: false)
        }
    }

    // MARK: 검색창

    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").font(.system(size: 17, weight: .semibold)).foregroundStyle(.secondary)
            TextField("곡, 아티스트, 뮤직비디오 검색", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 17, weight: .medium))
                .focused($focused)
                .onSubmit {
                    Task { await run(force: true) }
                    // 검색을 마치면 포커스를 풀어 단축키가 바로 먹게
                    DispatchQueue.main.async { focused = false; NSApp.keyWindow?.makeFirstResponder(nil) }
                }
            if loading { ProgressView().controlSize(.small) }
            if !query.isEmpty {
                Button { query = ""; music = []; artist = nil; lastQuery = ""; error = nil; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 50)
        .frame(maxWidth: 620)
        .background(.white.opacity(focused ? 0.14 : 0.09), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(focused ? 0.35 : 0), lineWidth: 1.5))
        .animation(.easeOut(duration: 0.15), value: focused)
        .frame(maxWidth: .infinity)
    }

    // MARK: 검색 전 화면: 최근 검색 · 둘러보기

    private static let genres: [(String, String, [Color])] = [
        ("K-POP", "K-POP 최신곡", [.pink, .purple]),
        ("힙합", "한국 힙합", [.orange, .red]),
        ("R&B", "K R&B", [.indigo, .blue]),
        ("발라드", "발라드 명곡", [.teal, .blue]),
        ("인디", "한국 인디 밴드", [.green, .teal]),
        ("J-POP", "J-POP", [.red, .pink]),
        ("팝", "Pop hits", [.blue, .cyan]),
        ("재즈", "jazz", [.brown, .orange]),
        ("록", "rock", [.gray, .red]),
        ("Lo-fi", "lofi hip hop", [.purple, .indigo]),
        ("OST", "드라마 OST", [.mint, .green]),
    ]

    private var browse: some View {
        VStack(alignment: .leading, spacing: 26) {
            if !recents.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("최근 검색").font(.system(size: 24, weight: .bold))
                        Spacer()
                        Button("모두 지우기") { recentRaw = "" }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    FlowChips(items: recents, onTap: { q in query = q; Task { await run(force: true) } },
                              onRemove: { q in recentRaw = recents.filter { $0 != q }.joined(separator: "\n") })
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("둘러보기").font(.system(size: 24, weight: .bold))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 14)], spacing: 14) {
                    ForEach(Self.genres, id: \.0) { g in
                        Button { query = g.1; Task { await run(force: true) } } label: {
                            ZStack(alignment: .topLeading) {
                                LinearGradient(colors: g.2, startPoint: .topLeading, endPoint: .bottomTrailing)
                                Text(g.0).font(.system(size: 22, weight: .heavy)).foregroundStyle(.white).padding(16)
                                Image(systemName: "music.note").font(.system(size: 54, weight: .bold)).foregroundStyle(.white.opacity(0.22))
                                    .rotationEffect(.degrees(20))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                    .padding(10)
                            }
                            .frame(height: 110)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(HoverLift())
                    }
                }
            }
        }
    }

    // MARK: 결과

    private var results: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 8) {
                ForEach(SearchFilter.allCases) { f in
                    Button { withAnimation(.snappy) { filter = f } } label: {
                        Text(f.rawValue).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(filter == f ? Color.black : .primary)
                            .padding(.horizontal, 14).frame(height: 32)
                            .background(filter == f ? Color.white : Color.white.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            let list = filtered
            if filter == .all, let first = list.first {
                HStack(alignment: .top, spacing: 26) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("상위 결과").font(.system(size: 24, weight: .bold))
                        TopResultCard(artist: artist, track: artist == nil ? first : nil,
                                      playArtist: { a in Task { let s = await DiscoverCache.shared.songs(a); if !s.isEmpty { player.play(s, startAt: 0) } } },
                                      playTrack: { player.play(list, startAt: 0) })
                    }
                    .frame(width: 400)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("노래").font(.system(size: 24, weight: .bold)).padding(.bottom, 6)
                        ForEach(Array(list.prefix(4).enumerated()), id: \.element.id) { i, t in row(t, list: list, index: i, number: nil) }
                    }
                    .frame(maxWidth: .infinity)
                }
                .animation(.spring(duration: 0.4), value: artist)
            }
            if list.count > (filter == .all ? 4 : 0) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(filter == .all ? "모든 곡" : filter.rawValue).font(.system(size: 24, weight: .bold))
                        Text("\(list.count)").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button { player.play(list, startAt: 0) } label: {
                            Label("모두 재생", systemImage: "play.fill").font(.callout.weight(.semibold)).foregroundStyle(.black)
                                .padding(.horizontal, 14).frame(height: 32).background(Color.white, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.bottom, 8)
                    ForEach(Array(list.enumerated()).dropFirst(filter == .all ? 4 : 0), id: \.element.id) { i, t in
                        row(t, list: list, index: i, number: i + 1)
                    }
                }
            } else if list.isEmpty {
                Text("이 분류에는 결과가 없어요.").foregroundStyle(.secondary).padding(.top, 20)
            }
        }
    }

    private func row(_ t: Track, list: [Track], index: Int, number: Int?) -> some View {
        TrackRow(track: t, number: number, selected: selected == t.id)
            .onTapGesture {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.62)) { selected = t.id }
                player.play(list, startAt: index)
            }
            .contextMenu { TrackMenu(track: t, play: { player.play(list, startAt: index) }) }
    }

    /// 공식 음원(자동 생성 채널·아티스트 채널) → 뮤직비디오 → 나머지(팬 가사 영상 등) 순
    private static func ranked(_ list: [Track], artist: ArtistInfo?) -> [Track] {
        let names = [artist?.name, artist?.channelTitle].compactMap { $0 }.map(flatText)
        func rank(_ t: Track) -> Int {
            let ch = flatText((t.channel ?? "").replacingOccurrences(of: " - Topic", with: ""))
            if t.isArtTrack || (t.channel ?? "").hasSuffix(" - Topic") || names.contains(ch) { return 0 }
            if t.title.lowercased().range(of: #"(\bm/?v\b|official|뮤직비디오)"#, options: .regularExpression) != nil { return 1 }
            return 2
        }
        return list.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    private static func dedupe(_ list: [Track]) -> [Track] {
        var ids = Set<String>(), keys = Set<String>()
        return list.filter { t in
            guard ids.insert(t.id).inserted else { return false }
            return keys.insert(DiscoverCache.songKey(t)).inserted
        }
    }

    private func run(force: Bool) async {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, force || q != lastQuery || error != nil else { return }
        if q != lastQuery { music = []; artist = nil }
        lastQuery = q
        remember(q)
        filter = .all
        loading = true
        error = nil
        artist = nil
        // 늦게 끝난 이전 검색이 지금 검색의 "검색 중"을 꺼 버리지 않게
        defer { if q == lastQuery { loading = false } }
        // 둘러보기 장르는 영상 검색이 아니라 YouTube Music 추천 재생목록에서 가져온다
        // (영상 검색 결과는 대부분 모음 영상이라 전부 걸러져 아무것도 안 떴다)
        if Self.genres.contains(where: { $0.1 == q }) {
            let list = await YTDLP.playlistSearch(q)
            guard q == lastQuery else { return }
            if !list.isEmpty { music = Self.dedupe(list); return }
        }
        do {
            // 일반 검색 + 노래 위주 검색을 같이 돌려서, 노래·뮤비와 일반 영상을 나눈다.
            async let extraTask = try? YTDLP.search("\(q) 노래")
            let found = try await YTDLP.search(q)
            let extra = await extraTask ?? []
            guard q == lastQuery else { return }
            music = Self.ranked(Self.dedupe((found + extra).filter(YTDLP.isMusic)), artist: nil)

            // "lofi", "드라이브 노래" 처럼 곡 하나가 아닌 말은 다 걸러질 수 있다 → 추천 재생목록으로
            if music.isEmpty {
                let list = await YTDLP.playlistSearch(q)
                guard q == lastQuery else { return }
                music = Self.dedupe(list)
            }

            // 아티스트 카드 (한국어로 검색해도 영어 이름 아티스트를 찾는다) + 그 아티스트 곡을 노래 탭 맨 앞에
            Task {
                guard let a = await DiscoverCache.shared.artist(q, hints: found + extra), q == lastQuery else { return }
                artist = a
                let songs = await DiscoverCache.shared.songs(a)
                guard q == lastQuery else { return }
                music = Self.ranked(Self.dedupe(Array(songs.prefix(15)) + music), artist: a)
            }

            // "Release - Topic" 처럼 아티스트를 모르는 음원은 뒤에서 채운다.
            let missing = music.filter { $0.artist.isEmpty }.map(\.id)
            await YTDLP.fetchArtists(ids: missing) { map in
                guard q == lastQuery else { return }
                for i in music.indices { if let a = map[music[i].id] { music[i].artist = a } }
                for (id, a) in map { player.updateArtist(id: id, artist: a) }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: 곡 목록

struct TrackListView: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    let title: String
    var symbol: String = "music.note"
    var subtitle: String? = nil
    let tracks: [Track]
    let empty: String
    var allowDelete = false
    var loading = false
    var top: AnyView? = nil
    var details: [String: String] = [:]
    @Environment(\.navigate) private var navigate
    @State private var selected: Track.ID?

    var body: some View {
        if tracks.isEmpty && top == nil {
            ContentUnavailableView(title, systemImage: symbol, description: Text(empty))
        } else {
            // 기본 List 선택(파란 직사각형) 대신: 둥근 리퀴드 글래스가 톡 부풀어 오르며 선택된다
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if let top { top.padding(.horizontal, 8) }
                    header
                    if tracks.isEmpty {
                        Text(empty).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 20)
                    }
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                        TrackRow(track: t, number: i + 1, detail: details[t.id], selected: selected == t.id)
                            .onTapGesture {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.62)) { selected = t.id }
                                play(t)
                            }
                            .contextMenu { menu(t) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private func menu(_ t: Track) -> some View {
        TrackMenu(track: t, play: { play(t) })
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 30, weight: .bold))
                HStack(spacing: 6) {
                    if let subtitle { Text(subtitle) }
                    Text("\(tracks.count)곡")
                    if loading { ProgressView().controlSize(.small) }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Spacer()
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button { player.play(tracks, startAt: 0) } label: {
                        Label("재생", systemImage: "play.fill").padding(.horizontal, 6)
                    }
                    .buttonStyle(.glassProminent)
                    Button { player.play(tracks.shuffled(), startAt: 0) } label: {
                        Label("셔플", systemImage: "shuffle").padding(.horizontal, 6)
                    }
                    .buttonStyle(.glass)
                }
                .controlSize(.large)
            }
        }
        .padding(.top, 18)
        .padding(.bottom, 10)
        .padding(.horizontal, 8)
    }

    private func play(_ t: Track) {
        if let i = tracks.firstIndex(of: t) { player.play(tracks, startAt: i) }
    }
}

struct TrackRow: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    let track: Track
    var number: Int? = nil
    var detail: String? = nil
    var selected = false
    @State private var hover = false

    private var isCurrent: Bool { player.current?.id == track.id }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Artwork(track: track, size: 48, corner: 10)
                if isCurrent {
                    RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.45)).frame(width: 48, height: 48)
                    Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                        .symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                        .foregroundStyle(.white)
                } else if hover {
                    RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.35)).frame(width: 48, height: 48)
                    Image(systemName: "play.fill").foregroundStyle(.white)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.body.weight(isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(1)
                Group {
                    if track.artist.isEmpty {
                        Text("아티스트 불러오는 중…").redacted(reason: .placeholder)
                    } else {
                        Text(track.artist)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 12)
            if AppPaths.audioFile(for: track.id) != nil {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tertiary).help("저장됨")
            }
            if let detail { Text(detail).font(.callout.monospacedDigit()).foregroundStyle(.tertiary).frame(minWidth: 90, alignment: .trailing) }
            Text(track.durationText).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Button { library.toggleFavorite(track) } label: {
                Image(systemName: library.isFavorite(track) ? "heart.fill" : "heart")
                    .foregroundStyle(library.isFavorite(track) ? Color.pink : .secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .opacity(hover || library.isFavorite(track) ? 1 : 0.4)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background {
            if selected {
                // 선택: 둥근 리퀴드 글래스 알약이 살짝 튀어 오른다
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.clear)
                    .glassEffect(.regular.tint(.accentColor.opacity(0.18)).interactive(), in: .rect(cornerRadius: 20, style: .continuous))
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            } else if hover || isCurrent {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.primary.opacity(isCurrent ? 0.10 : 0.06))
            }
        }
        .scaleEffect(selected ? 1.012 : 1)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        // 잠깐 머물면(0.35초) 미리 불러 둔다 → 누르면 바로 재생
        .task(id: hover) {
            guard hover else { return }
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { player.warm(track) }
        }
        .animation(.easeOut(duration: 0.15), value: hover)
    }
}

// MARK: 대기열

struct QueueView: View {
    var title = "재생 대기열"
    /// 있으면 제목 옆에 닫기 버튼
    var onClose: (() -> Void)? = nil
    @Environment(Player.self) private var player

    var body: some View {
        if player.queue.isEmpty {
            ContentUnavailableView("대기열이 비어 있어요", systemImage: "list.bullet")
        } else {
            List {
                HStack {
                    Text(title).font(.system(size: 30, weight: .bold))
                    Spacer()
                    if let onClose {
                        Button(action: onClose) { Image(systemName: "xmark").font(.title3) }.buttonStyle(.plain).help("닫기 (C)")
                    }
                }
                    .padding(.top, 18).padding(.bottom, 8).padding(.horizontal, 8)
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                ForEach(Array(player.queue.enumerated()), id: \.offset) { i, t in
                    TrackRow(track: t)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .onTapGesture { player.jump(to: i) }
                        .contextMenu {
                            TrackMenu(track: t, play: { player.jump(to: i) },
                                      removeFromQueue: i != player.index ? { player.removeFromQueue(at: i) } : nil)
                        }
                }
                .onMove { player.moveInQueue(from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }
}


// MARK: 검색 보조 뷰

/// 상위 결과: 아티스트(있으면) 또는 첫 곡을 크게
struct TopResultCard: View {
    @Environment(\.navigate) private var navigate
    let artist: ArtistInfo?
    let track: Track?
    let playArtist: (ArtistInfo) -> Void
    let playTrack: () -> Void
    @State private var hover = false

    var body: some View {
        Button {
            if let artist { navigate(.artist(artist)) } else { playTrack() }
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                if let artist {
                    ArtistImage(url: artist.imageURL, size: 104).shadow(color: .black.opacity(0.35), radius: 10, y: 5)
                    Text(artist.name).font(.system(size: 32, weight: .heavy)).lineLimit(1)
                    pill("아티스트")
                } else if let track {
                    Artwork(track: track, size: 104, corner: 8).shadow(color: .black.opacity(0.35), radius: 10, y: 5)
                    Text(track.title).font(.system(size: 28, weight: .heavy)).lineLimit(2)
                    HStack(spacing: 8) { pill("노래"); Text(track.artist).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: 236, alignment: .topLeading)
            .background(.white.opacity(hover ? 0.13 : 0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                Button { if let artist { playArtist(artist) } else { playTrack() } } label: {
                    Image(systemName: "play.fill").font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 52, height: 52).background(Color.green, in: Circle())
                        .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
                }
                .buttonStyle(.plain)
                .padding(18)
                .opacity(hover ? 1 : 0)
                .offset(y: hover ? 0 : 8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.18), value: hover)
    }

    private func pill(_ s: String) -> some View {
        Text(s).font(.system(size: 12, weight: .bold)).padding(.horizontal, 10).padding(.vertical, 4)
            .background(.black.opacity(0.35), in: Capsule())
    }
}

/// 줄바꿈되는 칩 목록 (최근 검색)
struct FlowChips: View {
    let items: [String]
    let onTap: (String) -> Void
    let onRemove: (String) -> Void
    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(items, id: \.self) { q in
                HStack(spacing: 6) {
                    Button { onTap(q) } label: { Text(q).font(.system(size: 13, weight: .medium)) }.buttonStyle(.plain)
                    Button { onRemove(q) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 12).frame(height: 32)
                .background(.white.opacity(0.09), in: Capsule())
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > w, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += s.width + spacing; row = max(row, s.height)
        }
        return CGSize(width: w, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += row + spacing; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; row = max(row, s.height)
        }
    }
}

/// 마우스를 올리면 살짝 커지는 버튼
struct HoverLift: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : (hover ? 1.03 : 1))
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.15), value: hover)
    }
}
