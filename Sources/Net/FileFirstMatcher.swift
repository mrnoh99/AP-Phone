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
        /// 같은 곡이 여러 곳에 있을 때 먼저 쓸 순서: 0 이 기기에 붙은 외장하드·폴더, 1 서버
        var rank = 1
    }

    /// 파일 이름의 낱말 → 그 낱말이 든 파일 번호. 곡마다 파일 전체를 훑지 않게 한다.
    struct Index {
        let files: [File]
        private let postings: [String: [Int]]

        init(_ files: [File]) {
            self.files = files
            var p: [String: [Int]] = [:]
            for (i, f) in files.enumerated() {
                for t in f.nameTokens { p[t, default: []].append(i) }
            }
            postings = p
        }

        /// 이름에 이 낱말이 모두 든 파일. 가장 드문 낱말의 파일만 살펴본다.
        func files(containing words: [String]) -> [File] {
            var rarest: [Int]?
            for w in words {
                guard let list = postings[w] else { return [] }
                if rarest == nil || list.count < rarest!.count { rarest = list }
            }
            return (rarest ?? []).map { files[$0] }.filter { f in words.allSatisfy { f.nameTokens.contains($0) } }
        }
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
    static func buildIndex(sourceID: String, entries: [String: [FileItem]], rank: Int = 1, into out: inout [File]) {
        for (_, items) in entries {
            for item in items where item.kind == .audio {
                let ext = (item.name as NSString).pathExtension.lowercased()
                guard audioExt.contains(ext) else { continue }
                let base = sub(trackNo, (item.name as NSString).deletingPathExtension, "")
                out.append(File(sourceID: sourceID, path: item.path, name: item.name,
                                nameTokens: Set(tokens(base)), pathTokens: Set(tokens(item.path)), rank: rank))
            }
        }
    }

    /// 서버 맨 위 폴더를 뺀 나머지 경로. 집·학교 거울 서버는 맨 위 폴더만 다르다.
    static func mirrorKey(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3 else { return nil }
        return parts.dropFirst().joined(separator: "/")
    }

    /// 서로 다른 소스에 있는 같은 곡의 사본인가: 맨 위 폴더만 다르거나, 끝의 "아티스트/앨범/파일"(짧으면 "앨범/파일")이 같다.
    /// 외장하드는 NAS 보다 위 폴더가 얕거나 깊을 수 있어 뒤쪽을 견준다.
    static func isCopy(_ a: String, _ b: String) -> Bool {
        if let x = mirrorKey(a), x == mirrorKey(b) { return true }
        let p = a.lowercased().split(separator: "/"), q = b.lowercased().split(separator: "/")
        let n = min(3, p.count, q.count)
        return n >= 2 && p.suffix(n).elementsEqual(q.suffix(n))
    }

    static func match(title: String, artist: String?, in files: [File], margin: Double = 0.05,
                      usable: (File) -> Bool = { _ in true }) -> Result {
        match(title: title, artist: artist, in: Index(files), margin: margin, usable: usable)
    }

    /// `usable`: 이 파일을 지금 재생할 수 있는가(서버에 닿거나 받아 둔 복사본이 있음). 아니면 후보에서 뺀다.
    static func match(title: String, artist: String?, in index: Index, margin: Double = 0.05,
                      usable: (File) -> Bool = { _ in true }) -> Result {
        let tt = tokens(title)
        guard !tt.isEmpty else { return Result(status: .missing, candidates: []) }
        let at = artist.map(tokens) ?? []
        var cands: [(Double, File)] = []
        for f in index.files(containing: tt) {   // 제목의 낱말이 모두 이름에 있는 파일만
            let a = at.isEmpty ? 1.0 : Double(at.filter { f.pathTokens.contains($0) }.count) / Double(at.count)
            if !at.isEmpty && a < 0.5 { continue }
            guard usable(f) else { continue }
            cands.append((0.7 + 0.3 * a, f))
        }
        guard !cands.isEmpty else { return Result(status: .missing, candidates: []) }
        cands.sort { $0.0 > $1.0 }
        let top = cands[0].0
        // 사본이 여럿이면 이 기기에 붙은 것을 먼저 쓴다(와이파이를 타지 않는다)
        let close = cands.filter { top - $0.0 <= margin }.sorted {
            if $0.1.rank != $1.1.rank { return $0.1.rank < $1.1.rank }
            return $0.0 != $1.0 ? $0.0 > $1.0 : $0.1.path < $1.1.path
        }
        var kept: [File] = []
        for c in close {
            if kept.contains(where: { $0.sourceID != c.1.sourceID && isCopy($0.path, c.1.path) }) { continue }
            kept.append(c.1)
        }
        let shown = close.prefix(5).map { Candidate(sourceID: $0.1.sourceID, path: $0.1.path, name: $0.1.name) }
        return Result(status: kept.count == 1 ? .found : .ambiguous, candidates: Array(shown))
    }
}
