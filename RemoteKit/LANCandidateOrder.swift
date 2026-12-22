import Foundation

/// 찾은 본체 광고 가운데 어디에 먼저 붙을지 — 순수 로직(단위 테스트 대상).
/// 이미 사라진 옛 광고가 섞여 있을 수 있으므로, 방금 실패한 곳은 뒤로 돌리고 아직 안 해 본 곳부터 시도한다.
enum LANCandidateOrder {
    static func next<ID: Hashable>(_ candidates: [ID], failedAt: [ID: Date]) -> ID? {
        candidates.first { failedAt[$0] == nil }
            ?? candidates.min { (failedAt[$0] ?? .distantPast) < (failedAt[$1] ?? .distantPast) }
    }
}
