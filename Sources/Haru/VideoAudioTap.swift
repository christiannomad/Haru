import CoreAudio
import Foundation
import os

/// 영상(HLS)은 AVPlayerItem 에 오디오 탭이 안 붙어서, 이 앱이 내는 소리만 Core Audio 프로세스 탭으로 받아 파형을 잰다.
/// 처음 시작할 때 macOS 가 "시스템 오디오 녹음" 허용을 묻는다. 소리는 저장하지 않고 파형 계산에만 쓴다.
final class VideoAudioTap: @unchecked Sendable {
    static let shared = VideoAudioTap()

    private let queue = DispatchQueue(label: "musicglass.videotap")
    private let ioQueue = DispatchQueue(label: "musicglass.videotap.io", qos: .userInteractive)
    private let flags = OSAllocatedUnfairLock(initialState: (running: false, heard: false, retryAfter: Date.distantPast))
    private let appVolume = OSAllocatedUnfairLock(initialState: Float(1))
    /// 탭으로 받는 소리는 앱 음량이 이미 곱해져 있어서, 파형 크기가 음량을 따라가지 않게 이 값으로 되돌린다
    var playerVolume: Float {
        get { appVolume.withLock { $0 } }
        set { appVolume.withLock { $0 = newValue } }
    }
    // 아래 셋은 queue 안에서만 만진다
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    /// 실제 소리를 한 번이라도 받았는지. 허용하지 않으면 계속 false (무음만 들어온다)
    var working: Bool { flags.withLock { $0.running && $0.heard } }

    func start() {
        let go = flags.withLock { s -> Bool in
            guard !s.running, Date() > s.retryAfter else { return false }
            s.running = true
            return true
        }
        if go { queue.async { self.open() } }
    }

    func stop() {
        let go = flags.withLock { s -> Bool in
            guard s.running else { return false }
            s.running = false
            return true
        }
        if go { queue.async { self.close() } }
    }

    private func open() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var pid = getpid()
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                             UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process)
        guard err == noErr, process != kAudioObjectUnknown else { return fail("process", err) }

        let desc = CATapDescription(stereoMixdownOfProcesses: [process])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted   // 소리는 원래대로 스피커로 나간다
        err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { return fail("tap", err) }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceUIDKey: "local.personal.musicglass.tap.\(desc.uuid.uuidString)",
            kAudioAggregateDeviceNameKey: "Haru 파형",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        err = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &deviceID)
        guard err == noErr else { return fail("aggregate", err) }

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, ioQueue) { [flags, appVolume] _, input, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let first = list.first, let data = first.mData else { return }
            let n = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            guard n >= 10 else { return }
            let samples = data.assumingMemoryBound(to: Float.self)
            if (0..<n).contains(where: { abs(samples[$0]) > 0.0001 }) { flags.withLock { $0.heard = true } }
            let gain = 1 / max(appVolume.withLock { $0 }, 0.02)
            var restored = (0..<n).map { max(-1, min(1, samples[$0] * gain)) }
            restored.withUnsafeMutableBufferPointer { b in
                if let base = b.baseAddress { AudioMeter.shared.analyze(base, count: n) }
            }
        }
        guard err == noErr else { return fail("ioproc", err) }
        err = AudioDeviceStart(deviceID, procID)
        guard err == noErr else { return fail("start", err) }
        TimingLog.write("[T] videoTap started")
    }

    private func close() {
        if let p = procID {
            AudioDeviceStop(deviceID, p)
            AudioDeviceDestroyIOProcID(deviceID, p)
            procID = nil
        }
        if deviceID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(deviceID); deviceID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }

    private func fail(_ step: String, _ err: OSStatus) {
        TimingLog.write("[T] videoTap failed step=\(step) err=\(err)")
        close()
        flags.withLock { $0.running = false; $0.retryAfter = Date().addingTimeInterval(15) }
    }
}
