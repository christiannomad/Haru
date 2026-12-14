import Foundation
import NaturalLanguage
import Translation
import SwiftUI

/// 가사 번역 (macOS 기본 번역 기능, 기기 안에서 처리 — 인터넷·키 불필요)
/// 한국 노래 → 한글 줄을 영어로, 해외 노래 → 한국어로. 곡마다 한 번 번역해 디스크에 저장한다.
enum LyricsTranslator {
    /// 번역을 못 한 이유 (언어 데이터 없음 등). 화면에 작게 알려 준다
    @MainActor static var lastNote: String?

    private static let dir: URL = {
        let d = AppPaths.support.appendingPathComponent("Translations", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private struct Saved: Codable {
        let sig: String
        let target: String
        let lines: [String: String]
    }

    private static func hasHangul(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) || (0x3131...0x318E).contains($0.value) }
    }
    private static func hasLetters(_ s: String) -> Bool { s.unicodeScalars.contains { CharacterSet.letters.contains($0) } }

    /// 가사가 바뀌면(다른 출처) 저장본을 버리도록 서명
    private static func signature(_ lines: [LyricLine]) -> String {
        "\(lines.count)|" + lines.prefix(8).map(\.text).joined(separator: "|")
    }

    /// 줄 id → 번역문
    static func translate(trackID: String, lines: [LyricLine]) async -> (lines: [Int: String], note: String?) {
        let texts = lines.filter { hasLetters($0.text) }
        guard !texts.isEmpty else { return ([:], nil) }
        let sig = signature(lines) + (uiEnglish ? "|en" : "")
        let file = dir.appendingPathComponent("\(trackID).json")
        if let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Saved.self, from: d), s.sig == sig {
            return (Dictionary(uniqueKeysWithValues: s.lines.compactMap { k, v in Int(k).map { ($0, v) } }), nil)
        }

        // 한국 노래인지: 글자 중 한글 비율
        var hangul = 0, letters = 0
        for l in texts {
            for u in l.text.unicodeScalars where CharacterSet.letters.contains(u) {
                letters += 1
                if (0xAC00...0xD7A3).contains(u.value) { hangul += 1 }
            }
        }
        let korean = letters > 0 && Double(hangul) / Double(letters) > 0.2
        let ko = Locale.Language(identifier: "ko"), en = Locale.Language(identifier: "en")

        // 언어별로 줄을 묶는다
        var groups: [String: [LyricLine]] = [:]
        let target: Locale.Language
        if korean || uiEnglish {
            target = en
            if !korean {
                let rest = texts.filter { !hasHangul($0.text) }
                let whole = NLLanguageRecognizer()
                whole.processString(rest.map(\.text).joined(separator: "\n"))
                guard let main = whole.dominantLanguage, main != .undetermined, main != .english else { return ([:], nil) }
                groups[main.rawValue] = rest.filter { l in
                    let r = NLLanguageRecognizer(); r.languageConstraints = [main, .english]; r.processString(l.text)
                    return !(r.dominantLanguage == .english && l.text.unicodeScalars.allSatisfy { $0.isASCII })
                }
            }
            if korean {
            groups["ko"] = texts.filter { hasHangul($0.text) }      // 영어 줄은 그대로 둔다
            }
        } else {
            target = ko
            let rest = texts.filter { !hasHangul($0.text) }        // 해외 노래 속 한국어 줄은 그대로
            let whole = NLLanguageRecognizer()
            whole.processString(rest.map(\.text).joined(separator: "\n"))
            guard let main = whole.dominantLanguage, main != .undetermined else { return ([:], nil) }
            for l in rest {
                var lang = main.rawValue
                if main != .english {
                    // 섞인 영어 줄은 영어로 따로 번역 (짧은 줄 오판을 줄이려고 두 언어 중에서만 고른다)
                    let r = NLLanguageRecognizer()
                    r.languageConstraints = [main, .english]
                    r.processString(l.text)
                    if r.dominantLanguage == .english, l.text.unicodeScalars.allSatisfy({ $0.isASCII }) { lang = "en" }
                }
                groups[lang, default: []].append(l)
            }
        }

        var out: [Int: String] = [:]
        var note: String?
        let availability = LanguageAvailability()
        for (lang, ls) in groups where !ls.isEmpty {
            let src = Locale.Language(identifier: lang)
            let status = await availability.status(from: src, to: target)
            if status == .unsupported {
                let name = Locale.current.localizedString(forLanguageCode: lang) ?? lang
                note = L("\(name) 가사는 번역을 지원하지 않아요.", "Translation isn't available for \(name) lyrics.")
                continue
            }
            // 앱 안에서는 데이터가 깔려 있어도 상태가 .supported 로 나올 때가 있어서, 일단 번역을 시도하고 실패할 때만 안내한다
            let session = TranslationSession(installedSource: src, target: target)
            let reqs = ls.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id)) }
            var res: [TranslationSession.Response]
            do { res = try await session.translations(from: reqs) } catch {
                // 일반 앱 안에서는 installedSource 세션이 데이터를 못 찾을 때가 있다 → SwiftUI translationTask 로 다시
                if let r = await TranslationBridge.shared.translate(reqs, from: src, to: target) { res = r } else {
                let name = Locale.current.localizedString(forLanguageCode: lang) ?? lang
                let tname = Locale.current.localizedString(forLanguageCode: target.languageCode?.identifier ?? "") ?? ""
                note = L("\(name)→\(tname) 번역 데이터가 없어요. 시스템 설정 › 일반 › 언어 및 지역 › 번역 언어에서 받을 수 있어요.", "No \(name)→\(tname) translation data. Download it in Settings › General › Language & Region › Translation Languages.")
                let log = "\(Date()) \(lang)->\(target.minimalIdentifier) status=\(status) error=\(error)\n"
                let f = dir.appendingPathComponent("_errors.log")
                if let h = try? FileHandle(forWritingTo: f) { h.seekToEndOfFile(); h.write(Data(log.utf8)); try? h.close() }
                else { try? log.write(to: f, atomically: true, encoding: .utf8) }
                continue
                }
            }
            for r in res {
                guard let k = r.clientIdentifier.flatMap(Int.init) else { continue }
                let t = r.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                // 의성어 등 그대로 나온 건 버린다
                if t.isEmpty || t.compare(r.sourceText, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame { continue }
                out[k] = t
            }
        }
        if !out.isEmpty || note == nil {
            let saved = Saved(sig: sig, target: target.languageCode?.identifier ?? "", lines: Dictionary(uniqueKeysWithValues: out.map { (String($0.key), $0.value) }))
            if let d = try? JSONEncoder().encode(saved) { try? d.write(to: file, options: .atomic) }
        }
        return (out, note)
    }
}

/// SwiftUI .translationTask 를 통해 번역 세션을 빌려 쓰는 창구. 요청을 줄 세워 하나씩 처리한다.
@MainActor @Observable
final class TranslationBridge {
    static let shared = TranslationBridge()
    var config: TranslationSession.Configuration?

    private struct Job {
        let id = UUID()
        let src: Locale.Language, target: Locale.Language
        let reqs: [TranslationSession.Request]
        let cont: CheckedContinuation<[TranslationSession.Response]?, Never>
    }
    @ObservationIgnored private var jobs: [Job] = []

    nonisolated func translate(_ reqs: [TranslationSession.Request], from src: Locale.Language, to target: Locale.Language) async -> [TranslationSession.Response]? {
        await withCheckedContinuation { c in
            Task { @MainActor in
                let job = Job(src: src, target: target, reqs: reqs, cont: c)
                self.jobs.append(job)
                if self.jobs.count == 1 { self.startNext() }
                // 시스템이 세션을 안 주면 (창이 없을 때 등) 영원히 기다리지 않게
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(60))
                    guard let i = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
                    let wasFirst = i == 0
                    self.jobs.remove(at: i)
                    job.cont.resume(returning: nil)
                    if wasFirst { self.startNext() }
                }
            }
        }
    }

    private func startNext() {
        guard let j = jobs.first else { return }
        if let c = config, c.source == j.src, c.target == j.target {
            config?.invalidate()                     // 같은 언어쌍이면 다시 돌리기
        } else {
            config = .init(source: j.src, target: j.target)
        }
    }

    func run(_ session: TranslationSession) async {
        guard let j = jobs.first else { return }
        let r: [TranslationSession.Response]?
        do { r = try await session.translations(from: j.reqs) } catch { r = nil }
        guard jobs.first?.id == j.id else { return }   // 그새 시간 초과로 빠졌으면 무시
        jobs.removeFirst()
        j.cont.resume(returning: r)
        startNext()
    }
}

struct TranslationHost: View {
    @State private var bridge = TranslationBridge.shared
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .translationTask(bridge.config) { session in await bridge.run(session) }
    }
}
