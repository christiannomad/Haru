import WidgetKit
import SwiftUI

struct NowEntry: TimelineEntry { let date: Date; let title: String; let artist: String; let playing: Bool }

struct NowProvider: TimelineProvider {
    private func read() -> NowEntry {
        let g = UserDefaults(suiteName: "group.com.Jaewon.musicglass")
        return NowEntry(date: .now, title: g?.string(forKey: "title") ?? "", artist: g?.string(forKey: "artist") ?? "", playing: g?.bool(forKey: "playing") ?? false)
    }
    func placeholder(in context: Context) -> NowEntry { NowEntry(date: .now, title: "Haru", artist: "", playing: false) }
    func getSnapshot(in context: Context, completion: @escaping (NowEntry) -> Void) { completion(read()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<NowEntry>) -> Void) {
        completion(Timeline(entries: [read()], policy: .after(.now.addingTimeInterval(15 * 60))))
    }
}

struct NowView: View {
    @Environment(\.widgetFamily) private var family
    let e: NowEntry
    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack { AccessoryWidgetBackground(); Image(systemName: e.playing ? "waveform" : "music.note").font(.title3) }
        case .accessoryCorner:
            Image(systemName: e.playing ? "waveform" : "music.note").widgetLabel(e.title.isEmpty ? "Haru" : e.title)
        default:
            VStack(alignment: .leading, spacing: 1) {
                Label(e.playing ? "재생 중" : "Haru", systemImage: e.playing ? "waveform" : "music.note").font(.caption2).foregroundStyle(.secondary)
                Text(e.title.isEmpty ? "재생 중인 곡이 없어요" : e.title).font(.headline).lineLimit(2)
                if !e.artist.isEmpty { Text(e.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }
}

@main
struct HaruWatchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HaruNow", provider: NowProvider()) { e in
            NowView(e: e).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("지금 재생")
        .description("지금 재생 중인 곡을 보여줘요")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryCorner, .accessoryInline])
    }
}
