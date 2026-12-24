import Foundation

/// 가수의 전체 앨범·싱글 목록 (유튜브 공식 채널의 재생목록·발매 탭에서)
struct DiscAlbum: Identifiable, Hashable {
    let id: String        // 재생목록 id
    let title: String
    let thumb: URL?
}

enum Discography {
    private static let isAlbum = try! NSRegularExpression(pattern: #"(mini album|full album|studio album|single album|repackage|\b\d+(st|nd|rd|th)\s+(mini\s+|full\s+|studio\s+)?album|\balbum\b|\bep\b|미니\s*앨범|정규|싱글\s*앨범|앨범)"#, options: .caseInsensitive)
    private static let notAlbum = try! NSRegularExpression(pattern: #"(tour|concert|reaction|survival|vlog|episode|teaser|behind|sitcom|showcase|special video|fan ?meeting|콘서트|투어|리액션|예능|브이로그)"#, options: .caseInsensitive)

    private static func has(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// 가수 이름으로 공식 채널을 찾아 앨범 재생목록들을 모은다
    static func albums(for name: String) async -> [DiscAlbum] {
        let key = flatText(name)
        guard !key.isEmpty else { return [] }
        let hits = await YTAPI.searchAll(name).channels
        // 이름이 같은 채널(공식 아티스트 채널 · Topic)을 모두 본다
        let chans = hits.filter { flatText($0.name) == key || flatText($0.name) == key + "topic" }.prefix(3)
        var out: [DiscAlbum] = []
        var byKey: [String: (album: DiscAlbum, audio: Bool)] = [:]
        var order: [String] = []
        func add(_ l: ChList) {
            let isOLAK = l.id.hasPrefix("OLAK5uy_")
            guard isOLAK || (has(isAlbum, l.title) && !has(notAlbum, l.title)) else { return }
            let audio = l.title.lowercased().contains("official audio") || isOLAK
            let clean = l.title.replacingOccurrences(of: #"(?i)\s*\|?\s*official audio"#, with: "", options: .regularExpression)
            let k = flatText(clean)
            if let old = byKey[k] {
                if audio && !old.audio { byKey[k] = (DiscAlbum(id: l.id, title: clean, thumb: l.thumb), true) }
            } else {
                byKey[k] = (DiscAlbum(id: l.id, title: clean, thumb: l.thumb), audio); order.append(k)
            }
        }
        for c in chans {
            let tabs = await ChannelAPI.tabs(c.id)
            for tab in tabs where ["재생목록", "playlists", "발매", "releases", "앨범", "albums"].contains(where: tab.title.lowercased().contains) {
                var page = await ChannelAPI.page(c.id, tab, channel: c.name)
                var all = page.lists
                var rounds = 0
                while let n = page.next, rounds < 5 {
                    rounds += 1
                    let p = await ChannelAPI.more(n, channel: c.name)
                    if p.isEmpty { break }
                    page = p
                    all += p.lists
                }
                all.forEach(add)
            }
        }
        out = order.compactMap { byKey[$0]?.album }
        return out
    }
}
