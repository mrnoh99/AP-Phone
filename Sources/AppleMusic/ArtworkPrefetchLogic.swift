import Foundation

/// 앨범아트를 곡이 바뀌기 전에 준비할 때 쓰는 규칙 — 순수 로직(단위 테스트 대상).
enum ArtworkPrefetchLogic {
    /// 같은 앨범의 곡끼리 아트를 나눠 쓰기 위한 열쇠. 앨범 이름을 모르면 nil(나눠 쓰지 않는다).
    static func albumKey(artist: String, album: String) -> String? {
        guard !album.isEmpty else { return nil }
        return "\(artist)|\(album)".lowercased()
    }

    /// 카탈로그에서 찾은 앨범이 재생 중인 앨범과 같은 것인지. 다른 앨범(모음집 등)의 아트를 앨범 전체에 퍼뜨리지 않는다.
    /// "앨범" 과 "앨범 (Remastered)" 처럼 한쪽이 다른 쪽을 포함하면 같은 것으로 본다.
    static func sameAlbum(_ a: String?, _ b: String) -> Bool {
        guard let a = a?.lowercased(), !a.isEmpty, !b.isEmpty else { return false }
        let b = b.lowercased()
        return a == b || a.contains(b) || b.contains(a)
    }

    /// 다른 소스가 말하는 곡의 아트를 지금 곡에 빌려 써도 되는지.
    /// 곡이 막 바뀌면 시스템 '지금 재생 중'은 몇 초 동안 이전 곡을 가리키므로, 제목이 비슷하거나 같은 앨범일 때만 빌린다.
    static func canBorrowArtwork(title: String, album: String, fromTitle: String, fromAlbum: String) -> Bool {
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let a = norm(title), b = norm(fromTitle)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        if min(a.count, b.count) >= 4, a.hasPrefix(b) || b.hasPrefix(a) { return true }
        let x = norm(album), y = norm(fromAlbum)
        return !x.isEmpty && x == y
    }

    /// 미리 준비할 곡: 다음 두 곡, 그리고 직전 곡(이전 곡 버튼).
    static func targets(upcoming: [QueueEntry], history: [QueueEntry], currentID: String) -> [QueueEntry] {
        var seen: Set<String> = [currentID]
        return (Array(upcoming.prefix(2)) + history.reversed().filter { $0.id != currentID }.prefix(1))
            .filter { seen.insert($0.id).inserted }
    }
}
