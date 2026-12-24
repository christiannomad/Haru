import SwiftUI

/// 재생 속도 메뉴 (재생 화면 위쪽 줄)
struct SpeedMenu: View {
    @Environment(Player.self) private var player

    var body: some View {
        Menu {
            ForEach(Player.speeds, id: \.self) { s in
                Button { player.speed = s } label: {
                    if player.speed == s { Label(player.speedText(s), systemImage: "checkmark") } else { Text(player.speedText(s)) }
                }
            }
        } label: {
            Group {
                if player.speed == 1 { Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 15, weight: .bold)) }
                else { Text(String(format: "%g×", player.speed)).font(.system(size: 13, weight: .bold)) }
            }
            .frame(width: 38, height: 38)
            .background(.primary.opacity(player.speed == 1 ? 0.12 : 0.28), in: Circle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("재생 속도 ( [ 느리게 · ] 빠르게 )")
    }
}

/// 수면 타이머 메뉴
struct SleepMenu: View {
    @Environment(Player.self) private var player

    var body: some View {
        Menu {
            if player.sleepActive { Button("끄기", systemImage: "xmark") { player.setSleep(minutes: nil) } ; Divider() }
            ForEach([15, 30, 45, 60, 90], id: \.self) { m in
                Button("\(m)분 뒤") { player.setSleep(minutes: m) }
            }
            Button("이 곡이 끝나면") { player.setSleep(minutes: nil, atTrackEnd: true) }
        } label: {
            ZStack {
                Image(systemName: player.sleepActive ? "moon.zzz.fill" : "moon.zzz").font(.system(size: 15, weight: .bold))
            }
            .frame(width: 38, height: 38)
            .background(.primary.opacity(player.sleepActive ? 0.28 : 0.12), in: Circle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(helpText)
    }

    private var helpText: String {
        if player.sleepAtTrackEnd { return "수면 타이머: 이 곡이 끝나면 멈춤" }
        if let e = player.sleepEnd { return "수면 타이머: \(Int(max(0, e.timeIntervalSinceNow) / 60) + 1)분 남음" }
        return "수면 타이머"
    }
}

/// 이퀄라이저 버튼
struct EQMenu: View {
    @State private var show = false
    @State private var on = EQSettings.shared.enabled
    var body: some View {
        Button { show.toggle() } label: {
            Image(systemName: "slider.vertical.3").font(.system(size: 15, weight: .bold)).frame(width: 38, height: 38)
                .background(.primary.opacity(on ? 0.28 : 0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .help("이퀄라이저")
        .popover(isPresented: $show) { EqualizerPanel().frame(width: 380) }
        .onReceive(NotificationCenter.default.publisher(for: .eqChanged)) { _ in on = EQSettings.shared.enabled }
    }
}
