import SwiftUI
import AVFoundation
import MediaToolbox

/// 10밴드 이퀄라이저. 재생 중인 소리에 MTAudioProcessingTap 으로 필터를 건다.
/// (영상의 HLS 스트림은 소리 줄기에 접근할 수 없어 적용되지 않는다 — 노래·내려받은 파일 재생에 적용)
final class EQSettings: @unchecked Sendable {
    static let shared = EQSettings()
    static let freqs: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let presets: [(name: String, gains: [Double])] = [
        ("기본", [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ("저음 강조", [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
        ("고음 강조", [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
        ("보컬", [-2, -1, 0, 2, 4, 4, 3, 1, 0, -1]),
        ("록", [5, 4, 2, -1, -2, -1, 2, 4, 5, 5]),
        ("팝", [-1, 1, 3, 4, 3, 0, -1, -1, 1, 2]),
        ("클래식", [4, 3, 2, 1, 0, 0, -1, -2, -2, -3]),
        ("EDM", [6, 5, 2, 0, -2, 0, 1, 4, 5, 6]),
    ]
    private let lock = NSLock()
    private var _enabled: Bool
    private var _gains: [Double]
    private(set) var version = 0

    private init() {
        let d = UserDefaults.standard
        _enabled = d.bool(forKey: "eqEnabled")
        _gains = (d.array(forKey: "eqGains") as? [Double]) ?? Array(repeating: 0, count: 10)
        if _gains.count != 10 { _gains = Array(repeating: 0, count: 10) }
    }
    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _enabled }
        set { lock.lock(); _enabled = newValue; version += 1; lock.unlock(); UserDefaults.standard.set(newValue, forKey: "eqEnabled"); NotificationCenter.default.post(name: .eqChanged, object: nil) }
    }
    var gains: [Double] {
        get { lock.lock(); defer { lock.unlock() }; return _gains }
        set { lock.lock(); _gains = newValue; version += 1; lock.unlock(); UserDefaults.standard.set(newValue, forKey: "eqGains") }
    }
    func snapshot() -> (Bool, [Double], Int) { lock.lock(); defer { lock.unlock() }; return (_enabled, _gains, version) }
}

extension Notification.Name { static let eqChanged = Notification.Name("eqChanged") }

private final class TapCtx {
    var sr = 44100.0
    var supported = true
    var ver = -1
    var coef: [[Float]] = []        // 밴드별 [b0,b1,b2,a1,a2]
    var preGain: Float = 1
    var z: [Int: [Float]] = [:]     // 채널별 상태 (밴드×2)

    func rebuild(_ gains: [Double], _ v: Int) {
        ver = v
        coef = []
        let q = 1.41
        for (i, f) in EQSettings.freqs.enumerated() {
            let g = gains[i]
            if abs(g) < 0.05 { coef.append([]); continue }
            let A = pow(10, g / 40), w0 = 2 * Double.pi * f / sr
            let alpha = sin(w0) / (2 * q), c = cos(w0)
            let b0 = 1 + alpha * A, b1 = -2 * c, b2 = 1 - alpha * A
            let a0 = 1 + alpha / A, a1 = -2 * c, a2 = 1 - alpha / A
            coef.append([Float(b0 / a0), Float(b1 / a0), Float(b2 / a0), Float(a1 / a0), Float(a2 / a0)])
        }
        // 올린 만큼 전체 볼륨을 낮춰 소리가 깨지지 않게
        preGain = Float(pow(10, -max(0, gains.max() ?? 0) / 20))
        z = [:]
    }

    func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        let (on, gains, v) = EQSettings.shared.snapshot()
        guard on, supported else { return }
        if v != ver { rebuild(gains, v) }
        let bufs = UnsafeMutableAudioBufferListPointer(list)
        for (ch, b) in bufs.enumerated() {
            guard b.mNumberChannels == 1, let raw = b.mData else { continue }
            let n = min(frames, Int(b.mDataByteSize) / MemoryLayout<Float>.size)
            let p = raw.assumingMemoryBound(to: Float.self)
            var state = z[ch] ?? [Float](repeating: 0, count: 20)
            for band in 0..<coef.count where !coef[band].isEmpty {
                let c = coef[band]
                var z1 = state[band * 2], z2 = state[band * 2 + 1]
                for i in 0..<n {
                    let x = p[i]
                    let y = c[0] * x + z1
                    z1 = c[1] * x - c[3] * y + z2
                    z2 = c[2] * x - c[4] * y
                    p[i] = y
                }
                state[band * 2] = z1; state[band * 2 + 1] = z2
            }
            if preGain != 1 { for i in 0..<n { p[i] *= preGain } }
            z[ch] = state
        }
    }
}

private let tapInit: MTAudioProcessingTapInitCallback = { _, info, out in out.pointee = info }
private let tapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    Unmanaged<TapCtx>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}
private let tapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, fmt in
    let ctx = Unmanaged<TapCtx>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let f = fmt.pointee
    ctx.sr = f.mSampleRate
    ctx.supported = (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && f.mBitsPerChannel == 32
    ctx.ver = -1
}
private let tapProcess: MTAudioProcessingTapProcessCallback = { tap, frames, _, list, framesOut, flagsOut in
    guard MTAudioProcessingTapGetSourceAudio(tap, frames, list, flagsOut, nil, framesOut) == noErr else { return }
    let ctx = Unmanaged<TapCtx>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    ctx.process(list, frames: Int(framesOut.pointee))
}

enum EQTap {
    /// 이퀄라이저가 켜져 있으면 이 항목에 필터를 단다
    @MainActor static func attach(to item: AVPlayerItem?) {
        guard let item, EQSettings.shared.enabled, item.audioMix == nil else { return }
        Task { @MainActor in
            guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first else { return }
            var cb = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: Unmanaged.passRetained(TapCtx()).toOpaque(),
                init: tapInit, finalize: tapFinalize, prepare: tapPrepare, unprepare: nil, process: tapProcess)
            var tap: MTAudioProcessingTap?
            guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
                  let t = tap else { return }
            let params = AVMutableAudioMixInputParameters(track: track)
            params.audioTapProcessor = t
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            item.audioMix = mix
        }
    }
}

/// 이퀄라이저 설정 화면 (맥 팝오버 · 아이폰 시트 공용)
struct EqualizerPanel: View {
    @State private var on = EQSettings.shared.enabled
    @State private var gains = EQSettings.shared.gains

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Toggle("이퀄라이저", isOn: $on).font(.headline)
                    .onChange(of: on) { _, v in EQSettings.shared.enabled = v }
                Spacer()
                Menu("프리셋") {
                    ForEach(EQSettings.presets, id: \.name) { p in
                        Button(p.name) { gains = p.gains; EQSettings.shared.gains = p.gains; if !on { on = true } }
                    }
                }
                .fixedSize()
            }
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(0..<10, id: \.self) { i in
                    VStack(spacing: 6) {
                        Text(String(format: "%+.0f", gains[i])).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                        BandSlider(value: Binding(get: { gains[i] }, set: { gains[i] = $0; EQSettings.shared.gains = gains }))
                            .frame(width: 26, height: 130)
                        Text(EQSettings.freqs[i] >= 1000 ? "\(Int(EQSettings.freqs[i] / 1000))k" : "\(Int(EQSettings.freqs[i]))")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
            }
            .opacity(on ? 1 : 0.45)
            Text("노래 재생에 적용돼요 (영상 스트림 제외)").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16)
    }
}

/// 세로 슬라이더 (-12 ~ +12 dB)
private struct BandSlider: View {
    @Binding var value: Double
    var body: some View {
        GeometryReader { g in
            let h = g.size.height, y = h * (1 - (value + 12) / 24)
            ZStack(alignment: .top) {
                Capsule().fill(.primary.opacity(0.18)).frame(width: 4).frame(maxWidth: .infinity)
                Capsule().fill(.primary.opacity(0.18)).frame(width: 12, height: 1).offset(y: h / 2)
                Circle().fill(Color.accentColor).frame(width: 18, height: 18).offset(y: y - 9)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let r = min(1, max(0, v.location.y / h))
                value = ((1 - r) * 24 - 12).rounded()
            })
        }
    }
}
