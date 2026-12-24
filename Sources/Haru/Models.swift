import Foundation

/// 화면 언어: 아이폰 언어가 한국어가 아니면 영어 UI (맥은 항상 한국어)
#if os(iOS)
let uiEnglish: Bool = !(Locale.preferredLanguages.first ?? "ko").hasPrefix("ko")
#else
let uiEnglish = false
#endif
func L(_ ko: String, _ en: String) -> String { uiEnglish ? en : ko }
/// YouTube 요청 언어 (영어 UI면 제목·조회수 문구도 영어로)
var ytHL: String { uiEnglish ? "en" : "ko" }

struct Track: Identifiable, Codable, Hashable {
    let id: String          // YouTube video id
    var title: String
    var artist: String
    var duration: Double?
    var channel: String?

    /// "아티스트 - Topic" 채널의 자동 생성 음원(정지 이미지 영상)인지
    var isArtTrack: Bool {
        guard let c = channel else { return false }
        return c.hasSuffix("- Topic") || c == "Release"
    }

    /// 16:9, 검은 띠 없음, 항상 존재 → 작은 썸네일용
    var thumbnailURL: URL { URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")! }
    /// 큰 아트워크용 (없을 수 있음)
    var largeThumbnailURL: URL { URL(string: "https://i.ytimg.com/vi/\(id)/maxresdefault.jpg")! }
    /// 큰 아트워크 대체용 (4:3, 위아래 검은 띠)
    var fallbackThumbnailURL: URL { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")! }

    var watchURL: String { "https://www.youtube.com/watch?v=\(id)" }
    var durationText: String {
        guard let d = duration, d > 0 else { return "" }
        return formatTime(d)
    }
}

struct VideoInfo {
    let videoId: String
    let title: String
    let hlsURL: URL
    let heights: [Int]
    let subtitles: [SubtitleOption]
}

struct SubtitleOption: Identifiable, Hashable {
    let id: String       // 언어 키
    let name: String
    let url: URL
    let isAuto: Bool
}

struct Cue: Hashable {
    let start: Double
    let end: Double
    let text: String
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "0:00" }
    let s = Int(t.rounded(.down))
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// 비교용 정규화: 소문자, 괄호 안 내용 제거, 글자·숫자만 남김
func normalizeForMatch(_ s: String) -> String {
    var t = s.lowercased()
    t = t.replacingOccurrences(of: #"[\(\[][^\)\]]*[\)\]]"#, with: " ", options: .regularExpression)
    return String(t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
}

enum AppPaths {
    /// 잘못 잡힌 영상 id → 바로잡은 음원
    static let matchFixes: [String: Track] = {
        guard let d = try? Data(contentsOf: support.appendingPathComponent("match_fixes.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: Track].self, from: d)) ?? [:]
    }()
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("MusicGlass", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static let audio: URL = {
        let dir = support.appendingPathComponent("Audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static func audioFile(for id: String) -> URL? {
        let url = audio.appendingPathComponent("\(id).m4a")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

/// 유튜브 영상 이어 보기: 영상마다 마지막으로 보던 위치 (맥·아이폰 공용)
enum VideoResume {
    private static let key = "videoResume"
    /// id → [위치(초), 길이(초), 저장 시각]
    /// 카드마다 UserDefaults 를 통째로 읽으면 스크롤이 끊기므로 메모리에 들고 있는다
    nonisolated(unsafe) private static var cache: [String: [Double]]?
    private static var all: [String: [Double]] {
        get {
            if let c = cache { return c }
            let c = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]
            cache = c
            return c
        }
        set { cache = newValue; UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// 이어 볼 위치 (거의 처음이거나 거의 끝까지 봤으면 nil)
    static func position(_ id: String) -> Double? {
        guard let v = all[id], v.count >= 2, v[0] >= 10, v[1] - v[0] >= 20 else { return nil }
        return v[0]
    }

    /// 썸네일 빨간 줄용 (0~1)
    static func progress(_ id: String) -> Double? {
        guard let v = all[id], v.count >= 2, v[1] > 0 else { return nil }
        return min(1, v[0] / v[1])
    }

    static func save(_ id: String, time: Double, duration: Double) {
        guard time.isFinite, duration.isFinite, duration > 30 else { return }
        var a = all
        if time < 10 { a[id] = nil }
        else if duration - time < 20 { a[id] = [duration, duration, Date().timeIntervalSince1970] }   // 끝까지 봄: 줄은 꽉 차고 처음부터 다시
        else { a[id] = [time, duration, Date().timeIntervalSince1970] }
        if a.count > 600 {
            for (k, _) in a.sorted(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) }).prefix(a.count - 500) { a[k] = nil }
        }
        all = a
        if let v = a[id] { InnerTube.queueResumePush(id: id, time: v[0], duration: v[1]) }
    }

    /// 유튜브 계정에 남은 시청 지점(본 비율 0~100)을 가져와 합친다.
    /// 방금 여기서 본 것(90초 안)이나 거의 같은 지점(10초 안)은 건드리지 않는다.
    static func mergeRemote(_ percents: [String: Double], durations: [String: Double]) {
        var a = all, changed = false
        let now = Date().timeIntervalSince1970
        for (id, pct) in percents where pct > 0 {
            let dur = durations[id] ?? a[id]?[1] ?? 0
            guard dur > 30 else { continue }
            let remote = dur * min(pct, 100) / 100
            if let v = a[id], v.count >= 3, now - v[2] < 90 || abs(v[0] - remote) < 10 { continue }
            if pct >= 97 { a[id] = [dur, dur, now - 100] }
            else if remote >= 10 { a[id] = [remote, dur, now - 100] }
            else { continue }
            changed = true
        }
        if changed { all = a }
    }
}
