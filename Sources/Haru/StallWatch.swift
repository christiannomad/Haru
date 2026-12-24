import AVFoundation

/// 재생 중 로딩에 걸려 멈추면 유튜브처럼 스스로 풀어 준다.
/// 6초 넘게 멈추면 15초 앞 위치로 되감아 다시 받고, 그래도 안 풀리면 스트림 주소를 새로 받아 이어 튼다.
@MainActor
final class StallWatch {
    private weak var player: AVPlayer?
    private var observer: NSKeyValueObservation?
    private var task: Task<Void, Never>?
    private let rebuild: () -> Void

    init(_ player: AVPlayer, rebuild: @escaping () -> Void) {
        self.player = player
        self.rebuild = rebuild
        observer = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let waiting = p.timeControlStatus == .waitingToPlayAtSpecifiedRate
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.changed(waiting: waiting) } }
        }
    }

    private func changed(waiting: Bool) {
        if !waiting { task?.cancel(); task = nil; return }
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            await self?.recover()
            self?.task = nil
        }
    }

    private var stuck: Bool {
        guard let p = player, p.timeControlStatus == .waitingToPlayAtSpecifiedRate, p.currentItem != nil else { return false }
        return true
    }

    private func recover() async {
        try? await Task.sleep(for: .seconds(6))
        guard !Task.isCancelled, stuck, let p = player, let item = p.currentItem else { return }
        let now = p.currentTime().seconds
        guard now.isFinite, now > 1 else { return }     // 처음 시작할 때의 로딩은 건드리지 않는다
        // 1단계: 15초 앞으로 되감아 받던 조각을 새로 받는다
        await p.seek(to: CMTime(seconds: max(0, now - 15), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        guard !Task.isCancelled, p.currentItem === item else { return }
        p.play()
        try? await Task.sleep(for: .seconds(8))
        guard !Task.isCancelled, stuck, p.currentItem === item else { return }
        // 2단계: 주소가 막힌 것 → 새 주소로 갈아끼워 지금 위치부터
        rebuild()
    }
}
