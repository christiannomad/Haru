import Foundation

/// 개발용: `MusicGlass --test-mv <tracks.json>` → 곡마다 뮤비를 찾아 결과를 출력하고 끝낸다 (앱 상태는 건드리지 않음)
enum MVTest {
    static func run() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--test-mv"), args.count > i + 1,
              let d = FileManager.default.contents(atPath: args[i + 1]),
              let tracks = try? JSONDecoder().decode([Track].self, from: d) else { print("no tracks"); exit(1) }
        var done = false
        Task.detached {
            await withTaskGroup(of: String.self) { g in
                var it = tracks.makeIterator()
                func add() { if let t = it.next() { g.addTask {
                    if CommandLine.arguments.contains("--official") {
                        let o = await YTDLP.officialAudio(for: t)
                        return "\(t.artist) - \(t.title) => \(o.map { "\($0.id) \($0.channel ?? "") | \($0.title)" } ?? "NONE")"
                    }
                    let v = await YTDLP.findMusicVideo(for: t)
                    let who = await YTDLP.uploader(of: v) ?? "?"
                    return "\(t.artist) - \(t.title) [\(t.id)] => \(v == t.id ? "SAME" : v) (\(who))"
                } } }
                for _ in 0..<4 { add() }
                for await line in g { print(line); fflush(stdout); add() }
            }
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        exit(0)
    }
}
