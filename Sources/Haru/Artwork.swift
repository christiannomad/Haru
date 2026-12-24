import AppKit
import SwiftUI
import ImageIO
import CoreImage

/// 유튜브 썸네일에서 앨범아트(정사각형)만 깔끔하게 잘라 캐시한다.
@MainActor
final class ArtworkLoader {
    static let shared = ArtworkLoader()
    /// 상한이 없으면 큰 커버(장당 최대 10MB)가 곡을 넘길수록 쌓인다. 넘치면 오래된 것부터 버리고 다시 받는다.
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    /// 곡 id → 그 곡이 실린 앨범(재생목록)의 정사각 커버. 있으면 무엇보다 먼저 쓴다.
    private var albumArt: [String: URL] = [:]

    /// 앨범 수록곡에 앨범 커버를 묶는다. force 면 이미 묶인 것도 이 앨범으로 바꾼다(앨범 페이지를 연 경우).
    func register(_ album: Album, force: Bool = false) {
        guard let s = album.art, let u = URL(string: s) else { return }
        for t in album.tracks where force || albumArt[t.id] == nil { albumArt[t.id] = u; albumName[t.id] = album.title }
    }
    /// 곡 id → 실린 앨범 이름 (재생 화면 "PLAYING FROM")
    private(set) var albumName: [String: String] = [:]
    func hasAlbumArt(_ id: String) -> Bool { albumArt[id] != nil }
    /// 뮤비를 공식 음원으로 바꿔 틀 때 앨범 커버도 넘겨준다
    func carryAlbumArt(from a: String, to b: String) {
        if let u = albumArt[a], albumArt[b] == nil { albumArt[b] = u; albumName[b] = albumName[a] }
        AlbumArt.shared.carry(from: a, to: b)
    }

    func cached(for track: Track, large: Bool) -> NSImage? {
        cache.object(forKey: key(track, large) as NSString)
    }

    func image(for track: Track, large: Bool) async -> NSImage? {
        let k = key(track, large)
        if let img = cache.object(forKey: k as NSString) { return img }
        if let t = inflight[k] { return await t.value }
        let task = Task<NSImage?, Never> {
            var img: NSImage?
            // 0순위: 이 곡이 실린 앨범의 커버 (YouTube Music 재생목록 커버, 정사각)
            if let u = await MainActor.run(body: { self.albumArt[track.id] }) {
                // 큰 화면은 고해상도 주소로 먼저 (레티나에서 640px 커버를 늘리면 깨진다)
                if large, let hi = Self.hiRes(u), hi != u, let i = await Self.fetch(hi) { return i }
                if let i = await Self.fetch(u) { return i }
            }
            // 0.5순위: 유튜브 뮤직이 이 음원에 붙여 둔 커버 (버전별 앨범·멤버별 스페셜 앨범도 그 버전 그대로)
            if track.isArtTrack, let u = await YTMusicArt.url(track.id) {
                if large, let hi = Self.hiRes(u), hi != u, let i = await Self.fetch(hi) { return i }
                if let i = await Self.fetch(u) { return i }
            }
            // 1순위: 스포티파이에서 온 곡이면 스포티파이 앨범아트 (애플 뮤직에 없는 국내 앨범도 있다)
            if let s = await MainActor.run(body: { SpotifyAccount.shared.spotifyImage(forYouTube: track.id) }) {
                // 300px → 큰 화면은 640px 주소로
                let hi = large ? s.replacingOccurrences(of: "ab67616d00001e02", with: "ab67616d0000b273") : s
                if let u = URL(string: hi), let i = await Self.fetch(u) { return i }
                if hi != s, let u = URL(string: s), let i = await Self.fetch(u) { return i }
            }
            // 2순위: Apple Music 카탈로그의 진짜 앨범아트
            if let art = await AlbumArt.shared.url(for: track, size: large ? 1600 : 300),
               let i = await Self.fetch(art) {
                return i
            }
            if large {
                // maxres(1280×720, 띠 없음) → 없으면 hq(480×360, 위아래 띠)
                if let i = await Self.fetch(track.largeThumbnailURL) { img = Self.cropSquare(i, fraction: 1) }
                else if let i = await Self.fetch(track.fallbackThumbnailURL) { img = Self.cropSquare(i, fraction: 0.75) }
            } else if let i = await Self.fetch(track.thumbnailURL) {
                img = Self.cropSquare(i, fraction: 1)
            }
            return img
        }
        inflight[k] = task
        let result = await task.value
        inflight[k] = nil
        if let result {
            let r = result.representations.first
            cache.setObject(result, forKey: k as NSString, cost: (r?.pixelsWide ?? 600) * (r?.pixelsHigh ?? 600) * 4)
        }
        return result
    }

    /// 유튜브 썸네일만 (빠름). Apple 앨범아트를 기다리는 동안 먼저 보여 준다.
    func quick(for track: Track, large: Bool) async -> NSImage? {
        if albumArt[track.id] != nil { return await image(for: track, large: large) }
        let k = track.id + (large ? "-QL" : "-QS")
        if let img = cache.object(forKey: k as NSString) { return img }
        var img: NSImage?
        if large, let i = await Self.fetch(track.largeThumbnailURL) { img = Self.cropSquare(i, fraction: 1) }
        else if let i = await Self.fetch(track.thumbnailURL) { img = Self.cropSquare(i, fraction: 1) }
        if let img { cache.setObject(img, forKey: k as NSString) }
        return img
    }

    private func key(_ t: Track, _ large: Bool) -> String { t.id + (albumArt[t.id]?.absoluteString.suffix(12).description ?? "") + (large ? "-L" : "-S") + (t.artist.isEmpty ? "-noartist" : "") }

    /// 같은 그림의 큰 버전 주소: 스포티파이 300/640 → 2000px, 구글(유튜브 뮤직) =wN-hN / =sN → 1600px
    nonisolated static func hiRes(_ url: URL) -> URL? {
        var s = url.absoluteString
        if s.contains("i.scdn.co/image/") {
            s = s.replacingOccurrences(of: "ab67616d00001e02", with: "ab67616d000082c1")
                 .replacingOccurrences(of: "ab67616d0000b273", with: "ab67616d000082c1")
        } else if s.contains("googleusercontent.com") || s.contains("ggpht.com") {
            s = s.replacingOccurrences(of: #"=w\d+-h\d+"#, with: "=w1600-h1600", options: .regularExpression)
                 .replacingOccurrences(of: #"=s\d+"#, with: "=s1600", options: .regularExpression)
        }
        return URL(string: s)
    }

    nonisolated private static func fetch(_ url: URL) async -> NSImage? {
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return decodeImage(data)
    }

    /// 가운데 정사각형. fraction은 짧은 변 대비 크기 (hqdefault는 위아래 검은 띠 때문에 0.75).
    private static func cropSquare(_ image: NSImage, fraction: CGFloat) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let side = Int(CGFloat(min(cg.width, cg.height)) * fraction)
        let rect = CGRect(x: (cg.width - side) / 2, y: (cg.height - side) / 2, width: side, height: side)
        guard let c = cg.cropping(to: rect) else { return image }
        return NSImage(cgImage: c, size: NSSize(width: side, height: side))
    }
}

struct Artwork: View {
    let track: Track
    let size: CGFloat
    var large = false
    var corner: CGFloat? = nil
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
                    .overlay(Image(systemName: "music.note").font(.system(size: size * 0.3)).foregroundStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner ?? size * 0.16, style: .continuous))
        .task(id: track.id + track.artist) {
            image = ArtworkLoader.shared.cached(for: track, large: large)
            guard image == nil else { return }
            image = await ArtworkLoader.shared.quick(for: track, large: large)
            if let better = await ArtworkLoader.shared.image(for: track, large: large) { image = better }
        }
    }
}

/// 현재 곡 아트워크를 크게 흐려 배경으로 깐다. 유리 질감이 이 색을 받아 보이게 한다.
struct ArtworkBackdrop: View {
    @Environment(Player.self) private var player
    @Environment(\.colorScheme) private var scheme
    @State private var image: NSImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .opacity(scheme == .dark ? 0.7 : 0.55)
                        .clipped()
                        .transition(.opacity)
                }
                // 다크 모드는 아래로 어둡게, 라이트 모드는 밝게 덮어 글자가 잘 보이게
                if scheme == .dark {
                    LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.45)], startPoint: .top, endPoint: .bottom)
                } else {
                    LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task(id: (player.current?.id ?? "") + (player.current?.artist ?? "")) {
            guard let t = player.current else { image = nil; return }
            guard let raw = await ArtworkLoader.shared.image(for: t, large: false) else { return }
            let img = await Task.detached(priority: .utility) { blurredBackdrop(raw) }.value
            withAnimation(.easeInOut(duration: 0.8)) { image = img }
        }
    }
}


/// 이미지를 메인 스레드 밖에서 미리 풀어 둔다 (스크롤 중 화면에 처음 그릴 때 디코딩하느라 끊기지 않게).
nonisolated func decodeImage(_ data: Data, maxPixel: Int = 800) -> NSImage? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}

/// 배경용: 작게 줄여 한 번만 흐리게 만든 이미지 (매 프레임 실시간 블러 대신)
nonisolated func blurredBackdrop(_ image: NSImage) -> NSImage? {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let scale = 160.0 / Double(max(cg.width, cg.height))
    let ci = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let ctx = CIContext()
    guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
    blur.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
    blur.setValue(12, forKey: kCIInputRadiusKey)
    guard let out = blur.outputImage?.cropped(to: ci.extent),
          let sat = CIFilter(name: "CIColorControls") else { return nil }
    sat.setValue(out, forKey: kCIInputImageKey)
    sat.setValue(1.4, forKey: kCIInputSaturationKey)
    guard let o2 = sat.outputImage, let res = ctx.createCGImage(o2, from: ci.extent) else { return nil }
    return NSImage(cgImage: res, size: NSSize(width: res.width, height: res.height))
}
