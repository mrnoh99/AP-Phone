import Foundation

/// Finding a track in the queue when the same track can be in it more than once.
///
/// A track's `id` is its source + path, so two copies of a song share an id; looking one up
/// by id alone always lands on the first copy, which is the wrong one when the second is the
/// one playing (or about to).
enum QueueIndex {
    /// '지금 재생'한 결과: 새 곡들은 지금 곡 바로 뒤, 남은 곡들은 그 뒤. 재생은 새 곡의 첫 곡(start)부터.
    static func playingNow<T>(_ new: [T], in queue: [T], current: Int) -> (queue: [T], start: Int) {
        (Array(queue[...current]) + new + Array(queue[(current + 1)...]), current + 1)
    }

    /// '다음 곡'의 번호. 마지막 곡에서는 `wraps` 일 때만 처음으로 돌아가고, 아니면 nil(갈 곳이 없음).
    static func next(after index: Int, count: Int, wraps: Bool) -> Int? {
        if index + 1 < count { return index + 1 }
        return wraps && count > 1 ? 0 : nil
    }

    /// '이전 곡'의 번호. 첫 곡에서는 `wraps` 일 때만 맨 끝으로 간다.
    static func previous(before index: Int, count: Int, wraps: Bool) -> Int? {
        if index > 0 { return index - 1 }
        return wraps && count > 1 ? count - 1 : nil
    }

    /// 셔플 전 순서에 새 곡을 넣은 결과: 지금 곡 바로 뒤에 넣는다(셔플을 꺼도 남은 곡이 그 뒤에 이어지게). 지금 곡이 없으면 맨 뒤.
    static func inserting(_ new: [Track], after id: String?, in tracks: [Track]) -> [Track] {
        guard let id, let at = tracks.firstIndex(where: { $0.id == id }) else { return tracks + new }
        return Array(tracks[...at]) + new + Array(tracks[(at + 1)...])
    }

    /// The queue position of the track with `id` to use for work on the track that is playing
    /// now: the current position if it holds that track, else the first copy.
    static func ofPlaying(id: String, in ids: [String], current: Int?) -> Int? {
        if let current, ids.indices.contains(current), ids[current] == id { return current }
        return ids.firstIndex(of: id)
    }

    /// Where the track that gapless playback just moved on to sits: the position it was queued
    /// at if that still holds it, else the nearest copy after the current position, else the
    /// first copy anywhere (the queue was edited meanwhile).
    static func ofGaplessNext(id: String, queuedAt: Int, in ids: [String], current: Int?) -> Int? {
        if ids.indices.contains(queuedAt), ids[queuedAt] == id { return queuedAt }
        let after = (current ?? -1) + 1
        if after < ids.count, let found = ids[after...].firstIndex(of: id) { return found }
        return ids.firstIndex(of: id)
    }

    /// Positions a remote sent for a list of `count` items, or nil when any is outside it.
    /// A remote can be showing an older list; using its positions as they are would trap,
    /// so an edit with a stale position is refused whole.
    static func offsets(_ raw: [Int], within count: Int) -> IndexSet? {
        guard !raw.isEmpty, raw.allSatisfy({ (0..<count).contains($0) }) else { return nil }
        return IndexSet(raw)
    }

    /// Where the track a remote picked at `index` is now: there if it still is, else the nearest copy of it.
    /// Without an id (older remotes) the position is taken as it is.
    static func position(_ index: Int, id: String?, in ids: [String]) -> Int? {
        guard let id else { return ids.indices.contains(index) ? index : nil }
        if ids.indices.contains(index), ids[index] == id { return index }
        return ids.indices.filter { ids[$0] == id }.min { abs($0 - index) < abs($1 - index) }
    }

    /// The same for several tracks. Ones no longer in the queue are left out; nil when none is left.
    static func positions(_ raw: [Int], ids wanted: [String]?, in ids: [String]) -> IndexSet? {
        guard let wanted, wanted.count == raw.count else { return offsets(raw, within: ids.count) }
        var out = IndexSet()
        var moved: [(index: Int, id: String)] = []
        for (index, id) in zip(raw, wanted) {
            if ids.indices.contains(index), ids[index] == id { out.insert(index) } else { moved.append((index, id)) }
        }
        for m in moved {
            let copies = ids.indices.filter { ids[$0] == m.id && !out.contains($0) }
            if let nearest = copies.min(by: { abs($0 - m.index) < abs($1 - m.index) }) { out.insert(nearest) }
        }
        return out.isEmpty ? nil : out
    }

    /// Whether moving `offsets` to `destination` fits a list of `count` items.
    static func canMove(_ offsets: IndexSet, to destination: Int, count: Int) -> Bool {
        !offsets.isEmpty && offsets.allSatisfy { (0..<count).contains($0) } && (0...count).contains(destination)
    }
}
