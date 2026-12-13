import Foundation

/// 단독/본체에서 다른 본체로 재생을 넘길 때, 재시작 뒤 리모트가 본체에 연결되면 보낼 대기열.
public enum PendingHandout {
    private static let key = "apphone.pendingHandout.v1"
    private static let maxAge: TimeInterval = 600     // 10분이 지나면 버린다

    struct Payload: Codable {
        var tracks: [DirectTrackRef]
        var index: Int
        var time: TimeInterval
        var savedAt: Date
    }

    public static func save(tracks: [DirectTrackRef], index: Int, time: TimeInterval) {
        guard tracks.indices.contains(index) else { return }
        var list = tracks, idx = index
        if list.count > 1500 {
            let lo = max(0, index - 200), hi = min(list.count, lo + 1500)
            list = Array(list[lo..<hi]); idx = index - lo
        }
        let p = Payload(tracks: list, index: idx, time: time, savedAt: Date())
        if let data = try? JSONEncoder().encode(p) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// 저장된 것을 꺼내고 지운다. 없거나 너무 오래됐으면 nil
    static func take() -> Payload? {
        defer { UserDefaults.standard.removeObject(forKey: key) }
        guard let data = UserDefaults.standard.data(forKey: key),
              let p = try? JSONDecoder().decode(Payload.self, from: data),
              p.tracks.indices.contains(p.index),
              Date().timeIntervalSince(p.savedAt) < maxAge else { return nil }
        return p
    }
}

extension AppModel {
    /// 본체에 연결되면 넘겨받은 대기열로 재생을 이어 간다(리모트 역할에서만)
    func applyPendingHandout() {
        guard !LocalLoopback.isOn, fw.isConnected, let p = PendingHandout.take() else { return }
        let tracks = p.tracks.map { FWRemoteQueueTrack(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
        fw.setQueue(tracks, startAt: p.index)
        showToast("넘겨받은 대기열로 재생합니다")
        let time = p.time
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if time > 1 { self?.fw.seek(to: time) }
        }
    }
}
