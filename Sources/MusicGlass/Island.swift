import SwiftUI
import AppKit

// MARK: 다이내믹 아일랜드처럼 화면 맨 위(노치)에서 내려오는 미니 플레이어
// 메뉴 막대의 음표 아이콘을 누르면 노치 크기의 검은 알약이 아래로 부풀어 오르며 열린다.

@MainActor @Observable
final class IslandState {
    var expanded = false
}

@MainActor
final class IslandController: NSObject {
    static let shared = IslandController()
    private var statusItem: NSStatusItem?
    private var panel: NSPanel?
    private var outsideMonitor: Any?
    private let state = IslandState()
    private let size = NSSize(width: 440, height: 230)

    func setup(player: Player, library: Library) {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Haru")
        item.button?.target = self
        item.button?.action = #selector(toggle)
        statusItem = item

        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar + 1          // 메뉴 막대 위(노치 자리)에 그린다
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isMovable = false
        p.hidesOnDeactivate = false
        let host = FirstClickHostingView(rootView:
            IslandView(state: state, close: { [weak self] in self?.close() })
                .environment(player)
                .environment(library)
                .environment(\.colorScheme, .dark))
        host.frame = NSRect(origin: .zero, size: size)
        p.contentView = host
        panel = p
    }

    @objc func toggle() { state.expanded ? close() : open() }

    func open() {
        guard let panel else { return }
        let screen = statusItem?.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let f = screen.frame
        panel.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.maxY - size.height))
        panel.orderFrontRegardless()
        // 한 프레임 뒤에 펼쳐야 부풀어 오르는 애니메이션이 보인다
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { self.state.expanded = true }
        }
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func close() {
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
        guard state.expanded else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { state.expanded = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) { [weak self] in
            guard let self, !self.state.expanded else { return }
            self.panel?.orderOut(nil)
        }
    }
}

/// 비활성 패널에서도 첫 클릭부터 버튼이 눌리게
final class FirstClickHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct IslandView: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    let state: IslandState
    let close: () -> Void

    @State private var colors: [Color] = [.white.opacity(0.8)]

    private func openApp() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        close()
    }

    private var w: CGFloat { state.expanded ? 420 : 190 }
    private var h: CGFloat { state.expanded ? (player.current == nil ? 120 : 210) : 34 }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                UnevenRoundedRectangle(topLeadingRadius: state.expanded ? 18 : 10, bottomLeadingRadius: state.expanded ? 40 : 17,
                                       bottomTrailingRadius: state.expanded ? 40 : 17, topTrailingRadius: state.expanded ? 18 : 10,
                                       style: .continuous)
                    .fill(.black)
                    .shadow(color: .black.opacity(state.expanded ? 0.45 : 0), radius: 18, y: 8)
                    // 버튼이 아닌 빈 곳을 누르면 바로 접힌다
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                if state.expanded {
                    content
                        .padding(.horizontal, 26)
                        .padding(.top, player.current == nil ? 0 : 40)   // 곡이 없으면 검은 모양 정가운데
                        .frame(width: w, height: h, alignment: player.current == nil ? .center : .top)
                        .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
                }
            }
            .frame(width: w, height: h)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var content: some View {
        if let t = player.current {
            VStack(spacing: 12) {
                HStack(spacing: 14) {
                    // 앨범아트·제목을 누르면 앱 창이 열린다
                    Button(action: openApp) {
                        HStack(spacing: 14) {
                            Artwork(track: t, size: 58, large: true, corner: 12)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(t.title).font(.headline).foregroundStyle(.white).lineLimit(1)
                                Text(t.artist).font(.subheadline).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("앱 열기")
                    Spacer(minLength: 8)
                    Equalizer(playing: player.isPlaying, colors: colors)
                }
                .task(id: t.id) {
                    guard let img = await ArtworkLoader.shared.image(for: t, large: false) else { return }
                    let c = await Task.detached(priority: .utility) { artworkPalette(img) }.value
                    withAnimation(.easeInOut(duration: 0.5)) { colors = c }
                }
                ProgressBar()
                HStack {
                    Button { library.toggleFavorite(t) } label: {
                        Image(systemName: library.isFavorite(t) ? "heart.fill" : "heart")
                            .foregroundStyle(library.isFavorite(t) ? Color.pink : .white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    TransportControls()
                    Spacer()
                    DownloadButton()
                }
                .foregroundStyle(.white)
            }
        } else {
            HStack(spacing: 10) {
                Image(systemName: "music.note").font(.title3).foregroundStyle(.white.opacity(0.6))
                Text("재생 중인 곡이 없어요").foregroundStyle(.white.opacity(0.75))
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }
}

/// 재생 중일 때 움직이는 막대 — 실제 재생 소리 크기를 따라 움직이고, 앨범아트 색으로 칠한다
struct Equalizer: View {
    let playing: Bool
    var colors: [Color] = [.white]
    @State private var levels: [CGFloat] = [0.1, 0.1, 0.1, 0.1, 0.1]
    private let tick = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()
    private let weights: [CGFloat] = [0.8, 1.0, 0.9, 1.0, 0.75]

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<5, id: \.self) { i in
                Capsule()
                    .fill(LinearGradient(colors: colors.count > 1 ? colors : [colors.first ?? .white, (colors.first ?? .white).opacity(0.7)],
                                         startPoint: .bottom, endPoint: .top))
                    .frame(width: 3.5, height: 4 + 22 * levels[i])
            }
        }
        .frame(width: 30, height: 28)
        .onReceive(tick) { _ in step() }
    }

    private func step() {
        var target: [CGFloat]
        if !playing {
            target = Array(repeating: 0, count: 5)
        } else if let l = AudioMeter.shared.levels {
            target = l.enumerated().map { CGFloat($0.element) * weights[$0.offset] }
        } else {
            // 소리 데이터가 없으면(영상 스트림 등) 부드러운 가짜 움직임
            let t = Date().timeIntervalSinceReferenceDate
            target = (0..<5).map { i in CGFloat((sin(t * (6 + Double(i) * 1.9) + Double(i) * 1.3) + 1) / 2) * 0.8 + 0.1 }
        }
        // 올라갈 땐 빠르게, 내려갈 땐 천천히 (실제 레벨미터처럼)
        levels = zip(levels, target).map { cur, tgt in tgt > cur ? cur + (tgt - cur) * 0.6 : cur + (tgt - cur) * 0.18 }
    }
}

/// 앨범아트에서 선명한 색 2~3개를 뽑는다 (가장 채도 높은 색 + 색상이 다른 색)
nonisolated func artworkPalette(_ image: NSImage) -> [Color] {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [.white] }
    let n = 24
    var px = [UInt8](repeating: 0, count: n * n * 4)
    guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [.white] }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
    var cands: [(h: CGFloat, s: CGFloat, b: CGFloat, score: CGFloat)] = []
    for i in stride(from: 0, to: px.count, by: 4) {
        let c = NSColor(red: CGFloat(px[i]) / 255, green: CGFloat(px[i + 1]) / 255, blue: CGFloat(px[i + 2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        guard b > 0.25 else { continue }
        cands.append((h, s, b, s * 0.7 + b * 0.3))
    }
    cands.sort { $0.score > $1.score }
    var picked: [(h: CGFloat, s: CGFloat, b: CGFloat)] = []
    for c in cands where c.s > 0.25 {
        if picked.allSatisfy({ min(abs($0.h - c.h), 1 - abs($0.h - c.h)) > 0.08 }) { picked.append((c.h, c.s, c.b)) }
        if picked.count == 3 { break }
    }
    // 무채색 앨범아트면 밝은 회색/흰색
    if picked.isEmpty { return [Color(white: 0.75), .white] }
    let out = picked.map { Color(hue: $0.h, saturation: min(1, $0.s * 1.1), brightness: max(0.75, $0.b)) }
    return out.count == 1 ? [out[0], out[0].opacity(0.65)] : out
}
