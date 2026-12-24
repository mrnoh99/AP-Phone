import Foundation

/// 앱이 관리하는 재생 대기열의 규칙 — 순수 로직(단위 테스트 대상).
/// 플레이어(기록·무효화)와 리모컨(다음 곡·남은 곡 표시)이 같은 규칙을 쓴다.
enum QueueLogic {
    static let storePrefix = "store:"

    /// 지금 재생 중인 곡. 라이브러리 곡은 itemID(persistentID), 스트리밍 곡은 storeID 로 식별한다.
    struct Current: Equatable {
        var itemID: String?
        var storeID: String?

        /// 무슨 곡인지 아는지(불러오는 중이면 번호가 비어 있거나 0)
        var isKnown: Bool {
            [itemID, storeID].contains { id in id.map { !$0.isEmpty && $0 != "0" } ?? false }
        }

        /// 같은 곡을 가리키는지(보관함 번호나 곡 ID 가운데 하나라도 같으면)
        func isSame(as other: Current) -> Bool {
            func same(_ a: String?, _ b: String?) -> Bool { a != nil && a == b && a != "0" && a != "" }
            return same(itemID, other.itemID) || same(storeID, other.storeID)
        }

        /// 대기열 항목 ID 가 지금 곡인지
        func matches(_ entryID: String) -> Bool {
            if let itemID, itemID == entryID { return true }
            if let storeID, QueueLogic.storePrefix + storeID == entryID { return true }
            return false
        }
    }

    /// 지금 곡의 위치. 기록에 없으면 nil.
    static func index(of cur: Current, in entries: [QueueEntry]) -> Int? {
        entries.firstIndex { cur.matches($0.id) }
    }

    /// 지금 곡부터 남은 항목. 지금 곡이 기록에 없으면(다른 재생 중) 빈 배열 — 낡은 큐를 보여주지 않는다.
    static func upcoming(_ entries: [QueueEntry], cur: Current) -> [QueueEntry] {
        guard let i = index(of: cur, in: entries) else { return [] }
        return Array(entries[i...])
    }

    /// 지금 곡 다음 항목
    static func next(_ entries: [QueueEntry], cur: Current) -> QueueEntry? {
        guard let i = index(of: cur, in: entries), i + 1 < entries.count else { return nil }
        return entries[i + 1]
    }

    /// 같은 곡이 대기열에 두 번 있을 때, 이미 지나간 앞쪽 것을 (그 앞의 들은 곡들과 함께) 뺀 결과. `last` 는 방금까지 듣던 곡.
    /// 위치는 '처음 나오는 같은 곡'으로 찾으므로, 빼지 않으면 뒤쪽 것이 재생될 때 이미 들은 곡들이 남은 곡으로 되살아난다.
    /// 바로 앞 곡으로 되돌아간 것이면(뒤쪽 것이 바로 다음이 아닌 한) 그대로 둔다.
    static func droppingPassedCopy(_ entries: [QueueEntry], last: String, cur: Current) -> [QueueEntry] {
        guard let first = index(of: cur, in: entries),
              let from = entries.firstIndex(where: { $0.id == last }), first < from,
              let later = entries[(from + 1)...].firstIndex(where: { cur.matches($0.id) }) else { return entries }
        if later != from + 1, first == from - 1 { return entries }
        return Array(entries[(first + 1)...])
    }

    /// 앱이 만들지 않은 재생(직접 다른 곡 재생)으로 바뀌어 기록이 낡았는지.
    /// 큐를 만든 직후에는 이전 곡이 잠깐 남아 있을 수 있어 grace 초 동안은 판단을 미룬다.
    static func isForeign(entries: [QueueEntry], cur: Current, age: TimeInterval, grace: TimeInterval = 4) -> Bool {
        guard !entries.isEmpty, age > grace else { return false }
        // 곡을 불러오는 중이라 무슨 곡인지 아직 모르면 판단하지 않는다(멀쩡한 대기열을 지우지 않게)
        guard cur.isKnown else { return false }
        return index(of: cur, in: entries) == nil
    }

    /// 대기열 편집(순서 변경·삭제) 적용. `order` 는 '지금 곡부터 남은 항목'의 새 순서(ID).
    /// 지금 곡 앞(이미 들은 곡)은 그대로 두고, 지금 곡은 항상 맨 앞에 둔다. 목록에 없는 ID 는 무시하고,
    /// 같은 곡이 두 번 있어도 개수만큼 유지한다. 지금 곡이 기록에 없으면 nil.
    static func applying(order: [String], to entries: [QueueEntry], cur: Current) -> [QueueEntry]? {
        guard let i = index(of: cur, in: entries) else { return nil }
        let prefix = Array(entries[..<i])
        let currentEntry = entries[i]
        var pool = Array(entries[(i + 1)...])
        var upcoming: [QueueEntry] = []
        var skippedCurrent = false
        for id in order {
            if !skippedCurrent, id == currentEntry.id { skippedCurrent = true; continue }   // 지금 곡은 아래에서 맨 앞에 둔다
            guard let k = pool.firstIndex(where: { $0.id == id }) else { continue }
            upcoming.append(pool.remove(at: k))
        }
        return prefix + [currentEntry] + upcoming
    }

    // MARK: - 재생 흐름 규칙(재생한 곡 · 이전 곡 · 탭 재생 · 편집 적용)

    /// 재생한 곡 목록에 보관하는 최대 곡 수
    static let historyCap = 300

    /// 곡이 바뀌었을 때 직전 곡(last)을 재생한 곡 목록에 쌓은 결과.
    /// 같은 곡이 이어지거나(last 와 new 가 같음) 이미 마지막으로 기록된 곡이면 그대로 둔다. 오래된 것부터 cap 개만 남긴다.
    static func pushingHistory(_ history: [QueueEntry], last: QueueEntry?, new: QueueEntry, cap: Int = historyCap) -> [QueueEntry] {
        guard let last, last.id != new.id else { return history }
        return adding(last, to: history, cap: cap)
    }

    /// 듣던 곡을 재생한 곡 목록에 넣은 결과. 이미 마지막으로 기록된 곡이면 그대로 둔다.
    static func adding(_ entry: QueueEntry, to history: [QueueEntry], cap: Int = historyCap) -> [QueueEntry] {
        guard history.last?.id != entry.id else { return history }
        var h = history
        h.append(entry)
        if h.count > cap { h.removeFirst(h.count - cap) }
        return h
    }

    /// 이전 곡 버튼으로 거슬러 올라간 결과: 재생할 큐(되돌아간 곡 + 지금 곡부터 이어진 기존 대기열)와 줄어든 재생한 곡 목록.
    /// 재생한 곡이 없으면 nil.
    struct SteppedBack: Equatable {
        var entries: [QueueEntry]
        var history: [QueueEntry]
    }

    static func steppingBack(history: [QueueEntry], queue: [QueueEntry], cur: Current) -> SteppedBack? {
        guard let previous = history.last else { return nil }
        var rest: [QueueEntry] = []
        if let idx = index(of: cur, in: queue) { rest = Array(queue[idx...]) }
        return SteppedBack(entries: [previous] + rest, history: Array(history.dropLast()))
    }

    /// 막 떠난 곡이 뒤늦게 다시 알려 온 것인지(재생한 곡에 쌓으면 안 된다). 곡 번호가 없는 알림은 무슨 곡인지 몰라 함께 거른다.
    static func isLeavingEcho(_ cur: Current, leaving: Current?, until: Date, now: Date) -> Bool {
        guard let leaving, now < until else { return false }
        return !cur.isKnown || cur.isSame(as: leaving)
    }

    enum StepBackWay: Equatable { case rebuild, insert }

    /// 이전 곡으로 갈 때 시스템 큐를 새로 만들어도 되는지(rebuild), 지금 곡 옆에 끼워 넣어야 하는지(insert).
    /// 뒤에 이어질 곡을 다 알지 못하는데 큐를 새로 만들면, 되돌아간 한 곡만 남아 '다음 곡'이 갈 곳이 없어진다.
    static func stepBackWay(queue: [QueueEntry], cur: Current, tailUnknown: Bool) -> StepBackWay {
        guard cur.isKnown else { return .rebuild }   // 재생 중인 곡이 없다 — 잃을 큐도 없다
        return tailUnknown || index(of: cur, in: queue) == nil ? .insert : .rebuild
    }

    /// 재생한 곡 목록에서 index 번째부터를 다시 재생하려고 대기열 맨 앞으로 옮길 때 남는 목록.
    /// 요청을 만든 화면의 목록과 플레이어의 목록이 어긋났을 수 있어, 그 번호의 곡이 firstID 와 같을 때만 자른다(아니면 그대로).
    static func trimmingHistory(_ history: [QueueEntry], from index: Int, firstID: String) -> [QueueEntry] {
        guard index >= 0, index < history.count, history[index].id == firstID else { return history }
        return Array(history[..<index])
    }

    /// 곡 탭 재생(keepQueue): 새 곡들을 지금 곡 자리에 넣고, 아직 재생하지 않은 곡들을 그 뒤에 그대로 잇는다.
    /// 듣던 곡은 다시 넣지 않는다('재생한 곡'으로 간다) — 넣으면 '다음 곡'을 눌렀을 때 방금 듣던 곡이 또 나온다.
    /// 지금 곡을 대기열에서 못 찾으면 새 곡들만.
    static func keepingQueue(new: [QueueEntry], existing: [QueueEntry], cur: Current) -> [QueueEntry] {
        guard let idx = index(of: cur, in: existing) else { return new }
        return new + Array(existing[(idx + 1)...])
    }

    /// 보류된 편집을 곡이 넘어갈 때 적용할 때 쓰는, 기준 곡(anchor) 뒤에 남은 항목.
    /// 기준 곡이 큐에 없으면 nil, 남은 곡이 없으면 빈 배열(= 재생을 멈춰야 함).
    static func entriesAfter(anchor: String, in queue: [QueueEntry]) -> [QueueEntry]? {
        guard let ai = queue.firstIndex(where: { $0.id == anchor }) else { return nil }
        return Array(queue[(ai + 1)...])
    }

    /// 플레이리스트로 저장할 곡들: (재생한 곡) + 지금 곡부터 남은 대기열. 지금 곡이 큐에 없으면 재생한 곡만(포함 시).
    static func playlistEntries(history: [QueueEntry], queue: [QueueEntry], cur: Current, includeHistory: Bool) -> [QueueEntry] {
        (includeHistory ? history : []) + upcoming(queue, cur: cur)
    }

    /// 다음에 재생 = 지금 곡 바로 뒤, 맨 뒤 = 끝.
    /// 앱이 큐를 모르는 상태(기록 없음)에서 지금 곡이 있으면 그 곡만 시드로 시작한다.
    /// 기록은 있는데 지금 곡을 못 찾으면 '다음에 재생'도 끝에 붙인다.
    static func inserting(_ entry: QueueEntry, into entries: [QueueEntry], next: Bool,
                          cur: Current, seed: QueueEntry?) -> [QueueEntry] {
        var q = entries
        var idx = index(of: cur, in: q)
        if idx == nil, q.isEmpty, let seed {
            q = [seed]
            idx = 0
        }
        if next, let idx { q.insert(entry, at: idx + 1) } else { q.append(entry) }
        return q
    }
}

/// 대기열을 저장할 플레이리스트의 이름 규칙
enum PlaylistNaming {
    static let maxLength = 80

    /// 기본 이름: "대기열 2026-12-05 21:30"
    static func defaultName(for date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return "대기열 " + f.string(from: date)
    }

    /// 앞뒤 공백을 지우고 너무 길면 자른다. 비어 있으면 fallback.
    static func sanitized(_ raw: String, fallback: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return fallback }
        return String(t.prefix(maxLength))
    }
}
