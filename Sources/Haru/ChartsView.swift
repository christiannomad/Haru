import SwiftUI

// MARK: 차트 · 신곡 (유튜브 뮤직 공식 차트 재생목록 + 내가 듣는 아티스트 신곡)

enum Chart: String, CaseIterable, Identifiable {
    case krSongs = "한국 인기곡"
    case krTrending = "한국 급상승"
    case krVideos = "한국 인기 뮤비"
    case global = "글로벌 인기곡"
    var id: String { rawValue }
    /// YouTube Music Global Charts / YouTube "Music" 채널의 공식 재생목록
    var playlistID: String {
        switch self {
        case .krSongs: return "PL4fGSI1pDJn6jXS_Tv_N9B8Z0HTRVJE0m"
        case .krTrending: return "PLFgquLnL59am99wt5l_oKNAAz6u73IpPd"
        case .krVideos: return "PL4fGSI1pDJn5S09aId3dUGp40ygUqmPGc"
        case .global: return "PL4fGSI1pDJn6puJdseH2Rt9sMvt9E2M4i"
        }
    }
    var subtitle: String {
        switch self {
        case .krSongs: return "YouTube Music 주간 차트 Top 100"
        case .krTrending: return "지금 뜨는 곡 20"
        case .krVideos: return "YouTube Music 주간 뮤직비디오 Top 100"
        case .global: return "YouTube Music 글로벌 주간 Top 100"
        }
    }
}

extension YTDLP {
    /// 차트 재생목록. 뮤비 제목("ILLIT (아일릿) '체포하겠어' Official MV")에서 가수와 곡 이름을 뽑아 정리한다.
    static func chart(_ c: Chart) async -> [Track] {
        guard let out = await runRetrying(["--flat-playlist", "-J", "--no-warnings", "https://www.youtube.com/playlist?list=\(c.playlistID)"]) else { return [] }
        return parseEntries(out).map(tidyChartTrack)
    }

    static func tidyChartTrack(_ t: Track) -> Track {
        guard !t.isArtTrack else { return t }
        var title = t.title.replacingOccurrences(of: #"^\s*\[[^\]]*\]\s*"#, with: "", options: .regularExpression)   // [MV]
        var artist: String?
        if let m = title.range(of: #"^(.+?)\s*[‘'"“](.+)[’'"”]"#, options: .regularExpression) {
            let s = String(title[m])
            if let q = s.firstIndex(where: { "‘'\"“".contains($0) }) {
                artist = String(s[..<q]).trimmingCharacters(in: CharacterSet(charactersIn: " -–_"))
                title = String(s[s.index(after: q)...]).trimmingCharacters(in: CharacterSet(charactersIn: "’'\"” "))
            }
        } else {
            for sep in [" - ", " _ ", " – "] {
                let parts = title.components(separatedBy: sep)
                if parts.count >= 2 {
                    artist = parts[0].trimmingCharacters(in: .whitespaces)
                    title = parts[1...].joined(separator: sep)
                    break
                }
            }
        }
        title = Lyrics.cleanTitle(title)
            .replacingOccurrences(of: #"(?i)\s*\b(official\s*(mv|m/v|music video|video|audio)|m/?v|film|performance video|lyric video)\b.*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: " _ ", with: " ")
            .trimmingCharacters(in: .whitespaces)
        var u = t
        if !title.isEmpty { u.title = title }
        if let a = artist, !a.isEmpty {
            // "ILLIT (아일릿)" → "ILLIT"
            let short = a.replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
            u.artist = short.isEmpty ? a : short
        }
        return u
    }
}

@MainActor
final class ChartCache {
    static let shared = ChartCache()
    private var charts: [Chart: (Date, [Track])] = [:]
    func tracks(_ c: Chart) async -> [Track] {
        if let (d, t) = charts[c], Date().timeIntervalSince(d) < 3 * 3600, !t.isEmpty { return t }
        let t = await YTDLP.chart(c)
        if !t.isEmpty { charts[c] = (Date(), t) }
        return t
    }
}

struct ChartsView: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @State private var chart: Chart = .krSongs
    @State private var tracks: [Track] = []
    @State private var loading = true
    @State private var newAlbums: [Album] = []
    @State private var newLoading = false

    var body: some View {
        TrackListView(title: chart.rawValue, symbol: "chart.bar.fill", subtitle: chart.subtitle, tracks: tracks,
                      empty: loading ? "차트 불러오는 중…" : "차트를 불러오지 못했어요.", loading: loading,
                      top: AnyView(top))
            .task(id: chart) {
                loading = true
                tracks = await ChartCache.shared.tracks(chart)
                loading = false
            }
            .task(id: library.artistTastes.prefix(8).map(\.name).joined(separator: "|")) { await loadNew() }
    }

    private var top: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("차트 · 신곡").font(.system(size: 34, weight: .heavy)).padding(.top, 8)
            Shelf(title: "내 아티스트 신곡", subtitle: newLoading ? "자주 듣는 아티스트의 최근 발매를 찾는 중…" : "자주 듣는 아티스트가 최근 4개월 안에 낸 곡") {
                if newAlbums.isEmpty {
                    Text(newLoading ? "찾는 중…" : "최근 발매가 없어요. 노래를 더 들으면 여기에 떠요.")
                        .font(.callout).foregroundStyle(.secondary).frame(height: 60)
                } else {
                    ForEach(newAlbums, id: \.id) { AlbumCard(album: $0) }
                }
            }
            Picker("차트", selection: $chart) {
                ForEach(Chart.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
        }
    }

    /// 자주 듣는 아티스트 8명의 공식 음원 중 최근 120일 안에 나온 것 (앨범 단위)
    private func loadNew() async {
        let names = library.artistTastes.prefix(8).map(\.name)
        guard !names.isEmpty else { return }
        newLoading = true
        defer { newLoading = false }
        let cutoff: String = {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            return f.string(from: Date().addingTimeInterval(-120 * 86400))
        }()
        var found: [String: Album] = [:]
        // 두 명씩 (yt-dlp 프로세스가 너무 많아지지 않게)
        for pair in stride(from: 0, to: names.count, by: 2).map({ Array(names[$0..<min($0 + 2, names.count)]) }) {
            await withTaskGroup(of: [OfficialSong].self) { g in
                for n in pair {
                    g.addTask { @MainActor in
                        guard let a = await DiscoverCache.shared.artist(n) else { return [] }
                        return await DiscoverCache.shared.officialSongs(a).filter { $0.mine && ($0.released ?? "") >= cutoff && ($0.released ?? "").count == 10 }
                    }
                }
                for await list in g {
                    for s in list {
                        let k = s.albumID ?? "single-" + s.track.id
                        var al = found[k] ?? Album(id: k, title: s.album ?? s.track.title, artist: s.track.artist, released: s.released, tracks: [])
                        if !al.tracks.contains(where: { $0.id == s.track.id }) { al.tracks.append(s.track) }
                        found[k] = al
                    }
                }
            }
            if Task.isCancelled { return }
            newAlbums = found.values.sorted { ($0.released ?? "") > ($1.released ?? "") }
        }
    }
}
