import Foundation

/// 앱이 켜져 있는 동안 yt-dlp 를 하나 계속 띄워 두고 요청만 주고받는다.
/// 곡마다 yt-dlp 를 새로 실행하면 매번 유튜브 플레이어 스크립트를 다시 받고 보안 문제를 다시 풀어서 6초쯤 걸리는데,
/// 계속 켜 두면 그걸 재사용해서 3~4초로 준다. 문제가 생기면 예전 방식(한 번씩 실행)으로 돌아간다.
final class YTWorker: @unchecked Sendable {
    static let shared = YTWorker()

    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    private var failures = 0

    private static let script = #"""
import sys, json, threading, queue, yt_dlp
from concurrent.futures import ThreadPoolExecutor

out_lock = threading.Lock()
def reply(obj):
    with out_lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n"); sys.stdout.flush()

# 스레드마다 yt-dlp 하나씩 (안에 플레이어 스크립트·풀이 결과를 들고 있어서 다음 요청이 빨라진다)
pools = {}
def make(kind):
    base = {'quiet': True, 'no_warnings': True, 'noplaylist': True, 'skip_download': True}
    if kind == 'stream':
        base.update({'format': 'bestaudio[ext=m4a]/bestaudio',
                     'extractor_args': {'youtube': {'skip': ['hls', 'dash']}}})
    else:
        base.update({'extract_flat': 'in_playlist'})
    return yt_dlp.YoutubeDL(base)
def get(kind):
    q = pools.setdefault(kind, queue.Queue())
    try: return q.get_nowait()
    except queue.Empty: return make(kind)
def put(kind, y): pools[kind].put(y)

def handle(req):
    rid = req.get('id'); kind = req.get('op')
    y = get(kind)
    try:
        if kind == 'stream':
            info = y.extract_info(req['url'], download=False)
            reply({'id': rid, 'url': info.get('url')})
        else:
            end = req.get('end')
            y.params['playlistend'] = end
            info = y.extract_info(req['url'], download=False)
            reply({'id': rid, 'json': json.dumps(y.sanitize_info(info), ensure_ascii=False)})
    except Exception as e:
        reply({'id': rid, 'error': str(e)})
    finally:
        put(kind, y)

pool = ThreadPoolExecutor(max_workers=6)
for line in sys.stdin:
    try: req = json.loads(line)
    except Exception: continue
    pool.submit(handle, req)
"""#

    private var python: String? {
        guard let bin = YTDLP.binary,
              let first = (try? String(contentsOfFile: bin, encoding: .utf8))?.split(separator: "\n").first,
              first.hasPrefix("#!") else { return nil }
        return String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    /// 켜져 있지 않으면 띄운다. 실패하면 nil.
    private func ensure() -> FileHandle? {
        if let p = process, p.isRunning, let input { return input }
        guard failures < 3, let python else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", "-u", "-c", Self.script]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            self?.received(d)
        }
        p.terminationHandler = { [weak self] _ in self?.died() }
        do { try p.run() } catch { failures += 1; return nil }
        process = p
        input = inPipe.fileHandleForWriting
        buffer = Data()
        return input
    }

    private func received(_ d: Data) {
        lock.lock()
        buffer.append(d)
        var done: [(CheckedContinuation<[String: Any]?, Never>, [String: Any])] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = obj["id"] as? Int, let c = waiting.removeValue(forKey: id) else { continue }
            done.append((c, obj))
        }
        lock.unlock()
        for (c, o) in done { c.resume(returning: o) }
    }

    private func died() {
        lock.lock()
        let pending = waiting
        waiting = [:]
        process = nil
        input = nil
        failures += 1
        lock.unlock()
        for (_, c) in pending { c.resume(returning: nil) }
    }

    private func request(_ body: [String: Any], timeout: Double) async -> [String: Any]? {
        lock.lock()
        guard let input = ensure() else { lock.unlock(); return nil }
        nextID += 1
        let id = nextID
        var b = body; b["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: b) else { lock.unlock(); return nil }
        lock.unlock()
        return await withCheckedContinuation { (c: CheckedContinuation<[String: Any]?, Never>) in
            lock.lock()
            waiting[id] = c
            lock.unlock()
            do { try input.write(contentsOf: data + Data([0x0A])) } catch {
                lock.lock(); let w = waiting.removeValue(forKey: id); lock.unlock()
                w?.resume(returning: nil)
                return
            }
            // 너무 오래 걸리면 포기하고 예전 방식으로
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock(); let w = self.waiting.removeValue(forKey: id); self.lock.unlock()
                w?.resume(returning: nil)
            }
        }
    }

    /// 바로 재생할 음원 주소. nil 이면 예전 방식으로.
    func streamURL(_ watchURL: String) async -> URL? {
        guard let r = await request(["op": "stream", "url": watchURL], timeout: 8),
              let s = r["url"] as? String else { return nil }
        return URL(string: s)
    }

    /// `yt-dlp --flat-playlist -J [--playlist-end N] URL` 과 같은 결과(JSON 문자열). nil 이면 예전 방식으로.
    func flatJSON(_ url: String, end: Int?) async -> String? {
        var body: [String: Any] = ["op": "flat", "url": url]
        if let end { body["end"] = end }
        guard let r = await request(body, timeout: 25) else { return nil }
        return r["json"] as? String
    }
}
