import AVFoundation
import MediaToolbox
import os

// MARK: 실제 재생 소리 크기 측정 (다이내믹 아일랜드 막대용)
// AVPlayerItem 오디오에 탭을 걸어, 오디오 스레드에서 막대 5개 몫의 크기(RMS)를 계산해 둔다.
// (HLS 영상 스트림은 탭이 안 붙어서, 그때는 막대가 기본 애니메이션으로 움직인다)

final class AudioMeter: @unchecked Sendable {
    static let shared = AudioMeter()
    private let state = OSAllocatedUnfairLock(initialState: (levels: [Float](repeating: 0, count: 5), at: Date.distantPast))

    /// 최근 0.4초 안에 소리 데이터가 들어왔으면 그 값, 아니면 nil
    var levels: [Float]? {
        let s = state.withLock { $0 }
        return Date().timeIntervalSince(s.at) < 0.4 ? s.levels : nil
    }

    private let waveState = OSAllocatedUnfairLock(initialState: (pts: [Float](repeating: 0, count: 64), at: Date.distantPast))
    /// 최근 소리의 실제 파형 64점 (-1...1). 0.4초 넘게 갱신 없으면 nil
    var wave: [Float]? {
        let s = waveState.withLock { $0 }
        return Date().timeIntervalSince(s.at) < 0.4 ? s.pts : nil
    }
    fileprivate func updateWave(_ p: [Float]) { waveState.withLock { $0 = (p, Date()) } }

    fileprivate func update(_ l: [Float]) { state.withLock { $0 = (l, Date()) } }

    @MainActor
    static func install(on item: AVPlayerItem) async {
        guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first else { return }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(AudioMeter.shared).toOpaque()),
            init: tapInit, finalize: nil, prepare: nil, unprepare: nil, process: tapProcess)
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
              let tap else { return }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
    }
}

nonisolated(unsafe) private var bandLP = [Float](repeating: 0, count: 4)
nonisolated(unsafe) private var bandPeak = [Float](repeating: -30, count: 5)   // 대역마다 최근 최대 크기(dB)
nonisolated(unsafe) private var waveLP: Float = 0
nonisolated(unsafe) private var wavePeak: Float = 0.05

private let tapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, storageOut in
    storageOut.pointee = clientInfo
}

private let tapProcess: MTAudioProcessingTapProcessCallback = { tap, frames, _, bufferList, framesOut, flagsOut in
    guard MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, nil, framesOut) == noErr else { return }
    let meter = Unmanaged<AudioMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(bufferList)
    guard let first = abl.first, let data = first.mData else { return }
    let n = Int(first.mDataByteSize) / MemoryLayout<Float>.size
    guard n >= 10 else { return }
    meter.analyze(data.assumingMemoryBound(to: Float.self), count: n)
}

extension AudioMeter {
    /// 샘플 한 묶음으로 막대 크기와 파형을 계산해 둔다 (음원 탭·영상 탭이 같이 쓴다)
    nonisolated func analyze(_ samples: UnsafeMutablePointer<Float>, count n: Int) {
    // 소리를 저음→고음 5개 대역으로 나눠 대역마다 크기를 잰다 (노래의 킥·보컬·하이햇에 따라 막대가 따로 움직임)
    var out = [Float](repeating: 0, count: 5)
    let sr: Float = 44100
    let cuts: [Float] = [140, 450, 1400, 4000]
    let alphas = cuts.map { 1 - expf(-2 * .pi * $0 / sr) }
    var energy = [Float](repeating: 0, count: 5)
    for i in 0..<n {
        let x = samples[i]
        var prev: Float = 0
        for k in 0..<4 {
            bandLP[k] += alphas[k] * (x - bandLP[k])
            let b = bandLP[k] - prev      // 이 대역 = 이번 저역통과 - 이전 것
            energy[k] += b * b
            prev = bandLP[k]
        }
        let hi = x - prev
        energy[4] += hi * hi
    }
    // 베이스만 크게 보이지 않게, 대역마다 자기 최근 최대치를 기준으로 24dB 폭을 0...1 로
    for b in 0..<5 {
        let db = 20 * log10f(max(sqrtf(energy[b] / Float(n)), 1e-6))
        bandPeak[b] = max(db, bandPeak[b] - 0.15, -42)
        out[b] = min(1, max(0, (db - bandPeak[b] + 24) / 24))
    }
    update(out)
    // 실제 파형 64점: 저음을 덜어내 보컬·하이햇도 보이게 하고, 칸마다 가장 크게 튄 값을 쓴다
    // (평균을 내면 높은 소리는 서로 지워져서 베이스만 남는다)
    let low = 1 - expf(-2 * .pi * 250 / sr)
    var pts = [Float](repeating: 0, count: 64)
    let chunk = max(1, n / 64)
    var loudest: Float = 0
    for k in 0..<64 {
        let lo = k * chunk, hi = min(n, lo + chunk)
        if lo >= hi { break }
        var peak: Float = 0
        for i in lo..<hi {
            waveLP += low * (samples[i] - waveLP)
            let y = samples[i] - 0.75 * waveLP
            if abs(y) > abs(peak) { peak = y }
        }
        pts[k] = peak
        loudest = max(loudest, abs(peak))
    }
    // 모양은 이번 묶음 안에서 가장 큰 값을 기준으로 잡고(그대로 유지), 크기는 실제 음량(dB)에 비례하게 곱한다.
    // 예전에는 최근 최대치로 나눠서 조용한 부분도 비슷한 크기로 잔잔하게만 움직였다.
    var sumSq: Float = 0
    for i in 0..<n { sumSq += samples[i] * samples[i] }
    let rmsDB = 20 * log10f(max(sqrtf(sumSq / Float(n)), 1e-5))
    let env = min(1, max(0.04, (rmsDB + 40) / 26))
    let shapePeak = max(loudest, 0.003)
    for k in 0..<64 { pts[k] = copysignf(powf(min(1, abs(pts[k]) / shapePeak), 1.3) * env, pts[k]) }
    updateWave(pts)
    }
}
