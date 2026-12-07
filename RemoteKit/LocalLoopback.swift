import Foundation

/// AP-Phone: 이 앱 안의 재생 엔진(플레이어)에 같은 기기 안에서 직접(127.0.0.1) 붙는 모드.
/// 엔진 쪽(Sources)이 리스너 포트를 UserDefaults 에 적어 두고, 리모컨 쪽(RemoteKit)이 그 포트로 접속한다.
/// 두 모듈이 서로의 타입을 모르므로 UserDefaults 키 이름만 맞춘다. Bonjour 로 다른 기기를 찾지 않는다.
enum LocalLoopback {
    static let modeKey = "apphone.localMode"
    static let filePortKey = "apphone.local.filePort"
    static let lanPortKey = "apphone.local.lanPort"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: modeKey) }
    static var filePort: UInt16? { port(filePortKey) }
    static var lanPort: UInt16? { port(lanPortKey) }
    private static func port(_ key: String) -> UInt16? {
        let p = UserDefaults.standard.integer(forKey: key)
        return p > 0 && p <= 65535 ? UInt16(p) : nil
    }
}
