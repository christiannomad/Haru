import AppKit
import AVFoundation
import CoreImage
import SwiftUI

/// 앰비언트 라이트. WesselKroos/youtube-ambilight (MIT, © 2017 Wessel Kroos) 의 방식과 기본값을 옮겼다:
/// 지금 화면을 영상보다 조금씩 크게(가장자리 6%, 12%) 겹쳐 깔고, 영상 높이의 7.5% 만큼 흐린 뒤 바깥으로 갈수록 사라지게 한다.
private enum Glow {
    /// 계산에 쓰는 영상 가로 픽셀 (어차피 흐리므로 작아도 된다)
    static let width: CGFloat = 128
    /// 영상 밖으로 퍼지는 거리 (영상 가로 대비)
    static let margin: CGFloat = 0.2
}

@MainActor @Observable
final class AmbilightModel {
    var image: CGImage?
    var videoSize: CGSize = .zero
    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var output: AVPlayerItemVideoOutput?
    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var mask: CIImage?
    @ObservationIgnored private let ctx = CIContext(options: [.useSoftwareRenderer: false])

    func start(_ p: AVPlayer) {
        player = p
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let o = output, let i = item { i.remove(o) }
        output = nil; item = nil
    }

    private func tick() {
        guard let p = player, let cur = p.currentItem else { image = nil; return }
        let size = cur.presentationSize
        guard size.width > 0, size.height > 0 else { return }
        if cur !== item || size != videoSize {
            if let o = output, let i = item { i.remove(o) }
            // 작은 크기로 바로 받아서 4K 영상에서도 가볍다
            let h = (Glow.width * size.height / size.width).rounded()
            let o = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(Glow.width),
                kCVPixelBufferHeightKey as String: Int(max(1, h)),
            ])
            cur.add(o)
            output = o; item = cur; videoSize = size; mask = nil; image = nil
        }
        guard let o = output else { return }
        let time = cur.currentTime()
        guard image == nil || o.hasNewPixelBuffer(forItemTime: time),
              let buf = o.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        image = render(CIImage(cvPixelBuffer: buf))
    }

    private func render(_ frame: CIImage) -> CGImage? {
        let w = frame.extent.width, h = frame.extent.height
        guard w > 0, h > 0 else { return nil }
        let m = (w * Glow.margin).rounded()
        let canvas = CGRect(x: -m, y: -m, width: w + 2 * m, height: h + 2 * m)
        func layer(_ spread: CGFloat) -> CIImage {
            let d = w * spread
            return frame.transformed(by: CGAffineTransform(scaleX: (w + 2 * d) / w, y: (h + 2 * d) / h))
                .transformed(by: CGAffineTransform(translationX: -d, y: -d))
        }
        let stack = frame.composited(over: layer(0.06)).composited(over: layer(0.12))
        let soft = stack.clampedToExtent().applyingGaussianBlur(sigma: h * 0.075).cropped(to: canvas)
        if mask == nil { mask = Self.fadeMask(video: CGSize(width: w, height: h), margin: m) }
        guard let mask else { return nil }
        let faded = soft.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask.transformed(by: CGAffineTransform(translationX: -m, y: -m)),
        ])
        return ctx.createCGImage(faded, from: canvas)
    }

    /// 영상 가장자리에서는 그대로, 퍼짐 거리의 15% 부터 바깥 끝까지 부드럽게 사라진다
    private static func fadeMask(video: CGSize, margin m: CGFloat) -> CIImage? {
        let w = Int(video.width + 2 * m), h = Int(video.height + 2 * m)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let dx = max(0, m - CGFloat(x), CGFloat(x) - (m + video.width))
                let dy = max(0, m - CGFloat(y), CGFloat(y) - (m + video.height))
                let t = min(1, max(0, ((dx * dx + dy * dy).squareRoot() / m - 0.15) / 0.85))
                let a = UInt8((pow(1 - t, 1.8) * 255).rounded())
                let i = (y * w + x) * 4
                px[i] = a; px[i + 1] = a; px[i + 2] = a; px[i + 3] = a
            }
        }
        return CIImage(bitmapData: Data(px), bytesPerRow: w * 4, size: CGSize(width: w, height: h),
                       format: .RGBA8, colorSpace: nil)
    }
}

/// `stage` 안에 비율을 맞춰 놓인 영상 둘레에 빛을 깐다 (검은 여백 자리까지 퍼진다)
struct AmbilightLayer: View {
    let player: AVPlayer
    let stage: CGRect
    /// 옆 목록 뒤까지 빛을 넓게 깔 때: 창 크기
    var spill: CGSize? = nil
    @State private var model = AmbilightModel()

    var body: some View {
        ZStack {
            if let img = model.image, stage.width > 0, stage.height > 0 {
                let video = AVMakeRect(aspectRatio: model.videoSize, insideRect: stage)
                let m = video.width * Glow.margin
                if let spill {
                    // 같은 그림을 창 전체보다 크게 한 번 더 깔아, 목록 자리에도 영상 색이 은은하게 번진다
                    GlowImage(image: img)
                        .frame(width: spill.width * 1.8, height: spill.height * 1.8)
                        .position(x: video.midX, y: video.midY)
                        .opacity(0.4)
                }
                GlowImage(image: img)
                    .frame(width: video.width + 2 * m, height: video.height + 2 * m)
                    .position(x: video.midX, y: video.midY)
            }
        }
        .allowsHitTesting(false)
        .onAppear { model.start(player) }
        .onDisappear { model.stop() }
    }
}

/// 아주 작은 그림을 GPU 레이어가 그대로 늘려 그린다
private struct GlowImage: NSViewRepresentable {
    let image: CGImage

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let layer = CALayer()
        layer.contentsGravity = .resize
        layer.magnificationFilter = .linear
        v.layer = layer          // 레이어를 직접 넣어야 AppKit 이 내용을 덮어쓰지 않는다
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        v.layer?.contents = image
        CATransaction.commit()
    }
}

/// 재생 화면에서 영상이 놓인 자리
struct VideoFrameKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = nextValue() ?? value }
}
