import Foundation

/// 유튜브 뮤직이 그 음원(videoId)에 붙여 둔 앨범 커버.
/// 같은 곡이 버전별 앨범(멤버별 스페셜 등)에 따로 있어도, 음원마다 자기 버전의 커버를 가진다.
enum YTMusicArt {
    nonisolated(unsafe) private static var cache: [String: String] = {
        (UserDefaults.standard.dictionary(forKey: "ytmArt") as? [String: String]) ?? [:]
    }()
    nonisolated(unsafe) private static var inflight: [String: Task<URL?, Never>] = [:]
    /// 여러 곡이 동시에 커버를 물으므로 cache·inflight 는 이 자물쇠 안에서만 읽고 쓴다
    /// (자물쇠 없이 여러 스레드가 딕셔너리를 바꾸면 메모리가 깨져 앱이 죽었다)
    private static let lock = NSLock()

    /// 공식 음원(Topic)일 때만 쓴다. 뮤비 영상은 영상 화면이라 앨범 커버가 아니다.
    static func url(_ id: String) async -> URL? {
        guard id.count == 11 else { return nil }
        lock.lock()
        if let c = cache[id] { lock.unlock(); return c.isEmpty ? nil : URL(string: c) }
        if let t = inflight[id] { lock.unlock(); return await t.value }
        let t = Task<URL?, Never> {
            var req = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/next?prettyPrint=false")!, timeoutInterval: 8)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
            req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "videoId": id,
                "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20251201.01.00", "hl": "ko", "gl": "KR"]],
            ])
            guard let (d, _) = try? await URLSession.shared.data(for: req),
                  let root = try? JSONSerialization.jsonObject(with: d) else { return nil }
            var found: String?
            func walk(_ o: Any) {
                guard found == nil else { return }
                if let dict = o as? [String: Any] {
                    if let r = dict["playlistPanelVideoRenderer"] as? [String: Any], r["videoId"] as? String == id,
                       let th = ((r["thumbnail"] as? [String: Any])?["thumbnails"] as? [[String: Any]])?.last?["url"] as? String {
                        found = th; return
                    }
                    for v in dict.values { walk(v) }
                } else if let a = o as? [Any] { a.forEach(walk) }
            }
            walk(root)
            // 커버는 googleusercontent 의 정사각 이미지여야 한다 (유튜브 영상 썸네일이면 쓰지 않는다)
            guard let f = found, f.contains("googleusercontent.com") || f.contains("ggpht.com") else {
                if found == nil { return nil }   // 네트워크·응답 문제: 저장하지 않고 다음에 다시
                store(id, ""); return nil
            }
            store(id, f)
            return URL(string: f)
        }
        inflight[id] = t
        lock.unlock()
        let r = await t.value
        lock.lock(); inflight[id] = nil; lock.unlock()
        return r
    }

    private static func store(_ id: String, _ v: String) {
        lock.lock()
        cache[id] = v
        let snapshot = cache
        lock.unlock()
        UserDefaults.standard.set(snapshot, forKey: "ytmArt")
    }
}
