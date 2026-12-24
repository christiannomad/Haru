import SwiftUI

@main
struct MusicGlassApp: App {
    @State private var library: Library
    @State private var player: Player

    init() {
        if CommandLine.arguments.contains("--test-mv") { MVTest.run() }
        let lib = Library()
        _library = State(initialValue: lib)
        _player = State(initialValue: Player(library: lib))
        let p = _player.wrappedValue
        FirstMouse.enableRepeatedly()
        AppActivation.observe()
        DispatchQueue.main.async { ClickGuard.install() }
        YouTubeAccount.shared.onHistory = { lib.mergeRemoteRecent($0) }
        // 앱을 켜거나 다시 돌아올 때마다 다른 기기에서 본·들은 기록 받기 (유튜브 탭을 열지 않아도)
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { await YouTubeAccount.shared.refreshHistory(minGap: 60) }
        }
        InnerTube.resumePusher = { id, t, d in await YouTubeAccount.shared.reportPosition(id, t, d) }
        // 메뉴 막대 아이콘 → 다이내믹 아일랜드 미니 플레이어
        DispatchQueue.main.async {
            IslandController.shared.setup(player: p, library: lib)
            TouchBarController.shared.setup(player: p, library: lib)
            // 유튜브 계정이 연결돼 있으면 추천·좋아요를 뒤에서 새로 받는다 (3시간에 한 번)
            Task { await YouTubeAccount.shared.refresh() }
        }
    }

    var body: some Scene {
        WindowGroup("Haru") {
            ContentView()
                .environment(player)
                .environment(library)
                .frame(minWidth: 520, minHeight: 440)
        }
        .windowStyle(.hiddenTitleBar)   // 제목줄 띠 없이 창 버튼만
        .commands {
            CommandMenu("재생") {
                Button(player.isPlaying ? "일시정지" : "재생") { player.togglePlay() }
                    .keyboardShortcut("p", modifiers: .command)
                Button("다음 곡") { player.next() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("이전 곡") { player.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Divider()
                Button("10초 앞으로") { player.seek(to: player.currentTime + 10) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("10초 뒤로") { player.seek(to: max(0, player.currentTime - 10)) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            }
        }

    }
}
