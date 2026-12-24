import SwiftUI
import WatchConnectivity
import AVFoundation
import WidgetKit
import WatchKit
import AVKit

@main
struct HaruWatchApp: App {
    @State private var model = WatchModel.shared
    var body: some Scene {
        WindowGroup { RootView().environment(model).preferredColorScheme(.dark) }
    }
}

struct SongRow: Identifiable, Hashable { let id: String; let title: String; let artist: String }

/// 아이폰에서 받은 상태 + 워치에 저장된 노래 + 워치 단독 재생
@MainActor @Observable
final class WatchModel: NSObject, WCSessionDelegate {
    static let shared = WatchModel()

    // 아이폰 쪽 상태
    var title = ""
    var artist = ""
    var lyric = ""
    var playing = false
    var liked = false
    var pos = 0.0
    var dur = 0.0
    var art: UIImage?
    var queue: [(i: Int, t: String, a: String)] = []
    var favs: [SongRow] = []
    var phoneSaved: [SongRow] = []
    var reachable = false
    private var posStamp = Date()

    // 워치 단독 재생
    var local: [SongRow] = []
    var localPlaying: SongRow?
    var localIsPlaying = false
    let av = AVPlayer()
    var sections: [(name: String, items: [SongRow])] = []
    var streamTitle = ""
    var streamBusy = false
    var streamError: String?
    var showVideo = false
    private var localIndex = 0
    private var obs: NSObjectProtocol?

    nonisolated private static var dir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Songs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private var indexURL: URL { Self.dir.appendingPathComponent("index.json") }

    var position: Double { playing ? min(dur, pos + Date().timeIntervalSince(posStamp)) : pos }

    func start() {
        if sections.isEmpty, let data = UserDefaults.standard.data(forKey: "sections"),
           let s = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] { apply(["sections": s]) }
        if let d = try? Data(contentsOf: indexURL), let v = try? JSONDecoder().decode([Entry].self, from: d) {
            local = v.filter { FileManager.default.fileExists(atPath: Self.dir.appendingPathComponent($0.file).path) }.map { SongRow(id: $0.id, title: $0.title, artist: $0.artist) }
        }
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private struct Entry: Codable { var id, title, artist, file: String }

    func send(_ cmd: String, _ extra: [String: Any] = [:]) {
        var m = extra; m["cmd"] = cmd
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(m, replyHandler: nil, errorHandler: nil)
        if cmd == "toggle" { playing.toggle(); pos = position; posStamp = Date() }
    }

    private func apply(_ d: [String: Any]) {
        if let v = d["title"] as? String { title = v } else { title = "" }
        artist = d["artist"] as? String ?? ""
        lyric = d["lyric"] as? String ?? ""
        playing = d["playing"] as? Bool ?? false
        liked = d["liked"] as? Bool ?? false
        if let p = d["pos"] as? Double { pos = p; posStamp = Date() }
        dur = d["dur"] as? Double ?? dur
        if let a = d["art"] as? Data { art = UIImage(data: a) } else if d["id"] == nil { art = nil }
        if let q = d["queue"] as? [[String: Any]] { queue = q.map { ($0["i"] as? Int ?? 0, $0["t"] as? String ?? "", $0["a"] as? String ?? "") } }
        if let f = d["favs"] as? [[String: Any]] { favs = f.map { SongRow(id: $0["id"] as? String ?? "", title: $0["t"] as? String ?? "", artist: $0["a"] as? String ?? "") } }
        if let s = d["sections"] as? [[String: Any]] {
            sections = s.map { sec in (sec["n"] as? String ?? "", (sec["items"] as? [[String: Any]] ?? []).map { SongRow(id: $0["id"] as? String ?? "", title: $0["t"] as? String ?? "", artist: $0["a"] as? String ?? "") }) }
            if let data = try? JSONSerialization.data(withJSONObject: s) { UserDefaults.standard.set(data, forKey: "sections") }
        }
        if let f = d["saved"] as? [[String: Any]] { phoneSaved = f.map { SongRow(id: $0["id"] as? String ?? "", title: $0["t"] as? String ?? "", artist: $0["a"] as? String ?? "") } }
        // 워치 얼굴 위젯용
        let g = UserDefaults(suiteName: "group.com.Jaewon.musicglass")
        g?.set(title, forKey: "title"); g?.set(artist, forKey: "artist"); g?.set(playing, forKey: "playing")
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// 유튜브 곡·영상을 워치에서 직접 튼다 (주소는 아이폰이 찾아 준다. 아이폰이 근처에 있어야 시작할 수 있다)
    func playStream(_ s: SongRow, video: Bool) {
        guard WCSession.default.isReachable else { streamError = "아이폰과 연결돼야 시작할 수 있어요"; return }
        streamBusy = true; streamError = nil; streamTitle = s.title
        if playing { send("toggle") }
        WCSession.default.sendMessage(["cmd": "stream", "id": s.id, "t": s.title, "a": s.artist, "video": video], replyHandler: { r in
            Task { @MainActor in
                self.streamBusy = false
                guard let u = (r["url"] as? String).flatMap(URL.init(string:)) else { self.streamError = "재생할 수 없어요"; return }
                let sess = AVAudioSession.sharedInstance()
                try? sess.setCategory(.playback, mode: video ? .moviePlayback : .default, policy: video ? .default : .longFormAudio)
                sess.activate(options: []) { ok, _ in
                    Task { @MainActor in
                        guard ok else { self.streamError = "소리를 낼 수 없어요 (블루투스 이어폰을 연결해 보세요)"; return }
                        self.localPlaying = s; self.localIsPlaying = true
                        self.av.replaceCurrentItem(with: AVPlayerItem(url: u))
                        self.av.play()
                        self.showVideo = video
                    }
                }
            }
        }, errorHandler: { _ in Task { @MainActor in self.streamBusy = false; self.streamError = "아이폰과 연결이 끊겼어요" } })
    }

    // MARK: 워치 단독 재생
    func playLocal(_ i: Int) {
        guard local.indices.contains(i) else { return }
        let s = local[i]
        guard let e = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: indexURL)))?.first(where: { $0.id == s.id }) else { return }
        if playing { send("toggle") }
        let sess = AVAudioSession.sharedInstance()
        try? sess.setCategory(.playback, mode: .default, policy: .longFormAudio)
        sess.activate(options: []) { ok, _ in
            Task { @MainActor in
                guard ok else { return }
                self.localIndex = i; self.localPlaying = s
                let item = AVPlayerItem(url: Self.dir.appendingPathComponent(e.file))
                self.av.replaceCurrentItem(with: item)
                self.av.play(); self.localIsPlaying = true
                if let o = self.obs { NotificationCenter.default.removeObserver(o) }
                self.obs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
                    Task { @MainActor in self.playLocal((self.localIndex + 1) % max(1, self.local.count)) }
                }
            }
        }
    }
    func toggleLocal() { if localIsPlaying { av.pause() } else { av.play() }; localIsPlaying.toggle() }
    func stepLocal(_ d: Int) { guard !local.isEmpty else { return }; playLocal((localIndex + d + local.count) % local.count) }
    func removeLocal(_ s: SongRow) {
        guard var e = try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: indexURL)) else { return }
        if let f = e.first(where: { $0.id == s.id }) { try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(f.file)) }
        e.removeAll { $0.id == s.id }
        try? JSONEncoder().encode(e).write(to: indexURL)
        local.removeAll { $0.id == s.id }
    }

    // MARK: WCSessionDelegate
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let ctx = session.receivedApplicationContext
        Task { @MainActor in self.reachable = session.isReachable; if !ctx.isEmpty { self.apply(ctx) }; self.send("sync") }
    }
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.reachable = session.isReachable; if session.isReachable { self.send("sync") } }
    }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.apply(applicationContext) }
    }
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in self.apply(message) }
    }
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let id = file.metadata?["id"] as? String else { return }
        let title = file.metadata?["title"] as? String ?? id, artist = file.metadata?["artist"] as? String ?? ""
        let name = "\(id).m4a"
        let dest = Self.dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: file.fileURL, to: dest)
        Task { @MainActor in
            var e = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: self.indexURL))) ?? []
            e.removeAll { $0.id == id }
            e.append(Entry(id: id, title: title, artist: artist, file: name))
            try? JSONEncoder().encode(e).write(to: self.indexURL)
            self.local = e.map { SongRow(id: $0.id, title: $0.title, artist: $0.artist) }
        }
    }
}

// MARK: 화면

struct RootView: View {
    @Environment(WatchModel.self) private var m
    var body: some View {
        TabView {
            NowView()
            QueueView()
            FavsView()
            AllListsView()
            SavedView()
        }
        .tabViewStyle(.verticalPage)
        .onAppear { m.start() }
    }
}

struct NowView: View {
    @Environment(WatchModel.self) private var m
    @State private var vol = 0.0
    var body: some View {
        VStack(spacing: 4) {
            if m.localPlaying != nil && !m.playing {
                Text(m.localPlaying?.title ?? "").font(.headline).lineLimit(2).multilineTextAlignment(.center)
                Text(m.localPlaying?.artist ?? "").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 2)
                HStack(spacing: 14) {
                    Button { m.stepLocal(-1) } label: { Image(systemName: "backward.fill") }
                    Button { m.toggleLocal() } label: { Image(systemName: m.localIsPlaying ? "pause.fill" : "play.fill").font(.title2) }
                    Button { m.stepLocal(1) } label: { Image(systemName: "forward.fill") }
                }.buttonStyle(.plain)
                Text("워치에서 재생 중").font(.system(size: 10)).foregroundStyle(.secondary)
            } else if m.title.isEmpty {
                Image(systemName: "iphone.radiowaves.left.and.right").font(.largeTitle).foregroundStyle(.secondary)
                Text(m.reachable ? "아이폰에서 곡을 재생해 보세요" : "아이폰과 연결 중…").font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    if let a = m.art { Image(uiImage: a).resizable().scaledToFill().frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 8)) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(m.title).font(.footnote.weight(.semibold)).lineLimit(2)
                        Text(m.artist).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                if !m.lyric.isEmpty { Text(m.lyric).font(.system(size: 12, weight: .medium)).lineLimit(2).multilineTextAlignment(.center).foregroundStyle(.pink.opacity(0.95)) }
                ProgressView(value: min(1, m.position / max(m.dur, 1))).tint(.pink)
                HStack(spacing: 12) {
                    Button { m.send("prev") } label: { Image(systemName: "backward.fill") }
                    Button { m.send("toggle") } label: { Image(systemName: m.playing ? "pause.fill" : "play.fill").font(.title2) }
                    Button { m.send("next") } label: { Image(systemName: "forward.fill") }
                    Button { m.send("like") } label: { Image(systemName: m.liked ? "heart.fill" : "heart").foregroundStyle(m.liked ? .pink : .primary) }
                }.buttonStyle(.plain)
            }
        }
        .focusable()
        .digitalCrownRotation($vol, from: -1000, through: 1000, by: 1, sensitivity: .medium, isContinuous: true, isHapticFeedbackEnabled: true)
        .onChange(of: vol) { old, new in m.send("volume", ["delta": (new - old) * 0.02]) }
    }
}

struct QueueView: View {
    @Environment(WatchModel.self) private var m
    var body: some View {
        List {
            Section("다음 곡") {
                if m.queue.isEmpty { Text("대기열이 비어 있어요").foregroundStyle(.secondary) }
                ForEach(m.queue, id: \.i) { q in
                    Button { m.send("jump", ["i": q.i]) } label: {
                        VStack(alignment: .leading) { Text(q.t).lineLimit(1); Text(q.a).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
            }
        }
    }
}

struct FavsView: View {
    @Environment(WatchModel.self) private var m
    var body: some View {
        List {
            Section("좋아요 (아이폰에서 재생)") {
                if m.favs.isEmpty { Text("좋아요한 곡이 없어요").foregroundStyle(.secondary) }
                ForEach(Array(m.favs.enumerated()), id: \.offset) { i, s in
                    Button { m.send("playFav", ["i": i]) } label: {
                        VStack(alignment: .leading) { Text(s.title).lineLimit(1); Text(s.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
            }
        }
    }
}

struct SavedView: View {
    @Environment(WatchModel.self) private var m
    var body: some View {
        List {
            Section("워치에 저장한 곡") {
                if m.local.isEmpty { Text("아이폰의 곡 메뉴에서 ‘애플워치로 보내기’를 누르세요").font(.footnote).foregroundStyle(.secondary) }
                ForEach(Array(m.local.enumerated()), id: \.element.id) { i, s in
                    Button { m.playLocal(i) } label: {
                        VStack(alignment: .leading) { Text(s.title).lineLimit(1); Text(s.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    .swipeActions { Button(role: .destructive) { m.removeLocal(s) } label: { Image(systemName: "trash") } }
                }
            }
        }
    }
}

/// 모든 목록 (최근·시청 기록·재생목록 …) → 곡을 고르면 아이폰/워치 소리/워치 영상 중에서 고른다
struct AllListsView: View {
    @Environment(WatchModel.self) private var m
    var body: some View {
        NavigationStack {
            List {
                if m.sections.isEmpty { Text("아이폰에서 Haru를 한 번 열어 주세요").font(.footnote).foregroundStyle(.secondary) }
                ForEach(Array(m.sections.enumerated()), id: \.offset) { si, sec in
                    NavigationLink(sec.name) { SectionItemsView(si: si) }
                }
            }
            .navigationTitle("목록")
        }
    }
}

struct SectionItemsView: View {
    @Environment(WatchModel.self) private var m
    let si: Int
    var body: some View {
        let sec = m.sections.indices.contains(si) ? m.sections[si] : (name: "", items: [])
        List {
            ForEach(Array(sec.items.enumerated()), id: \.offset) { i, s in
                NavigationLink {
                    SongActions(si: si, i: i, song: s)
                } label: {
                    VStack(alignment: .leading) { Text(s.title).lineLimit(2); Text(s.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
        }
        .navigationTitle(sec.name)
    }
}

struct SongActions: View {
    @Environment(WatchModel.self) private var m
    @Environment(\.dismiss) private var dismiss
    let si: Int, i: Int, song: SongRow
    var body: some View {
        VStack(spacing: 8) {
            Text(song.title).font(.footnote.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
            Button { m.send("playSec", ["s": si, "i": i]); dismiss() } label: { Label("아이폰에서 재생", systemImage: "iphone") }
            Button { m.playStream(song, video: false) } label: { Label("워치에서 소리", systemImage: "applewatch") }
            Button { m.playStream(song, video: true) } label: { Label("워치에서 영상", systemImage: "play.rectangle") }
            if m.streamBusy { ProgressView() }
            if let e = m.streamError { Text(e).font(.caption2).foregroundStyle(.orange) }
        }
        .fullScreenCover(isPresented: Binding(get: { m.showVideo }, set: { m.showVideo = $0 })) {
            VideoPlayer(player: m.av).ignoresSafeArea()
                .onDisappear { m.av.pause(); m.localIsPlaying = false }
        }
    }
}
