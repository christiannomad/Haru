import AVFoundation
import Foundation

/// 재생이 시작되기까지 어디서 시간이 걸리는지 남기는 로그.
/// 화면 출력(print)과 ~/Library/Application Support/MusicGlass/timing.log 에 한 줄씩 쌓인다.
enum TimingLog {
    private static let queue = DispatchQueue(label: "musicglass.timinglog")
    static var fileURL: URL { AppPaths.support.appendingPathComponent("timing.log") }

    static func write(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "\(stamp) \(line)"
        print(text)
        queue.async {
            let url = fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            // 너무 커지면 앞부분을 버린다 (2MB)
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 2_000_000,
               let d = try? Data(contentsOf: url) { try? d.suffix(500_000).write(to: url) }
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data((text + "\n").utf8))
        }
    }

    /// 한 번의 재생 시도 (노래 또는 영상)
    final class Trace: @unchecked Sendable {
        let kind: String, id: String
        let t0 = CFAbsoluteTimeGetCurrent()
        private let lock = NSLock()
        private var _src = "-"
        private var laps: [(String, Double)] = []
        private var finished = false
        var src: String { get { lock.lock(); defer { lock.unlock() }; return _src } set { lock.lock(); _src = newValue; lock.unlock() } }
        var elapsed: Double { CFAbsoluteTimeGetCurrent() - t0 }

        init(kind: String, id: String, note: String = "") {
            self.kind = kind; self.id = id
            TimingLog.write("[T] \(kind) id=\(id) start \(note)")
        }
        func mark(_ what: String) { TimingLog.write("[T] \(kind) id=\(id) +\(String(format: "%.2f", elapsed))s \(what)") }
        /// 단계 하나가 끝났을 때 (시작부터 지금까지의 시간을 기록)
        func lap(_ name: String) {
            lock.lock(); let dup = laps.contains { $0.0 == name }; if !dup { laps.append((name, elapsed)) }; lock.unlock()
            if !dup { mark(name) }
        }
        func has(_ name: String) -> Bool { lock.lock(); defer { lock.unlock() }; return laps.contains { $0.0 == name } }
        /// 폴백 단계의 성공/실패와 그 단계에 걸린 시간
        func stage(_ name: String, ok: Bool, since: CFAbsoluteTime) {
            mark("stage \(name) \(ok ? "ok" : "fail") took=\(String(format: "%.2f", CFAbsoluteTimeGetCurrent() - since))s")
        }
        func finish(_ status: String) {
            lock.lock(); if finished { lock.unlock(); return }; finished = true
            let parts = laps.map { "\($0.0)=\(String(format: "%.2f", $0.1))s" }.joined(separator: " ")
            let s = _src; lock.unlock()
            TimingLog.write("[T] \(kind) id=\(id) src=\(s) \(parts) status=\(status)")
        }
    }

    /// 영상 화면(레이어)이 첫 프레임을 낼 준비가 되면 부른다
    @MainActor static var currentVideo: Trace?
    @MainActor static func videoLayerReady() {
        guard let t = currentVideo, !t.has("firstFrame") else { return }
        t.lap("firstFrame")
    }

    /// item 이 실제로 재생을 시작할 때까지 지켜보며 로그를 남긴다 (30초까지)
    @MainActor static func watch(_ item: AVPlayerItem, player: AVPlayer, trace tr: Trace, startAt: Double) {
        let video = tr.kind == "video"
        Task { @MainActor in
            // 상태가 바뀌는 순간 바로 기록 (50ms 확인 사이에 지나가도 놓치지 않게)
            var statusObs: NSKeyValueObservation? = item.observe(\.status, options: [.initial, .new]) { it, _ in
                if it.status == .readyToPlay { tr.lap("readyToPlay") }
            }
            defer { statusObs?.invalidate(); statusObs = nil }
            for _ in 0..<600 {
                try? await Task.sleep(for: .milliseconds(50))
                if player.currentItem !== item { tr.mark("replaced by another item"); tr.finish("superseded"); return }
                if item.status == .readyToPlay { tr.lap("readyToPlay") }
                if item.status == .failed {
                    tr.mark("item failed: \(item.error?.localizedDescription ?? "?")")
                    tr.finish("failed"); return
                }
                if player.rate > 0, player.currentTime().seconds > startAt + 0.1 {
                    tr.lap(video ? "playing" : "firstAudio")
                    if !video { tr.finish("ok"); return }
                }
                if video, tr.has("firstFrame"), tr.has("playing") { tr.finish("ok"); return }
            }
            tr.finish(item.status == .readyToPlay ? "stalled" : "never-ready")
        }
    }
}
