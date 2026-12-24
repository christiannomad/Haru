import Foundation
import AVFoundation
import Observation

/// 노래(m4a)·영상(mp4)을 앱 안에 저장해 인터넷 없이도 재생한다.
/// 유튜브는 한 번에 통째로 받으면 속도를 크게 제한해서, 조각(Range)으로 나눠 받는다.
@MainActor @Observable
final class Downloads {
    static let shared = Downloads()

    enum Kind: String, Codable { case audio, video }
    struct Item: Codable, Identifiable, Hashable {
        var track: Track
        var kind: Kind
        var file: String          // Downloads 폴더 안 파일 이름
        var id: String { kind.rawValue + ":" + track.id }
    }

    private(set) var items: [Item] = []
    /// 받는 중: id → 진행률(0~1)
    private(set) var progress: [String: Double] = [:]
    /// 받는 중인 것 (목록에 진행 상황을 보여 주려고 곡 정보를 같이 들고 있는다)
    struct Pending: Identifiable { let key: String; let track: Track; let kind: Kind; var id: String { key } }
    private(set) var pending: [Pending] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    var lastError: String?

    static let dir: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private var indexFile: URL { Self.dir.appendingPathComponent("downloads.json") }

    private init() {
        if let d = try? Data(contentsOf: indexFile), let v = try? JSONDecoder().decode([Item].self, from: d) {
            items = v.filter { FileManager.default.fileExists(atPath: Self.dir.appendingPathComponent($0.file).path) }
        }
    }
    private func save() { try? JSONEncoder().encode(items).write(to: indexFile, options: .atomic) }

    /// 같은 파일이 두 id 로 들어 있을 수 있어서 파일 기준으로 하나씩
    private func unique(_ k: Kind) -> [Track] {
        var seen = Set<String>()
        return items.filter { $0.kind == k && seen.insert($0.file).inserted }.map(\.track)
    }
    var songs: [Track] { unique(.audio) }
    var videos: [Track] { unique(.video) }

    func localURL(_ id: String, _ kind: Kind) -> URL? {
        items.first { $0.kind == kind && $0.track.id == id }.map { Self.dir.appendingPathComponent($0.file) }
    }
    func has(_ t: Track, _ kind: Kind) -> Bool { localURL(t.id, kind) != nil }
    func isBusy(_ t: Track, _ kind: Kind) -> Bool { progress[kind.rawValue + ":" + t.id] != nil }

    func remove(_ t: Track, _ kind: Kind) {
        let files = Set(items.filter { $0.kind == kind && $0.track.id == t.id }.map(\.file))
        for f in files { try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(f)) }
        items.removeAll { $0.kind == kind && files.contains($0.file) }
        save()
    }

    func download(_ t: Track, _ kind: Kind) {
        let key = kind.rawValue + ":" + t.id
        guard progress[key] == nil, !has(t, kind) else { return }
        progress[key] = 0
        pending.append(Pending(key: key, track: t, kind: kind))
        tasks[key] = Task {
            defer { progress[key] = nil; pending.removeAll { $0.key == key }; tasks[key] = nil }
            do {
                // 스포티파이 곡 등은 실제 유튜브 영상으로 바꾼 뒤 받는다
                guard let real = await Store.shared.resolve(t) else { throw Fail(L("이 곡을 찾지 못했어요", "Couldn't find this song")) }
                let file: String
                if kind == .audio { file = try await fetchAudio(real.id, key: key) } else { file = try await fetchVideo(real.id, key: key) }
                var saved = t
                if t.id.hasPrefix("sp:") == false { saved = real }
                items.removeAll { $0.kind == kind && $0.track.id == saved.id }
                items.insert(Item(track: saved, kind: kind, file: file), at: 0)
                // 실제 영상 id 로도 찾을 수 있게
                if real.id != saved.id { items.insert(Item(track: real, kind: kind, file: file), at: 1) }
                save()
            } catch {
                // 사용자가 X 로 멈춘 것은 오류로 알리지 않는다
                if !(error is CancellationError), !Task.isCancelled {
                    lastError = (error as? Fail)?.msg ?? L("다운로드하지 못했어요", "Download failed")
                }
            }
        }
    }

    /// 받는 중인 것을 중간에 멈춘다 (받던 조각 파일은 지운다)
    func cancel(_ key: String) {
        tasks[key]?.cancel()
        progress[key] = nil
        pending.removeAll { $0.key == key }
    }

    private struct Fail: Error { let msg: String; init(_ m: String) { msg = m } }

    // MARK: 받기

    private func formats(_ id: String) async throws -> [[String: Any]] {
        guard let root = await InnerTube.player(videoID: id),
              let fs = (root["streamingData"] as? [String: Any])?["adaptiveFormats"] as? [[String: Any]] else {
            throw Fail(L("이 영상은 받을 수 없어요", "This video can't be downloaded"))
        }
        return fs.filter { $0["url"] is String }
    }
    private func size(_ f: [String: Any]) -> Int64 { Int64(f["contentLength"] as? String ?? "") ?? 0 }

    private func fetchAudio(_ id: String, key: String) async throws -> String {
        let fs = try await formats(id)
        let audio = fs.filter { ($0["mimeType"] as? String ?? "").hasPrefix("audio/mp4") }
        guard let a = audio.first(where: { $0["itag"] as? Int == 141 }) ?? audio.first(where: { $0["itag"] as? Int == 140 }) ?? audio.first,
              let u = (a["url"] as? String).flatMap(URL.init(string:)) else { throw Fail(L("음원을 찾지 못했어요", "No audio stream found")) }
        let name = "\(id).m4a"
        do {
            let aItag = a["itag"] as? Int
            try await fetch(u, total: size(a), to: Self.dir.appendingPathComponent(name), fresh: { await self.freshURL(id, itag: aItag) }) { p in self.progress[key] = p }
        } catch {
            try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(name))
            throw error
        }
        return name
    }

    private func fetchVideo(_ id: String, key: String) async throws -> String {
        let fs = try await formats(id)
        // 아이폰이 바로 틀 수 있는 H.264 영상 중 1080p 이하 가장 큰 것 + AAC 소리
        let vids = fs.filter { ($0["mimeType"] as? String ?? "").hasPrefix("video/mp4") && ($0["mimeType"] as? String ?? "").contains("avc1") }
            .filter { ($0["height"] as? Int ?? 0) <= 1080 }
            .sorted { ($0["height"] as? Int ?? 0) > ($1["height"] as? Int ?? 0) }
        let audio = fs.filter { ($0["mimeType"] as? String ?? "").hasPrefix("audio/mp4") }
        guard let v = vids.first, let vu = (v["url"] as? String).flatMap(URL.init(string:)),
              let a = audio.first(where: { $0["itag"] as? Int == 140 }) ?? audio.first,
              let au = (a["url"] as? String).flatMap(URL.init(string:)) else { throw Fail(L("이 영상은 받을 수 없어요", "This video can't be downloaded")) }
        let tmpV = Self.dir.appendingPathComponent("\(id).v.tmp.mp4"), tmpA = Self.dir.appendingPathComponent("\(id).a.tmp.m4a")
        defer { try? FileManager.default.removeItem(at: tmpV); try? FileManager.default.removeItem(at: tmpA) }
        let vs = Double(size(v)), asz = Double(size(a)), all = max(vs + asz, 1)
        let vItag = v["itag"] as? Int, aItag = a["itag"] as? Int
        try await fetch(vu, total: size(v), to: tmpV, fresh: { await self.freshURL(id, itag: vItag) }) { p in self.progress[key] = p * vs / all * 0.95 }
        try await fetch(au, total: size(a), to: tmpA, fresh: { await self.freshURL(id, itag: aItag) }) { p in self.progress[key] = (vs + p * asz) / all * 0.95 }

        // 영상 + 소리를 한 파일로 (다시 인코딩하지 않음)
        let comp = AVMutableComposition()
        let va = AVURLAsset(url: tmpV), aa = AVURLAsset(url: tmpA)
        guard let vt = try await va.loadTracks(withMediaType: .video).first,
              let at = try await aa.loadTracks(withMediaType: .audio).first else { throw Fail(L("영상 파일이 이상해요", "Downloaded file is broken")) }
        let dur = try await va.load(.duration)
        let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        try cv?.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vt, at: .zero)
        let adur = try await aa.load(.duration)
        try ca?.insertTimeRange(CMTimeRange(start: .zero, duration: min(dur, adur)), of: at, at: .zero)
        let name = "\(id).mp4"
        let out = Self.dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: out)
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { throw Fail(L("영상을 합치지 못했어요", "Couldn't save the video")) }
        try await ex.export(to: out, as: .mp4)
        return name
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.waitsForConnectivity = true      // 잠깐 끊겨도 포기하지 않고 연결을 기다린다
        return URLSession(configuration: c)
    }()

    /// 같은 itag 의 새 주소 (주소가 만료됐거나 막혔을 때 다시 받아 온다)
    private func freshURL(_ id: String, itag: Int?) async -> URL? {
        guard let fs = try? await formats(id) else { return nil }
        let f = fs.first { $0["itag"] as? Int == itag } ?? fs.first
        return (f?["url"] as? String).flatMap(URL.init(string:))
    }

    /// 조각씩 받아 파일에 이어 붙인다. 실패하면 기다렸다가 다시, 계속 안 되면 새 주소로 이어서 받는다.
    private func fetch(_ url: URL, total: Int64, to dest: URL, fresh: (() async -> URL?)? = nil,
                       progress: @escaping @MainActor (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: dest)
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let h = try FileHandle(forWritingTo: dest)
        defer { try? h.close() }
        let chunk: Int64 = 4_000_000       // 폰 데이터에서 끊겨도 적게 다시 받도록 작게
        var url = url
        var pos: Int64 = 0
        var lastFail = ""
        while true {
            try Task.checkCancellation()
            let end = total > 0 ? min(pos + chunk, total) - 1 : pos + chunk - 1
            var data = Data()
            var ok = false
            for attempt in 0..<6 {
                try Task.checkCancellation()
                var req = URLRequest(url: url)
                req.setValue("bytes=\(pos)-\(end)", forHTTPHeaderField: "Range")
                do {
                    let (d, r) = try await Self.session.data(for: req)
                    let code = (r as? HTTPURLResponse)?.statusCode ?? 0
                    if code == 206 || code == 200 { data = d; ok = true; break }
                    lastFail = "HTTP \(code)"
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                    lastFail = (error as? URLError).map { "\($0.code.rawValue)" } ?? "오류"
                }
                // 두 번 실패하면 주소가 막힌 것일 수 있어 새 주소로 바꿔 본다
                if attempt == 1, let fresh, let u = await fresh() { url = u }
                try await Task.sleep(for: .seconds(min(1.5 * Double(attempt + 1), 6)))
            }
            try Task.checkCancellation()
            guard ok else { throw Fail(L("다운로드가 끊겼어요 (\(lastFail))", "Download was interrupted (\(lastFail))")) }
            try h.write(contentsOf: data)
            pos += Int64(data.count)
            if total > 0 { progress(Double(pos) / Double(total)) }
            if data.isEmpty || (total > 0 && pos >= total) || (total <= 0 && Int64(data.count) < chunk) { break }
        }
    }
}

import SwiftUI

/// 노래 메뉴 안 다운로드 항목
struct DownloadMenuItems: View {
    let track: Track
    var body: some View {
        let d = Downloads.shared
        Group {
            if d.has(track, .audio) {
                Button(role: .destructive) { d.remove(track, .audio) } label: { Label(L("다운로드한 노래 삭제", "Remove Downloaded Song"), systemImage: "trash") }
            } else if d.isBusy(track, .audio) {
                Label(L("노래 받는 중…", "Downloading Song…"), systemImage: "arrow.down.circle.dotted")
            } else {
                Button { d.download(track, .audio) } label: { Label(L("노래 다운로드", "Download Song"), systemImage: "arrow.down.circle") }
            }
            if d.has(track, .audio) {
                Button { WatchBridge.shared.sendToWatch(track) } label: { Label(L("애플워치로 보내기", "Send to Apple Watch"), systemImage: "applewatch") }
            }
            if !track.id.hasPrefix("sp:") {
                if d.has(track, .video) {
                    Button(role: .destructive) { d.remove(track, .video) } label: { Label(L("다운로드한 동영상 삭제", "Remove Downloaded Video"), systemImage: "trash") }
                } else if !d.isBusy(track, .video) {
                    Button { d.download(track, .video) } label: { Label(L("동영상 다운로드", "Download Video"), systemImage: "arrow.down.to.line") }
                }
            }
        }
    }
}

/// 영상 화면의 다운로드 버튼 (진행률 표시)
struct DownloadPill: View {
    let track: Track
    let kind: Downloads.Kind
    var body: some View {
        let d = Downloads.shared
        let p = d.progress[kind.rawValue + ":" + track.id]
        let done = d.has(track, kind)
        let name = kind == .video ? L("동영상 저장", "Save Video") : L("노래 저장", "Save Song")
        Button { if !done, p == nil { d.download(track, kind) } } label: {
            HStack(spacing: 6) {
                Image(systemName: done ? "checkmark.circle.fill" : kind == .video ? "arrow.down.to.line" : "arrow.down.circle")
                Text(p.map { "\(Int($0 * 100))%" } ?? (done ? L("저장됨", "Saved") : name))
            }
            .font(.system(size: 14, weight: .medium)).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8).background(Color.ytChip, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 받는 중인 항목: 썸네일 + 제목 + 진행 막대와 퍼센트
struct DownloadingRows: View {
    let kind: Downloads.Kind
    var body: some View {
        let d = Downloads.shared
        ForEach(d.pending.filter { $0.kind == kind }) { p in
            let v = d.progress[p.key] ?? 0
            HStack(alignment: .top, spacing: 12) {
                AsyncImage(url: p.track.fallbackThumbnailURL) { i in i.resizable().scaledToFill() } placeholder: { Color.ytChip }
                    .frame(width: 140, height: 79).clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay { Color.black.opacity(0.35).clipShape(RoundedRectangle(cornerRadius: 8)) }
                    .overlay { ProgressView().tint(.white).opacity(v < 0.01 ? 1 : 0) }
                VStack(alignment: .leading, spacing: 6) {
                    Text(p.track.title).font(.system(size: 14, weight: .medium)).lineLimit(2).foregroundStyle(.white)
                    ProgressView(value: min(1, max(0, v))).tint(Color.ytRed)
                    Text(v < 0.01 ? L("준비 중…", "Preparing…") : L("받는 중 \(Int(v * 100))%", "Downloading \(Int(v * 100))%"))
                        .font(.system(size: 12)).foregroundStyle(Color.ytGray)
                }
                Spacer(minLength: 0)
                Button { d.cancel(p.key) } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 36, height: 36).background(Color.ytChip, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("다운로드 취소", "Cancel download"))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }
}

/// 보관함 › 다운로드한 동영상
struct DownloadedVideosView: View {
    @State private var watching: WatchItem?
    var body: some View {
        let d = Downloads.shared
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if d.videos.isEmpty, !d.pending.contains(where: { $0.kind == .video }) {
                    Text(L("다운로드한 동영상이 없어요", "No downloaded videos")).foregroundStyle(Color.ytGray).frame(maxWidth: .infinity).padding(40)
                }
                DownloadingRows(kind: .video)
                // 아이패드는 칸을 나눠 작게 (한 줄에 화면 가득 나오던 것을 줄인다)
                VideoGrid {
                    ForEach(d.videos) { t in
                        VideoCard(track: t, onTap: { watching = WatchItem(track: t, list: d.videos) })
                            .contextMenu {
                                if let u = d.localURL(t.id, .video) {
                                    ShareLink(item: u) { Label(L("사진·파일에 저장", "Save to Photos / Files"), systemImage: "square.and.arrow.up") }
                                }
                                Button(role: .destructive) { d.remove(t, .video) } label: { Label(L("삭제", "Delete"), systemImage: "trash") }
                            }
                    }
                }
                Color.clear.frame(height: 80)
            }
        }
        .background(Color.ytBG.ignoresSafeArea())
        .navigationTitle(L("다운로드한 동영상", "Downloaded Videos"))
        .watchOverlay($watching)
    }
}
