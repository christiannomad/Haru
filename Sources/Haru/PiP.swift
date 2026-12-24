import AppKit
import AVFoundation
import SwiftUI

/// 눌렀을 때 키 입력을 받을 수 있는 PIP 창 (i = Haru 로 돌아가기). 다른 앱을 앞에서 밀어내지는 않는다.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// 영상 화면을 벗어나도 영상이 계속 보이는 떠 있는 작은 창 (웨일 PIP처럼 원하는 곳에 두고 크기 조절)
@MainActor
final class PiPWindow {
    static let shared = PiPWindow()
    private var panel: NSPanel?
    /// "앱으로 돌아가기"
    var onReturn: (() -> Void)?
    /// 닫기 버튼
    var onClose: (() -> Void)?
    var isShown: Bool { panel?.isVisible ?? false }

    func show(_ player: Player) {
        if panel == nil {
            let p = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 270),
                            styleMask: [.borderless, .resizable, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            p.hasShadow = true
            p.backgroundColor = .clear
            p.isOpaque = false
            p.minSize = NSSize(width: 240, height: 135)
            p.contentAspectRatio = NSSize(width: 16, height: 9)
            let host = NSHostingView(rootView: PiPContent().environment(player))
            host.wantsLayer = true
            host.layer?.cornerRadius = 12
            host.layer?.masksToBounds = true
            p.contentView = host
            // 처음엔 화면 오른쪽 아래, 그다음부턴 마지막 위치
            if !p.setFrameUsingName("MusicGlassPiP"), let vf = NSScreen.main?.visibleFrame {
                p.setFrame(NSRect(x: vf.maxX - 500, y: vf.minY + 20, width: 480, height: 270), display: false)
            }
            p.setFrameAutosaveName("MusicGlassPiP")
            panel = p
        }
        if let s = player.avPlayer.currentItem?.presentationSize, s.width > 0, s.height > 0 {
            panel?.contentAspectRatio = s
        }
        panel?.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    // MARK: 크기 조절 (모서리 손잡이 · 작게/중간/크게 · 트랙패드 핀치)

    /// 왼쪽 위 모서리는 고정하고 가로 폭을 바꾼다 (비율 유지)
    func setWidth(_ width: CGFloat, from base: NSRect? = nil) {
        guard let p = panel else { return }
        let f = base ?? p.frame
        let ar = p.contentAspectRatio.height > 0 ? p.contentAspectRatio.width / p.contentAspectRatio.height : 16.0 / 9
        let maxW = (p.screen ?? NSScreen.main)?.visibleFrame.width ?? 1600
        let w = min(max(width, 240), maxW * 0.9)
        p.setFrame(NSRect(x: f.minX, y: f.maxY - w / ar, width: w, height: w / ar), display: true)
    }
    var currentWidth: CGFloat { panel?.frame.width ?? 480 }
}

struct PiPContent: View {
    @Environment(Player.self) private var player
    @State private var hover = false
    @State private var pinchBase: CGFloat?
    @AppStorage("captionScale") private var captionScale = 1.0
    private var currentWidth: CGFloat { PiPWindow.shared.currentWidth }
    private var subtitleText: String? {
        if let c = player.currentCaption, !c.isEmpty { return c }
        return player.lyrics.synced.last(where: { $0.time <= player.currentTime + 0.25 })?.text
    }

    var body: some View {
        ZStack {
            PlayerLayerView(player: player.avPlayer)
                .gesture(WindowDragGesture())
                .onTapGesture(count: 2) { PiPWindow.shared.onReturn?() }
                .gesture(MagnifyGesture()
                    .onChanged { v in
                        if pinchBase == nil { pinchBase = PiPWindow.shared.currentWidth }
                        PiPWindow.shared.setWidth((pinchBase ?? 480) * v.magnification)
                    }
                    .onEnded { _ in pinchBase = nil })
            // 영상 자막이 있으면 자막, 없으면 지금 부르는 가사 한 줄
            if let line = subtitleText, !line.isEmpty {
                VStack {
                    Spacer()
                    Text(line)
                        .font(.system(size: max(11, currentWidth * 0.04) * captionScale, weight: .medium))
                        .foregroundStyle(.white).multilineTextAlignment(.center).lineLimit(3)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                        .padding(.bottom, hover ? 40 : 12).padding(.horizontal, 10)
                }
                .allowsHitTesting(false)
            }
            if hover {
                Color.black.opacity(0.35).allowsHitTesting(false)
                VStack {
                    HStack {
                        Button { PiPWindow.shared.onReturn?() } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 28, height: 28)
                        }
                        .help("앱에서 보기")
                        Spacer()
                        Button { PiPWindow.shared.onClose?() } label: {
                            Image(systemName: "xmark").frame(width: 28, height: 28)
                        }
                        .help("PIP 닫기")
                    }
                    Spacer()
                    if let t = player.current {
                        Text(t.title).font(.caption.weight(.semibold)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
                HStack(spacing: 28) {
                    Button { player.seek(to: max(0, player.currentTime - 10)) } label: { Image(systemName: "gobackward.10").font(.title2) }
                    Button { player.togglePlay() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 30))
                    }
                    Button { player.seek(to: min(player.duration, player.currentTime + 10)) } label: { Image(systemName: "goforward.10").font(.title2) }
                }
            }
            // 크기: 작게 · 중간 · 크게
            if hover {
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        Spacer()
                        ForEach([("S", CGFloat(320)), ("M", CGFloat(520)), ("L", CGFloat(820))], id: \.0) { label, w in
                            Button { PiPWindow.shared.setWidth(w) } label: {
                                Text(label).font(.system(size: 11, weight: .bold)).frame(width: 24, height: 22)
                                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                            }.help("크기 \(label)")
                        }
                    }
                    .padding(8)
                }
            }
            // 아래 얇은 진행선
            GeometryReader { g in
                Rectangle().fill(.red)
                    .frame(width: g.size.width * min(1, player.currentTime / max(player.duration, 1)), height: 3)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .allowsHitTesting(false)
            .opacity(hover ? 1 : 0)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(.black)
        .onHover { h in withAnimation(.easeInOut(duration: 0.15)) { hover = h } }
    }
}
