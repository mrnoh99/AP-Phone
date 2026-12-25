import Foundation

/// The iTunes Search API's album search, used for covers and album details.
enum ITunesSearch {
    /// Characters left as they are in a query value: everything a query allows except
    /// those that would end the value or change it ("&", "=", "#", and "+", which the
    /// server reads as a space). "Simon & Garfunkel" otherwise searches for "Simon ".
    static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+#")
        return set
    }()

    /// The URL that searches albums for `term`, best match first.
    static func albumSearchURL(term: String, limit: Int = 1) -> URL? {
        guard let encoded = term.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else { return nil }
        // 기기 지역의 스토어에서 찾는다: 지역이 없으면 미국 스토어라 한국 가수 이름이 영어("IU")로 와서 태그("아이유")와 맞지 않았다
        let country = Locale.current.region?.identifier.lowercased().addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        let store = country.map { "&country=\($0)" } ?? ""
        return URL(string: "https://itunes.apple.com/search?media=music&entity=album&limit=\(limit)\(store)&term=\(encoded)")
    }

    /// 검색 결과(JSON 의 results) 가운데 찾던 앨범과 제목·아티스트가 맞는 것
    static func bestAlbum(_ results: [[String: Any]], album: String, artist: String?) -> [String: Any]? {
        AlbumMatch.best(results, album: album, artist: artist,
                        title: { $0["collectionName"] as? String ?? "" },
                        artistName: { $0["artistName"] as? String ?? "" })
    }
}

/// 온라인 검색 결과가 찾던 앨범이 맞는지 가린다. 전에는 첫 번째 결과를 확인 없이 써서, 비슷한 이름의 다른 앨범
/// (흔한 클래식 제목, "CD1" 같은 폴더 이름) 표지가 자꾸 들어왔다. 맞는 것이 없으면 틀린 그림 대신 그림 없이 둔다.
enum AlbumMatch {
    /// 비교용으로 다듬은 낱말들: 대소문자·악센트 무시, 괄호 안(에디션·리마스터 표기)과 구두점 제거.
    static func words(_ s: String) -> [String] {
        var t = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        t = t.replacingOccurrences(of: "[\\(\\[][^\\)\\]]*[\\)\\]]", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: "&", with: " and ")
        t = t.replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ", options: .regularExpression)
        return t.split(separator: " ").map(String.init).filter { !$0.isEmpty }
    }

    /// 앨범 제목이 얼마나 같은지(0...1). 다듬은 제목이 같으면 1, 한쪽이 다른 쪽을 품으면 0.85, 아니면 낱말이 겹치는 정도.
    static func titleScore(wanted: String, candidate: String) -> Double {
        let a = words(wanted).filter { $0 != "the" }, b = words(candidate).filter { $0 != "the" }
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let ja = a.joined(separator: " "), jb = b.joined(separator: " ")
        if ja == jb { return 1 }
        // 한쪽이 다른 쪽을 통째로 품으면(에디션 표기 등) 거의 같다. 다만 한 낱말짜리는 아무 제목에나 들어 있을 수 있어 뺀다.
        if min(a.count, b.count) >= 2, (" " + jb + " ").contains(" " + ja + " ") || (" " + ja + " ").contains(" " + jb + " ") { return 0.85 }
        let sa = Set(a), sb = Set(b)
        return Double(sa.intersection(sb).count) / Double(sa.union(sb).count)
    }

    /// 아티스트가 같은 사람(들)인지: 흔한 낱말(orchestra, the 등)을 뺀 이름 낱말이 하나라도 겹치면 같다고 본다.
    /// ("Berliner Philharmoniker, Karajan" ↔ "Herbert von Karajan & Berliner Philharmoniker")
    static func artistMatches(wanted: String, candidate: String) -> Bool {
        let common: Set<String> = ["the", "and", "of", "orchestra", "philharmonic", "symphony", "ensemble",
                                   "quartet", "trio", "choir", "chorus", "band", "feat", "with", "von", "van", "de"]
        let a = Set(words(wanted)).subtracting(common), b = Set(words(candidate)).subtracting(common)
        guard !a.isEmpty, !b.isEmpty else { return true }   // 비교할 이름이 없으면 막지 않는다
        return !a.isDisjoint(with: b)
    }

    /// 후보들 가운데 찾던 앨범과 맞는 것. 아티스트를 알면 아티스트도 맞아야 하고, 모르면 제목이 더 엄격히 같아야 한다.
    static func best<T>(_ candidates: [T], album: String, artist: String?,
                        title: (T) -> String, artistName: (T) -> String) -> T? {
        let knownArtist = artist.map { !words($0).isEmpty } ?? false
        var pick: (item: T, score: Double)?
        for c in candidates {
            let score = titleScore(wanted: album, candidate: title(c))
            // 두 이름이 다른 글자(한글 ↔ 로마자)로 적혀 있으면 비교할 수 없다: 아티스트를 모를 때처럼 제목만 엄격히 본다
            if knownArtist, sameScript(artist!, artistName(c)) {
                guard score >= 0.6, artistMatches(wanted: artist!, candidate: artistName(c)) else { continue }
            } else {
                guard score >= 0.85 else { continue }
            }
            if score > (pick?.score ?? -1) { pick = (c, score) }
        }
        return pick?.item
    }

    /// 두 이름이 같은 글자로 적혔는지(라틴 문자만 쓰는지가 같은지). 이름이 비면 같다고 본다.
    static func sameScript(_ a: String, _ b: String) -> Bool {
        func latinOnly(_ s: String) -> Bool? {
            let letters = s.unicodeScalars.filter { CharacterSet.letters.contains($0) }
            guard !letters.isEmpty else { return nil }
            return letters.allSatisfy { $0.value < 0x0250 }   // 기본 라틴 + 라틴 확장(악센트 포함)
        }
        guard let la = latinOnly(a), let lb = latinOnly(b) else { return true }
        return la == lb
    }

    /// 폴더로 검색할 앨범 이름과 아티스트. "CD1"·"Disc 2" 같은 폴더는 한 단계 위 폴더 이름을 쓰고,
    /// "아티스트 - 앨범" 모양은 둘로 나눈다(앞이 연도면 앨범만 쓴다).
    static func query(forFolder folder: String) -> (album: String, artist: String?) {
        var name = (folder as NSString).lastPathComponent
        if isDiscFolder(name) {
            let parent = ((folder as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if !parent.isEmpty { name = parent }
        }
        let parts = name.components(separatedBy: " - ")
        if parts.count >= 2 {
            let left = parts[0].trimmingCharacters(in: .whitespaces)
            let right = parts.dropFirst().joined(separator: " - ").trimmingCharacters(in: .whitespaces)
            if !right.isEmpty {
                if left.range(of: "^\\d{4}$", options: .regularExpression) != nil { return (right, nil) }
                if !left.isEmpty { return (right, left) }
            }
        }
        return (name, nil)
    }

    /// "CD1", "CD 2", "Disc 1", "Disk2", "디스크 1" 처럼 디스크 번호만 있는 폴더 이름인지
    static func isDiscFolder(_ name: String) -> Bool {
        name.range(of: "^\\s*(cd|disc|disk|디스크)\\s*\\d+\\s*$", options: [.regularExpression, .caseInsensitive]) != nil
    }
}
