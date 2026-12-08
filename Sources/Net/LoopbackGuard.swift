import Foundation
import Network

/// 단독 모드: 이 기기 안(127.0.0.1)에서 온 연결만 받는다. 같은 와이파이의 다른 기기가 포트를 직접 찾아 붙는 것을 막는다.
enum LoopbackGuard {
    /// 본체 모드(`apphone.advertise`)가 아니면 loopback 이외의 접속은 거절한다.
    static func shouldRefuse(_ connection: NWConnection, advertising: Bool = UserDefaults.standard.bool(forKey: "apphone.advertise")) -> Bool {
        !advertising && !isLoopback(connection.endpoint)
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return a == IPv4Address.loopback
        case .ipv6(let a): return a == IPv6Address.loopback
        default: return false
        }
    }
}
