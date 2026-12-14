import SwiftUI
import AppKit

/// 사이드바 "Spotify": 내 스포티파이 재생목록·좋아요 표시한 곡을 유튜브 음원으로 튼다.
struct SpotifyView: View {
    @Environment(\.navigate) private var navigate
    @Environment(Player.self) private var player
    @State private var open: SPPlaylist?
    @State private var items: [SPTrack] = []
    @State private var itemsLoading = false
    @State private var itemsError: String?
    /// 재생목록 안에서 찾기
    @State private var filter = ""
    @State private var idDraft = ""
    @State private var playTask: Task<Void, Never>?
    /// 고른 곡을 유튜브에서 못 찾았을 때 안내
    @State private var playNote: String?
    @State private var prefetchTask: Task<Void, Never>?
    private var account: SpotifyAccount { SpotifyAccount.shared }
    private let green = Color(red: 0.11, green: 0.73, blue: 0.33)
    private let columns = [GridItem(.adaptive(minimum: 160, maximum: 200), spacing: 18, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    if open != nil {
                        Button { closePlaylist() } label: { Image(systemName: "chevron.left").font(.title2.weight(.semibold)) }
                            .buttonStyle(.plain).padding(.trailing, 4)
                    }
                    Image(systemName: "music.note.list").font(.title).foregroundStyle(green)
                    Text("Spotify").font(.largeTitle.weight(.bold))
                    if account.loading { ProgressView().controlSize(.small).padding(.leading, 6) }
                    Spacer()
                    if account.connected {
                        Button { Task { await account.refresh(force: true) } } label: { Image(systemName: "arrow.clockwise").font(.title3.weight(.semibold)) }
                            .buttonStyle(.plain).disabled(account.loading).help("스포티파이 좋아요·재생목록 새로고침")
                    }
                }
                .padding(.top, 8)

                if open == nil { spicyCard }
                if !account.connected {
                    setupCard
                } else if let p = open {
                    playlistDetail(p)
                } else {
                    accountBar
                    likeSyncBar
                    if let e = account.error {
                        Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
                    }
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                        likedCard
                        ForEach(account.playlists) { p in playlistCard(p) }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .scrollContentBackground(.hidden)
        .task { await account.refresh(force: true) }
        .onAppear { idDraft = account.clientID }
    }

    // MARK: Spicy Lyrics 키

    @State private var spicyDraft = SpicyLyrics.key
    @State private var spicySaved = !SpicyLyrics.key.isEmpty

    private var spicyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "quote.bubble.fill").foregroundStyle(.pink)
                Text("Spicy Lyrics 가사").font(.headline)
                if spicySaved { Label("사용 중", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green) }
            }
            Text("단어 단위로 빛나는 가사, 피처링 파트 위치, 코러스(Apple Music 가사 포함)를 받아 와요. developers.spicylyrics.org 에서 받은 개인 키를 넣어 주세요. 스포티파이를 연결해 두면 곡을 더 정확히 찾아요.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { NSWorkspace.shared.open(URL(string: "https://developers.spicylyrics.org/dashboard")!) } label: {
                    Label("키 받으러 가기", systemImage: "safari")
                }
                .buttonStyle(.glass).controlSize(.small)
                SecureField("sl_… 키", text: $spicyDraft)
                    .textFieldStyle(.roundedBorder).font(.callout.monospaced()).frame(maxWidth: 320)
                    .onSubmit { saveSpicy() }
                Button("저장") { saveSpicy() }.buttonStyle(.glassProminent).controlSize(.small)
                    .disabled(spicyDraft.trimmingCharacters(in: .whitespaces) == SpicyLyrics.key)
                if spicySaved {
                    Button("지우기", role: .destructive) { spicyDraft = ""; saveSpicy() }.buttonStyle(.glass).controlSize(.small)
                }
            }
            if let e = SpicyLyrics.lastError { Text(e).font(.caption).foregroundStyle(.orange) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    private func saveSpicy() {
        SpicyLyrics.key = spicyDraft
        spicySaved = !SpicyLyrics.key.isEmpty
        NSApp.keyWindow?.makeFirstResponder(nil)
        if let t = player.current { player.reloadLyrics(for: t) }
    }

    // MARK: 연결

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("스포티파이 계정 연결", systemImage: "person.crop.circle.badge.plus").font(.title3.weight(.bold))
            Text("내 재생목록과 좋아요 표시한 곡을 불러와서, 같은 곡을 유튜브 공식 음원으로 찾아 틀어요. 스포티파이 쪽은 읽기만 해요.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                Text("1. 아래 버튼으로 스포티파이 개발자 대시보드를 열고 로그인 → **Create app** (스포티파이 정책상 Premium 계정이어야 해요)")
                Text("2. 이름·설명은 아무거나, **Redirect URI**에 아래 주소를 넣고 Add, **Web API** 체크 후 Save")
                HStack(spacing: 8) {
                    Text(SpotifyAccount.redirectURI).font(.callout.monospaced()).textSelection(.enabled)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    Button("복사") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(SpotifyAccount.redirectURI, forType: .string)
                    }
                    .controlSize(.small)
                }
                .padding(.leading, 16)
                Text("3. 만든 앱의 **Client ID**를 복사해서 아래에 붙여넣고 로그인")
            }
            .font(.callout)
            HStack(spacing: 10) {
                Button { NSWorkspace.shared.open(URL(string: "https://developer.spotify.com/dashboard")!) } label: {
                    Label("대시보드 열기", systemImage: "safari")
                }
                .buttonStyle(.glass)
                TextField("Client ID", text: $idDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .frame(maxWidth: 340)
                    .onSubmit { login() }
                Button { login() } label: {
                    if account.loggingIn { ProgressView().controlSize(.small) } else { Label("Spotify로 로그인", systemImage: "arrow.right.circle.fill") }
                }
                .buttonStyle(.glassProminent)
                .tint(green)
                .disabled(idDraft.trimmingCharacters(in: .whitespaces).isEmpty || account.loggingIn)
            }
            if account.loggingIn {
                Text("브라우저에서 스포티파이 로그인 후 ‘동의’를 누르면 자동으로 연결돼요.").font(.caption).foregroundStyle(.secondary)
            }
            if let e = account.error {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func login() {
        account.clientID = idDraft
        NSApp.keyWindow?.makeFirstResponder(nil)
        Task { await account.login() }
    }

    private var accountBar: some View {
        HStack(spacing: 10) {
            Label("\(account.userName ?? "내 계정") 연결됨", systemImage: "person.crop.circle.badge.checkmark")
                .font(.callout.weight(.semibold))
            if let l = account.lastFetch {
                Text(l, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { Task { await account.refresh(force: true) } } label: { Label("새로고침", systemImage: "arrow.clockwise") }
                .disabled(account.loading)
            Button("연결 해제", role: .destructive) { account.disconnect() }
        }
        .buttonStyle(.glass)
    }

    @ViewBuilder private var likeSyncBar: some View {
        let _ = account.likeSyncTick
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { account.likeSync }, set: { account.likeSync = $0 })) {
                Text("Haru에서 누른 하트를 스포티파이 좋아요에도 반영")
            }
            .toggleStyle(.switch).controlSize(.small)
            if account.likeSync && !account.canWriteLibrary {
                Text("쓰기 권한이 없어 다시 로그인이 필요해요").font(.caption).foregroundStyle(.orange)
                Button("다시 로그인") { Task { await account.login() } }.buttonStyle(.glass).controlSize(.small)
            }
            Spacer()
        }
        if let n = account.syncNote {
            Label(n, systemImage: "heart.slash").font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: 목록

    private var likedPlaylist: SPPlaylist {
        SPPlaylist(id: SpotifyAccount.likedID, name: "좋아요 표시한 곡", image: nil, count: account.liked.count, owner: nil, readable: true)
    }

    private var likedCard: some View {
        Button { openPlaylist(likedPlaylist) } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    LinearGradient(colors: [Color(red: 0.27, green: 0.18, blue: 0.85), Color(red: 0.55, green: 0.75, blue: 0.95)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "heart.fill").font(.system(size: 44)).foregroundStyle(.white)
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text("좋아요 표시한 곡").font(.callout.weight(.semibold)).lineLimit(1)
                Text("\(account.liked.count)곡").font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func playlistCard(_ p: SPPlaylist) -> some View {
        Button { openPlaylist(p) } label: {
            VStack(alignment: .leading, spacing: 6) {
                cover(p.image)
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .opacity(p.readable ? 1 : 0.55)
                Text(p.name).font(.callout.weight(.semibold)).lineLimit(1)
                Text([p.count.map { "\($0)곡" }, p.readable ? nil : (p.owner ?? "다른 사람")].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }

    // 사진은 overlay 로 얹어야 가로로 긴 커버가 칸 크기를 늘리지 않는다 (옆 카드와 겹침 방지)
    private func cover(_ url: String?) -> some View {
        Rectangle().fill(.quaternary)
            .overlay {
                if let s = url, let u = URL(string: s) {
                    AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Color.clear }
                        .allowsHitTesting(false)
                } else {
                    Image(systemName: "music.note").font(.title).foregroundStyle(.secondary)
                }
            }
            .clipped()
    }

    // MARK: 재생목록 화면

    private func openPlaylist(_ p: SPPlaylist) {
        open = p
        items = []
        filter = ""
        itemsError = nil
        itemsLoading = true
        Task {
            do {
                let ts = try await account.tracks(of: p)
                guard open == p else { return }
                items = ts
                for t in ts { if let i = t.image { account.spImages[t.id] = i } }
                itemsLoading = false
                // 앞쪽 곡들은 미리 유튜브 음원을 찾아 둔다
                prefetchTask?.cancel()
                prefetchTask = Task {
                    for t in ts.prefix(40) {
                        if Task.isCancelled { break }
                        _ = await account.youtubeTrack(for: t)
                    }
                }
            } catch {
                guard open == p else { return }
                itemsError = error.localizedDescription
                itemsLoading = false
            }
        }
    }

    private func closePlaylist() {
        prefetchTask?.cancel()
        open = nil
        items = []
        filter = ""
    }

    @ViewBuilder private func playlistDetail(_ p: SPPlaylist) -> some View {
        HStack(alignment: .bottom, spacing: 18) {
            Group {
                if p.id == SpotifyAccount.likedID {
                    ZStack {
                        LinearGradient(colors: [Color(red: 0.27, green: 0.18, blue: 0.85), Color(red: 0.55, green: 0.75, blue: 0.95)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        Image(systemName: "heart.fill").font(.system(size: 50)).foregroundStyle(.white)
                    }
                } else { cover(p.image) }
            }
            .frame(width: 150, height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
            VStack(alignment: .leading, spacing: 8) {
                Text(p.name).font(.title.weight(.bold)).lineLimit(2)
                let found = items.filter { account.matches[$0.id] != nil }.count
                Text(items.isEmpty ? "" : "\(items.count)곡 · 유튜브 음원 \(found)곡 찾음")
                    .font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button { play(items, from: 0, shuffle: false) } label: { Label("재생", systemImage: "play.fill") }
                        .buttonStyle(.glassProminent).tint(green)
                    Button { play(items, from: 0, shuffle: true) } label: { Label("셔플", systemImage: "shuffle") }
                        .buttonStyle(.glass)
                }
                .disabled(items.isEmpty)
            }
            Spacer(minLength: 20)
            if !items.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("재생목록에서 찾기", text: $filter).textFieldStyle(.plain).frame(width: 200)
                    if !filter.isEmpty {
                        Button { filter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .glassEffect(.regular, in: Capsule())
            }
        }
        .padding(.bottom, 6)

        if let n = playNote {
            Label(n, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
        }

        if itemsLoading {
            HStack { ProgressView().controlSize(.small); Text("곡 목록 불러오는 중…").foregroundStyle(.secondary) }
        } else if let e = itemsError {
            Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else if items.isEmpty {
            Text("곡이 없어요.").foregroundStyle(.secondary)
        } else {
            let shown = shownItems
            if shown.isEmpty {
                Text("'\(filter)'와 맞는 곡이 없어요.").foregroundStyle(.secondary).padding(.top, 20)
            }
            LazyVStack(spacing: 2) {
                ForEach(shown, id: \.offset) { i, t in
                    row(t, index: i)
                }
            }
        }
    }

    /// 검색어에 맞는 곡 (원래 순번과 함께)
    private var shownItems: [(offset: Int, element: SPTrack)] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return Array(items.enumerated()).filter { _, t in
            q.isEmpty || t.name.lowercased().contains(q) || t.artistText.lowercased().contains(q) || t.album.lowercased().contains(q)
        }
    }

    /// 줄을 눌러 재생: 찾는 중이면 그 결과(걸러진 목록)에서 이어서, 못 찾았던 곡은 한 번 더 찾아본다
    private func playRow(_ i: Int) {
        let shown = shownItems
        guard let pos = shown.firstIndex(where: { $0.offset == i }) else { return }
        account.missing.remove(shown[pos].element.id)
        play(shown.map(\.element), from: pos, shuffle: false, mustFindFirst: true)
    }

    private func row(_ t: SPTrack, index i: Int) -> some View {
        let match = account.matches[t.id]
        let playing = match != nil && player.current?.id == match?.id
        let missing = account.missing.contains(t.id)
        return Button { playRow(i) } label: {
            HStack(spacing: 12) {
                Text("\(i + 1)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 30, alignment: .trailing)
                cover(t.image).frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.name).font(.body.weight(playing ? .bold : .regular)).foregroundStyle(playing ? green : .primary).lineLimit(1)
                    Text(t.artistText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(t.album).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: 220, alignment: .leading)
                Group {
                    if missing {
                        Image(systemName: "xmark.circle").foregroundStyle(.orange).help("유튜브에서 이 곡을 못 찾았어요")
                    } else if match == nil {
                        Image(systemName: "circle.dotted").foregroundStyle(.tertiary)
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(green.opacity(0.8))
                    }
                }
                .frame(width: 18)
                Text(t.durationText).font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            }
            .padding(.vertical, 5).padding(.horizontal, 8)
            .background(playing ? green.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let match {
                // 유튜브 음원을 찾은 곡: 다른 화면과 똑같은 메뉴
                TrackMenu(track: match, play: { playRow(i) })
                Divider()
                Button("Spotify에서 열기", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(URL(string: "https://open.spotify.com/track/\(t.id)")!) }
            } else {
                // 아직 못 찾은 곡: 고르면 그때 찾아서 실행
                Button("재생", systemImage: "play.fill") { playRow(i) }
                Button("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") {
                    Task { if let m = await account.youtubeTrack(for: t) { player.playNext(m) } }
                }
                Button("대기열에 추가", systemImage: "text.badge.plus") {
                    Task { if let m = await account.youtubeTrack(for: t) { player.addToQueue(m) } }
                }
                Divider()
                if t.artists.count > 1 {
                    Menu("아티스트로 이동") {
                        ForEach(t.artists, id: \.self) { a in Button(a) { navigate(.artistName(a)) } }
                    }
                } else if let a = t.artists.first {
                    Button("아티스트로 이동", systemImage: "person.crop.circle") { navigate(.artistName(a)) }
                }
                Divider()
                Button("Spotify 링크 복사", systemImage: "link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("https://open.spotify.com/track/\(t.id)", forType: .string)
                }
                Button("Spotify에서 열기", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(URL(string: "https://open.spotify.com/track/\(t.id)")!) }
            }
        }
    }

    // MARK: 재생

    /// 첫 곡을 찾는 대로 바로 틀고, 나머지는 찾는 대로 순서대로 대기열 뒤에 붙인다.
    private func play(_ list: [SPTrack], from i: Int, shuffle: Bool, mustFindFirst: Bool = false) {
        guard list.indices.contains(i) else { return }
        playTask?.cancel()
        playNote = nil
        let first = list[i]
        let order = shuffle ? list.shuffled() : Array(list[i...])
        let acc = account
        playTask = Task {
            // 앞쪽 몇 곡은 동시에 찾기 시작
            var pending: [Task<Track?, Never>] = order.prefix(6).map { s in Task { await acc.youtubeTrack(for: s) } }
            var nextIdx = pending.count
            var anchor: String?
            var seen = Set<String>()
            while !pending.isEmpty {
                let t = await pending.removeFirst().value
                if Task.isCancelled { return }
                // 누른 곡을 못 찾았으면 엉뚱한 다음 곡을 틀지 말고 알려 준다
                if mustFindFirst, anchor == nil, t == nil {
                    playNote = "‘\(first.name)’을(를) 유튜브에서 찾지 못했어요."
                    return
                }
                if nextIdx < order.count {
                    let s = order[nextIdx]; nextIdx += 1
                    pending.append(Task { await acc.youtubeTrack(for: s) })
                }
                guard let t, seen.insert(t.id).inserted else { continue }
                if let a = anchor {
                    // 사용자가 다른 걸 틀었으면 그만 붙인다
                    guard player.queue.contains(where: { $0.id == a }) else { return }
                    player.addToQueue(t)
                } else {
                    player.play([t], startAt: 0)
                    anchor = t.id
                }
            }
        }
    }
}
