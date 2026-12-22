import Foundation

/// 본체가 같은 내용을 어느 Multipeer 상대에게도 보내야 하는지 — 순수 로직(단위 테스트 대상).
///
/// 본체는 자기 화면(127.0.0.1)이 늘 LAN 으로 붙어 있다. "LAN 으로 하나라도 보냈으면 끝"으로 처리하면
/// Multipeer 로만 붙은 리모트는 명령은 보낼 수 있는데 곡 정보는 하나도 받지 못한다.
enum MultipeerRouting {
    /// "이름#1a2b" 에서 이름만
    static func name(ofPeer displayName: String) -> String {
        guard let i = displayName.lastIndex(of: "#") else { return displayName }
        return String(displayName[..<i])
    }

    /// LAN 으로 이미 받고 있는 리모트를 뺀 Multipeer 상대의 번호.
    /// 이름이 같은 기기("iPad" 여러 대)는 구별할 수 없으므로, LAN 쪽 수가 모자라면 그 이름 모두에게 보낸다
    /// (같은 곡 정보를 두 번 받는 것은 해가 없지만 못 받으면 화면이 멈춘다).
    static func targets(peers: [String], lanNames: [String]) -> [Int] {
        let lan = Dictionary(lanNames.map { ($0, 1) }, uniquingKeysWith: +)
        let names = peers.map(name(ofPeer:))
        let mp = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
        return names.indices.filter { (lan[names[$0]] ?? 0) < (mp[names[$0]] ?? 0) }
    }
}
