import AppKit
import AVFoundation
import CoreImage
import SwiftUI

/// 영상 뒤로 화면 색이 은은하게 번지는 효과 (YouTube Ambilight 확장 프로그램처럼).
/// 지금 프레임을 아주 작게 줄여 크게 흐리게 깔아 준다. 1초에 12번 정도만 갱신해서 가볍다.
@MainActor @Observable
final class AmbilightModel {
    var image: CGImage?
    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var output: AVPlayerItemVideoOutput?
    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private let ctx = CIContext(options: [.useSoftwareRenderer: false])

    func start(_ p: AVPlayer) {
        player = p
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }
    func stop() {
        timer?.invalidate(); timer = nil
        if let o = output, let i = item { i.remove(o) }
        output = nil; item = nil
    }

    private func tick() {
        guard let p = player, let cur = p.currentItem else { image = nil; return }
        if cur !== item {
            if let o = output, let i = item { i.remove(o) }
            let o = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            cur.add(o)
            output = o; item = cur
        }
        guard p.rate != 0 || image == nil, let o = output else { return }
        let t = cur.currentTime()
        guard o.hasNewPixelBuffer(forItemTime: t), let buf = o.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) else { return }
        let ci = CIImage(cvPixelBuffer: buf)
        let w = ci.extent.width
        guard w > 0 else { return }
        let s = 32 / w
        let small = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
        // 흐림·채도는 여기서 작은 그림에 미리 먹인다 (화면 크기로 흐리면 매 프레임 CPU 를 다 썼다)
        let soft = small.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.3])
            .applyingGaussianBlur(sigma: 3.5)
        image = ctx.createCGImage(soft, from: small.extent.insetBy(dx: -8, dy: -8))
    }
}

/// 영상 뒤에 까는 빛 번짐 (영상보다 크게, 많이 흐리게)
struct AmbilightGlow: View {
    let player: AVPlayer
    @AppStorage("ambilight") private var on = true
    @State private var model = AmbilightModel()

    var body: some View {
        ZStack {
            if on, let img = model.image {
                GlowLayer(image: img)
                    .scaleEffect(1.9)
                    .opacity(0.75)
            }
        }
        .allowsHitTesting(false)
        .onAppear { if on { model.start(player) } }
        .onDisappear { model.stop() }
        .onChange(of: on) { _, v in if v { model.start(player) } else { model.stop(); model.image = nil } }
    }
}

/// 아주 작은 그림을 GPU 레이어가 그대로 늘려 그리고, 바뀔 때만 부드럽게 겹쳐 넘긴다.
private struct GlowLayer: NSViewRepresentable {
    let image: CGImage

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.contentsGravity = .resize
        v.layer?.magnificationFilter = .linear
        v.layer?.contents = image
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.3
        v.layer?.add(fade, forKey: "contents")
        v.layer?.contents = image
    }
}
