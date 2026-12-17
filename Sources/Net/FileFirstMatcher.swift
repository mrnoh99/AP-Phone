import Foundation

/// Apple Music 곡과 같은 곡이 NAS 파일로 있는지 본체가 저장해 둔 폴더 목록에서 찾는다(파일이 음질이 더 좋다).
/// 파일 이름·경로만 쓰며 서버에 묻지 않는다. 규칙은 tools/muse-bridge/matcher.py 와 같다.
enum FileFirstMatcher {
    struct File: Hashable {
        var sourceID: String
        var path: String
        var name: String
        var nameTokens: Set<String>
        var pathTokens: Set<String>
    }

    struct Candidate: Hashable {
        var sourceID: String
        var path: String
        var name: String
    }

    enum Status: String { case found, ambiguous, missing }

    struct Result {
        var status: Status
        var candidates: [Candidate]
    }

    /// MP3 는 음질 우선의 대상이 아니라서 뺐다
    private static let audioExt: Set<String> = ["flac", "wav", "aif", "aiff", "alac", "m4a", "aac", "ogg", "opus", "wv", "ape", "dsf", "dff"]
    private static let brackets = try! NSRegularExpression(pattern: "[\\[\\(].*?[\\]\\)]")
    private static let junk = try! NSRegularExpression(pattern: "[^0-9a-z가-힣ぁ-ヿ一-鿿 ]+")
    private static let trackNo = try! NSRegularExpression(pattern: "^\\s*\\d{1,3}\\s*[.\\-_)]*\\s*")

    private static func sub(_ re: NSRegularExpression, _ s: String, _ with: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: with)
    }

    static func tokens(_ text: String) -> [String] {
        var t = text.precomposedStringWithCompatibilityMapping.lowercased()
        t = sub(brackets, t, " ")
        t = sub(junk, t, " ")
        return t.split(separator: " ").map(String.init)
    }

    /// 저장된 폴더 목록(경로 → 항목)에서 오디오 파일만 모아 비교용 토큰을 붙인다.
    static func buildIndex(sourceID: String, entries: [String: [FileItem]], into out: inout [File]) {
        for (_, items) in entries {
            for item in items where item.kind == .audio {
                let ext = (item.name as NSString).pathExtension.lowercased()
                guard audioExt.contains(ext) else { continue }
                let base = sub(trackNo, (item.name as NSString).deletingPathExtension, "")
                out.append(File(sourceID: sourceID, path: item.path, name: item.name,
                                nameTokens: Set(tokens(base)), pathTokens: Set(tokens(item.path))))
            }
        }
    }

    /// 서버 맨 위 폴더를 뺀 나머지 경로. 집·학교 거울 서버는 맨 위 폴더만 다르다.
    static func mirrorKey(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3 else { return nil }
        return parts.dropFirst().joined(separator: "/")
    }

    /// `usable`: 이 파일을 지금 재생할 수 있는가(서버에 닿거나 받아 둔 복사본이 있음). 아니면 후보에서 뺀다.
    static func match(title: String, artist: String?, in index: [File], margin: Double = 0.05,
                      usable: (File) -> Bool = { _ in true }) -> Result {
        let tt = tokens(title)
        guard !tt.isEmpty else { return Result(status: .missing, candidates: []) }
        let at = artist.map(tokens) ?? []
        var cands: [(Double, File)] = []
        for f in index {
            let cover = Double(tt.filter { f.nameTokens.contains($0) }.count) / Double(tt.count)
            if cover < 0.99 { continue }
            let a = at.isEmpty ? 1.0 : Double(at.filter { f.pathTokens.contains($0) }.count) / Double(at.count)
            if !at.isEmpty && a < 0.5 { continue }
            guard usable(f) else { continue }
            cands.append((0.7 * cover + 0.3 * a, f))
        }
        guard !cands.isEmpty else { return Result(status: .missing, candidates: []) }
        cands.sort { $0.0 > $1.0 }
        let top = cands[0].0
        let close = cands.filter { top - $0.0 <= margin }
        var kept: [(String?, String)] = []
        for c in close {
            let rest = mirrorKey(c.1.path)
            if let rest, kept.contains(where: { $0.0 == rest && $0.1 != c.1.sourceID }) { continue }
            kept.append((rest, c.1.sourceID))
        }
        let shown = close.prefix(5).map { Candidate(sourceID: $0.1.sourceID, path: $0.1.path, name: $0.1.name) }
        return Result(status: kept.count == 1 ? .found : .ambiguous, candidates: Array(shown))
    }
}
