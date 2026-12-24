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

    /// `offsets` 의 항목들을 `destination` 앞으로 옮긴 결과(번호는 옮기기 전 기준).
    static func moving<T>(_ items: [T], from offsets: IndexSet, to destination: Int) -> [T] {
        let kept = items.indices.filter { !offsets.contains($0) }
        var places = kept.filter { $0 < destination }
        places.append(contentsOf: offsets)
        places.append(contentsOf: kept.filter { $0 >= destination })
        return places.map { items[$0] }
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

/// 곡 번호를 모를 때(Mac 은 Music 앱의 지금 곡을 제목으로만 알려 준다) 제목·아티스트로 대기열에서 자리를 찾는다.
enum QueueTitleMatch {
    static func index(title: String, artist: String?, in songs: [(title: String, artist: String?)]) -> Int? {
        func norm(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let title = norm(title), artist = norm(artist)
        guard !title.isEmpty else { return nil }
        let same = songs.indices.filter { norm(songs[$0].title) == title }
        if let exact = same.first(where: { norm(songs[$0].artist) == artist }) { return exact }
        // 아티스트 표기가 다르면(합동 표기 등) 제목이 하나뿐일 때만
        return same.count == 1 ? same[0] : nil
    }
}

/// 셔플한 대기열의 각 자리가 원래 몇 번째였는지. 곡 이름이 아니라 자리로 기억하므로,
/// 같은 곡이 두 번 있거나 셔플 중에 넣고 빼고 옮겨도 셔플을 끄면 정확한 자리로 돌아간다.
struct ShuffleOrder: Equatable {
    private(set) var original: [Int]

    init(count: Int) { original = Array(0..<count) }
    init(original: [Int]) { self.original = original }

    /// 섞은 순서. `first` 는 맨 앞에 둔다(지금 곡).
    static func shuffled(count: Int, first: Int?) -> ShuffleOrder {
        guard let first, (0..<count).contains(first) else { return ShuffleOrder(original: Array(0..<count).shuffled()) }
        return ShuffleOrder(original: [first] + (0..<count).filter { $0 != first }.shuffled())
    }

    /// 원래 순서로 되돌린 목록. 개수가 맞지 않으면 nil.
    func restoring<T>(_ queue: [T]) -> [T]? {
        guard queue.count == original.count else { return nil }
        return original.indices.sorted { original[$0] < original[$1] }.map { queue[$0] }
    }

    /// `position` 자리 바로 뒤에 새 곡 `count` 개: 원래 순서에서도 그 곡 바로 뒤에 놓인다. 그런 자리가 없으면 맨 뒤.
    mutating func insert(_ count: Int, after position: Int) {
        guard original.indices.contains(position) else { append(count); return }
        let base = original[position]
        original = original.map { $0 > base ? $0 + count : $0 }
        original.insert(contentsOf: (base + 1)..<(base + 1 + count), at: position + 1)
    }

    mutating func append(_ count: Int) {
        let end = original.count
        original.append(contentsOf: end..<(end + count))
    }

    mutating func remove(_ offsets: IndexSet) {
        let kept = original.indices.filter { !offsets.contains($0) }.map { original[$0] }
        var rank: [Int: Int] = [:]
        for (i, value) in kept.sorted().enumerated() { rank[value] = i }
        original = kept.map { rank[$0] ?? 0 }
    }

    /// 새 순서의 각 자리에 옛 자리 번호를 담은 `places` 대로 옮긴다.
    mutating func reorder(_ places: [Int]) {
        guard places.count == original.count else { return }
        let before = original
        original = places.map { before[$0] }
    }
}

/// 셔플 버튼(대기열 전체, 파일·Apple Music 이 섞여도 하나로)의 규칙 — 순수 로직(단위 테스트 대상).
/// 켜면 남은 곡을 실제로 섞어 놓고, 끄면 기억해 둔 원래 순서로 되돌린다. 곡은 `key` 로 알아본다.
struct ShuffleMemory: Equatable {
    /// 섞기 전 순서(지금 곡부터)
    var original: [String] = []

    /// 남은 곡을 원래 순서로: 지금 곡 다음부터 끝까지, 그다음 앞쪽에 있던 곡. 기억에 없는 곡(그 사이 끼워 넣은 곡)은 맨 앞에 둔다.
    func restoring<T>(_ items: [T], current: String?, key: (T) -> String) -> [T] {
        let start = current.flatMap { original.firstIndex(of: $0) }
        let base = start.map { $0 + 1 } ?? 0
        var places: [String: [Int]] = [:]
        for step in original.indices {
            let index = (base + step) % original.count
            if index != start { places[original[index], default: []].append(step) }
        }
        var unknown: [T] = []
        var known: [(place: Int, item: T)] = []
        for item in items {
            let k = key(item)
            if let place = places[k]?.first {
                places[k]?.removeFirst()
                known.append((place: place, item: item))
            } else {
                unknown.append(item)
            }
        }
        return unknown + known.sorted { $0.place < $1.place }.map { $0.item }
    }

    /// 지금 곡(`index`) 앞에 있지만 아직 듣지 않은 곡의 자리: 목록 중간부터 재생했을 때 셔플에 함께 넣는다. 들은 곡은 다시 넣지 않는다.
    static func unheard(before index: Int, in keys: [String], heard: [String]) -> IndexSet {
        let heard = Set(heard)
        return IndexSet(keys.indices.filter { $0 < index && !heard.contains(keys[$0]) })
    }

    /// `items` 에서 새로 넣을 곡(`new`)과 같은 곡을 뺀 것
    static func leavingOut<T>(_ new: [T], from items: [T], key: (T) -> String) -> [T] {
        let keys = Set(new.map(key))
        return items.filter { !keys.contains(key($0)) }
    }

    /// 섞은 결과. 곡이 몇 개 안 남아 우연히 원래와 같은 순서가 나오면 다시 섞는다.
    static func mixed<T>(_ items: [T], key: (T) -> String) -> [T] {
        let before = items.map(key)
        guard Set(before).count > 1 else { return items }
        for _ in 0..<20 {
            let out = items.shuffled()
            if out.map(key) != before { return out }
        }
        return Array(items.reversed())
    }

    /// 화면에 보일 셔플 상태. 이 앱이 순서를 아는 대기열에서는 시스템 셔플 값을 보지 않는다 — 예전에 켠 값이 남아 있거나
    /// 끄는 것이 늦게 반영되면 늘 '켜짐'으로 보여, 버튼을 눌러도 끄기만 되풀이하고 다시 섞지 못한다.
    static func isOn(own: Bool, knowsOrder: Bool, system: Bool) -> Bool {
        own || (!knowsOrder && system)
    }

    /// 목록을 새로 재생할 때의 번호 순서: `shuffle` 이면 고른 곡(없으면 아무 곡)부터 섞어서, 아니면 그대로.
    static func startOrder(count: Int, start: Int?, shuffle: Bool) -> [Int] {
        shuffle ? ShuffleOrder.shuffled(count: count, first: start).original : Array(0..<count)
    }
}
