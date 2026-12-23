import Foundation

/// 본체 대기열의 사본. 본체는 상태에 대기열을 넣지 않고 "몇 번째 판(revision)의 몇 번째 곡인지"만 보내고,
/// 대기열은 바뀐 부분만 따로 보낸다(`queueChange`). 여기서 둘을 맞춰 화면이 쓰는 완전한 상태로 만든다.
/// 연결마다 새로 만든다(번호는 그 연결 안에서만 뜻이 있다).
struct FWQueueMirror {
    private(set) var revision = 0
    private(set) var queue: [FWRemoteTrack] = []
    /// 대기열보다 먼저 온 상태(대기열이 오면 다시 맞춘다)
    private var waiting: FWPlaybackState?

    /// 지금 화면의 대기열이 본체의 것과 아직 다른가(큰 대기열을 받는 중)
    var isWaiting: Bool { waiting != nil }

    enum Outcome: Equatable {
        case kept
        /// 기다리던 대기열이 와서 이 상태를 다시 보여 줘야 한다
        case completed(FWPlaybackState)
        /// 중간에 빠진 것이 있다 — 처음부터 다시 받아야 한다
        case broken
    }

    mutating func apply(_ change: FWRemoteQueueChange) -> Outcome {
        guard change.base == 0 || change.base == revision,
              let next = FWRemoteSplice.apply(change.splices, to: change.base == 0 ? [] : queue) else { return .broken }
        queue = next
        revision = change.revision
        guard var state = waiting, state.queueRevision == revision else { return .kept }
        waiting = nil
        state.queue = queue
        return .completed(state)
    }

    /// 받은 상태에 대기열을 채운다. 그 대기열이 아직 안 왔으면 지금 보이는 것(`shown`)을 쓰되, 곡은 새 곡이 보이게 한다.
    mutating func fill(_ state: FWPlaybackState, shown: FWPlaybackState?) -> FWPlaybackState {
        guard let wanted = state.queueRevision else { waiting = nil; return state }   // 예전 본체: 대기열이 상태 안에 있다
        var out = state
        if wanted == revision {
            waiting = nil
            out.queue = queue
            return out
        }
        waiting = state
        let old = shown?.queue ?? []
        guard let index = state.currentIndex, let track = state.currentTrack else {
            out.queue = old
            return out
        }
        if old.indices.contains(index), old[index].id == track.id {
            out.queue = old
            out.queue[index] = track
        } else {
            out.queue = [track]
            out.currentIndex = 0
        }
        return out
    }
}
