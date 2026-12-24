import SwiftUI

struct SearchView: View {
    @Environment(Player.self) private var player
    @Environment(Store.self) private var store
    @State private var query = ""
    @State private var results: [Track] = []
    @State private var loading = false
    @State private var task: Task<Void, Never>?
    @State private var searched = ""
    @State private var recent: [String] = Store.shared.recentSearches
    @State private var suggestions: [String] = []

    static let genres: [(String, String, Color)] = [
        (L("K-힙합", "K-Hip-Hop"), "한국 힙합", Color(red: 0.73, green: 0.36, blue: 0.13)),
        ("K-POP", "kpop", Color(red: 0.86, green: 0.15, blue: 0.47)),
        ("R&B", "korean r&b", Color(red: 0.47, green: 0.33, blue: 0.67)),
        (L("발라드", "Ballads"), "발라드", Color(red: 0.12, green: 0.4, blue: 0.67)),
        (L("인디", "K-Indie"), "한국 인디", Color(red: 0.2, green: 0.55, blue: 0.35)),
        (L("팝", "Pop"), "pop hits", Color(red: 0.55, green: 0.53, blue: 0.2)),
        ("EDM", "edm", Color(red: 0.05, green: 0.45, blue: 0.93)),
        (L("힙합", "Hip-Hop"), "hip hop", Color(red: 0.73, green: 0.2, blue: 0.2)),
        ("J-POP", "jpop", Color(red: 0.9, green: 0.35, blue: 0.5)),
        (L("재즈", "Jazz"), "jazz", Color(red: 0.55, green: 0.4, blue: 0.3)),
        (L("록", "Rock"), "rock", Color(red: 0.6, green: 0.1, blue: 0.1)),
        (L("운동", "Workout"), "workout music", Color(red: 0.47, green: 0.6, blue: 0.1)),
        (L("로파이", "Lo-fi"), "lofi", Color(red: 0.3, green: 0.3, blue: 0.55)),
        (L("인도 음악", "Indian Music"), "hindi songs", Color(red: 0.85, green: 0.45, blue: 0.1)),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !query.isEmpty && query != searched {
                    // 입력 중: 검색어 자동완성
                    ForEach(suggestions.isEmpty ? [query] : suggestions, id: \.self) { q in
                        HStack(spacing: 12) {
                            Image(systemName: "magnifyingglass").foregroundStyle(Color.spGray)
                            Text(q).lineLimit(1)
                            Spacer()
                            // 검색하지 않고 입력창에만 채워서 이어서 쓰기
                            Button { query = q + " " } label: { Image(systemName: "arrow.up.left").foregroundStyle(Color.spGray).frame(width: 44, height: 32) }
                                .buttonStyle(.plain)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            query = q; run()
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        }
                    }
                } else if query.isEmpty || searched.isEmpty {
                    if !recent.isEmpty && query.isEmpty {
                        Text(L("최근 검색", "Recent Searches")).font(.system(size: 18, weight: .bold))
                        ForEach(recent, id: \.self) { q in
                            HStack {
                                Image(systemName: "clock").foregroundStyle(Color.spGray)
                                Text(q)
                                Spacer()
                                Button { recent.removeAll { $0 == q }; store.recentSearches = recent } label: { Image(systemName: "xmark").foregroundStyle(Color.spGray) }.buttonStyle(.plain)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { query = q; run() }
                        }
                    }
                    Text(L("카테고리 둘러보기", "Browse Categories")).font(.system(size: 18, weight: .bold)).padding(.top, 6)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                        ForEach(Self.genres, id: \.0) { g in
                            Button { query = g.0; run(g.1) } label: {
                                ZStack(alignment: .bottomLeading) {
                                    LinearGradient(colors: [g.2, g.2.mix(with: .black, by: 0.35)], startPoint: .topLeading, endPoint: .bottomTrailing)
                                    Image(systemName: "music.note").font(.system(size: 54, weight: .bold)).foregroundStyle(.white.opacity(0.15))
                                        .rotationEffect(.degrees(-12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).offset(x: -10, y: 8)
                                    Text(g.0).font(.system(size: 17, weight: .bold)).padding(12)
                                }
                                .frame(height: 110)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }.buttonStyle(.plain)
                        }
                    }
                } else {
                    if let top = results.first {
                        Text(L("상위 결과", "Top Result")).font(.system(size: 18, weight: .bold))
                        Button { player.play(results, at: 0, context: L("검색: \(searched)", "Search: \(searched)")) } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                Artwork(url: store.artURL(top, large: true)).frame(width: 92, height: 92)
                                Text(top.title).font(.system(size: 24, weight: .bold)).lineLimit(2)
                                HStack {
                                    Text(L("곡 · \(top.artist)", "Song · \(top.artist)")).font(.system(size: 13)).foregroundStyle(Color.spGray).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "play.fill").foregroundStyle(.white).frame(width: 44, height: 44)
                                        .glassEffect(.regular.tint(.am), in: Circle())
                                }
                            }
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }.buttonStyle(.plain)
                        Text(L("곡", "Songs")).font(.system(size: 18, weight: .bold)).padding(.top, 4)
                        LazyVStack(spacing: 12) {
                            ForEach(Array(results.enumerated()), id: \.offset) { i, t in
                                TrackRow(track: t).onTapGesture { player.play(results, at: i, context: L("검색: \(searched)", "Search: \(searched)")) }
                            }
                        }
                    } else if !loading {
                        VStack(spacing: 8) {
                            Text(L("'\(searched)'에 대한 결과가 없어요", "No results for '\(searched)'")).foregroundStyle(Color.spGray)
                            if let e = YouTubeSearch.lastError {
                                Text(e).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                                Button(L("다시 검색", "Retry")) { run() }.buttonStyle(.bordered)
                            }
                        }
                        .frame(maxWidth: .infinity).padding(.top, 60)
                    }
                }
                Color.clear.frame(height: 80)
            }
            .padding(.horizontal, 16)
        }
        .overlay { if loading { ProgressView().controlSize(.large) } }
        .background(Color.black)
        .navigationTitle(L("검색", "Search"))
        .toolbarTitleDisplayMode(.inlineLarge)
        .searchable(text: $query, prompt: Text(L("아티스트, 노래, 가사 등", "Artists, songs, lyrics and more")))
        .onSubmit(of: .search) { run() }
        .onChange(of: query) { _, q in if q.isEmpty { searched = ""; results = [] } }
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty, query != searched else { suggestions = []; return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let found = await Self.suggest(q)
            if !Task.isCancelled { suggestions = found }
        }
    }

    /// 유튜브 검색창의 자동완성 목록 (로그인 정보 없이)
    private static func suggest(_ q: String) async -> [String] {
        var c = URLComponents(string: "https://suggestqueries.google.com/complete/search")!
        c.queryItems = [.init(name: "client", value: "firefox"), .init(name: "ds", value: "yt"), .init(name: "hl", value: ytHL),
                        .init(name: "ie", value: "utf-8"), .init(name: "oe", value: "utf-8"), .init(name: "q", value: q)]
        var req = URLRequest(url: c.url!, timeoutInterval: 5)
        req.httpShouldHandleCookies = false
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: d) as? [Any], root.count > 1,
              let list = root[1] as? [String] else { return [] }
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    private func run(_ override: String? = nil) {
        let q = (override ?? query).trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        if override == nil {
            recent.removeAll { $0 == q }; recent.insert(q, at: 0); store.recentSearches = recent
        }
        if searched != query { results = [] }   // 이전 검색 결과가 남아 보이지 않게
        task?.cancel(); loading = true; searched = query
        task = Task {
            if override != nil {
                let list = await YTAPI.playlistSongs(q)
                guard !Task.isCancelled else { return }
                if !list.isEmpty { results = list; loading = false; return }
            }
            async let a = YouTubeSearch.search(q)
            async let b = YouTubeSearch.search(q + " topic")
            let (r1, r2) = await (a, b)
            guard !Task.isCancelled else { return }
            var seen = Set<String>()
            let merged = (r2.filter(\.isArtTrack) + r1 + r2).filter { seen.insert($0.id).inserted }
            // 공식 음원을 위로, 노래가 아닌 영상(긴 영상 등)은 아래로
            results = merged.enumerated().sorted { x, y in
                func rank(_ t: Track) -> Int { t.isArtTrack ? 0 : ((t.duration ?? 0) > 600 || looksNonMusic(t.title)) ? 2 : 1 }
                return (rank(x.element), x.offset) < (rank(y.element), y.offset)
            }.map(\.element)
            loading = false
        }
    }
}
