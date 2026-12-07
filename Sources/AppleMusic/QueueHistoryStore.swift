import Foundation

/// 재생한 곡 목록의 저장·복원 — 아이패드 앱을 껐다 켜도 이어지게 한다.
/// UserDefaults 를 주입할 수 있어 단위 테스트에서 별도 저장소로 확인한다.
enum QueueHistoryStore {
    static let key = "queueHistory.v1"

    static func load(from defaults: UserDefaults = .standard) -> [QueueEntry] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([QueueEntry].self, from: data) else { return [] }
        return Array(list.suffix(QueueLogic.historyCap))
    }

    static func save(_ history: [QueueEntry], to defaults: UserDefaults = .standard) {
        let kept = Array(history.suffix(QueueLogic.historyCap))
        if kept.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(kept) { defaults.set(data, forKey: key) }
    }
}

/// 앱이 관리하는 Apple Music 재생 대기열(남은 곡)의 저장 — 앱을 껐다 켜도 대기열 편집(순서·삭제)을 계속할 수 있게 한다.
/// 시스템 큐는 읽을 수 없으므로 앱이 기록해 둔 것만 되살린다. 되살린 큐가 지금 곡과 안 맞으면(그 사이 다른 곡을 틀었음)
/// 기존 규칙(invalidateQueueIfForeign)이 알아서 비운다.
enum ManagedQueueStore {
    static let key = "managedQueue.v1"
    static let cap = 2000

    static func load(from defaults: UserDefaults = .standard) -> [QueueEntry] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([QueueEntry].self, from: data) else { return [] }
        return Array(list.prefix(cap))
    }

    static func save(_ queue: [QueueEntry], to defaults: UserDefaults = .standard) {
        let kept = Array(queue.prefix(cap))
        if kept.isEmpty { defaults.removeObject(forKey: key); return }
        if let data = try? JSONEncoder().encode(kept) { defaults.set(data, forKey: key) }
    }
}
