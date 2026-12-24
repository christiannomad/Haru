import Combine
import SwiftUI

// MARK: 하단 재생 바 (리퀴드 글래스)

struct PlayerBar: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @Binding var showLyrics: Bool
    @Binding var showNowPlaying: Bool

    @State private var width: CGFloat = 1000
    /// 창이 좁으면(창 조절 앱으로 반쪽 등) 두 줄짜리 작은 바로
    private var compact: Bool { width < 700 }
    /// 유튜브 영상을 보는 중 — 노래용 버튼 대신 영상용 버튼을 둔다
    private var isVideo: Bool { player.videoSession && player.mode == .video && player.current != nil }

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            Group {
                if compact {
                    VStack(spacing: 6) {
                        HStack(spacing: 10) {
                            info(art: 40)
                            heart
                            Spacer(minLength: 6)
                            TransportControls(skip: isVideo)
                            Spacer(minLength: 6)
                            extras
                        }
                        ProgressBar()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                } else {
                    // 양옆 칸을 같은 너비로 두어 재생 버튼·진행 바가 바 정가운데에 오게
                    HStack(spacing: 18) {
                        HStack(spacing: 18) {
                            info(art: 50)
                            heart
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        VStack(spacing: 6) {
                            TransportControls(skip: isVideo)
                            ProgressBar()
                        }
                        .frame(minWidth: 280, maxWidth: 520)
                        HStack(spacing: 14) {
                            extras
                            VolumeSlider()
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .font(.body)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26, style: .continuous))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    // 곡 정보 — 누르면 재생 화면이 열린다
    private func info(art: CGFloat) -> some View {
        Button { if player.current != nil { showNowPlaying.toggle() } } label: {
            HStack(spacing: 10) {
                if let t = player.current {
                    Group {
                        if isVideo {
                            // 영상은 16:9 썸네일 전체가 보이게
                            VideoThumb(track: t).id(t.id)
                                .frame(width: art * 16 / 9, height: art)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        } else {
                            Artwork(track: t, size: art, large: true, corner: art > 44 ? 12 : 9)
                        }
                    }
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.title).font(compact ? .callout.weight(.semibold) : .body.weight(.semibold)).lineLimit(1)
                        Text(player.errorMessage ?? (t.artist.isEmpty ? " " : t.artist))
                            .font(compact ? .caption : .callout)
                            .foregroundStyle(player.errorMessage == nil ? Color.secondary : Color.red)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: compact ? 180 : 260, alignment: .leading)
                } else {
                    RoundedRectangle(cornerRadius: 10).fill(.quaternary).frame(width: art, height: art)
                        .overlay(Image(systemName: "music.note").foregroundStyle(.secondary))
                    if !compact { Text("재생 중인 곡 없음").foregroundStyle(.secondary) }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("재생 화면 열기")
        .layoutPriority(1)
    }

    @ViewBuilder private var heart: some View {
        if let t = player.current {
            Button { library.toggleFavorite(t) } label: {
                Image(systemName: library.isFavorite(t) ? "heart.fill" : "heart")
                    .foregroundStyle(library.isFavorite(t) ? Color.pink : .secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
        }
    }

    private var extras: some View {
        HStack(spacing: compact ? 12 : 14) {
            if isVideo {
                Button { player.toggleCaptions() } label: {
                    Image(systemName: player.subtitle == nil ? "captions.bubble" : "captions.bubble.fill")
                        .foregroundStyle(player.subtitle == nil ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(player.video?.subtitles.isEmpty ?? true)
                .help(player.video?.subtitles.isEmpty ?? true ? "자막 없음" : "자막 (⇧C)")

                SettingsMenu().buttonStyle(.plain).foregroundStyle(.secondary)
            } else {
                Button { player.toggleShuffle() } label: {
                    Image(systemName: "shuffle")
                        .foregroundStyle(player.shuffleOn ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("s", modifiers: .command)
                .help("셔플 (⌘S)")

                Button { player.cycleRepeat() } label: {
                    Image(systemName: player.repeatMode.symbol)
                        .foregroundStyle(player.repeatMode == .off ? .secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("반복")
            }

            // 영상에서도 가사 칸이 열려 있으면 닫을 수 있게 남긴다
            if !isVideo || showLyrics {
                Button { showLyrics.toggle() } label: {
                    Image(systemName: "quote.bubble.fill")
                        .foregroundStyle(showLyrics ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("l", modifiers: .command)
                .help("가사 (⌘L)")
            }

            Button { if player.current != nil { showNowPlaying.toggle() } } label: {
                Image(systemName: showNowPlaying ? "chevron.down" : "chevron.up")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("재생 화면")
        }
    }
}

struct TransportControls: View {
    @Environment(Player.self) private var player
    var large = false
    /// 영상용 10초 앞뒤 버튼
    var skip = false

    var body: some View {
        HStack(spacing: large ? 34 : skip ? 18 : 22) {
            Button { player.previous() } label: {
                Image(systemName: "backward.fill").font(large ? .title2 : .title3)
            }
            .buttonStyle(.plain)

            if skip {
                Button { player.seek(to: max(0, player.currentTime - 10)) } label: {
                    Image(systemName: "gobackward.10").font(.title3)
                }
                .buttonStyle(.plain)
                .help("10초 뒤로 (j)")
            }

            Button { player.togglePlay() } label: {
                ZStack {
                    if player.isLoading {
                        ProgressView().controlSize(large ? .regular : .small)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(large ? .title : .title3)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: large ? 64 : 40, height: large ? 64 : 40)
                .glassEffect(.regular.tint(Color.primary.opacity(0.12)).interactive(), in: .circle)
            }
            .buttonStyle(.plain)

            if skip {
                Button { player.seek(to: min(max(player.duration - 0.5, 0), player.currentTime + 10)) } label: {
                    Image(systemName: "goforward.10").font(.title3)
                }
                .buttonStyle(.plain)
                .help("10초 앞으로 (l)")
            }

            Button { player.next() } label: {
                Image(systemName: "forward.fill").font(large ? .title2 : .title3)
            }
            .buttonStyle(.plain)
        }
        .disabled(player.current == nil)
    }
}

struct ProgressBar: View {
    @Environment(Player.self) private var player
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0

    var body: some View {
        HStack(spacing: 8) {
            Text(formatTime(scrubbing ? scrubValue : player.currentTime))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
            Slider(
                value: Binding(
                    get: { scrubbing ? scrubValue : min(player.currentTime, max(player.duration, 1)) },
                    set: { scrubValue = $0 }
                ),
                in: 0...max(player.duration, 1),
                onEditingChanged: { editing in
                    if editing { scrubValue = player.currentTime } else { player.seek(to: scrubValue) }
                    scrubbing = editing
                }
            )
            .controlSize(.mini)
            .tint(Color.primary)
            .disabled(player.current == nil || player.isLoading)
            Text(formatTime(player.duration))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
        }
    }
}

struct VolumeSlider: View {
    @Environment(Player.self) private var player

    var body: some View {
        @Bindable var player = player
        HStack(spacing: 5) {
            Image(systemName: player.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: 16)
            Slider(value: $player.volume, in: 0...1).controlSize(.mini).tint(Color.primary).frame(width: 80)
        }
    }
}

// MARK: 재생 화면 (YouTube Music 스타일)

enum SidePanel: String, CaseIterable, Identifiable {
    case upNext = "다음 영상"
    case lyrics = "가사"
    case comments = "댓글"
    var id: String { rawValue }
}

struct UpNextList: View {
    @Environment(Player.self) private var player

    var body: some View {
        ScrollViewReader { proxy in
            List {
                    ForEach(Array(player.queue.enumerated()), id: \.offset) { i, t in
                        Button { player.jump(to: i) } label: {
                            HStack(spacing: 10) {
                                Artwork(track: t, size: 40, corner: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title).font(.callout.weight(i == player.index ? .bold : .regular)).lineLimit(1)
                                    Text(t.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if i == player.index {
                                    Image(systemName: "waveform").symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                                        .foregroundStyle(Color.accentColor)
                                } else {
                                    Text(t.durationText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                            .padding(8)
                            .background(i == player.index ? RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.1)) : nil)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            TrackMenu(track: t, play: { player.jump(to: i) },
                                      removeFromQueue: i != player.index ? { player.removeFromQueue(at: i) } : nil)
                        }
                        .id(i)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                    }
                    .onMove { player.moveInQueue(from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .onAppear { if let i = player.index { proxy.scrollTo(i, anchor: .center) } }
        }
    }
}

// MARK: 가사

/// 싱크 가사: 현재 줄을 강조하고 자동으로 따라 내려간다. 줄을 누르면 그 위치로 이동.
struct LyricsView: View {
    @Environment(Player.self) private var player
    /// 큰 화면(재생 화면 전체)용 글자 크기
    var large = false

    private var lines: [LyricLine] { player.lyrics.synced }

    private func lineEnd(_ i: Int) -> Double {
        if let e = lines[i].end { return e }
        return i + 1 < lines.count ? lines[i + 1].time : lines[i].time + 5
    }

    private var currentLine: Int? {
        lines.last(where: { $0.time <= player.currentTime + 0.25 })?.id
    }

    var body: some View {
        Group {
            if player.current == nil {
                ContentUnavailableView("가사", systemImage: "quote.bubble", description: Text("곡을 재생하면 가사가 나와요."))
            } else if player.lyricsLoading {
                ProgressView("가사 찾는 중…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !lines.isEmpty {
                let cur = currentLine   // 줄마다 다시 계산하지 않게 한 번만 (줄 수² 번 훑던 것)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: large ? 28 : 16) {
                            ForEach(Array(lines.enumerated()), id: \.element.id) { i, line in
                                LyricLineView(line: line, end: lineEnd(i), active: line.id == cur,
                                              past: (cur ?? -1) > line.id, large: large)
                                    .id(line.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture { player.seek(to: line.time) }
                            }
                            if !large, let src = player.lyrics.source {
                                Text("Lyrics from \(src)").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(.quaternary, in: Capsule())
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 20)
                            }
                        }
                        .padding(large ? 16 : 20)
                        .padding(.vertical, large ? 220 : 100)
                    }
                    .scrollIndicators(.hidden)
                    .mask {
                        LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: large ? 0.12 : 0.06),
                                               .init(color: .black, location: large ? 0.85 : 0.94), .init(color: .clear, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                    .overlay(alignment: .bottom) {
                        if large {
                            // 안내 문구와 출처가 겹치지 않게 한 줄에 나란히 (문구는 길면 줄바꿈)
                            HStack(alignment: .bottom, spacing: 10) {
                                if let note = player.translationNote {
                                    Text(note).font(.system(size: 11, weight: .medium))
                                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
                                }
                                Spacer(minLength: 0)
                                if let src = player.lyrics.source {
                                    Text("Lyrics from \(src)").font(.system(size: 11, weight: .semibold))
                                        .lineLimit(1).fixedSize()
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(.black.opacity(0.22), in: Capsule())
                                }
                            }
                            .padding(.horizontal, 16).padding(.bottom, 6)
                        }
                    }
                    .onChange(of: currentLine) { _, new in
                        guard let new else { return }
                        withAnimation(.spring(duration: 0.6, bounce: 0.1)) { proxy.scrollTo(new, anchor: UnitPoint(x: 0.5, y: large ? 0.3 : 0.35)) }
                    }
                }
            } else if let plain = player.lyrics.plain {
                ScrollView {
                    Text(plain).font(large ? .title2.weight(.semibold) : .body).padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            } else {
                ContentUnavailableView("가사를 찾지 못했어요", systemImage: "quote.bubble")
            }
        }
    }
}

/// 가사 한 줄: 지금 부르는 단어까지 밝게 차오르고 빛난다. 피처링 파트는 오른쪽, 코러스는 작게.
struct LyricLineView: View {
    @Environment(Player.self) private var player
    let line: LyricLine
    let end: Double
    let active: Bool
    let past: Bool
    let large: Bool
    @AppStorage("lyricsShowTranslation") private var showTranslation = true
    @AppStorage("lyricsShowRoman2") private var showRoman = false
    /// 지금 줄만 1/30초마다 재생 위치를 다시 읽는다.
    /// (TimelineView(.animation)은 스크롤·창 가림 등으로 멈췄다가 다시 그려질 때까지 안 움직여서, 빛이 멈췄다 따라잡았다)
    @State private var now: Double = 0
    private static let ticker = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()

    private var font: Font { large ? .system(size: 40, weight: .bold) : .title3.weight(.bold) }
    private var align: HorizontalAlignment { line.opposite ? .trailing : .leading }

    /// 단어 단위 정보가 없으면 줄 길이를 글자 수로 나눠 단어별 시간을 흉내 낸다
    private var words: [LyricWord] {
        if !line.words.isEmpty { return line.words }
        let parts = line.text.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return [] }
        // 글자마다 부르는 데 걸리는 시간을 어림잡는다 (한글·한자·가나 한 글자 ≈ 한 음절, 영문은 글자 3개 ≈ 한 음절).
        // 줄 사이 쉬는 구간까지 나눠 쓰면 빨리 부르는 줄에서 빛이 뒤처졌다가 다음 줄에서 따라잡는다.
        func weight(_ w: String) -> Double {
            w.unicodeScalars.reduce(0.0) { acc, u in
                let v = u.value
                if (0xAC00...0xD7A3).contains(v) || (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v) { return acc + 1 }
                return CharacterSet.letters.contains(u) || CharacterSet.decimalDigits.contains(u) ? acc + 0.34 : acc
            } + 0.15
        }
        let ws = parts.map(weight)
        let total = ws.reduce(0, +)
        let gap = max(0.5, end - line.time)
        // 한 음절 약 0.22초로 잡되, 줄 길이(다음 줄까지)의 92%를 넘지 않게
        let dur = min(gap * 0.92, max(0.6, total * 0.22 + 0.25))
        var t = line.time
        return parts.enumerated().map { i, p in
            let d = dur * ws[i] / max(total, 0.01)
            defer { t += d }
            return LyricWord(text: p, start: t, end: t + d)
        }
    }

    var body: some View {
        VStack(alignment: align, spacing: 4) {
            if active {
                words(words, now: now, font: font)
            } else {
                Text(line.text.isEmpty ? "♪" : line.text).font(font)
                    .foregroundStyle(.primary.opacity(large ? 0.32 : (past ? 0.45 : 0.3)))
            }
            if !line.background.isEmpty {
                let bf: Font = large ? .system(size: 22, weight: .bold).italic() : .callout.weight(.semibold).italic()
                if active {
                    words(line.background, now: now, font: bf)
                } else {
                    Text(SpicyLyrics.joinWords(line.background)).font(bf).foregroundStyle(.primary.opacity(0.25))
                }
            }
            if showRoman, let rom = Romanizer.romanize(line.text) {
                Text(rom).font(large ? .system(size: 21, weight: .regular) : .callout)
                    .foregroundStyle(.primary.opacity(active ? 0.85 : 0.32))
            }
            if showTranslation, let tr = player.translations[line.id] {
                Text(tr).font(large ? .system(size: 21, weight: .medium) : .callout)
                    .foregroundStyle(.primary.opacity(active ? 0.8 : 0.3))
            }
        }
        .multilineTextAlignment(line.opposite ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: line.opposite ? .trailing : .leading)
        .scaleEffect(active && !large ? 1.03 : 1, anchor: line.opposite ? .trailing : .leading)
        .animation(.spring(duration: 0.4), value: active)
        .onReceive(active ? Self.ticker.eraseToAnyPublisher() : Empty<Date, Never>().eraseToAnyPublisher()) { _ in
            now = player.preciseTime()
        }
        .onChange(of: active, initial: true) { _, a in if a { now = player.preciseTime() } }
    }

    /// 단어마다: 지나간 건 밝게, 지금 단어는 시간에 따라 점점 밝아지며 빛나고, 남은 건 흐리게
    private func words(_ ws: [LyricWord], now: Double, font: Font) -> some View {
        var text = Text("")
        for (i, w) in ws.enumerated() {
            let p = w.end > w.start ? min(1, max(0, (now - w.start) / (w.end - w.start))) : (now >= w.start ? 1 : 0)
            let op = 0.32 + 0.68 * p
            let sep = (i < ws.count - 1 && !w.partOfWord) ? " " : ""
            text = text + Text(w.text + sep).foregroundColor(.primary.opacity(op))
        }
        let singing = ws.contains { now >= $0.start && now < $0.end }
        return text.font(font)
            .shadow(color: .white.opacity(singing ? 0.55 : 0.15), radius: singing ? 10 : 4)
    }
}

/// 한글 → 로마자 (국어의 로마자 표기법 기본 규칙, 음운 변화는 생략)
enum Romanizer {
    private static let initials = ["g","kk","n","d","tt","r","m","b","pp","s","ss","","j","jj","ch","k","t","p","h"]
    private static let vowels = ["a","ae","ya","yae","eo","e","yeo","ye","o","wa","wae","oe","yo","u","wo","we","wi","yu","eu","ui","i"]
    private static let finals = ["","k","k","k","n","n","n","t","l","k","m","l","l","l","p","l","m","p","p","t","t","ng","t","t","k","t","p","t"]

    static func romanize(_ s: String) -> String? {
        guard s.unicodeScalars.contains(where: { (0xAC00...0xD7A3).contains($0.value) }) else { return nil }
        var out = ""
        var prevHangul = false
        for u in s.unicodeScalars {
            let v = Int(u.value)
            if (0xAC00...0xD7A3).contains(v) {
                let idx = v - 0xAC00
                let ini = idx / (21 * 28), med = (idx % (21 * 28)) / 28, fin = idx % 28
                var i = initials[ini]
                if ini == 5 { i = prevHangul ? "r" : "r" }   // ㄹ
                out += i + vowels[med] + finals[fin]
                prevHangul = true
            } else {
                out.unicodeScalars.append(u)
                prevHangul = false
            }
        }
        return out
    }
}

// MARK: 메뉴바 미니 플레이어

struct MiniPlayerView: View {
    @Environment(Player.self) private var player

    var body: some View {
        VStack(spacing: 12) {
            if let t = player.current {
                Artwork(track: t, size: 220, large: true, corner: 18)
                VStack(spacing: 2) {
                    Text(t.title).fontWeight(.semibold).lineLimit(1)
                    Text(t.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                ProgressBar()
                TransportControls()
            } else {
                Text("재생 중인 곡 없음").foregroundStyle(.secondary).padding(30)
            }
        }
        .padding(16)
        .frame(width: 270)
    }
}


/// 재생 바 오른쪽: 현재 곡 저장(오프라인) 버튼 + 저장 상태
struct DownloadButton: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library

    var body: some View {
        if let t = player.current {
            let saved = player.isDownloaded(t)
            let busy = player.downloadingIDs.contains(t.id)
            Button { player.download(t) } label: {
                ZStack {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: saved ? "checkmark.circle.fill" : "arrow.down.circle")
                            .foregroundStyle(saved ? Color.green : .secondary)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(saved || busy)
            .help(saved ? "저장됨 — 오프라인에서도 들을 수 있어요" : busy ? "저장 중…" : "이 곡 저장하기")
            .animation(.snappy, value: saved)
        }
    }
}
