import AppKit
import AVFoundation
import SwiftUI

/// 컨트롤 없는 AVPlayerLayer 화면
struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()
        private var readyObs: NSKeyValueObservation?
        override init(frame: NSRect) {
            super.init(frame: frame)
            // 첫 프레임이 나올 준비가 되면 타이밍 로그에 기록
            readyObs = playerLayer.observe(\.isReadyForDisplay, options: [.new]) { _, change in
                if change.newValue == true { DispatchQueue.main.async { MainActor.assumeIsolated { TimingLog.videoLayerReady() } } }
            }
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.clear.cgColor   // 검은 바탕은 감싸는 쪽이 깐다
            playerLayer.videoGravity = .resizeAspect
            layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> LayerView {
        let v = LayerView()
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ v: LayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
}

/// YouTube 스타일 동영상 플레이어: 마우스를 올리면 컨트롤, 빨간 진행 바, 설정(화질·자막), 자막, 영화관 모드, 전체 화면
struct VideoStage: View {
    @Environment(Player.self) private var player
    @Binding var theater: Bool
    var fullscreen = false
    @AppStorage("ambilight") private var ambient = true
    @AppStorage("captionScale") private var captionScale = 1.0
    @State private var sizeNotice: String?
    @State private var sizeTask: Task<Void, Never>?
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var flash: String?
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 앰비언트 라이트: 전체 화면은 위아래 검은 여백에 빛을 채우고, 재생 화면은 바탕(NowPlaying)이 그린다
                if fullscreen || !ambient { Color.black }
                if fullscreen && ambient { AmbilightLayer(player: player.avPlayer, stage: CGRect(origin: .zero, size: geo.size)) }
                PlayerLayerView(player: player.avPlayer)

                if player.videoLoading {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.large)
                        Text("뮤직비디오 찾는 중…").font(.callout).foregroundStyle(.white.opacity(0.8))
                    }
                }
                if player.isBuffering && !player.videoLoading {
                    ProgressView().controlSize(.large).tint(.white)
                }
                if let err = player.videoError {
                    Text(err).foregroundStyle(.white).padding().glassEffect(.regular, in: .rect(cornerRadius: 14))
                }

                // 자막
                if let caption = player.currentCaption {
                    VStack {
                        Spacer()
                        Text(caption)
                            .font(.system(size: max(14, geo.size.height * 0.04) * captionScale, weight: .medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                            .padding(.bottom, showControls ? 70 : 24)
                            .animation(.easeOut(duration: 0.2), value: showControls)
                    }
                    .allowsHitTesting(false)
                }

                if let n = player.captionNotice {
                    VStack {
                        Text(n).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .glassEffect(.regular, in: .capsule)
                            .padding(.top, 20)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                if let n = player.skipNotice {
                    VStack {
                        HStack(spacing: 10) {
                            Text("\(n.seg.label) 구간을 건너뛰었어요").font(.system(size: 14, weight: .semibold))
                            Button("되돌리기") { player.undoSkip() }
                                .buttonStyle(.plain).font(.system(size: 14, weight: .bold)).foregroundStyle(.yellow)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.top, 20)
                        Spacer()
                    }
                    .transition(.opacity)
                } else if let sizeNotice = sizeNotice ?? player.toast {
                    VStack {
                        Text(sizeNotice).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.7), in: Capsule())
                            .padding(.top, 20)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                // 가운데 재생/일시정지 표시 (클릭할 때 잠깐)
                if let flash {
                    Image(systemName: flash)
                        .font(.system(size: 34))
                        .foregroundStyle(.white)
                        .frame(width: 76, height: 76)
                        .background(.black.opacity(0.5), in: Circle())
                        .transition(.scale(scale: 1.3).combined(with: .opacity))
                }

                // 클릭 영역
                Color.clear
                    .contentShape(Rectangle())
                    // 누르고 있으면 2배속, 떼면 원래대로
                    .onLongPressGesture(minimumDuration: 0.35, maximumDistance: 30, perform: { player.beginBoost() },
                                        onPressingChanged: { pressing in if !pressing { player.endBoost() } })
                    // 더블클릭 = 전체 화면 켜고 끄기. 두 번째 클릭을 직접 세서 놓치지 않는다 (첫 클릭의 멈춤은 되돌린다)
                    .onTapGesture {
                        guard Date().timeIntervalSince(AppActivation.lastActive) > 0.4,
                              Date().timeIntervalSince(player.boostEndedAt) > 0.3 else { return }
                        togglePlay()
                        if NSApp.currentEvent?.clickCount == 2 { toggleFullScreen() }
                    }

                VStack {
                    Spacer()
                    if showControls || !player.isPlaying {
                        VideoControls(theater: $theater, onFullScreen: toggleFullScreen)
                            .transition(.opacity)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: fullscreen ? 0 : theater ? 12 : 18, style: .continuous))
            .onContinuousHover { phase in
                switch phase {
                case .active: hovering = true; poke()
                case .ended: hovering = false; if player.isPlaying { withAnimation { showControls = false } }
                }
            }
            .onAppear { poke() }
            .onChange(of: captionScale) { _, v in
                sizeNotice = "자막 크기 \(Int((v * 100).rounded()))%"
                sizeTask?.cancel()
                sizeTask = Task {
                    try? await Task.sleep(for: .seconds(1.2))
                    if !Task.isCancelled { sizeNotice = nil }
                }
            }
        }
    }

    private func togglePlay() {
        player.togglePlay()
        withAnimation(.easeOut(duration: 0.15)) { flash = player.isPlaying ? "play.fill" : "pause.fill" }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            withAnimation(.easeOut(duration: 0.3)) { flash = nil }
        }
        poke()
    }

    private func poke() {
        withAnimation(.easeOut(duration: 0.15)) { showControls = true }
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, player.isPlaying else { return }
            withAnimation(.easeOut(duration: 0.4)) { showControls = false }
            // 영상 위에 가만히 있으면 커서도 숨긴다 (마우스를 움직이면 다시 보이고 컨트롤도 다시 뜬다)
            if hovering { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }

    private func toggleFullScreen() {
        player.toggleVideoFullscreen()
    }
}

struct VideoControls: View {
    @Environment(Player.self) private var player
    @Binding var theater: Bool
    let onFullScreen: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            VideoScrubber()
            HStack(spacing: 18) {
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").contentTransition(.symbolEffect(.replace))
                }
                Button { player.next() } label: { Image(systemName: "forward.end.fill") }
                VolumeSlider()
                Text("\(formatTime(player.currentTime)) / \(formatTime(player.duration))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
                if let c = player.currentChapter {
                    Text("· \(c.title)").font(.callout.weight(.semibold)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
                } else if let v = player.video, !v.title.isEmpty {
                    Text("· \(v.title)").font(.callout).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                Spacer()

                if !player.chapters.isEmpty {
                    Menu {
                        ForEach(Array(player.chapters.enumerated()), id: \.offset) { i, c in
                            Button { player.seek(to: c.start) } label: {
                                let now = Chapters.current(player.chapters, at: player.currentTime) == i
                                Text("\(now ? "▶ " : "")\(formatTime(c.start))  \(c.title)")
                            }
                        }
                    } label: { Image(systemName: "list.bullet.indent") }
                    .menuStyle(.button).menuIndicator(.hidden).fixedSize()
                    .help("챕터")
                }

                // 자막 버튼 (CC)
                Button { toggleCaptions() } label: {
                    Image(systemName: player.subtitle == nil ? "captions.bubble" : "captions.bubble.fill")
                        .overlay(alignment: .bottom) {
                            if player.subtitle != nil {
                                Rectangle().fill(.red).frame(width: 18, height: 2).offset(y: 6)
                            }
                        }
                }
                .disabled(player.video?.subtitles.isEmpty ?? true)
                .help(player.video?.subtitles.isEmpty ?? true ? "자막 없음" : "자막 (⇧C)")

                SettingsMenu()

                Button { theater.toggle() } label: {
                    Image(systemName: theater ? "rectangle.inset.filled" : "rectangle")
                }
                .help("영화관 모드")

                Button(action: onFullScreen) {
                    Image(systemName: player.videoFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .help("전체 화면 (f · 더블클릭)")
            }
            .font(.title3)
            .buttonStyle(.plain)
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .padding(.top, 30)
        .padding(.bottom, 12)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
    }

    private func toggleCaptions() { player.toggleCaptions() }
}

/// 설정(톱니바퀴): 화질 · 자막
struct SettingsMenu: View {
    @Environment(Player.self) private var player

    var body: some View {
        Menu {
            Section("화질") {
                Button { player.quality = nil } label: {
                    if player.quality == nil { Label("자동", systemImage: "checkmark") } else { Text("자동") }
                }
                ForEach(player.video?.heights ?? [], id: \.self) { h in
                    Button { player.quality = h } label: {
                        let name = h >= 2160 ? "\(h)p 4K" : h >= 1080 ? "\(h)p HD" : "\(h)p"
                        if player.quality == h { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                }
            }
            Section("재생 속도") {
                ForEach(Player.speeds, id: \.self) { s in
                    Button { player.speed = s } label: {
                        if player.speed == s { Label(player.speedText(s), systemImage: "checkmark") } else { Text(player.speedText(s)) }
                    }
                }
            }
            Toggle("낚시 제목 바로잡기 (DeArrow)", isOn: Binding(get: { YTExtras.dearrowEnabled }, set: { UserDefaults.standard.set($0, forKey: "dearrow") }))
            Toggle("스폰서·홍보 구간 건너뛰기", isOn: Binding(get: { SponsorBlock.enabled }, set: { UserDefaults.standard.set($0, forKey: "sponsorBlock") }))
            Toggle("앰비언트 라이트", isOn: Binding(get: { UserDefaults.standard.object(forKey: "ambilight") as? Bool ?? true },
                                                       set: { UserDefaults.standard.set($0, forKey: "ambilight") }))
            Section("자막") {
                Button { player.subtitle = nil } label: {
                    if player.subtitle == nil { Label("사용 안함", systemImage: "checkmark") } else { Text("사용 안함") }
                }
                ForEach(player.video?.subtitles ?? []) { s in
                    Button { player.subtitle = s } label: {
                        if player.subtitle?.id == s.id { Label(s.name, systemImage: "checkmark") } else { Text(s.name) }
                    }
                }
                if player.video?.subtitles.isEmpty ?? true {
                    Text("이 영상에는 자막이 없어요")
                }
            }
        } label: {
            Image(systemName: "gearshape.fill")
                .overlay(alignment: .topTrailing) {
                    if let q = player.quality, q >= 720 {
                        Text("HD").font(.system(size: 7, weight: .heavy))
                            .padding(.horizontal, 2)
                            .background(.red, in: RoundedRectangle(cornerRadius: 2))
                            .offset(x: 8, y: -6)
                    }
                }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("설정")
    }
}

/// YouTube 같은 빨간 진행 바: 마우스를 올리면 두꺼워지고 동그란 손잡이가 생긴다.
struct VideoScrubber: View {
    @Environment(Player.self) private var player
    @State private var hover = false
    @State private var dragValue: Double?
    @State private var hoverX: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let dur = max(player.duration, 1)
            let value = dragValue ?? player.currentTime
            let x = CGFloat(value / dur) * geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                if let hx = hoverX {
                    Capsule().fill(.white.opacity(0.35)).frame(width: hx)
                }
                Capsule().fill(.red).frame(width: max(0, x))
                ForEach(player.chapters.dropFirst(), id: \.self) { c in
                    Rectangle().fill(.black.opacity(0.75)).frame(width: 2)
                        .offset(x: CGFloat(c.start / dur) * geo.size.width - 1)
                }
                Circle().fill(.red)
                    .frame(width: hover || dragValue != nil ? 13 : 0, height: hover || dragValue != nil ? 13 : 0)
                    .offset(x: x - 6.5)
                if let hx = hoverX {
                    let hoverT = Double(hx / geo.size.width) * dur
                    Text(formatTime(hoverT) + (Chapters.current(player.chapters, at: hoverT).map { "  " + player.chapters[$0].title } ?? ""))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .lineLimit(1).fixedSize()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                        .offset(x: min(max(hx - 22, 0), max(0, geo.size.width - 200)), y: -22)
                }
            }
            .frame(height: hover || dragValue != nil ? 5 : 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let p): hover = true; hoverX = min(max(0, p.x), geo.size.width)
                case .ended: hover = false; hoverX = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in dragValue = Double(min(max(0, g.location.x), geo.size.width) / geo.size.width) * dur }
                .onEnded { _ in
                    if let v = dragValue { player.seek(to: v) }
                    dragValue = nil
                })
            .animation(.easeOut(duration: 0.12), value: hover)
        }
        .frame(height: 16)
    }
}


/// 다른 앱에서 돌아오며 누른 첫 클릭은 창만 앞으로 가져오고, 영상 재생/일시정지로 먹지 않게 한다.
enum AppActivation {
    nonisolated(unsafe) static var lastActive = Date.distantPast
    static func observe() {
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in lastActive = Date() }
    }
}
