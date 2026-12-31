import Foundation

/// 파일 우선 재생에서 곡마다 무엇을 쓸지 정하는 규칙: 기억해 둔 선택 → 후보가 하나면 그것 → 후보 여럿이면 설정한 우선순위.
enum FileFirstChoices {
    static let preferKey = "apphone.qualityPrefer"        // pcm(기본) / dsd / ask
    private static let memoryKey = "apphone.qualityChoices"
    private static let appleMusic = "-"

    static var prefer: String { UserDefaults.standard.string(forKey: preferKey) ?? "pcm" }

    /// 제목·아티스트에서 괄호와 기호를 뺀 비교용 열쇠
    static func key(title: String, artist: String?) -> String {
        func n(_ s: String) -> String {
            var t = s.precomposedStringWithCompatibilityMapping.lowercased()
            t = t.replacingOccurrences(of: "[\\[\\(].*?[\\]\\)]", with: " ", options: .regularExpression)
            t = t.replacingOccurrences(of: "[^0-9a-z가-힣ぁ-ヿ一-鿿]+", with: "", options: .regularExpression)
            return t
        }
        return n(title) + "|" + n(artist ?? "")
    }

    static func mirrorKey(_ path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count >= 3 ? parts.dropFirst().joined(separator: "/") : path
    }

    /// 같은 곡의 사본인가(본체의 FileFirstMatcher.isCopy 와 같은 규칙). 외장하드와 NAS 는 위 폴더의 깊이가 다를 수 있다.
    static func isCopy(_ a: FWRemoteMatchCandidate, _ b: FWRemoteMatchCandidate) -> Bool {
        if mirrorKey(a.path) == mirrorKey(b.path) { return true }
        guard a.sourceID != b.sourceID else { return false }
        let p = a.path.lowercased().split(separator: "/"), q = b.path.lowercased().split(separator: "/")
        let n = min(3, p.count, q.count)
        return n >= 2 && p.suffix(n).elementsEqual(q.suffix(n))
    }

    private static func isDSD(_ c: FWRemoteMatchCandidate) -> Bool {
        let e = (c.name as NSString).pathExtension.lowercased()
        return e == "dsf" || e == "dff"
    }

    private static func memory() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: memoryKey) as? [String: String] ?? [:]
    }

    /// 사용자가 고른 것을 기억한다(candidate 가 nil 이면 'Apple Music 으로').
    static func remember(title: String, artist: String?, choice: FWRemoteMatchCandidate?) {
        var m = memory()
        if m.count > 5000 { m.removeAll() }
        m[key(title: title, artist: artist)] = choice.map { $0.sourceID + "\n" + $0.path } ?? appleMusic
        UserDefaults.standard.set(m, forKey: memoryKey)
    }

    static func forgetAll() { UserDefaults.standard.removeObject(forKey: memoryKey) }
    static var rememberedCount: Int { memory().count }

    // MARK: Apple Music 원곡 고정(파일을 잘못 찾는 곡·플레이리스트)

    /// 메뉴가 고정 상태를 다시 읽게 하는 번호
    static let pinRevisionKey = "apphone.qualityPinRevision"
    private static let listKey = "apphone.qualityOriginalLists"
    private static let substitutionKey = "apphone.qualitySubstitutions"

    static func isPinned(title: String, artist: String?) -> Bool { memory()[key(title: title, artist: artist)] == appleMusic }

    /// on 이면 이 곡은 늘 Apple Music 원곡, off 면 다시 자동으로 찾는다.
    static func setPinned(_ on: Bool, title: String, artist: String?) {
        var m = memory()
        m[key(title: title, artist: artist)] = on ? appleMusic : nil
        UserDefaults.standard.set(m, forKey: memoryKey)
        bumpPinRevision()
    }

    static func isListPinned(_ id: String) -> Bool { UserDefaults.standard.stringArray(forKey: listKey)?.contains(id) == true }

    static func setListPinned(_ on: Bool, id: String) {
        var lists = Set(UserDefaults.standard.stringArray(forKey: listKey) ?? [])
        if on { lists.insert(id) } else { lists.remove(id) }
        UserDefaults.standard.set(Array(lists), forKey: listKey)
    }

    private static func bumpPinRevision() {
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: pinRevisionKey) + 1, forKey: pinRevisionKey)
    }

    /// 파일로 바꿔 재생한 곡의 원래 Apple Music 곡을 적어 둔다(재생 중에 원곡으로 되돌릴 수 있게).
    static func noteSubstitutions(_ list: [(candidate: FWRemoteMatchCandidate, original: QueueEntry)]) {
        guard !list.isEmpty else { return }
        var m = substitutions()
        if m.count > 3000 { m.removeAll() }
        for item in list {
            m[item.candidate.sourceID + "\n" + item.candidate.path] = try? JSONEncoder().encode(item.original)
        }
        UserDefaults.standard.set(m, forKey: substitutionKey)
    }

    /// 이 파일이 대신하고 있는 Apple Music 곡. 바꿔 재생한 적이 없으면 nil.
    static func original(sourceID: String, path: String) -> QueueEntry? {
        substitutions()[sourceID + "\n" + path].flatMap { try? JSONDecoder().decode(QueueEntry.self, from: $0) }
    }

    private static func substitutions() -> [String: Data] {
        UserDefaults.standard.dictionary(forKey: substitutionKey) as? [String: Data] ?? [:]
    }

    /// 이 곡에 쓸 파일 후보. nil 이면 Apple Music.
    static func resolve(title: String, artist: String?, result: FWRemoteMatchResult, prefer: String? = nil,
                        memory mem: [String: String]? = nil) -> FWRemoteMatchCandidate? {
        guard !result.candidates.isEmpty, result.status != "missing" else { return nil }
        if let saved = (mem ?? memory())[key(title: title, artist: artist)] {
            if saved == appleMusic { return nil }
            let savedPath = saved.split(separator: "\n", maxSplits: 1).last.map(String.init) ?? ""
            if let c = result.candidates.first(where: { $0.sourceID + "\n" + $0.path == saved })
                ?? result.candidates.first(where: { mirrorKey($0.path) == mirrorKey(savedPath) }) { return c }
        }
        if result.status == "found" { return result.candidates.first }
        let pref = prefer ?? Self.prefer
        guard pref != "ask" else { return nil }
        let wanted = result.candidates.filter { pref == "dsd" ? isDSD($0) : !isDSD($0) }
        // 같은 곡의 사본(거울 서버·외장하드)만 남았으면 하나로 본다
        guard let first = wanted.first, wanted.allSatisfy({ isCopy($0, first) }) else { return nil }
        return first
    }
}
