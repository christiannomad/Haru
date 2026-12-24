import Foundation

enum YTError: LocalizedError {
    case notInstalled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "yt-dlp가 없어요. 터미널에서 `brew install yt-dlp deno`를 실행해 주세요."
        case .failed(let msg):
            return msg
        }
    }
}

/// yt-dlp 명령줄 도구를 감싸는 얇은 래퍼. 검색과 오디오 저장을 맡는다.
enum YTDLP {
    private static let candidates = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"]
    private static let ffmpegCandidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]

    static var binary: String? { candidates.first { FileManager.default.isExecutableFile(atPath: $0) } }
    static var ffmpeg: String? { ffmpegCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } }


    /// yt-dlp가 YouTube 서명을 풀 때 쓰는 JS 엔진. deno가 기본이고, 없으면 node를 쓴다.
    private static var jsRuntimeArgs: [String] {
        let fm = FileManager.default
        if ["/opt/homebrew/bin/deno", "/usr/local/bin/deno"].contains(where: fm.isExecutableFile) { return [] }
        if let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: fm.isExecutableFile) {
            return ["--js-runtimes", "node:\(node)"]
        }
        return []
    }

    static func run(_ args: [String], progress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        let out = try await runRaw(args, progress: progress)
        return args.contains("--flat-playlist") ? await markTopicChannels(out) : out
    }

    /// 요즘 yt-dlp 검색 결과는 Topic(자동 생성 음원) 채널 이름에서 " - Topic" 이 빠져 나온다 ("Block B").
    /// @핸들이 없는 채널만 골라 실제 채널 이름을 확인하고(채널마다 한 번, 기억해 둠) 다시 붙인다.
    private static let topicCache = TopicCache()
    private actor TopicCache {
        var known: [String: Bool] = [:]   // channel_id → Topic 인지
        func get(_ c: String) -> Bool? { known[c] }
        func set(_ c: String, _ v: Bool) { known[c] = v }
    }

    static func markTopicChannels(_ json: String) async -> String {
        guard let d = json.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              var entries = root["entries"] as? [[String: Any]] else { return json }
        // 확인할 것: 이름에 Topic 이 없고 @핸들이 없는 채널 (채널당 영상 하나로 확인)
        var probe: [String: String] = [:]   // channel_id → video id
        for e in entries {
            guard let ch = e["channel"] as? String, !ch.isEmpty, !ch.hasSuffix(" - Topic"),
                  let cid = e["channel_id"] as? String, let vid = e["id"] as? String,
                  (e["uploader_id"] as? String ?? "").isEmpty else { continue }
            if await topicCache.get(cid) == nil, probe[cid] == nil { probe[cid] = vid }
        }
        if !probe.isEmpty {
            await withTaskGroup(of: (String, Bool?).self) { g in
                for (cid, vid) in probe { g.addTask { (cid, await uploader(of: vid).map { $0.hasSuffix("- Topic") }) } }
                for await (cid, v) in g { if let v { await topicCache.set(cid, v) } }
            }
        }
        var changed = false
        for i in entries.indices {
            // 공식 아티스트 채널은 음원과 무대 영상이 같이 올라온다 → 제목이 영상 같으면 음원으로 치지 않는다
            let title = (entries[i]["title"] as? String ?? "").lowercased()
            if ["showcase", "stage", "performance", "fancam", "직캠", "무대", "teaser", "festival", "concert", "콘서트", "live", "라이브",
                "m/v", "[mv]", "official mv", "music video", "special clip"].contains(where: title.contains) { continue }
            guard let ch = entries[i]["channel"] as? String, !ch.hasSuffix(" - Topic"),
                  let cid = entries[i]["channel_id"] as? String, await topicCache.get(cid) == true else { continue }
            entries[i]["channel"] = ch + " - Topic"
            entries[i]["uploader"] = ch + " - Topic"
            changed = true
        }
        guard changed else { return json }
        root["entries"] = entries
        guard let out = try? JSONSerialization.data(withJSONObject: root), let str = String(data: out, encoding: .utf8) else { return json }
        return str
    }

    private static func runRaw(_ args: [String], progress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        guard let bin = binary else { throw YTError.notInstalled }
        // "--flat-playlist -J [--playlist-end N] 주소" 는 계속 켜 둔 yt-dlp 로 (새로 실행하는 것보다 빠르다)
        if let flat = flatRequest(args), let out = await YTWorker.shared.flatJSON(flat.url, end: flat.end) { return out }
        let fullArgs = jsRuntimeArgs + args
        // 출력은 임시 파일로 받고 프로세스 종료는 콜백으로 기다린다.
        // (스레드를 붙잡고 기다리면 동시에 여러 개 돌릴 때 스레드 풀이 바닥나 앱 전체가 멈춘다)
        let dir = FileManager.default.temporaryDirectory
        let outURL = dir.appendingPathComponent("mg-\(UUID().uuidString).out")
        let errURL = dir.appendingPathComponent("mg-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: outURL)
            try? FileManager.default.removeItem(at: errURL)
        }
        let outHandle = try FileHandle(forWritingTo: outURL)
        let errHandle = try FileHandle(forWritingTo: errURL)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = fullArgs
        var env = ProcessInfo.processInfo.environment
        // Finder에서 실행한 앱은 PATH가 짧아서 deno·ffmpeg를 못 찾는다.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        p.standardOutput = outHandle
        p.standardError = errHandle
        p.standardInput = FileHandle.nullDevice

        // 진행률: 출력 파일에 쌓이는 "[download]  42.3%" 줄을 0.4초마다 읽는다. 영상+소리를 따로 받으면 앞(영상)을 90% 로 친다.
        let poll: Task<Void, Never>? = progress.map { report in
            Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard let d = try? Data(contentsOf: outURL), !d.isEmpty else { continue }
                    let text = String(decoding: d, as: UTF8.self)
                    let stage = text.components(separatedBy: "[download] Destination:").count - 1
                    guard let r = text.range(of: #"\[download\]\s+([0-9.]+)%"#, options: [.regularExpression, .backwards]) else { continue }
                    let num = text[r].replacingOccurrences(of: "[download]", with: "").replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)
                    guard let pct = Double(num) else { continue }
                    let v = pct / 100
                    report(stage <= 1 ? v * 0.9 : 0.9 + v * 0.1)
                }
            }
        }
        defer { poll?.cancel() }
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
                p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
                do { try p.run() } catch {
                    p.terminationHandler = nil
                    cont.resume(throwing: error)
                }
            }
        } onCancel: {
            if p.isRunning { p.terminate() }
        }
        try? outHandle.close()
        try? errHandle.close()

        let stdout = String(decoding: (try? Data(contentsOf: outURL)) ?? Data(), as: UTF8.self)
        if status != 0 {
            let stderr = String(decoding: (try? Data(contentsOf: errURL)) ?? Data(), as: UTF8.self)
            let line = stderr.split(separator: "\n").last(where: { $0.contains("ERROR") }) ?? stderr.split(separator: "\n").last ?? "알 수 없는 오류"
            throw YTError.failed(String(line))
        }
        return stdout
    }

    // MARK: 검색

    static func search(_ query: String) async throws -> [Track] {
        // yt-dlp의 YouTube Music 검색은 현재 빈 결과를 돌려줘서 일반 YouTube 검색을 쓴다.
        let json = try await run(["--flat-playlist", "-J", "--no-warnings", "ytsearch25:\(query)"])
        return parseEntries(json)
    }

    /// YouTube Music 이 직접 만든 추천 재생목록을 찾아 그 곡들을 돌려준다.
    static func playlistSearch(_ q: String) async -> [Track] {
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20251201.01.00", "hl": "ko", "gl": "KR"]],
            "query": q, "params": "EgeKAQQoADgBahAQDhAKEAkQEBAREBUQBBAF",   // 추천 재생목록만
        ]
        var req = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/search?prettyPrint=false")!, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) else { return [] }
        var ids: [String] = []
        func walk(_ o: Any) {
            if let dct = o as? [String: Any] {
                if let item = dct["musicResponsiveListItemRenderer"] as? [String: Any],
                   let nav = item["navigationEndpoint"] as? [String: Any],
                   let browse = (nav["browseEndpoint"] as? [String: Any])?["browseId"] as? String, browse.hasPrefix("VL") {
                    ids.append(String(browse.dropFirst(2)))
                    return
                }
                dct.values.forEach(walk)
            } else if let arr = o as? [Any] { arr.forEach(walk) }
        }
        walk(root)
        for id in ids.prefix(3) {
            let url = "https://www.youtube.com/playlist?list=\(id)"
            var json = await YTWorker.shared.flatJSON(url, end: 60)
            if json == nil { json = try? await run(["--flat-playlist", "-J", "--no-warnings", "--playlist-end", "60", url]) }
            let tracks = parseEntries(json ?? "").filter { ($0.duration ?? 0) >= 60 && ($0.duration ?? 0) <= 600 }
            if tracks.count >= 5 { return tracks }
        }
        return []
    }

    static func parseEntries(_ json: String) -> [Track] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["entries"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return entries.compactMap { e in
            guard let id = e["id"] as? String, id.count == 11, !seen.contains(id) else { return nil }
            if let live = e["live_status"] as? String, live == "is_live" || live == "is_upcoming" { return nil }
            seen.insert(id)
            var title = (e["track"] as? String) ?? (e["title"] as? String) ?? "제목 없음"
            // Topic 음원 제목 "KISS ME (KISS ME)" 같은 중복 정리
            if let ch = e["channel"] as? String, ch.hasSuffix(" - Topic") { title = cleanTopicTitle(title) }
            let channel = (e["channel"] as? String) ?? (e["uploader"] as? String)
            var artist = ""
            if let artists = e["artists"] as? [String], !artists.isEmpty {
                artist = artists.joined(separator: ", ")
            } else if let a = e["artist"] as? String {
                artist = a
            } else if let c = channel, !c.hasSuffix("- Topic"), c != "Release" {
                artist = c
            } else if let c = channel, c.hasSuffix(" - Topic"), c != "Release - Topic" {
                // "아이유 - Topic" 처럼 채널 이름이 곧 아티스트인 경우
                artist = String(c.dropLast(" - Topic".count))
            }
            // 나머지("Release - Topic" 등)는 비워 두고 fetchArtists로 채운다.
            let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
            return Track(id: id, title: title, artist: artist, duration: dur, channel: channel)
        }
    }

    // MARK: 실제 아티스트 이름 (Topic 음원용, 4개 프로세스 병렬)

    static func fetchArtists(ids: [String], onBatch: @escaping @MainActor ([String: String]) -> Void) async {
        guard !ids.isEmpty else { return }
        let chunks = stride(from: 0, to: ids.count, by: 3).map { Array(ids[$0..<min($0 + 3, ids.count)]) }
        await withTaskGroup(of: [String: String].self) { group in
            var it = chunks.makeIterator()
            func addNext() {
                guard let chunk = it.next() else { return }
                group.addTask {
                    let out = (try? await run([
                        "--skip-download", "--no-warnings", "--ignore-no-formats-error",
                        "--extractor-args", "youtube:player_skip=js",
                        "--print", "%(id)s\t%(artists)l",
                    ] + chunk)) ?? ""
                    var map: [String: String] = [:]
                    for line in out.split(separator: "\n") {
                        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                        if parts.count >= 2, parts[1] != "NA", !parts[1].isEmpty {
                            map[String(parts[0])] = String(parts[1])
                        }
                    }
                    return map
                }
            }
            for _ in 0..<4 { addNext() }
            for await map in group {
                await onBatch(map)
                addNext()
            }
        }
    }

    // MARK: 뮤직비디오 찾기

    /// Topic 음원의 레이블(℗ 줄)과 앨범 이름
    static func releaseInfo(id: String) async -> (label: String?, album: String?) {
        if let root = await InnerTube.player(videoID: id),
           let desc = (root["videoDetails"] as? [String: Any])?["shortDescription"] as? String {
            return (releaseLabel(desc), nil)
        }
        guard let out = try? await run([
            "--skip-download", "--no-warnings", "--ignore-no-formats-error",
            "--extractor-args", "youtube:player_skip=js",
            "--print", "%(.{album,description})j", id,
        ]), let data = out.data(using: .utf8),
           let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        return ((d["description"] as? String).flatMap(releaseLabel), d["album"] as? String)
    }

    private static func releaseLabel(_ desc: String) -> String? {
        for line in desc.components(separatedBy: .newlines) where line.hasPrefix("℗") {
            return line.dropFirst().trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"^\d{4}\s+"#, with: "", options: .regularExpression)
        }
        return nil
    }

    /// 유튜브 내부 API 검색 (yt-dlp 를 띄우지 않아서 1초 안쪽)
    static func innerSearch(_ q: String) async -> [Track] {
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": "2.20251201.01.00", "hl": ytHL, "gl": "KR"]],
            "query": q,
        ]
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false")!, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) else { return [] }
        func text(_ o: Any?) -> String {
            guard let o = o as? [String: Any] else { return "" }
            if let s = o["simpleText"] as? String { return s }
            return (o["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        }
        var out: [Track] = []
        func walk(_ o: Any) {
            if let dct = o as? [String: Any] {
                if let v = dct["videoRenderer"] as? [String: Any], let id = v["videoId"] as? String {
                    let len = text(v["lengthText"]).split(separator: ":").compactMap { Double($0) }
                    guard !len.isEmpty else { return }   // 라이브 방송 제외
                    let ch = text(v["ownerText"])
                    out.append(Track(id: id, title: text(v["title"]), artist: ch, duration: len.reduce(0) { $0 * 60 + $1 }, channel: ch))
                    return
                }
                dct.values.forEach(walk)
            } else if let arr = o as? [Any] { arr.forEach(walk) }
        }
        walk(root)
        return Array(out.prefix(10))
    }

    /// 레이블 이름에서 채널 매칭에 쓸 핵심 단어 ("DJMAX Entertainment" → ["djmax"])
    static func labelKeys(_ label: String?) -> [String] {
        guard let label else { return [] }
        let generic: Set<String> = ["entertainment", "music", "records", "record", "inc", "co", "ltd", "corp", "corporation",
                                    "media", "label", "the", "and", "group", "company", "studio", "studios", "production", "productions"]
        return label.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !generic.contains($0) }
    }

    /// 리듬게임 플레이·채보 영상에만 나오는 표시
    private static let playVideo = #"clone ?hero|k-?shoot|\bksm\b|sound ?voltex|\bsdvx\b|osu!|beat ?saber|arcaea|phigros|chunithm|\bmaimai\b|beatmania|\biidx\b|guitar hero|custom (chart|map|song)|auto ?play|playthrough|perfect play|full combo|all (combo|perfect)|max ?combo|풀콤|성과|\b[45678]\s?b(\b|sc|mx|hd|nm)|\b(mxm|exh)\b|\d{2}\.\d{2}%|100\.\d+%|[☆★✦] ?\d"#

    /// 음원(Topic) 곡이면 아티스트·레이블 공식 채널의 MV/BGA를 찾고, 이미 영상이면 그대로 쓴다.
    static func findMusicVideo(for track: Track) async -> String {
        // 지금 영상이 이미 공식 뮤비면 그대로. 음원(Topic·Official Audio)·라이브·직캠·재업로드 등이면 뮤비를 찾는다.
        let meta = await oembed(track.id)
        let curTitle = (meta?.title ?? track.title).lowercased()
        let curAuthor = meta?.author ?? track.channel ?? ""
        let isAudio = track.isArtTrack || curAuthor.hasSuffix("- Topic") || curAuthor == "Release"
        let notMV = ["audio", "lyric", "가사", "live", "@", "stage", "performance", "festival", "concert", "fancam", "직캠",
                     "practice", "안무", "teaser", "티저", "reaction", "cover", "visualizer", "방송", "show", "교차"]
        if !isAudio, curTitle.range(of: #"\bm/?v\b|music video|뮤직비디오|official video"#, options: .regularExpression) != nil,
           !notMV.contains(where: curTitle.contains) {
            return track.id
        }

        let baseTitle = Lyrics.cleanTitle(track.title)
            .replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+-\s+.*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let artists = track.artist.components(separatedBy: CharacterSet(charactersIn: ",&"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let firstArtist = artists.first ?? track.artist
        let plainArtist = firstArtist.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        // 모든 참여 가수, "태연 (TAEYEON)" 처럼 괄호 안 다른 이름도 각각
        let artistAlts = Array(Set(artists.flatMap { $0.lowercased().components(separatedBy: CharacterSet(charactersIn: "()[]")) }
            .map(flatText).filter { $0.count >= 2 }))

        let info = await releaseInfo(id: track.id)
        let labels = labelKeys(info.label)

        var queries = ["\(plainArtist) \(track.title)", "\(plainArtist) \(baseTitle) MV", "\(plainArtist) \(baseTitle) official music video",
                       "\(baseTitle) by \(plainArtist)"]
        if let l = labels.first { queries.append("\(baseTitle) \(l) MV") }
        var candidates: [Track] = []
        await withTaskGroup(of: [Track].self) { group in
            for q in queries {
                group.addTask {
                    let found = await innerSearch(q)
                    if !found.isEmpty { return found }
                    guard let json = try? await run(["--flat-playlist", "-J", "--no-warnings", "ytsearch10:\(q)"]) else { return [] }
                    return parseEntries(json)
                }
            }
            for await list in group { candidates += list }
        }
        // 리듬게임 곡은 공식 BGA가 DJMAX ARCHIVE 에 있는데 일반 검색에는 잘 안 떠서 채널 안을 따로 찾는다
        if candidates.contains(where: { ($0.title + " " + ($0.channel ?? "")).lowercased().contains("djmax") }) {
            var c = URLComponents(string: "https://www.youtube.com/channel/UCyWiQldYO_-yeLJC0j5oq2g/search")!
            c.queryItems = [URLQueryItem(name: "query", value: baseTitle)]
            if let u = c.url, let json = try? await run(["--flat-playlist", "--playlist-end", "8", "-J", "--no-warnings", u.absoluteString]) {
                candidates += parseEntries(json).map { var t = $0; t.channel = "DJMAX ARCHIVE"; return t }
            }
        }
        var seen = Set<String>([track.id])
        candidates = candidates.filter { !$0.isArtTrack && seen.insert($0.id).inserted }

        let want = normalizeForMatch(baseTitle)
        let bad = ["cover", "reaction", "lyrics", "lyric", "perfect play", "piano", "arr.", "arrange", "remix", "fan-made", "fanmade",
                   "가사", "커버", "반응", "full combo", "maxcombo", "max combo", "tutorial", "karaoke", "노래방", "teaser", "티저", "shorts",
                   "dance practice", "안무", "animation ver", "vfx", "breakdown", "logo motion", "behind", "making", "fancam", "직캠",
                   "relay", "live", "stage", "@", "audio", "concert", "1 hour", "1시간", "loop", "sped up", "slowed", "nightcore", "8d"]
        let good = ["official", "m/v", "mv", "music video", "bga", "뮤직비디오", "performance video", "video"]
        let scored = candidates.compactMap { c -> (Track, Int)? in
            let t = normalizeForMatch(c.title)
            guard !want.isEmpty, let r = t.range(of: want) else { return nil }
            // "파급효과" 를 찾는데 "파급효과2" 는 다른 곡
            if r.upperBound < t.endIndex, t[r.upperBound].isNumber, !(want.last?.isNumber ?? false) { return nil }
            // 길이가 원곡과 크게 다르면 MV가 아님 (게임·방송 영상 등)
            if let td = track.duration, td > 0, let cd = c.duration, cd > 0,
               cd > td + max(150, td * 0.6) || cd < td * 0.5 { return nil }
            let lower = c.title.lowercased()
            // 짧은 제목("21", "UP")은 단어 단위로 맞아야 함
            if want.count <= 3 {
                let esc = NSRegularExpression.escapedPattern(for: baseTitle.lowercased())
                if lower.range(of: "(^|[^\\p{L}\\p{N}])\(esc)($|[^\\p{L}\\p{N}])", options: .regularExpression) == nil { return nil }
            }
            let ch = normalizeForMatch(c.channel ?? "")
            let chLower = (c.channel ?? "").lowercased()
            // 짧은 이름("CAMO")은 단어로 맞아야 ("Camo Kimono" 는 다른 가수)
            func has(_ hay: String, _ flat: String, _ a: String) -> Bool {
                // 괄호 안 이름("식구 (SIKKOO)")도 보이게 괄호를 지우지 않은 글자로 비교
                guard a.count <= 5, a.allSatisfy({ $0.isASCII }) else { return flatText(hay).contains(a) }
                // 띄어쓰기 있는 이름("7 go up")도: 글자 사이에 공백·기호가 있어도 되게
                let pat = a.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "[^a-z0-9]?")
                return hay.range(of: "(^|[^a-z0-9])\(pat)($|[^a-z0-9])", options: .regularExpression) != nil
            }
            // 다른 사람의 리듬게임 플레이 영상은 뮤비가 아니다 (Clone Hero, K-Shoot, DJMAX 판정 영상 등)
            let rest = lower.replacingOccurrences(of: baseTitle.lowercased(), with: " ")
            if rest.range(of: Self.playVideo, options: .regularExpression) != nil { return nil }
            if rest.contains("djmax respect"), !chLower.contains("djmax"), !rest.contains("bga") { return nil }
            // 팬이 만든 영상(Fan Made·Unofficial·AMV·FMV), 인스트루멘털, 해설·분석 영상, 자막 편집본은 공식 뮤비가 아니다
            if rest.range(of: #"unofficial\s*(m/?v|music|edit|video)|\(unofficial|\bamv\b|\bfmv\b|fan[\s-]?made|instrumental|\bedit music|분석|그냥자막|\(edit\)|remake"#, options: .regularExpression) != nil { return nil }
            if ["unofficial", "fan page", "팬페이지", "amv", "fanmade"].contains(where: chLower.contains) { return nil }
            let artistInTitle = artistAlts.contains { has(lower, t, $0) }
            let artistChannel = artistAlts.contains { has(chLower, ch, $0) }
            // 가수 이름이 제목이나 채널에 없으면 다른 노래 (동요 "Pajama Song" 같은 것)
            guard artistInTitle || artistChannel else { return nil }
            let labelChannel = labels.contains { $0.count >= 4 && chLower.contains($0) }
            var s = 0
            // 공식 BGA 모음 채널, "곡 by 작곡가" 꼴의 BGA 제목
            if chLower.contains("djmax archive") || chLower == "djmax official" { s += 4 }
            if rest.range(of: #"^\s*(\([^)]*\)\s*)?by\s"#, options: .regularExpression) != nil { s += 4 }
            if rest.range(of: #"\bbga\b"#, options: .regularExpression) != nil { s += 3 }
            if artistChannel { s += 6 }
            if labelChannel { s += 4 }
            if artistInTitle { s += 2 }
            if good.contains(where: { lower.contains($0) }) { s += 2 }
            if lower.contains("official mv") || lower.contains("official music video") || lower.contains("official m/v") { s += 2 }
            // 진짜 뮤비 > 퍼포먼스 비디오·비주얼라이저
            if lower.range(of: #"\bm/?v\b|music video|뮤직비디오"#, options: .regularExpression) != nil { s += 4 }
            if ["performance video", "visualizer", "special video", "special clip"].contains(where: lower.contains) { s -= 3 }
            if ["gameplay", "league of legends", "롤", "lol ", "highlights", "하이라이트", "patch", "full game", "vod", "stream", "방송"]
                .contains(where: { lower.contains($0) }) { s -= 8 }
            if bad.contains(where: { lower.contains($0) }) { s -= 6 }
            return (c, s)
        }
        // 점수 높은 순으로, 실제로 Topic(정지 화면 음원)이 아닌 첫 영상
        for (c, sc) in scored.sorted(by: { $0.1 > $1.1 }).prefix(4) where sc >= 4 {
            if let a = await uploader(of: c.id), a.hasSuffix("- Topic") || a == "Release" { continue }
            return c.id
        }
        return track.id
    }

    /// 영상의 (올린 채널, 제목)
    static func oembed(_ id: String) async -> (author: String, title: String)? {
        guard id.count == 11, let u = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(id)&format=json") else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 5)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let a = o["author_name"] as? String, let t = o["title"] as? String else { return nil }
        return (a, t)
    }

    /// 영상을 올린 채널 이름 (oEmbed, 가볍고 빠르다)
    static func uploader(of id: String) async -> String? {
        guard id.count == 11, let u = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(id)&format=json") else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 5)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["author_name"] as? String
    }

    // MARK: 영상 정보 (HLS 주소 · 화질 · 자막)

    static func videoInfo(id: String) async throws -> VideoInfo {
        let json = try await runAgeAware(["-J", "--skip-download", "--no-playlist", "--no-warnings", "https://www.youtube.com/watch?v=\(id)"])
        guard let data = json.data(using: .utf8),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let formats = d["formats"] as? [[String: Any]] else {
            throw YTError.failed("영상 정보를 읽지 못했어요.")
        }
        let hls = formats.filter { ($0["protocol"] as? String)?.contains("m3u8") == true }
        guard let manifest = hls.compactMap({ $0["manifest_url"] as? String }).first, let url = URL(string: manifest) else {
            throw YTError.failed("이 영상은 재생할 수 있는 형식이 없어요.")
        }
        let heights = Array(Set(hls.compactMap { f -> Int? in
            guard (f["vcodec"] as? String) != "none" else { return nil }
            // 세로가 긴 영상도 있으니 짧은 변 기준으로 화질을 센다.
            let h = f["height"] as? Int, w = f["width"] as? Int
            if let h, let w { return min(h, w) }
            return h
        })).sorted(by: >)

        var subs: [SubtitleOption] = []
        func collect(_ dict: [String: Any]?, auto: Bool, filter: (String) -> Bool) {
            guard let dict else { return }
            for (lang, value) in dict where filter(lang) {
                guard let list = value as? [[String: Any]] else { continue }
                let pick = list.first { ($0["ext"] as? String) == "json3" } ?? list.first { ($0["ext"] as? String) == "vtt" }
                guard let p = pick, let s = p["url"] as? String, let u = URL(string: s) else { continue }
                var name = (p["name"] as? String) ?? lang
                if auto { name += " (자동 생성)" }
                subs.append(SubtitleOption(id: (auto ? "auto-" : "") + lang, name: name, url: u, isAuto: auto))
            }
        }
        collect(d["subtitles"] as? [String: Any], auto: false) { $0 != "live_chat" }
        // 자동 자막은 원어(-orig)와 한국어 번역만 보여 준다.
        collect(d["automatic_captions"] as? [String: Any], auto: true) { $0.hasSuffix("-orig") || $0 == "ko" }
        subs.sort { ($0.isAuto ? 1 : 0, $0.name) < ($1.isAuto ? 1 : 0, $1.name) }

        return VideoInfo(videoId: id, title: (d["title"] as? String) ?? "", hlsURL: url, heights: heights, subtitles: subs)
    }

    // MARK: 자막 파일 (json3 또는 vtt)

    static func loadCues(from url: URL) async -> [Cue] {
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return [] }
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let events = root["events"] as? [[String: Any]] {
            var cues: [Cue] = []
            for e in events {
                guard let segs = e["segs"] as? [[String: Any]],
                      let start = (e["tStartMs"] as? Double) ?? (e["tStartMs"] as? Int).map(Double.init) else { continue }
                let dur = (e["dDurationMs"] as? Double) ?? (e["dDurationMs"] as? Int).map(Double.init) ?? 2000
                let text = segs.compactMap { $0["utf8"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                cues.append(Cue(start: start / 1000, end: (start + dur) / 1000, text: text))
            }
            return cues
        }
        // VTT
        let text = String(decoding: data, as: UTF8.self)
        var cues: [Cue] = []
        let blocks = text.components(separatedBy: "\n\n")
        for b in blocks {
            let lines = b.components(separatedBy: "\n")
            guard let tl = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[tl].components(separatedBy: "-->")
            guard parts.count == 2 else { continue }
            func secs(_ s: String) -> Double {
                let f = s.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")[0].components(separatedBy: ":").compactMap(Double.init)
                return f.reduce(0) { $0 * 60 + $1 }
            }
            let body = lines[(tl + 1)...].joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            if cues.last?.text == body { continue }
            cues.append(Cue(start: secs(parts[0]), end: secs(parts[1]), text: body))
        }
        return cues
    }

    // MARK: 스트리밍 주소 (바로 재생용)

    private static func flatRequest(_ args: [String]) -> (url: String, end: Int?)? {
        guard args.contains("--flat-playlist"), args.contains("-J") else { return nil }
        var rest: [String] = [], end: Int?
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--flat-playlist" || a == "-J" || a == "--no-warnings" { i += 1; continue }
            if a == "--playlist-end", i + 1 < args.count, let n = Int(args[i + 1]) { end = n; i += 2; continue }
            rest.append(a); i += 1
        }
        guard rest.count == 1, !rest[0].hasPrefix("-") else { return nil }   // 쿠키 등 다른 옵션이 있으면 예전 방식
        return (rest[0], end)
    }

    /// 여러 작업 중 URL 을 먼저 낸 쪽을 바로 돌려준다 (진 쪽을 기다리지 않는다).
    /// 모두 실패하면 ("none", nil), timeout 이 지나도 결과가 없으면 ("timeout", nil).
    private final class FirstURL: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<(String, URL?), Never>?
        private var remaining: Int
        init(_ c: CheckedContinuation<(String, URL?), Never>, count: Int) { cont = c; remaining = count }
        private func resolve(_ v: (String, URL?)) { lock.lock(); let c = cont; cont = nil; lock.unlock(); c?.resume(returning: v) }
        func report(_ name: String, _ u: URL?) {
            lock.lock(); let alive = cont != nil
            if alive, u == nil { remaining -= 1 }
            let allFailed = alive && u == nil && remaining == 0
            lock.unlock()
            if u != nil { resolve((name, u)) } else if allFailed { resolve(("none", nil)) }
        }
        func timeout() { resolve(("timeout", nil)) }
    }
    private static func firstURL(_ jobs: [(String, @Sendable () async -> URL?)], timeout: Double?) async -> (String, URL?) {
        await withCheckedContinuation { cont in
            let box = FirstURL(cont, count: jobs.count)
            for (name, job) in jobs { Task { box.report(name, await job()) } }
            if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { box.timeout() } }
        }
    }

    /// InnerTube 직접 주소가 재생 중에 계속 멈추면 켠다 → 이후엔 yt-dlp 주소만 쓴다 (앱을 다시 켜도 12시간 기억)
    static var innerDirectBad: Bool {
        get { Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: "innerDirectBadAt") < 12 * 3600 }
        set { UserDefaults.standard.set(newValue ? Date().timeIntervalSince1970 : 0, forKey: "innerDirectBadAt") }
    }

    private static func directURL(_ watch: String) async -> URL? {
        guard let out = try? await run(["-g", "-f", "bestaudio[ext=m4a]/bestaudio", "--no-playlist", "--no-warnings", watch]),
              let line = out.split(separator: "\n").first else { return nil }
        return URL(string: String(line))
    }

    /// 연령 제한 영상만: 앱에 연결해 둔 내 유튜브 계정의 로그인 정보로 한 번 더 받는다
    static func runAgeAware(_ args: [String]) async throws -> String {
        do { return try await run(args) }
        catch {
            // 나이 확인이나 "로봇이 아닌지 확인" 요구(VPN 같은 공용 주소에서 자주 나온다)는 연결한 계정 쿠키로 다시 해 본다
            let msg = error.localizedDescription
            let bot = msg.contains("not a bot")
            guard msg.contains("confirm your age") || bot else { throw error }
            let jar = await MainActor.run { YouTubeAccount.cookieFile }
            // yt-dlp 가 쿠키 파일을 다시 쓰므로 복사본을 넘긴다
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("mg-c-\(UUID().uuidString).txt")
            guard let data = try? Data(contentsOf: jar),
                  FileManager.default.createFile(atPath: copy.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { throw bot ? error : YTError.failed("연령 제한 영상이에요. 유튜브 계정을 연결하면 재생할 수 있어요.") }
            defer { try? FileManager.default.removeItem(at: copy) }
            do { return try await run(["--cookies", copy.path] + args) }
            catch {
                if bot { throw error }
                throw YTError.failed("연령 제한 영상이라 재생하지 못했어요. 연결한 계정에서 성인 확인이 됐는지 확인해 주세요.") }
        }
    }

    static func streamURL(for track: Track, trace: TimingLog.Trace? = nil) async throws -> URL {
        // 1순위: HLS 소리 (시작이 가장 빠르다). 4초 안에 못 받으면 아래 방법들로.
        let h0 = CFAbsoluteTimeGetCurrent()
        let hid = track.id
        let hls = await firstURL([("hls", { await InnerTube.hlsAudio(videoID: hid) })], timeout: 4)
        if let u = hls.1 { trace?.stage("hls", ok: true, since: h0); trace?.src = "hls"; return u }
        trace?.stage("hls", ok: false, since: h0)
        if innerDirectBad {
            // 상주 yt-dlp 가 3초 안에 못 주면 새 프로세스도 같이 돌려 먼저 오는 쪽을 쓴다
            let t = CFAbsoluteTimeGetCurrent()
            let watch = track.watchURL
            let worker = Task { await YTWorker.shared.streamURL(watch) }
            var got = await firstURL([("worker", { await worker.value })], timeout: 3)
            if got.1 == nil {
                got = await firstURL([("worker", { await worker.value }), ("ytdlp", { await directURL(watch) })], timeout: nil)
            }
            if let u = got.1 { trace?.stage(got.0, ok: true, since: t); trace?.src = got.0; return u }
            trace?.stage("worker+ytdlp", ok: false, since: t)
            innerDirectBad = false   // yt-dlp 도 안 되면 직접 주소부터 다시
        }
        // 유튜브 내부 API 가 1.5초 안에 못 받으면 상주 yt-dlp 도 같이 시작해서 먼저 오는 쪽을 쓴다.
        // 둘 다 안 되면 yt-dlp 를 새로 실행.
        let t0 = CFAbsoluteTimeGetCurrent()
        let id = track.id, watch = track.watchURL
        let innerTask = Task { await InnerTube.audioCandidates(videoID: id) }

        // 1) 1.5초까지 InnerTube 만 기다린다
        let first = await firstURL([("inner", { await innerTask.value.first })], timeout: 1.5)
        if let u = first.1 { trace?.stage("inner", ok: true, since: t0); trace?.src = "inner"; return u }
        if first.0 == "timeout" {
            trace?.mark("inner slow (>1.5s) → worker 동시 시작")
            // 2) 경주: InnerTube(계속 진행) vs 상주 yt-dlp (8초 타임아웃)
            let tw = CFAbsoluteTimeGetCurrent()
            let w = await firstURL([("inner", { await innerTask.value.first }),
                                    ("worker", { await YTWorker.shared.streamURL(watch) })], timeout: nil)
            if let u = w.1 {
                trace?.stage(w.0, ok: true, since: w.0 == "inner" ? t0 : tw); trace?.src = w.0
                return u
            }
            trace?.stage("inner+worker", ok: false, since: t0)
        } else {
            trace?.stage("inner", ok: false, since: t0)
            let tw = CFAbsoluteTimeGetCurrent()
            if let u = await YTWorker.shared.streamURL(watch) {
                trace?.stage("worker", ok: true, since: tw); trace?.src = "worker"; return u
            }
            trace?.stage("worker", ok: false, since: tw)
        }
        // 3) 새 yt-dlp 프로세스
        let t3 = CFAbsoluteTimeGetCurrent()
        let out = try await runAgeAware(["-g", "-f", "bestaudio[ext=m4a]/bestaudio", "--no-playlist", "--no-warnings", track.watchURL])
        guard let line = out.split(separator: "\n").first, let url = URL(string: String(line)) else {
            trace?.stage("ytdlp", ok: false, since: t3)
            throw YTError.failed("재생 주소를 찾지 못했어요.")
        }
        trace?.stage("ytdlp", ok: true, since: t3); trace?.src = "ytdlp"
        return url
    }

    // MARK: 영상 저장 (다운로드 폴더에 mp4)

    static func downloadVideo(for track: Track, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var args = [
            "-f", "bv*[vcodec^=avc1][height<=1080]+ba[ext=m4a]/bv*[ext=mp4][height<=1080]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b",
            "--merge-output-format", "mp4",
            "-o", dir.path + "/%(title).150B [%(id)s].%(ext)s",
            "--no-playlist", "--no-warnings", "--newline", "--progress",
            "--http-chunk-size", "10M",
            "--print", "after_move:filepath",
        ]
        if let ff = ffmpeg { args += ["--ffmpeg-location", ff] }
        args.append(track.watchURL)
        let out = try await run(args, progress: progress)
        let path = out.split(separator: "\n").last.map(String.init) ?? ""
        guard FileManager.default.fileExists(atPath: path) else { throw YTError.failed("영상 파일을 받지 못했어요.") }
        return URL(fileURLWithPath: path)
    }

    // MARK: 오디오 저장 (m4a, 이미 있으면 그대로 사용)

    static func downloadAudio(for track: Track) async throws -> URL {
        if let existing = AppPaths.audioFile(for: track.id) { return existing }
        var args = [
            "-f", "bestaudio[ext=m4a]/bestaudio",
            "-o", AppPaths.audio.path + "/%(id)s.%(ext)s",
            "--no-playlist", "--no-warnings", "--no-progress",
            // 한 번에 통째로 받으면 YouTube가 속도를 크게 제한한다. 조각으로 나눠 받으면 빠르다.
            "--http-chunk-size", "1M",
            "--print", "after_move:filepath",
        ]
        if let ff = ffmpeg {
            args += ["-x", "--audio-format", "m4a", "--ffmpeg-location", ff]
        }
        args.append(track.watchURL)
        let out = try await run(args)
        if let file = AppPaths.audioFile(for: track.id) { return file }
        let path = out.split(separator: "\n").last.map(String.init) ?? ""
        guard FileManager.default.fileExists(atPath: path) else {
            throw YTError.failed("오디오 파일을 받지 못했어요.")
        }
        return URL(fileURLWithPath: path)
    }
}
