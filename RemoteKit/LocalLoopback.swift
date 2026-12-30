import Combine
import Foundation
import SwiftUI

extension Notification.Name {
    /// AP-Phone: 화면이 엔진에 붙지 못할 때, 앱이 엔진의 접속 창구(리스너)를 새로 올리게 하는 신호
    public static let apphoneRestartLocalListener = Notification.Name("apphone.restartLocalListener")
}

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

/// 앱(APPhone)이 RemoteKit 화면에 끼워 넣는 동작. RemoteKit 은 엔진 타입을 모르므로 뷰 생성만 받는다.
public enum RemoteKitHooks {
    /// 음악 소스(외장하드 폴더·SMB) 추가/삭제 화면. 설정돼 있으면 파일 탭에 "소스 추가·관리" 가 나타난다.
    public static var manageSources: (() -> AnyView)?
    /// 파일 탭 설정 버튼의 문구(리모트에서는 "역할 · 연결 설정")
    /// 본체: 지금 연결된 리모트들의 이름(안테나 메뉴에 표시). 단독이면 비어 있다.
    public static var connectedRemotes: AnyPublisher<[String], Never>?
    /// 리모트: 본체를 거치지 않고 이 기기가 NAS 폴더 목록·표지를 직접 읽게 하는 연결(앱이 설정, 없으면 늘 본체에 물어본다)
    public static var directBrowser: DirectBrowsing?
    /// 리모트: 지금 본체가 재생 중인 대기열·곡·위치(이 기기로 재생을 넘겨받을 때 쓴다). 연결돼 있지 않으면 nil
    public static var currentHandoff: (() -> PlaybackHandoff?)?
    public static var manageTitle = "설정 · 음악 소스 관리 (외장하드·SMB)"
}
