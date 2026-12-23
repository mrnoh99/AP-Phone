import Foundation

/// Apple Music 연결이 파일 연결과 같은 본체를 향하게 하는 규칙 — 순수 로직(단위 테스트 대상).
///
/// Apple Music 연결은 PIN 이 같은 본체면 어디든 붙으므로, PIN 이 같은 본체가 두 대 켜져 있으면
/// 파일은 A 에서, 곡 정보는 B 에서 받을 수 있었다. 본체는 LAN 광고 이름("PhoneToPad-번호")에 고정 번호를 싣고
/// 파일 연결의 첫 인사로도 같은 번호를 알려 주므로, 리모트는 그 번호의 본체에만 붙는다.
enum HostMatch {
    static let servicePrefix = "PhoneToPad-"

    /// 광고 이름에서 본체 번호. 이름이 겹쳐 Bonjour 가 붙인 " (2)" 는 뗀다.
    static func id(ofService name: String) -> String? {
        guard name.hasPrefix(servicePrefix) else { return nil }
        let rest = name.dropFirst(servicePrefix.count)
        let id = rest.range(of: " (").map { rest[..<$0.lowerBound] } ?? rest
        return id.isEmpty ? nil : String(id)
    }

    /// 이 본체에 붙어도 되는가. `confirmed` = 파일 연결이 이번에 알려 준 번호(지난번 기억이 아니라)
    static func allows(_ id: String?, wanted: String?, confirmed: Bool) -> Bool {
        guard let wanted, confirmed else { return true }
        return id == wanted
    }

    /// 붙어 볼 후보. 원하는 본체가 보이면 그것만, 안 보이면 확인된 번호가 아닐 때만 다른 본체도 시도한다.
    static func candidates<T>(_ found: [T], wanted: String?, confirmed: Bool, id: (T) -> String?) -> [T] {
        guard let wanted else { return found }
        let mine = found.filter { id($0) == wanted }
        return mine.isEmpty && !confirmed ? found : mine
    }

    /// 새 번호를 받았을 때 Apple Music 연결을 새로 맺어야 하는가: 본체가 바뀌었거나, 이미 다른 본체에 붙어 있을 때.
    static func needsRestart(previous: String?, new: String?, attached: [String?]) -> Bool {
        guard let new else { return false }   // 번호를 모르는 예전 본체 — 지금 연결을 그대로 둔다
        if let previous, previous != new { return true }
        return attached.contains { $0 != new }
    }
}
