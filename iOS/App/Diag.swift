import Foundation

/// 재생이 느리거나 실패할 때 원인을 남기는 기록 (앱 문서 폴더의 diag.log, 최근 200KB만 유지)
enum Diag {
    private static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("diag.log")
    private static let q = DispatchQueue(label: "diag")
    private static let f: DateFormatter = { let d = DateFormatter(); d.dateFormat = "MM-dd HH:mm:ss.SSS"; return d }()

    static func log(_ s: String) {
        let line = "\(f.string(from: Date())) \(s)\n"
        print("[Diag] \(s)")
        q.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
                if let n = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, n > 200_000,
                   let d = try? Data(contentsOf: url) { try? d.suffix(100_000).write(to: url) }
            } else { try? Data(line.utf8).write(to: url) }
        }
    }

    /// AVPlayerItem 의 실패 원인을 오류 코드와 함께
    static func describe(_ e: Error?) -> String {
        guard let e = e as NSError? else { return "nil" }
        var s = "\(e.domain) \(e.code) \(e.localizedDescription)"
        if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError { s += " ← \(u.domain) \(u.code) \(u.localizedDescription)" }
        return s
    }
}
