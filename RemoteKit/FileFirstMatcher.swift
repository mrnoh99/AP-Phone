import Foundation

/// Apple Music 곡과 같은 곡이 NAS 파일로 있는지 찾는다(파일이 음질이 더 좋다).
/// 본체가 저장해 둔 폴더 목록(`fw.listings`)의 파일 이름·경로만 쓴다. 서버에 다시 묻지 않는다.
/// (tools/muse-bridge/matcher.py 와 같은 규칙)
enum FileFirstMatcher {
    struct File: Hashable {
        var sourceID: String
        var path: String
        var name: String
        var nameTokens: Set<String>
        var pathTokens: Set<String>
    }

    struct Candidate: Hashable, Identifiable {
        var sourceID: String
        var path: String
        var name: String
        var score: Double
        var id: String { sourceID + "\n" + path }
    }

    enum Status: Equatable { case found, ambiguous, missing }

    struct Result {
        var status: Status
        var candidates: [Candidate]
    }

    private static let audioExt: Set<String> = ["flac", "wav", "aif", "aiff", "alac", "m4a", "mp3", "aac", "ogg", "opus", "wv", "ape", "dsf", "dff"]

    static func norm(_ text: String) -> String {
        var t = text.precomposedStringWithCompatibilityMapping.lowercased()
        t = t.replacingOccurrences(of: "[\\[\\(].*?[\\]\\)]", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "[^0-9a-z가-힣ぁ-ヿ一-鿿 ]+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

    static func tokens(_ text: String) -> [String] {
        norm(text).split(separator: " ").map(String.init)
    }

    /// 저장된 폴더 목록 전체에서 오디오 파일만 모아 비교용 토큰을 붙인다.
    static func buildIndex(listings: [FWRemoteListing]) -> [File] {
        var out: [File] = []
        var seen = Set<String>()
        for l in listings {
            for item in l.items where item.kind == .audio {
                let ext = (item.name as NSString).pathExtension.lowercased()
                guard audioExt.contains(ext) else { continue }
                let key = l.sourceID + "\n" + item.path
                guard seen.insert(key).inserted else { continue }
                var base = (item.name as NSString).deletingPathExtension
                base = base.replacingOccurrences(of: "^\\s*\\d{1,3}\\s*[.\\-_)]*\\s*", with: "", options: .regularExpression)
                out.append(File(sourceID: l.sourceID, path: item.path, name: item.name,
                                nameTokens: Set(tokens(base)), pathTokens: Set(tokens(item.path))))
            }
        }
        return out
    }

    /// 서버 맨 위 폴더를 뺀 나머지 경로. 집·학교 거울 서버는 맨 위 폴더만 다르다.
    static func mirrorKey(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3 else { return nil }
        return parts.dropFirst().joined(separator: "/")
    }

    static func match(title: String, artist: String?, in index: [File], margin: Double = 0.05) -> Result {
        let tt = tokens(title)
        guard !tt.isEmpty else { return Result(status: .missing, candidates: []) }
        let at = artist.map(tokens) ?? []
        var cands: [(Double, File)] = []
        for f in index {
            let cover = Double(tt.filter { f.nameTokens.contains($0) }.count) / Double(tt.count)
            if cover < 0.99 { continue }
            let a = at.isEmpty ? 1.0 : Double(at.filter { f.pathTokens.contains($0) }.count) / Double(at.count)
            if !at.isEmpty && a < 0.5 { continue }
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
        let shown = close.prefix(5).map { Candidate(sourceID: $0.1.sourceID, path: $0.1.path, name: $0.1.name, score: ($0.0 * 100).rounded() / 100) }
        return Result(status: kept.count == 1 ? .found : .ambiguous, candidates: Array(shown))
    }
}
