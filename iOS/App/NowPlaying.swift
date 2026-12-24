import SwiftUI

// MARK: 탭 막대 위 미니 플레이어 (리퀴드 글라스)

struct MiniPlayer: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    var body: some View {
        if let t = player.current {
            HStack(spacing: 10) {
                Artwork(url: store.artURL(t), radius: 6).frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 0) {
                    Text(t.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    Text(t.artist).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                if player.isLoading { ProgressView().controlSize(.small) }
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 20))
                        .frame(width: 34, height: 34).contentTransition(.symbolEffect(.replace))
                }
                Button { player.next() } label: { Image(systemName: "forward.fill").font(.system(size: 18)).frame(width: 34, height: 34) }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
        } else {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 6).fill(Color.amCard).frame(width: 34, height: 34)
                    .overlay(Image(systemName: "music.note").foregroundStyle(.secondary))
                Text(L("재생 중이 아님", "Not Playing")).font(.system(size: 14)).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
        }
    }
}

// MARK: 지금 재생 중

struct NowPlayingView: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .art
    @State private var scrub: Double?
    @State private var showEQ = false
    @Namespace private var art
    enum Mode { case art, lyrics, queue }

    var body: some View {
        let t = player.current
        let url = t.map { store.artURL($0, large: true) }
        ZStack {
        ArtBackground(url: url).ignoresSafeArea()
            .sheet(isPresented: $showEQ) { EqualizerPanel().presentationDetents([.height(340)]) }
        GeometryReader { geo in
            VStack(spacing: 0) {
                Capsule().fill(.white.opacity(0.35)).frame(width: 36, height: 5).padding(.top, 8).padding(.bottom, 10)

                switch mode {
                case .art:
                    Spacer(minLength: 0)
                    Artwork(url: url, radius: 12)
                        .matchedGeometryEffect(id: "art", in: art)
                        .frame(width: min(geo.size.width - 56, geo.size.height * 0.52), height: min(geo.size.width - 56, geo.size.height * 0.52))
                        .scaleEffect(player.isPlaying || player.isLoading ? 1 : 0.8)
                        .shadow(color: .black.opacity(0.4), radius: player.isPlaying ? 30 : 12, y: player.isPlaying ? 18 : 6)
                        .animation(.spring(response: 0.5, dampingFraction: 0.7), value: player.isPlaying)
                        .gesture(DragGesture(minimumDistance: 30).onEnded { v in
                            if v.translation.width < -60 { player.next() } else if v.translation.width > 60 { player.previous() }
                        })
                    Spacer(minLength: 0)
                    if let t { titleRow(t).padding(.horizontal, 28) }
                case .lyrics, .queue:
                    if let t { compactHeader(t, url: url).padding(.horizontal, 24) }
                    Group {
                        if mode == .lyrics { LyricsPane() } else { QueuePane() }
                    }
                    .frame(maxHeight: .infinity)
                    .transition(.opacity)
                }

                progress.padding(.horizontal, 28).padding(.top, 18)
                controls.padding(.top, 8)
                HStack(spacing: 10) {
                    Image(systemName: "speaker.fill").font(.system(size: 12))
                    VolumeSlider().frame(height: 30)
                    Image(systemName: "speaker.wave.3.fill").font(.system(size: 12))
                }
                .foregroundStyle(.white.opacity(0.6))
                .padding(.horizontal, 28)
                bottomBar.padding(.horizontal, 50).padding(.top, 10).padding(.bottom, 14)
            }
        }
        .foregroundStyle(.white)
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: mode)
    }

    private func titleRow(_ t: Track) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(.system(size: 20, weight: .semibold)).lineLimit(1)
                NavigationLink { ArtistView(name: primaryArtist(t.artist)) } label: {
                    Text(t.artist).font(.system(size: 20)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
                .buttonStyle(.plain)
                if let e = player.error { Text(e).font(.caption).foregroundStyle(.yellow) }
            }
            Spacer(minLength: 0)
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    if !t.id.hasPrefix("sp:") {
                        Button { withAnimation(.bouncy) { store.toggleFavorite(t) } } label: {
                            Image(systemName: store.isFavorite(t) ? "star.fill" : "star").font(.system(size: 16, weight: .semibold))
                                .frame(width: 34, height: 34).contentTransition(.symbolEffect(.replace))
                        }
                        .glassEffect(.regular.interactive(), in: Circle())
                    }
                    Button { showEQ = true } label: {
                        Image(systemName: "slider.vertical.3").font(.system(size: 16, weight: .semibold)).frame(width: 34, height: 34)
                    }
                    .glassEffect(.regular.interactive(), in: Circle())
                    TrackMenu(track: t) {
                        Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).frame(width: 34, height: 34)
                    }
                    .glassEffect(.regular.interactive(), in: Circle())
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func compactHeader(_ t: Track, url: URL?) -> some View {
        HStack(spacing: 14) {
            Artwork(url: url, radius: 6)
                .matchedGeometryEffect(id: "art", in: art)
                .frame(width: 64, height: 64)
                .shadow(radius: 8)
                .onTapGesture { mode = .art }
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Text(t.artist).font(.system(size: 15)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer(minLength: 0)
            if !t.id.hasPrefix("sp:") {
                Button { store.toggleFavorite(t) } label: {
                    Image(systemName: store.isFavorite(t) ? "star.fill" : "star").font(.system(size: 15, weight: .semibold)).frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
            }
        }
        .padding(.bottom, 8)
    }

    private var progress: some View {
        let d = max(player.duration, 1)
        let cur = scrub ?? player.currentTime
        let active = scrub != nil
        return VStack(spacing: 6) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule().fill(.white.opacity(active ? 1 : 0.7)).frame(width: g.size.width * min(1, max(0, cur / d)))
                }
                .frame(height: active ? 12 : 7)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    scrub = min(d, max(0, Double(v.location.x / g.size.width) * d))
                }.onEnded { _ in
                    if let s = scrub { player.seek(s) }
                    scrub = nil
                })
                .animation(.spring(duration: 0.25), value: active)
            }
            .frame(height: 22)
            .scaleEffect(x: active ? 1.04 : 1, y: 1)
            HStack {
                Text(formatTime(cur))
                Spacer()
                if player.isLoading { ProgressView().controlSize(.mini).tint(.white) }
                Spacer()
                Text("-" + formatTime(max(0, d - cur)))
            }
            .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.55))
        }
    }

    private var controls: some View {
        HStack {
            Spacer()
            Button { player.previous() } label: { Image(systemName: "backward.fill").font(.system(size: 34)).frame(width: 80, height: 70) }
            Spacer()
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 50))
                    .frame(width: 80, height: 70).contentTransition(.symbolEffect(.replace))
            }
            Spacer()
            Button { player.next() } label: { Image(systemName: "forward.fill").font(.system(size: 34)).frame(width: 80, height: 70) }
            Spacer()
        }
        .buttonStyle(.plain)
    }

    private var bottomBar: some View {
        HStack {
            toggle("quote.bubble", on: mode == .lyrics) { mode = mode == .lyrics ? .art : .lyrics }
            Spacer()
            AirPlayButton().frame(width: 36, height: 36)
            Spacer()
            toggle("list.bullet", on: mode == .queue) { mode = mode == .queue ? .art : .queue }
        }
    }

    private func toggle(_ icon: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: on ? icon + ".fill" : icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(on ? Color.black : Color.white.opacity(0.7))
                .frame(width: 38, height: 38)
                .background { if on { Circle().fill(.white.opacity(0.85)) } }
        }
        .buttonStyle(.plain)
    }
}

/// 앨범아트를 크게 흐리게 깔고 천천히 돌린다 (애플뮤직 배경처럼)
struct ArtBackground: View {
    let url: URL?
    @State private var spin = false
    var body: some View {
        ZStack {
            Color.black
            GeometryReader { g in
                let s = max(g.size.width, g.size.height) * 1.6
                ZStack {
                    Artwork(url: url, radius: 0).frame(width: s, height: s)
                        .rotationEffect(.degrees(spin ? 360 : 0))
                    Artwork(url: url, radius: 0).frame(width: s * 0.8, height: s * 0.8)
                        .rotationEffect(.degrees(spin ? -360 : 0))
                        .offset(x: g.size.width * 0.2, y: g.size.height * 0.25)
                        .opacity(0.7)
                }
                .frame(width: g.size.width, height: g.size.height)
                .blur(radius: 70)
                .saturation(1.5)
            }
            Color.black.opacity(0.28)
        }
        .ignoresSafeArea()
        .drawingGroup()
        .onAppear { withAnimation(.linear(duration: 60).repeatForever(autoreverses: false)) { spin = true } }
    }
}

// MARK: 가사 (애플뮤직처럼 단어가 차오른다)

struct LyricsPane: View {
    @Environment(Player.self) private var player
    @AppStorage("lyricsShowTranslation") private var showTranslation = true
    @State private var userScrolling = false
    /// 가사 싱크 조절(초). 양수면 가사가 더 빨리 넘어간다. 곡마다 기억한다.
    @State private var offset = 0.0
    @State private var adjusting = false
    /// 지금 부르는 줄. 줄이 바뀔 때만 전체를 다시 그린다 (매 프레임 다시 그리면 끊긴다)
    @State private var cur = -1

    private func currentLine() -> Int {
        guard let lines = player.lyrics?.synced else { return -1 }
        let now = player.preciseTime + 0.1 + offset
        return lines.lastIndex { $0.time <= now } ?? -1
    }

    private func loadOffset() {
        offset = (UserDefaults.standard.dictionary(forKey: "lyricsOffsets")?[player.current?.id ?? ""] as? Double) ?? 0
    }
    private func setOffset(_ v: Double) {
        offset = min(10, max(-10, v))
        guard let id = player.current?.id else { return }
        var all = UserDefaults.standard.dictionary(forKey: "lyricsOffsets") ?? [:]
        all[id] = offset == 0 ? nil : offset
        UserDefaults.standard.set(all, forKey: "lyricsOffsets")
    }

    @ViewBuilder private var syncControls: some View {
        if adjusting {
            HStack(spacing: 4) {
                Button { setOffset(offset - 0.5) } label: { Text(L("늦게", "Later")).frame(minWidth: 48, minHeight: 36) }
                Button { setOffset(0) } label: {
                    Text(offset == 0 ? L("0초", "0s") : String(format: L("%+.1f초", "%+.1fs"), offset))
                        .monospacedDigit().frame(minWidth: 56, minHeight: 36)
                }
                Button { setOffset(offset + 0.5) } label: { Text(L("빨리", "Sooner")).frame(minWidth: 48, minHeight: 36) }
            }
            .font(.system(size: 14, weight: .semibold))
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .glassEffect(.regular.interactive(), in: Capsule())
        }
        Button { withAnimation(.snappy) { adjusting.toggle() } } label: {
            Image(systemName: "timer").font(.system(size: 15, weight: .semibold)).frame(width: 36, height: 36)
                .opacity(adjusting || offset != 0 ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel(L("가사 싱크 조절", "Adjust lyrics timing"))
    }

    var body: some View {
        if let r = player.lyrics, !r.synced.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 26) {
                            ForEach(Array(r.synced.enumerated()), id: \.offset) { i, line in
                                let next = i + 1 < r.synced.count ? r.synced[i + 1].time : (line.end ?? line.time + 5)
                                VStack(alignment: line.opposite ? .trailing : .leading, spacing: 6) {
                                    Group {
                                        if i == cur {
                                            // 부르는 줄만 화면 주사율대로 다시 그린다
                                            TimelineView(.animation(paused: !player.isPlaying)) { _ in
                                                lineText(line, now: player.preciseTime + 0.1 + offset, next: next, active: true)
                                            }
                                        } else {
                                            lineText(line, now: i < cur ? next : 0, next: next, active: false)
                                        }
                                    }
                                        .font(.system(size: 30, weight: .bold))
                                        .multilineTextAlignment(line.opposite ? .trailing : .leading)
                                    if showTranslation, let tr = player.translation[line.id], !tr.isEmpty {
                                        Text(tr).font(.system(size: 18, weight: .semibold))
                                            .foregroundStyle(.white.opacity(i == cur ? 0.7 : 0.3))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: line.opposite ? .trailing : .leading)
                                .scaleEffect(i == cur ? 1 : 0.96, anchor: line.opposite ? .trailing : .leading)
                                .blur(radius: userScrolling || i == cur ? 0 : min(Double(abs(i - cur)) * 0.6, 2.2))
                                .animation(.spring(duration: 0.5), value: cur)
                                .id(i)
                                .contentShape(Rectangle())
                                .onTapGesture { player.seek(max(0, line.time - offset)) }
                            }
                            if let s = r.source { Text(s).font(.system(size: 12)).foregroundStyle(.white.opacity(0.4)).padding(.top, 20) }
                        }
                        .padding(.horizontal, 28).padding(.vertical, 40)
                        .onChange(of: cur) { _, c in
                            guard !userScrolling else { return }
                            withAnimation(.spring(duration: 0.7)) { proxy.scrollTo(max(c, 0), anchor: UnitPoint(x: 0.5, y: 0.22)) }
                        }
                        .onAppear {
                            cur = currentLine()
                            proxy.scrollTo(max(cur, 0), anchor: UnitPoint(x: 0.5, y: 0.22))
                        }
                }
                .task(id: player.current?.id) {
                    while !Task.isCancelled {
                        let c = currentLine()
                        if c != cur { cur = c }
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                }
                .onScrollPhaseChange { _, p in
                    if p == .interacting { userScrolling = true }
                    if p == .idle { Task { try? await Task.sleep(for: .seconds(2.5)); userScrolling = false } }
                }
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08),
                                             .init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: 8) {
                    syncControls
                    if !player.translation.isEmpty {
                        Button { showTranslation.toggle() } label: {
                            Image(systemName: "translate").font(.system(size: 15, weight: .semibold)).frame(width: 36, height: 36)
                                .opacity(showTranslation ? 1 : 0.5)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: Circle())
                    }
                    }
                    .padding(.trailing, 20)
                }
                .onAppear { loadOffset() }
                .onChange(of: player.current?.id) { _, _ in loadOffset() }
            }
        } else if let p = player.lyrics?.plain {
            ScrollView { Text(p).font(.system(size: 24, weight: .bold)).frame(maxWidth: .infinity, alignment: .leading).padding(28) }
        } else if player.lyricsLoading || player.lyrics == nil {
            ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 14) {
                Text(L("가사가 없어요", "No lyrics")).font(.system(size: 22, weight: .bold)).foregroundStyle(.white.opacity(0.5))
                Button(L("다시 찾기", "Search again")) { player.reloadLyrics() }
                    .font(.system(size: 15, weight: .semibold)).buttonStyle(.bordered).tint(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 지금 줄은 단어(음절)가 부르는 만큼 밝아진다
    private func lineText(_ line: LyricLine, now: Double, next: Double, active: Bool) -> Text {
        let dim = Color.white.opacity(0.32)
        guard active else { return Text(line.text.isEmpty ? "♪" : line.text).foregroundStyle(now >= next ? Color.white.opacity(0.45) : dim) }
        var words: [(String, Double, Double)] = line.words.enumerated().map { i, w in
            let sep = (i + 1 < line.words.count && line.words[i + 1].partOfWord) ? "" : " "
            return (w.text + sep, w.start, w.end)
        }
        if words.isEmpty {
            // 줄 단위 가사: 글자 수 비율로 시간을 나눠 흉내 낸다
            let parts = line.text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            let total = max(1, parts.reduce(0) { $0 + $1.count + 1 })
            let span = max(0.6, min(next - line.time, Double(line.text.count) * 0.22 + 0.4))
            var t = line.time
            for p in parts {
                let d = span * Double(p.count + 1) / Double(total)
                words.append((p + " ", t, t + d)); t += d
            }
        }
        return words.reduce(Text("")) { acc, w in
            let p = min(1, max(0, (now - w.1) / max(0.05, w.2 - w.1)))
            return acc + Text(w.0).foregroundStyle(Color.white.opacity(0.32 + 0.68 * p))
        }
    }
}

// MARK: 대기열

struct QueuePane: View {
    @Environment(Player.self) private var player
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    chip("shuffle", on: player.shuffle) { player.toggleShuffle() }
                    chip(player.repeatMode == 2 ? "repeat.1" : "repeat", on: player.repeatMode > 0) { player.cycleRepeat() }
                    Spacer()
                }
            }
            .padding(.horizontal, 24)
            HStack {
                Text(L("다음 재생", "Playing Next")).font(.system(size: 17, weight: .bold))
                if !player.contextName.isEmpty { Text(player.contextName).font(.system(size: 15)).foregroundStyle(.white.opacity(0.55)).lineLimit(1) }
            }
            .padding(.horizontal, 24)
            List {
                ForEach(Array(player.queue.enumerated()).filter { $0.offset > player.index }, id: \.offset) { i, t in
                    TrackRow(track: t)
                        .onTapGesture { player.jump(to: i) }
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(.white.opacity(0.15))
                }
                .onDelete { idx in
                    let upcoming = Array(player.queue.indices.filter { $0 > player.index })
                    for k in idx.sorted(by: >) { player.remove(at: upcoming[k]) }
                }
                .onMove { from, to in
                    let base = player.index + 1
                    player.move(from: IndexSet(from.map { $0 + base }), to: to + base)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.editMode, .constant(.active))
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.9), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
        }
    }

    private func chip(_ icon: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                .foregroundStyle(on ? Color.black : .white)
                .frame(width: 58, height: 34)
        }
        .buttonStyle(.plain)
        .glassEffect(on ? .regular.tint(.white).interactive() : .regular.interactive(), in: Capsule())
    }
}
