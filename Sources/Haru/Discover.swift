import Foundation

/// 아티스트 채널 정보 (YouTube 채널 검색 결과)
struct OfficialSong: Hashable {
    var track: Track
    var views: Int?
    var released: String?   // "2023-02-15" 또는 "2023"
    var mine: Bool          // 이 가수 본인 Topic 채널 곡인지 (아니면 피처링)
    var album: String? = nil
    var albumID: String? = nil
    var trackNo: Int? = nil
    var year: Int? { released.flatMap { Int($0.prefix(4)) } }
    var viewsText: String? {
        guard let v = views, v > 0 else { return nil }
        if v >= 100_000_000 { return String(format: "%.1f억회", Double(v) / 1e8).replacingOccurrences(of: ".0", with: "") }
        if v >= 10_000 { return "\(v / 10_000)만회" }
        if v >= 1_000 { return String(format: "%.1f천회", Double(v) / 1e3).replacingOccurrences(of: ".0", with: "") }
        return "\(v)회"
    }
}

struct ArtistInfo: Hashable, Codable {
    var name: String
    var channelID: String?
    var channelTitle: String?
    var imageURL: URL?
    var followers: Int?
    var bio: String?
    /// "아티스트 - Topic" 채널 (공식 음원/앨범이 있는 곳)
    var topicID: String? = nil

    var followersText: String? {
        guard let f = followers, f > 0 else { return nil }
        if f >= 100_000_000 { return String(format: "구독자 %.1f억명", Double(f) / 100_000_000) }
        if f >= 10_000 { return "구독자 \(f / 10_000)만명" }
        if f >= 1_000 { return String(format: "구독자 %.1f천명", Double(f) / 1_000) }
        return "구독자 \(f)명"
    }
}

/// 홈 화면/검색에서 여는 화면들
/// 앨범(또는 싱글) 하나
struct Album: Hashable {
    let id: String
    var title: String
    var artist: String
    var released: String?
    var tracks: [Track]
    /// 앨범 재생목록 자체의 커버 (버전별로 다름, 640px 정사각)
    var art: String? = nil
    var isSingle: Bool { kind == .single }
    var year: Int? { released.flatMap { Int($0.prefix(4)) } }
    enum Kind { case album, ep, single }
    var kind: Kind {
        let low = title.lowercased()
        let n = tracks.count
        if low.range(of: #"(mini album|미니\s*앨범|\bep\b|single album|싱글\s*앨범)"#, options: .regularExpression) != nil { return n <= 2 ? .single : .ep }
        if low.range(of: #"(\balbum\b|정규|앨범|repackage|리패키지)"#, options: .regularExpression) != nil, n >= 5 { return .album }
        return n <= 3 ? .single : n <= 6 ? .ep : .album
    }
    var kindText: String { kind == .single ? "싱글" : kind == .ep ? "EP" : "앨범" }
}

enum Route: Hashable {
    case album(Album)
    case artist(ArtistInfo)
    case artistName(String)
    case mix(Mix)
    case channel(name: String, videoID: String)
    case ytPlaylist(id: String, title: String)
    case favorites
}

struct Mix: Hashable {
    enum Kind: Hashable { case artist(String), discover }
    var kind: Kind
    var title: String
    var subtitle: String
    var label: String      // 표지에 들어가는 글자
    var seeds: [Track]     // 이 믹스를 만드는 씨앗 곡들 (많이 들은 순)
    var seed: Track { seeds[0] }
}

struct SimilarArtist: Hashable {
    var name: String
    var sample: Track
    var count: Int
}

/// 괄호 안 글자까지 살린 비교용 문자열: "이지금 [IU Official]" → "이지금iuofficial"
func flatText(_ s: String) -> String {
    String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
}

/// "Miiro (미로), DIEIN" → "Miiro"
func primaryArtist(_ artist: String) -> String {
    let first = artist.components(separatedBy: ",").first ?? artist
    return first.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
}

extension YTDLP {
    /// 가끔 일시적으로 실패해서 한 번 더 시도
    static func runRetrying(_ args: [String]) async -> String? {
        if let r = try? await run(args) { return r }
        try? await Task.sleep(for: .milliseconds(400))
        return try? await run(args)
    }

    // MARK: 아티스트 찾기

    /// 검색어가 아티스트 이름과 같으면 그 아티스트 채널 정보를 돌려준다 (유튜브 뮤직의 "상위 검색결과" 아티스트 카드).
    static func searchArtist(_ query: String, hints: [Track] = []) async -> ArtistInfo? {
        let q = flatText(query)
        guard !q.isEmpty,
              let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let json = await runRetrying(["--flat-playlist", "-J", "--no-warnings", "--playlist-end", "8",
                                            "https://www.youtube.com/results?search_query=\(enc)&sp=EgIQAg%253D%253D"]),
              let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["entries"] as? [[String: Any]] else { return nil }

        func title(_ e: [String: Any]) -> String { (e["title"] as? String) ?? (e["channel"] as? String) ?? "" }
        func image(_ e: [String: Any]) -> URL? {
            guard let thumbs = e["thumbnails"] as? [[String: Any]], var s = thumbs.last?["url"] as? String else { return nil }
            if s.hasPrefix("//") { s = "https:" + s }
            s = s.replacingOccurrences(of: #"=s\d+-"#, with: "=s600-", options: .regularExpression)
            return URL(string: s)
        }
        func followers(_ e: [String: Any]) -> Int? {
            (e["channel_follower_count"] as? Int) ?? (e["channel_follower_count"] as? Double).map { Int($0) }
        }

        func topicName(_ e: [String: Any]) -> String { String(title(e).dropLast(" - Topic".count)) }
        let topics = entries.filter { title($0).hasSuffix(" - Topic") && title($0) != "Release - Topic" }
        // 1) "IU - Topic" 처럼 이름이 정확히 같은 자동 생성 아티스트 채널
        var topic = topics.first { flatText(topicName($0)) == q }
        // 2) "스윙스", "하츠투하츠", "딘"처럼 한국어로 검색했을 때: 유튜브가 찾아 준 영어 이름 아티스트 채널을
        //    노래 검색 결과에 그 아티스트 곡이 2곡 이상 있으면 같은 아티스트로 본다.
        if topic == nil, !topics.isEmpty {
            var hints = hints
            if hints.isEmpty { hints = (try? await search(query)) ?? [] }
            topic = topics.first { t in
                let n = flatText(topicName(t))
                guard n.count >= 2 else { return false }
                let support = hints.filter { tr in
                    let ch = flatText(tr.channel ?? "")
                    return ch == n || ch == n + "topic" || flatText(tr.artist).contains(n) || flatText(tr.title).contains(n)
                }.count
                return support >= 2
            }
        }
        // 공식 채널은 아티스트 이름(영어)으로 찾는다
        let key = topic.map { flatText(topicName($0)) } ?? q
        // 2) 공식 채널: 이름이 같거나 이름을 포함하는 채널 중 구독자가 가장 많은 곳
        let official = entries
            .filter { e in
                let t = title(e)
                guard !t.hasSuffix(" - Topic") else { return false }
                let n = flatText(t)
                // 공식 채널은 유튜브 인증 채널이거나 구독자 10만 이상이어야 한다 (같은 이름의 개인·팬 채널 방지)
                let verified = (e["channel_is_verified"] as? Bool) == true
                guard verified || (followers(e) ?? 0) >= 100_000 else { return false }
                // 자동 생성 아티스트 채널이 없으면 이름이 정확히 같고 구독자 10만 이상인 채널만 (일반 단어 검색에서 엉뚱한 카드 방지)
                if topic == nil { return n == key && (followers(e) ?? 0) >= 100_000 }
                // "DEANTRBL"(이름+짧은 꼬리), "이지금 [IU Official]"(official 표기)은 인정, "Dean Schneider" 같은 남은 아님
                let low = t.lowercased()
                return n == key || (n.contains(key) && (low.contains("official") || t.contains("공식")))
            }
            // 이름이 정확히 같고 구독자 10만 이상인 채널을 먼저, 없으면 구독자가 가장 많은 채널
            .sorted { a, b in
                func big(_ e: [String: Any]) -> Bool { flatText(title(e)) == key && (followers(e) ?? 0) >= 100_000 }
                if big(a) != big(b) { return big(a) }
                // 설명에 음악 관련 말이 있는 채널을 먼저 ("DEANTRBL: Singer-Song Writer" vs 다른 DEAN… 채널)
                func musical(_ e: [String: Any]) -> Bool {
                    let d = ((e["description"] as? String) ?? "").lowercased() + " " + title(e).lowercased()
                    return ["artist", "singer", "music", "record", "official", "rapper", "producer", "band", "가수", "음악", "공식", "아티스트", "래퍼"]
                        .contains(where: d.contains)
                }
                if musical(a) != musical(b) { return musical(a) }
                return (followers(a) ?? 0) > (followers(b) ?? 0)
            }
            .first

        guard topic != nil || official != nil else { return nil }
        let name: String = {
            if let t = topic { return topicName(t) }
            return title(official!)
        }()
        let bio = (topic?["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (official?["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ArtistInfo(
            name: name,
            channelID: (official ?? topic)?["channel_id"] as? String ?? (official ?? topic)?["id"] as? String,
            channelTitle: official.map(title),
            imageURL: official.flatMap(image) ?? topic.flatMap(image),
            followers: official.flatMap(followers) ?? topic.flatMap(followers),
            bio: bio,
            topicID: topic?["channel_id"] as? String ?? topic?["id"] as? String)
    }

    /// 노래·뮤직비디오인지 (일반 유튜브 영상, 플레이리스트, 리액션 등은 아님)
    static func isMusic(_ t: Track) -> Bool {
        guard let d = t.duration, d >= 60, d <= 600 else { return false }
        if looksNonMusic(t.title) { return false }
        let low = t.title.lowercased()
        if t.isArtTrack || (t.channel ?? "").hasSuffix(" - Topic") { return true }
        if low.range(of: #"(\bm/?v\b|official (music )?video|official audio|visualizer|lyric|가사|audio\b|뮤직비디오|\bbga\b)"#,
                     options: .regularExpression) != nil { return true }
        // "가수 - 곡명" 형식의 평범한 길이 영상
        if (t.title.contains(" - ") || t.title.contains(" – ")), d >= 90, d <= 480 { return true }
        return false
    }

    static func looksNonMusic(_ title: String) -> Bool {
        let low = title.lowercased()
        let bad = ["reaction", "리액션", "반응", "cover", "커버", "playlist", "플레이리스트", "모음", "1시간", "1 hour", "hour loop",
                   "compilation", "해석", "review", "리뷰", "vlog", "브이로그", "interview", "인터뷰", "behind", "비하인드", "teaser", "티저",
                   "shorts", "karaoke", "노래방", "piano", "피아노", "tutorial", "강좌", "교차편집", "직캠", "fancam", "stage", "무대",
                   "live", "라이브", "concert", "콘서트", "방송", "예능", "dance practice", "performance practice", "practice", "연습", "안무", "challenge", "챌린지", "mashup", "nightcore",
                   "sped up", "slowed", "8d audio", "가사 해석", "making", "메이킹", "episode", "ep.",
                   "쇼미", "show me the money", "audition", "오디션", "지원 영상", "freestyle", "프리스타일", "cypher", "싸이퍼", "podcast", "팟캐스트"]
        if bad.contains(where: low.contains) { return true }
        // 직캠·행사 영상: "251019 태연 - Rain", "[4K] ...", "@ 행사명" 처럼 날짜·화질·장소 꼬리표
        if low.range(of: #"^\s*[\[\(]?\d{6}[\]\)]?\s"#, options: .regularExpression) != nil { return true }
        if low.range(of: #"\b(4k|8k|fmv|focus|cam)\b|@\s"#, options: .regularExpression) != nil { return true }
        // 방송·시상식 무대 ("[2016 MAMA]", "#비긴어게인3", "유희열의 스케치북" 등)
        if low.range(of: #"^\s*[\[【]\s*\d{4}\s"#, options: .regularExpression) != nil { return true }
        let shows = ["비긴어게인", "begin again", "스케치북", "sketchbook", "골든디스크", "golden disc", "가요대전", "가요대제전", "가요제",
                     "뮤직뱅크", "music bank", "인기가요", "엠카운트다운", "m countdown", "음악중심", "music core", "놀면 뭐하니", "불후의",
                     "복면가왕", "dj티비씨", "킬링보이스", "killing voice", "it's live", "dingo", "딩고"]
        if shows.contains(where: low.contains) { return true }
        return false
    }

    /// 앨범 재생목록들을 6개씩 받아 온다 (순서 유지)
    private static func albumsInParallel(_ lists: [String], trusted: Set<String>, trustAll: Bool) async -> [[[String: Any]]] {
        var res = [[[String: Any]]](repeating: [], count: lists.count)
        await withTaskGroup(of: (Int, [[String: Any]]).self) { g in
            var waiting = lists.enumerated().makeIterator()
            var running = 0
            while true {
                while running < 6, let (i, l) = waiting.next() {
                    let ok = trustAll || trusted.contains(l)
                    g.addTask { (i, await albumTracks(l).map { e in var e = e; e["_trusted"] = ok; return e }) }
                    running += 1
                }
                guard let (i, es) = await g.next() else { break }
                res[i] = es
                running -= 1
            }
        }
        return res
    }

    /// 아티스트의 곡들: 일반 검색 두 번을 합쳐 그 아티스트 곡만 남긴다.
    /// 공식 음원("아티스트 - Topic" 채널 자동 생성 음원)만. 조회수와 발매일 포함.
    /// 다른 가수 Topic 채널의 곡이라도 제목에 이 가수가 피처링으로 있으면 포함.
    static func officialSongs(_ a: ArtistInfo) async -> [OfficialSong] { await officialCatalog(a).songs }

    /// 곡 목록(중복 제거) + 발매 목록(앨범·EP·싱글, 버전별로 따로, 전곡·커버 포함)
    static func officialCatalog(_ a: ArtistInfo) async -> (songs: [OfficialSong], releases: [Album]) {
        let topic = a.name + " - Topic"
        // async let 대신 Task: 결과를 기다리는 동안 배열을 늘려 가는 함수라, 섞었을 때 죽은 적이 있다 (2026-12-15)
        let s1 = Task { await runRetrying(["--flat-playlist", "-J", "--no-warnings", "ytsearch80:\(topic)"]) }
        let s2 = Task { await runRetrying(["--flat-playlist", "-J", "--no-warnings", "ytsearch40:\(a.name) official audio topic"]) }
        // 1) Topic 채널의 앨범/싱글 전곡 (가장 정확). 앨범 발매일은 첫 곡 하나로 확인.
        var raw: [[String: Any]] = []
        var albumDate: [String: String] = [:]   // 영상 id → 발매일
        var albumGroups: [[[String: Any]]] = []
        if a.topicID != nil || a.channelID != nil {
            // Topic 채널 첫 화면에는 앨범이 12개 정도만 나온다. 공식 아티스트 채널의 "발매" 탭에 전체 앨범·싱글이 있어 같이 쓴다.
            let tid = a.topicID, cid = a.channelID
            let homeTask = Task { () -> [String] in if let tid { return await topicAlbums(tid) }; return [] }
            let relTask = Task { () -> [String] in if let cid { return await channelReleases(cid) }; return [] }
            let home = await homeTask.value
            var rel = await relTask.value
            // '발매' 탭에는 싱글만 몇 개 나오는 가수가 있다(SM 등): 공식 채널의 앨범 재생목록(… - The 2nd Album 등)도 같이 쓴다
            if let cid { rel += await channelAlbumPlaylists(cid) }
            // 가수 본인 채널 '발매' 탭에 있는 건 본인 발매 (레이블 채널 뮤비만 든 싱글도)
            let trusted = Set(home + rel)
            var seenList = Set<String>()
            let lists = Array((home + rel).filter { seenList.insert($0).inserted }.prefix(150))
            var albums = await albumsInParallel(lists, trusted: trusted, trustAll: false)
            // Topic 채널만 알고 공식 채널을 모르는 경우(활동명 변경 등): 본인 앨범 곡을 올린 채널이 공식 채널이다.
            // 그 채널의 "발매" 탭과 업로드(앨범에 없는 싱글·데모)까지 가져온다.
            let known = Set([tid, cid].compactMap { $0 })
            var official: String? = (cid != nil && cid != tid) ? cid : nil
            if official == nil {
                let pool = albums.flatMap { $0 }.filter { $0["_trusted"] as? Bool == true }
                let ids = (pool.isEmpty ? albums.flatMap { $0 } : pool)
                    .filter { !(($0["channel"] as? String ?? "").hasSuffix(" - Topic")) }
                    .compactMap { $0["channel_id"] as? String }.filter { !known.contains($0) }
                let counts = Dictionary(ids.map { ($0, 1) }, uniquingKeysWith: +)
                if let (best, n) = counts.max(by: { $0.value < $1.value }), n >= 2 { official = best }
            }
            var uploads: [[String: Any]] = []
            if let off = official {
                let moreRel = off == cid ? [] : (await channelReleases(off) + (await channelAlbumPlaylists(off)))
                let extra = Array(moreRel.filter { seenList.insert($0).inserted }.prefix(80))
                if !extra.isEmpty {
                    let more = await albumsInParallel(extra, trusted: trusted, trustAll: true)
                    albums.append(contentsOf: more)
                }
                uploads = await channelUploads(off).map { e in var e = e; e["_upload"] = true; return e }
            }
            let firsts = albums.compactMap { $0.first?["id"] as? String }
            let dates = await fetchReleaseDates(ids: firsts)
            // 앨범 곡은 업로드 채널과 상관없이 공식 음원 (Topic 채널이 아닌 경우도 있다)
            let tagged = albums.map { $0.map { e -> [String: Any] in var e = e; e["_album"] = true; return e } }
            albumGroups = tagged
            for album in tagged {
                guard let f = album.first?["id"] as? String, let d = dates[f] else { raw += album; continue }
                for e in album { if let id = e["id"] as? String { albumDate[id] = d } }
                raw += album
            }
            raw += uploads
        }
        for r in [await s1.value, await s2.value] {
            guard let d = r?.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let es = root["entries"] as? [[String: Any]] else { continue }
            raw += es
        }
        let key = flatText(a.name)
        // Topic 채널 이름이 한글일 수 있다 (Swings → "스윙스 - Topic")
        var localName: String? = nil
        // 본인 Topic 곡을 먼저 훑어 한글 이름을 알아 둔다
        if let tid = a.topicID, let e = raw.first(where: { ($0["channel_id"] as? String) == tid }), let ch = e["channel"] as? String, ch.hasSuffix(" - Topic") {
            localName = String(ch.dropLast(" - Topic".count))
        }
        var seenID = Set<String>(), seenTitle = Set<String>()
        var out: [OfficialSong] = []
        for e in raw {
            guard let id = e["id"] as? String, id.count == 11, !seenID.contains(id),
                  let title = e["title"] as? String else { continue }
            let entryCh = e["channel"] as? String ?? ""
            let entryFlat = flatText(entryCh)
            // 발매 탭 앨범(OST·컴필레이션 포함)은 그 가수가 부른 곡만: 업로드 채널이 본인(공식·Topic)인 곡
            let ownAlbumTrack = (e["_trusted"] as? Bool == true)
                || [a.topicID, a.channelID].compactMap { $0 }.contains(e["channel_id"] as? String ?? "")
                || (!key.isEmpty && entryFlat.contains(key))
                || (localName.map { !flatText($0).isEmpty && entryFlat.contains(flatText($0)) } ?? false)
            let fromAlbum = e["_album"] as? Bool == true && ownAlbumTrack
            let isUpload = e["_upload"] as? Bool == true
            if isUpload {
                guard officialUploadIsSong(title) else { continue }
                // 크루·레이블 채널일 수 있어서: "다른 가수 - 곡" 은 빼고, 가수 표시가 없으면 채널 이름이 본인이어야
                let keys = [key, localName.map(flatText) ?? ""].filter { $0.count >= 2 }
                let chMine = keys.contains { entryFlat.contains($0) }
                if let r = title.range(of: " - ") {
                    let pre = flatText(String(title[..<r.lowerBound]))
                    let preMine = keys.contains { pre.contains($0) || ($0.contains(pre) && pre.count >= 2) }
                    if !preMine { continue }
                } else if !chMine { continue }
            }
            let isMV = (fromAlbum && e["_mv"] as? Bool == true) || isUpload
            // 뮤비 자리는 Topic 음원이 아니라서 재생할 때 공식 음원으로 바꿔 튼다 (채널을 Topic으로 두지 않는다)
            // 앨범 재생목록 항목은 채널이 재생목록 주인(Topic)으로 찍혀 오기도 해서, 뮤비면 Topic 을 뗀다
            // (안 떼면 음원으로 착각해 뮤비 소리를 그대로 틀고, 영상 한 장면을 잘라 앨범아트로 쓴다)
            let mvCh = entryCh.hasSuffix(" - Topic") ? String(entryCh.dropLast(" - Topic".count)) : entryCh
            let ch = isMV ? mvCh : fromAlbum ? ((localName ?? a.name) + " - Topic") : entryCh
            guard isMV || (ch.hasSuffix(" - Topic") && ch != "Release - Topic") else { continue }
            seenID.insert(id)
            let owner = isMV ? a.name : String(ch.dropLast(" - Topic".count))
            let mine = fromAlbum || flatText(owner) == key || (a.topicID != nil && (e["channel_id"] as? String) == a.topicID)
            if mine, let tid = a.topicID, (e["channel_id"] as? String) == tid { localName = owner }
            // 다른 가수 곡: 제목의 feat./with 부분에 이름(영문 또는 한글 이름)이 있어야
            if !mine {
                let low = title.lowercased()
                guard let r = low.range(of: #"(feat|ft\.|with|prod)"#, options: .regularExpression) else { continue }
                let part = flatText(String(low[r.lowerBound...]))
                guard part.contains(key) || (localName.map { part.contains(flatText($0)) } ?? false) else { continue }
            }
            let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
            // 본인 앨범 수록곡은 앨범 목록이 정답: 짧은 인트로나 제목에 live·freestyle이 들어간 곡도 그대로 둔다
            if fromAlbum {
                if let d = dur, d > 1800 { continue }
            } else {
                if let d = dur, d < (isUpload ? 60 : 45) || d > 900 { continue }
                if !isUpload && looksNonMusic(title) { continue }
            }
            // "Kim Tae-Hee (feat. Louie) (김태희 (Kim Tae-Hee) (feat. Louie))" → 앞쪽만
            // 공식 채널이 올린 음원은 "가수 - 곡 (Official Audio)" 꼴이라 곡 이름만 남긴다
            let clean = (entryCh.hasSuffix(" - Topic") && !isUpload) ? cleanTopicTitle(title)
                : officialUploadTitle(title, artistKey: key, localKey: localName.map(flatText))
            let tk = flatText(clean)
            guard !tk.isEmpty, !seenTitle.contains(tk) else { continue }
            seenTitle.insert(tk)
            let desc = e["description"] as? String ?? ""
            var released: String? = albumDate[id]
            if released != nil {
            } else if let m = desc.range(of: #"Released on: \d{4}-\d{2}-\d{2}"#, options: .regularExpression) {
                released = String(desc[m].suffix(10))
            } else if let m = desc.range(of: #"℗ \d{4}"#, options: .regularExpression) {
                released = String(desc[m].suffix(4))
            }
            let views = (e["view_count"] as? Int) ?? (e["view_count"] as? Double).map { Int($0) }
            let t = Track(id: id, title: clean, artist: mine ? a.name : owner, duration: dur, channel: ch)
            out.append(OfficialSong(track: t, views: views, released: released, mine: mine,
                                    album: e["_albumTitle"] as? String, albumID: e["_albumID"] as? String,
                                    trackNo: e["_albumIndex"] as? Int))
        }
        // 발매 목록: 앨범 재생목록을 그대로 (다른 버전끼리 곡이 겹쳐도 각자 전곡)
        var releases: [Album] = []
        for album in albumGroups {
            guard let f = album.first, let lid = f["_albumID"] as? String else { continue }
            func own(_ e: [String: Any]) -> Bool {
                let entryFlat = flatText(e["channel"] as? String ?? "")
                return (e["_trusted"] as? Bool == true)
                    || [a.topicID, a.channelID].compactMap { $0 }.contains(e["channel_id"] as? String ?? "")
                    || (!key.isEmpty && entryFlat.contains(key))
                    || (localName.map { !flatText($0).isEmpty && entryFlat.contains(flatText($0)) } ?? false)
            }
            let mineCount = album.filter(own).count
            guard mineCount > 0 else { continue }
            let keepAll = mineCount * 2 >= album.count
            let ts: [Track] = album.compactMap { e in
                guard keepAll || own(e), let id = e["id"] as? String, id.count == 11, let title = e["title"] as? String else { return nil }
                let entryCh = e["channel"] as? String ?? ""
                let isMV = e["_mv"] as? Bool == true
                let topicCh = entryCh.hasSuffix(" - Topic")
                let ch = isMV ? (topicCh ? String(entryCh.dropLast(" - Topic".count)) : entryCh) : topicCh ? entryCh : (localName ?? a.name) + " - Topic"
                let clean = (topicCh && !isMV) ? cleanTopicTitle(title) : officialUploadTitle(title, artistKey: key, localKey: localName.map(flatText))
                let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
                let artist = own(e) ? a.name : (topicCh ? String(entryCh.dropLast(" - Topic".count)) : entryCh)
                return Track(id: id, title: clean, artist: artist, duration: dur, channel: ch)
            }
            guard !ts.isEmpty else { continue }
            let first = (f["id"] as? String).flatMap { albumDate[$0] }
            releases.append(Album(id: lid, title: f["_albumTitle"] as? String ?? ts[0].title, artist: a.name,
                                  released: first, tracks: ts, art: f["_albumArt"] as? String))
        }
        return (out.sorted { ($0.views ?? 0) > ($1.views ?? 0) }, releases)
    }

    /// 곡 이름 후보들: "IU (아이유) _ Good Day (좋은 날) _ MV" → ["goodday", "좋은날"]
    static func songCores(_ title: String, artist: String = "") -> Set<String> {
        var t = Lyrics.cleanTitle(title)
        t = t.replacingOccurrences(of: #"(?i)^\s*\[[^\]]*\]\s*"#, with: "", options: .regularExpression)   // [MV] 머리말
        let akey = flatText(artist)
        // 구분자로 나눠 아티스트·MV 조각은 버린다
        var parts = t.components(separatedBy: " - ").flatMap { $0.components(separatedBy: " _ ") }
            .flatMap { $0.components(separatedBy: " | ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        parts = parts.filter { p in
            let f = flatText(p.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression))
            if f.isEmpty || ["mv", "m/v", "musicvideo", "officialmv", "lyrics", "가사"].contains(f) { return false }
            if !akey.isEmpty, f == akey || akey.contains(f) && f.count >= 2 { return false }
            return true
        }
        if parts.count > 1 { parts = Array(parts.dropFirst(parts.count - 1)) }   // 보통 마지막이 곡 이름
        var out = Set<String>()
        for p in parts {
            var main = p.replacingOccurrences(of: #"(?i)\s+(feat|ft)\..*$"#, with: "", options: .regularExpression)
            // 괄호 안 (한글 제목 등)도 후보
            let re = try! NSRegularExpression(pattern: #"[\(\[]([^\)\]]*)[\)\]]"#)
            for m in re.matches(in: main, range: NSRange(main.startIndex..., in: main)) {
                let inner = String(main[Range(m.range(at: 1), in: main)!])
                if inner.range(of: #"(?i)(feat|ft\.|prod|with|official|ver|mv)"#, options: .regularExpression) == nil {
                    let f = flatText(inner); if f.count >= 2 { out.insert(f) }
                }
            }
            main = main.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            main = main.replacingOccurrences(of: #"(?i)\b(m/?v|official|music video|lyrics?)\b"#, with: "", options: .regularExpression)
            let f = flatText(main)
            if f.count >= 2 { out.insert(f) }
        }
        return out
    }

    /// 뮤비·가사 영상·라이브처럼 길이가 원곡과 다른 영상 대신 쓸 공식 음원(Topic). 못 찾으면 nil.
    static func officialAudio(for t: Track) async -> Track? {
        guard !t.isArtTrack else { return nil }
        let artist = t.artist.isEmpty ? (t.channel ?? "") : t.artist
        let cores = songCores(t.title, artist: artist)
        guard !cores.isEmpty else { return nil }
        // 검색어: 아티스트 + 곡 이름 조각(괄호 등 뺀 것)
        var name = Lyrics.cleanTitle(t.title)
        let segs = name.components(separatedBy: " - ").flatMap { $0.components(separatedBy: " _ ") }
        if segs.count > 1 { name = segs.filter { flatText($0) != flatText(artist) && !["mv", "m/v"].contains(flatText($0)) }.last ?? name }
        name = name.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\b(m/?v|feat\..*|ft\..*)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "'", with: "").trimmingCharacters(in: .whitespaces)
        // 두 번째 검색어: 원래 제목에서 MV·가사 등 꼬리표만 뗀 것 (한글 이름이 들어 있어 더 잘 걸린다)
        let full = Lyrics.cleanTitle(t.title)
            .replacingOccurrences(of: #"(?i)(\[[^\]]*\]|\bm/?v\b|official|music video|lyrics?|가사|_)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "'", with: "")
        let q1 = "ytsearch10:\(artist) \(name) topic"
        async let r1 = runRetrying(["--flat-playlist", "-J", "--no-warnings", q1])
        async let r2 = runRetrying(["--flat-playlist", "-J", "--no-warnings", "ytsearch10:\(full) provided to youtube"])
        var es: [[String: Any]] = []
        for r in [await r1, await r2] {
            guard let d = r?.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let e = root["entries"] as? [[String: Any]] else { continue }
            es += e
        }
        // "태연 (TAEYEON)" 처럼 한글·영문 이름이 같이 있으면 각각도 키로 (공식 채널 이름은 보통 한쪽만 쓴다)
        var akeys = artist.components(separatedBy: CharacterSet(charactersIn: ",&")).map { flatText($0) }.filter { $0.count >= 2 }
        akeys += artist.components(separatedBy: CharacterSet(charactersIn: ",&()/")).map { flatText($0) }.filter { $0.count >= 2 }
        // "스윙스 (Swings) - ..." 처럼 제목 앞부분의 아티스트 이름(한글/영문)도
        // (구분자 " - " / " _ " 가 있을 때 그 앞부분만. 없으면 곡 이름까지 아티스트로 잘못 잡힌다)
        let cleaned = Lyrics.cleanTitle(t.title)
        if let sep = [" - ", " _ "].first(where: { cleaned.contains($0) }),
           let head = cleaned.components(separatedBy: sep).first, !head.isEmpty {
            for piece in head.components(separatedBy: CharacterSet(charactersIn: "()")) {
                let f = flatText(piece); if f.count >= 2, f.count <= 20 { akeys.append(f) }
            }
        }
        var best: Track?
        var bestScore = Double.infinity
        // 원래 곡 길이를 알면 길이가 크게 다른 음원은 다른 곡(짧은 편집본·다른 가수 동명곡 등)
        // 뮤비는 인트로·아웃트로 때문에 음원보다 길 수 있어 위쪽은 넉넉하게
        let src = t.duration ?? 0
        for e in es {
            guard let id = e["id"] as? String, id.count == 11,
                  let ch = e["channel"] as? String,
                  let title = e["title"] as? String else { continue }
            let isTopic = ch.hasSuffix(" - Topic")
            if !isTopic {
                // 토픽 채널이 없는 가수(아이유·Kelis 등)는 본인 공식 채널에 음원을 올린다 → 뮤비·라이브가 아닌 것만
                let chf = flatText(ch)
                // 유튜브가 올린 공식 음원은 "Beggar (Feat. …) (거지 (Feat. …))" 처럼 영어 제목 뒤 괄호에 원래 제목을 그대로 붙인다.
                // 채널 이름이 영어("GIRIBOY")라 한글 아티스트 이름("기리보이")과 안 맞아도 이 형식이면 본인 음원으로 본다.
                let orig = flatText(Lyrics.cleanTitle(t.title))
                let ft = flatText(title)
                let engKorPair = orig.count >= 2 && ft != orig && ft.hasSuffix(orig) && title.hasSuffix(")")
                    && t.title.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }
                guard akeys.contains(where: { $0.count >= 2 && chf.contains($0) }) || engKorPair else { continue }
                let tl0 = title.lowercased()
                if ["mv", "m/v", "music video", "official video", "teaser", "live", "performance", "lyric", "가사", "visualizer", "shorts", "behind", "making",
                     "practice", "dance", "choreo", "안무", "stage", "fancam", "직캠", "relay", "reaction", "trailer", "concept", "spoiler", "highlight", "medley", "preview", "challenge", "cam)", "focus"].contains(where: tl0.contains) { continue }
            }
            let dur = (e["duration"] as? Double) ?? (e["duration"] as? Int).map(Double.init)
            guard let dd = dur, dd >= 45, dd <= 900 else { continue }
            let tl = title.lowercased()
            if ["remix", "inst", "sped up", "slowed", "live", "acoustic", "ver.", "version", "(from ", "mix)", "edit)", "cover"].contains(where: { tl.contains($0) && !t.title.lowercased().contains($0) }) { continue }
            let owner = flatText(isTopic ? String(ch.dropLast(" - Topic".count)) : ch)
            let byArtist = ch != "Release - Topic" && akeys.contains { owner.contains($0) || $0.contains(owner) }
                || akeys.contains { flatText(title).contains($0) }
            // 한글 제목 ↔ 영어 제목("먼치킨" ↔ "Munchkin")처럼 이름이 달라도, 본인 음원이고 길이가 1.5초 안으로 같으면 같은 곡
            let sameLength = src > 0 && abs(dd - src) <= 1.5 && ch != "Release - Topic"
            let same = !songCores(title).isDisjoint(with: cores) || !songCores(cleanTopicTitle(title)).isDisjoint(with: cores) || sameLength
            // 주인 모를 "Release - Topic" 은 제목에 가수 이름이 있어야 (동명이곡 방지)
            // 스포티파이엔 "블락비", 유튜브 Topic 은 "Block B" 처럼 이름이 달라도: Topic 음원이고 제목이 같고 길이가 1.5초 안이면 같은 곡
            let titleSame = !songCores(title).isDisjoint(with: cores) || !songCores(cleanTopicTitle(title)).isDisjoint(with: cores)
            guard same, byArtist || (isTopic && ch != "Release - Topic" && titleSame && sameLength) else { continue }
            if src > 0, dd < src * 0.75 || dd > src + 45 { continue }
            // 점수: 아티스트 본인 Topic > 본인 공식 채널 > Release - Topic, 같으면 길이가 가까운 것
            let rank: Double = ch == "Release - Topic" ? 2000 : isTopic ? 0 : 500
            // 노래방·커버 음원 (Release - Topic 에 많다)
            if isKaraokeTitle(title), !isKaraokeTitle(t.title) { continue }
            // 일본어 버전(제목에 가나, 원래 제목엔 없음)은 다른 버전이 있으면 그쪽으로. 일본 노래면 가나 버전뿐이라 그대로 남는다
            let jp: Double = hasKana(title) && !hasKana(t.title) ? 1000 : 0
            let score = rank + jp + (src > 0 ? abs(dd - src) : 0)
            guard score < bestScore else { continue }
            bestScore = score
            var artistName = t.artist
            if artistName.isEmpty, ch != "Release - Topic" { artistName = String(ch.dropLast(" - Topic".count)) }
            best = Track(id: id, title: cleanTopicTitle(title), artist: artistName, duration: dur, channel: ch)
        }
        return best
    }

    /// Topic 채널의 "앨범 및 싱글" 재생목록 ID (OLAK5uy_…)
    static func topicAlbums(_ channelID: String) async -> [String] {
        guard let url = URL(string: "https://www.youtube.com/channel/\(channelID)") else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("ko-KR,ko;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: req), let html = String(data: d, encoding: .utf8) else { return [] }
        var seen = Set<String>(), out: [String] = []
        let re = try! NSRegularExpression(pattern: #"OLAK5uy_[A-Za-z0-9_-]+"#)
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            let id = String(html[Range(m.range, in: html)!])
            if seen.insert(id).inserted { out.append(id) }
        }
        return out
    }

    /// 공식 채널의 재생목록 중 앨범(정규·미니·싱글·EP)인 것. 같은 앨범이 뮤비 목록과 "Official Audio" 목록으로 둘 다 있으면 음원 쪽만.
    static func channelAlbumPlaylists(_ channelID: String) async -> [String] {
        guard let out = await runRetrying(["--flat-playlist", "--print", "%(id)s\t%(title)s", "--no-warnings",
                                           "https://www.youtube.com/channel/\(channelID)/playlists"]) else { return [] }
        let isAlbum = #"(?i)(mini album|full album|studio album|single album|repackage|\b\d+(st|nd|rd|th)\s+(mini\s+|full\s+|studio\s+)?album|\balbum\b|\bep\b|미니\s*앨범|정규|싱글\s*앨범|앨범)"#
        let notAlbum = #"(?i)(tour|concert|reaction|survival|vlog|episode|teaser|behind|sitcom|showcase|special video|fan meeting|fanmeeting|콘서트|투어|리액션|예능|브이로그)"#
        var byKey: [String: (id: String, audio: Bool)] = [:]
        var order: [String] = []
        for line in out.split(separator: "\n") {
            let p = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard p.count == 2, !p[0].hasPrefix("OLAK5uy_") else { continue }
            let title = p[1]
            guard title.range(of: isAlbum, options: .regularExpression) != nil,
                  title.range(of: notAlbum, options: .regularExpression) == nil else { continue }
            let audio = title.lowercased().contains("official audio")
            let key = flatText(title.replacingOccurrences(of: #"(?i)\|?\s*official audio"#, with: "", options: .regularExpression))
            if let old = byKey[key] {
                if audio && !old.audio { byKey[key] = (p[0], true) }
            } else { byKey[key] = (p[0], audio); order.append(key) }
        }
        return order.compactMap { byKey[$0]?.id }
    }

    /// 공식 아티스트 채널의 "발매" 탭: 앨범·싱글·EP 재생목록 id 전체
    /// 공식 채널 업로드 (최근 300개)
    static func channelUploads(_ channelID: String) async -> [[String: Any]] {
        guard let out = await runRetrying(["--flat-playlist", "-J", "--no-warnings", "--playlist-end", "300",
                                           "https://www.youtube.com/channel/\(channelID)/videos"]),
              let d = out.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let es = root["entries"] as? [[String: Any]] else { return [] }
        return es
    }

    /// 공식 채널 업로드 중 노래인 것: 음원·뮤비·비주얼라이저·데모
    static func officialUploadIsSong(_ title: String) -> Bool {
        let low = title.lowercased()
        if ["official audio", "visualizer", "(audio)", "[audio]", "(demo)", "[demo]"].contains(where: low.contains) {
            return !["teaser", "티저", "trailer", "snippet", "preview", "documentary"].contains(where: low.contains)
        }
        let mv = ["m/v", "official mv", "[mv]", "(mv)", " mv", "music video", "official video", "lyric video", "뮤직비디오"]
        return mv.contains(where: low.contains) && !looksNonMusic(title)
    }

    /// "Dabin.kr - Tic Tac? Album ver. (Official Audio)" → "Tic Tac?"
    static func officialUploadTitle(_ raw: String, artistKey: String, localKey: String?) -> String {
        var t = raw
        if let r = t.range(of: #"[‘'"“]([^’'"”]+)[’'"”]"#, options: .regularExpression) {
            t = String(t[r].dropFirst().dropLast())
        }
        t = t.replacingOccurrences(of: #"(?i)\s*[\(\[]\s*(official\s+)?(audio|visuali[sz]er|lyrics?\s+video|music\s+video|m/?v|video|album\s+ver\.?)\s*[\)\]]"#,
                                   with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?i)\s+(album\s+ver\.?|official\s+audio)$"#, with: "", options: .regularExpression)
        if let r = t.range(of: " - ") ?? t.range(of: " _ ") {
            let pre = flatText(String(t[..<r.lowerBound]))
            let keys = [artistKey, localKey ?? ""].filter { $0.count >= 2 }
            if !pre.isEmpty, keys.contains(where: { pre.contains($0) || ($0.contains(pre) && pre.count >= 2) }) {
                t = String(t[r.upperBound...])
            }
        }
        t = t.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-_|")))
        return t.isEmpty ? raw : t
    }

    static func channelReleases(_ channelID: String) async -> [String] {
        guard let out = await runRetrying(["--flat-playlist", "--print", "%(id)s", "--no-warnings",
                                           "https://www.youtube.com/channel/\(channelID)/releases"]) else { return [] }
        return out.split(separator: "\n").map(String.init).filter { $0.hasPrefix("OLAK5uy_") }
    }

    /// 앨범(재생목록)의 곡들. 반주(Inst/MR) 버전은 뺀다.
    static func albumTracks(_ listID: String) async -> [[String: Any]] {
        guard let out = await runRetrying(["--flat-playlist", "-J", "--no-warnings", "https://www.youtube.com/playlist?list=\(listID)"]),
              let d = out.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let es0 = root["entries"] as? [[String: Any]] else { return [] }
        let albumTitle = (root["title"] as? String ?? "").replacingOccurrences(of: #"(?i)\s*\|?\s*official audio"#, with: "", options: .regularExpression)
        // 재생목록 커버 = 앨범 커버 (정사각). 640px 짜리를 고른다
        let thumbs = root["thumbnails"] as? [[String: Any]] ?? []
        let art = (thumbs.first { ($0["width"] as? Int) == 640 } ?? thumbs.max { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) })?["url"] as? String
        let es = es0.enumerated().map { i, e -> [String: Any] in
            var e = e; e["_albumTitle"] = albumTitle; e["_albumID"] = listID; e["_albumIndex"] = i
            if let art { e["_albumArt"] = art }
            return e
        }
        return es.compactMap { e -> [String: Any]? in
            let t = (e["title"] as? String ?? "").lowercased()
            // 앨범 재생목록엔 음원 대신 뮤직비디오가 들어 있는 곡이 있다(아이유 LILAC 등).
            // 곡은 살리고, 재생할 때 공식 음원으로 바꿔 틀도록 뮤비 표시를 해 둔다.
            var e = e
            if t.range(of: #"(\bm/?v\b|music video|official video|뮤직비디오|performance video)"#, options: .regularExpression) != nil {
                guard let clean = mvSongTitle(e["title"] as? String ?? "") else { return nil }
                e["_mv"] = true
                e["title"] = clean
                e["duration"] = nil
            }
            let bad = t.contains("instrumental") || t.contains("inst.") || t.contains("(inst)") || t.contains("[inst]") || t.contains("(mr)") || t.contains("sped up") || t.contains("slowed")
            return bad ? nil : e
        }
    }

    /// "[MV] IU(아이유)_LILAC(라일락)" → "LILAC(라일락)", "IU '이 별로부터(Unknown Planet)' MV" → "이 별로부터(Unknown Planet)"
    static func mvSongTitle(_ raw: String) -> String? {
        var t = raw
        if let r = t.range(of: #"[‘'"“]([^’'"”]+)[’'"”]"#, options: .regularExpression) {
            t = String(t[r].dropFirst().dropLast())
        } else {
            t = t.replacingOccurrences(of: #"(?i)\[\s*(m/?v|official m/?v|teaser)\s*\]"#, with: "", options: .regularExpression)
            if let r = t.range(of: "_", options: .backwards) { t = String(t[r.upperBound...]) }
            else if let r = t.range(of: " - ", options: .backwards) { t = String(t[r.upperBound...]) }
        }
        t = t.replacingOccurrences(of: #"(?i)\b(official\s+)?(m/?v|music video|video)\b"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*(\(\s*\)|\[\s*\])"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-_|")))
        return t.isEmpty ? nil : t
    }

    /// Topic 제목은 "영문 (원제)" 꼴로 같은 이름이 두 번 들어가는 일이 많다.
    static func cleanTopicTitle(_ t: String) -> String {
        // 끝의 괄호 덩어리(짝 맞춰)를 떼어 앞부분과 같은 곡이면 앞부분만
        guard t.hasSuffix(")") else { return t }
        var depth = 0
        var idx = t.endIndex
        for i in t.indices.reversed() {
            if t[i] == ")" { depth += 1 } else if t[i] == "(" { depth -= 1; if depth == 0 { idx = i; break } }
        }
        guard idx != t.endIndex, idx > t.startIndex else { return t }
        let head = t[..<idx].trimmingCharacters(in: .whitespaces)
        let inner = String(t[t.index(after: idx)..<t.index(before: t.endIndex)])
        // 원제가 한글이면 원제를 쓴다 (예: 가짜래퍼 (prod. Tray B))
        if inner.range(of: #"\p{Hangul}"#, options: .regularExpression) != nil, !head.isEmpty { return inner }
        if flatText(inner) == flatText(head) || flatText(inner).hasPrefix(flatText(head)) || flatText(head).hasPrefix(flatText(inner)) {
            return head
        }
        return t
    }

    /// 발매일 모르는 음원들의 발매일 (4개 프로세스 병렬)
    @discardableResult
    static func fetchReleaseDates(ids: [String], onBatch: @escaping @MainActor ([String: String]) -> Void = { _ in }) async -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        let chunks = stride(from: 0, to: ids.count, by: 3).map { Array(ids[$0..<min($0 + 3, ids.count)]) }
        return await withTaskGroup(of: [String: String].self) { group in
            var it = chunks.makeIterator()
            func addNext() {
                guard let chunk = it.next() else { return }
                group.addTask {
                    let out = (try? await run([
                        "--skip-download", "--no-warnings", "--ignore-no-formats-error",
                        "--extractor-args", "youtube:player_skip=js",
                        "--print", "%(id)s\t%(release_date,upload_date)s",
                    ] + chunk)) ?? ""
                    var map: [String: String] = [:]
                    for line in out.split(separator: "\n") {
                        let p = line.split(separator: "\t")
                        if p.count == 2, p[1].count == 8, let _ = Int(p[1]) {
                            let d = String(p[1])
                            map[String(p[0])] = "\(d.prefix(4))-\(d.dropFirst(4).prefix(2))-\(d.suffix(2))"
                        }
                    }
                    return map
                }
            }
            for _ in 0..<4 { addNext() }
            var all: [String: String] = [:]
            for await map in group { all.merge(map) { a, _ in a }; await onBatch(map); addNext() }
            return all
        }
    }

    static func artistSongs(_ a: ArtistInfo) async -> [Track] {
        async let r1 = try? run(["--flat-playlist", "-J", "--no-warnings", "ytsearch30:\(a.name)"])
        async let r2 = try? run(["--flat-playlist", "-J", "--no-warnings", "ytsearch30:\(a.name) official audio"])
        async let r3 = try? run(["--flat-playlist", "-J", "--no-warnings", "ytsearch30:\(a.name) 노래 음원"])
        let all = parseEntries(await r1 ?? "") + parseEntries(await r2 ?? "") + parseEntries(await r3 ?? "")
        let q = normalizeForMatch(a.name)
        let official = a.channelTitle.map(normalizeForMatch)
        var seenID = Set<String>(), seenTitle = Set<String>()
        var out: [Track] = []
        for var t in all {
            guard !seenID.contains(t.id) else { continue }
            seenID.insert(t.id)
            if let d = t.duration, d < 60 || d > 720 { continue }
            let ch = normalizeForMatch(t.channel ?? "")
            let title = flatText(t.title)
            let byArtist = ch == q || ch == q + "topic" || (official != nil && ch == official)
                || normalizeForMatch(t.artist).contains(q)
                || title.hasPrefix(q) || title.hasPrefix("mv" + q) || title.hasPrefix("lyricsvideo" + q)
            guard byArtist else { continue }
            if looksNonMusic(t.title) { continue }
            // 같은 곡이 MV/음원으로 겹치면 하나만
            let key = normalizeForMatch(Lyrics.cleanTitle(t.title)).replacingOccurrences(of: q, with: "")
            guard !key.isEmpty, !seenTitle.contains(key) else { continue }
            seenTitle.insert(key)
            if !normalizeForMatch(t.artist).contains(q), !t.isArtTrack { t.artist = a.name }
            out.append(t)
        }
        return out
    }

    /// 잘린 아티스트 소개("... is a South Korean rapper. He was a ...")의 전체 글.
    /// YouTube 아티스트 소개는 위키백과 첫 문단이라, 위키백과에서 찾아 앞부분이 같을 때만 쓴다.
    /// 채널 정보 탭의 전체 소개글 (검색 결과에는 앞부분만 잘려 온다)
    static func channelDescription(_ channelID: String) async -> String? {
        guard let out = await runRetrying(["--flat-playlist", "-J", "--playlist-end", "1", "--no-warnings",
                                           "https://www.youtube.com/channel/\(channelID)"]),
              let d = out.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let desc = (root["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty else { return nil }
        return desc
    }

    static func fullBio(name: String, short: String) async -> String? {
        let head = String(short.replacingOccurrences(of: "...", with: "").prefix(40)).trimmingCharacters(in: .whitespaces)
        guard head.count >= 20 else { return nil }
        func get(_ url: URL) async -> [String: Any]? {
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("MusicGlass/1.0 (personal macOS player)", forHTTPHeaderField: "User-Agent")
            guard let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
        var c = URLComponents(string: "https://en.wikipedia.org/w/api.php")!
        c.queryItems = [.init(name: "action", value: "query"), .init(name: "list", value: "search"), .init(name: "format", value: "json"),
                        .init(name: "srlimit", value: "4"), .init(name: "srsearch", value: "\(name) musician")]
        guard let url = c.url, let res = await get(url),
              let hits = (res["query"] as? [String: Any])?["search"] as? [[String: Any]] else { return nil }
        for h in hits {
            guard let title = h["title"] as? String,
                  let enc = title.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let u = URL(string: "https://en.wikipedia.org/api/rest_v1/page/summary/\(enc)"),
                  let sum = await get(u), let extract = sum["extract"] as? String else { continue }
            if flatText(extract).hasPrefix(flatText(head)) { return extract }
        }
        return nil
    }

    /// 이 아티스트가 피처링한 곡 (다른 가수 곡에 참여한 것)
    static func features(_ name: String) async -> [Track] {
        async let r1 = runRetrying(["--flat-playlist", "-J", "--no-warnings", "ytsearch25:feat. \(name)"])
        async let r2 = runRetrying(["--flat-playlist", "-J", "--no-warnings", "ytsearch25:\(name) 피처링"])
        let all = parseEntries(await r1 ?? "") + parseEntries(await r2 ?? "")
        let key = flatText(name)
        var seen = Set<String>()
        return all.filter { t in
            guard seen.insert(t.id).inserted, let d = t.duration, d >= 60, d <= 600, !looksNonMusic(t.title) else { return false }
            let low = t.title.lowercased()
            // 제목의 (feat. …) / (with …) 부분이나 아티스트 목록에 이름이 있어야 함
            guard let r = low.range(of: #"(feat\.?|ft\.|with|피처링|prod\.?)"#, options: .regularExpression) else {
                return flatText(t.artist).contains(key) && !flatText(primaryArtist(t.artist)).hasPrefix(key)
            }
            return flatText(String(low[r.lowerBound...])).contains(key) || flatText(t.artist).contains(key)
        }
    }

    /// 유튜브 "믹스" 라디오: 이 곡과 비슷한 곡 ~25개
    static func radio(seed: Track) async -> [Track] {
        guard let json = await runRetrying(["--flat-playlist", "-J", "--no-warnings", "--playlist-end", "40",
                                            "https://www.youtube.com/watch?v=\(seed.id)&list=RD\(seed.id)"]) else { return [] }
        var tracks = parseEntries(json).filter { t in
            guard let d = t.duration else { return false }
            return d >= 60 && d <= 600 && !looksNonMusic(t.title)
        }
        if let i = tracks.firstIndex(where: { $0.id == seed.id }) { tracks[i] = seed }
        else { tracks.insert(seed, at: 0) }
        return tracks
    }
}

/// 같은 믹스·아티스트를 다시 열 때 기다리지 않도록 메모리에 담아 둔다.
@MainActor
final class DiscoverCache {
    static let shared = DiscoverCache()
    private var radios: [String: [Track]] = [:]
    private var artists: [String: ArtistInfo?] = [:]
    private var songs: [String: [Track]] = [:]

    func radio(_ seed: Track) async -> [Track] {
        if let r = radios[seed.id] { return r }
        let r = await YTDLP.radio(seed: seed)
        if !r.isEmpty { radios[seed.id] = r }
        return r
    }

    func artist(_ name: String, hints: [Track] = []) async -> ArtistInfo? {
        let k = normalizeForMatch(name)
        if let a = artists[k] { return a }
        let a = await YTDLP.searchArtist(name, hints: hints)
        if a != nil { artists[k] = a }   // 못 찾은 결과는 일시적 오류일 수 있어 담아 두지 않는다
        return a
    }

    var official: [String: [OfficialSong]] = [:]
    var releaseDates: [String: String] = [:]

    /// 이미 불러 둔 아티스트 공식 음원 목록에서 같은 곡 찾기 (뮤비 → 음원 바꾸기용)
    func cachedOfficial(for t: Track) -> Track? {
        let artist = t.artist.isEmpty ? (t.channel ?? "") : t.artist
        let cores = YTDLP.songCores(t.title, artist: artist)
        guard !cores.isEmpty else { return nil }
        let akey = flatText(artist)
        for (k, list) in official {
            let kf = flatText(k)
            guard !akey.isEmpty, kf.contains(akey) || akey.contains(kf) || flatText(t.title).contains(kf) else { continue }
            if let hit = list.first(where: { $0.mine && $0.track.isArtTrack && $0.track.id != t.id && !YTDLP.songCores($0.track.title).isDisjoint(with: cores) }) { return hit.track }
        }
        return nil
    }

    func officialSongs(_ a: ArtistInfo) async -> [OfficialSong] {
        let k = normalizeForMatch(a.name)
        if let s = official[k] { return s }
        let c = await YTDLP.officialCatalog(a)
        if !c.songs.isEmpty { official[k] = c.songs }
        if !c.releases.isEmpty { releases[k] = c.releases; c.releases.forEach { ArtworkLoader.shared.register($0) } }
        return c.songs
    }

    /// 아티스트 발매 목록 (officialSongs 를 부른 뒤에 채워진다)
    var releases: [String: [Album]] = [:]
    func releases(_ a: ArtistInfo) -> [Album] { releases[normalizeForMatch(a.name)] ?? [] }

    func songs(_ a: ArtistInfo) async -> [Track] {
        let k = normalizeForMatch(a.name)
        if let s = songs[k] { return s }
        // 공식 음원이 충분하면 공식 음원만, 아니면(Topic 채널 없는 가수) 예전 방식
        let off = await officialSongs(a)
        let s = off.count >= 5 ? off.filter(\.mine).map(\.track) + off.filter { !$0.mine }.map(\.track)
                               : await YTDLP.artistSongs(a)
        if !s.isEmpty { songs[k] = s }
        return s
    }

    // MARK: 추천 (스포티파이 데일리 믹스 / 새로운 발견 비슷하게)

    private var mixCache: [Mix: [Track]] = [:]
    private var featureCache: [String: [Track]] = [:]

    func features(_ name: String) async -> [Track] {
        let k = flatText(name)
        if let f = featureCache[k] { return f }
        let f = await YTDLP.features(name)
        if !f.isEmpty { featureCache[k] = f }
        return f
    }

    /// 곡의 아티스트 키 (비교용)
    static func artistKey(_ t: Track) -> String {
        let a = primaryArtist(t.artist)
        if !a.isEmpty { return flatText(a) }
        let ch = (t.channel ?? "").replacingOccurrences(of: " - Topic", with: "")
        return ch == "Release" ? "" : flatText(ch)
    }

    /// "KC"와 "KC 케이씨"처럼 한쪽이 다른 쪽으로 시작하면 같은 아티스트로 본다
    static func isKnown(_ k: String, in known: Set<String>) -> Bool {
        known.contains(k) || known.contains { $0.count >= 2 && k.count >= 2 && ($0.hasPrefix(k) || k.hasPrefix($0)) }
    }

    static func songKey(_ t: Track) -> String {
        normalizeForMatch(Lyrics.cleanTitle(t.title)) + "|" + artistKey(t)
    }

    /// 씨앗 곡마다 유튜브 라디오를 받아, 여러 라디오에 자주·앞쪽에 나온 곡일수록 점수를 높인다.
    private func scoredPool(_ seeds: [Track]) async -> [(track: Track, score: Double)] {
        let lists = await withTaskGroup(of: [Track].self) { g in
            for s in seeds { g.addTask { await self.radio(s) } }
            var all: [[Track]] = []
            for await r in g { all.append(r) }
            return all
        }
        var score: [String: Double] = [:], byKey: [String: Track] = [:]
        for list in lists {
            var seenInList = Set<String>()
            for (i, t) in list.enumerated() {
                let k = Self.songKey(t)
                guard seenInList.insert(k).inserted else { continue }
                score[k, default: 0] += 1.0 / (1.0 + Double(i) * 0.08)
                if byKey[k] == nil || (byKey[k]!.artist.isEmpty && !t.artist.isEmpty) { byKey[k] = t }
            }
        }
        return byKey.map { ($0.value, score[$0.key] ?? 0) }.sorted { $0.score > $1.score }
    }

    func mixTracks(_ mix: Mix, library: Library) async -> [Track] {
        if let c = mixCache[mix] { return c }
        var out: [Track] = []
        switch mix.kind {
        case .artist(let name):
            // 라디오(비슷한 곡) + 그 아티스트가 발매한 곡 + 피처링한 곡을 동시에 가져온다
            async let poolTask = scoredPool(Array(mix.seeds.prefix(4)))
            async let featTask = features(name)
            let info = await artist(name) ?? ArtistInfo(name: name)
            async let discTask = songs(info)
            let pool = await poolTask
            let disc = await discTask, feats = await featTask

            // 그 아티스트 쪽 곡: 내가 들은 곡 → 발매곡·피처링곡을 번갈아 → 라디오에 나온 그 아티스트 곡
            //   ↔ 비슷한 아티스트 곡과 1:1로 섞는다
            let key = flatText(name)
            var familiar: [Track] = mix.seeds
            var di = 0, fe = 0
            while di < disc.count || fe < feats.count {
                if di < disc.count { familiar.append(disc[di]); di += 1 }
                if di < disc.count { familiar.append(disc[di]); di += 1 }
                if fe < feats.count { familiar.append(feats[fe]); fe += 1 }
            }
            familiar += pool.map(\.track).filter { Self.artistKey($0) == key }
            var others = pool.map(\.track).filter { Self.artistKey($0) != key }
            var perArtist: [String: Int] = [:]
            others = others.filter { t in
                let k = Self.artistKey(t)
                perArtist[k, default: 0] += 1
                return perArtist[k]! <= 3
            }
            var seen = Set<String>()
            familiar = familiar.filter { seen.insert(Self.songKey($0)).inserted }
            others = others.filter { seen.insert(Self.songKey($0)).inserted }
            var fi = 0, oi = 0, step = 0
            while out.count < 50 && (fi < familiar.count || oi < others.count) {
                let wantFamiliar = step % 2 == 0
                if wantFamiliar, fi < familiar.count { out.append(familiar[fi]); fi += 1 }
                else if oi < others.count { out.append(others[oi]); oi += 1 }
                else if fi < familiar.count { out.append(familiar[fi]); fi += 1 }
                step += 1
            }
        case .discover:
            let pool = await scoredPool(Array(mix.seeds.prefix(5)))
            // 아직 안 들어 본 아티스트의 곡만, 아티스트당 2곡까지
            let known = library.knownArtistKeys
            let heard = Set((library.recent + library.favorites).map(\.id))
            var perArtist: [String: Int] = [:]
            for (t, _) in pool {
                let k = Self.artistKey(t)
                guard !heard.contains(t.id), !k.isEmpty, !Self.isKnown(k, in: known) else { continue }
                perArtist[k, default: 0] += 1
                if perArtist[k]! <= 2 { out.append(t) }
                if out.count >= 30 { break }
            }
        }
        if !out.isEmpty { mixCache[mix] = out }
        return out
    }

    /// 많이 듣는 곡들의 라디오에 자주 나오지만 아직 안 들어 본 아티스트
    func similarArtists(library: Library) async -> [SimilarArtist] {
        let seeds = library.artistTastes.prefix(5).compactMap(\.tracks.first)
        guard !seeds.isEmpty else { return [] }
        let pool = await scoredPool(seeds)
        let known = library.knownArtistKeys
        var agg: [String: SimilarArtist] = [:]
        for (t, sc) in pool {
            // 업로드 채널 이름이 아니라 진짜 아티스트 이름일 때만 (자동 생성 Topic 채널이거나 아티스트 정보가 있는 곡)
            let ch = t.channel ?? ""
            let name = primaryArtist(t.artist)
            guard !name.isEmpty, ch.hasSuffix(" - Topic") || flatText(name) != flatText(primaryArtist(ch)) else { continue }
            let k = flatText(name)
            guard !k.isEmpty, !Self.isKnown(k, in: known) else { continue }
            if var a = agg[k] { a.count += Int((sc * 10).rounded()); agg[k] = a }
            else { agg[k] = SimilarArtist(name: name, sample: t, count: Int((sc * 10).rounded())) }
        }
        return agg.values.sorted { $0.count > $1.count }.prefix(12).map { $0 }
    }

    func updateArtists(_ map: [String: String]) {
        for (k, list) in songs { songs[k] = list.map { t in var t = t; if let a = map[t.id] { t.artist = a }; return t } }
        for (k, list) in radios { radios[k] = list.map { t in var t = t; if let a = map[t.id] { t.artist = a }; return t } }
    }
}


/// 히라가나·가타카나가 들어 있는지 (일본어 버전 음원 걸러내기)
func hasKana(_ s: String) -> Bool {
    s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
}


/// 노래방·커버 음원 ("TAXI (By Jo Yuri)", "(Melody Karaoke Version)", "(Originally Performed By …)", "(Male Key)")
func isKaraokeTitle(_ s: String) -> Bool {
    s.range(of: #"(?i)\(by |\(originally|karaoke|originally perf|made famous|in the style of|tribute to|instrumental|\binst\.?(?:\)|\]|$|\s)|\(inst|\[inst|\bmr\b|melody ver|반주|무반주|노래방|male key|female key|music box|오르골|lullaby|\bcover\b|커버|off vocal|カラオケ|オフボーカル|backing track|piano ver|nightcore|8d audio|연주곡"#,
            options: .regularExpression) != nil
}
