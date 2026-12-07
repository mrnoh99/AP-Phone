import AVFoundation

/// 오디오 세션 카테고리를 바꾸는 유일한 창구.
///
/// 파일 재생(배타 .playback), 백그라운드 유지용 무음 재생(mixWithOthers), Apple Music(별도 프로세스)이 같은 세션을
/// 번갈아 건드리면서 "20초 뒤 멈춤", "포그라운드로 돌아오면 멈춤" 같은 끼어들기가 생겼다.
/// 여기서는 (1) 이미 원하는 카테고리면 건드리지 않고(불필요한 전환 = 끼어들기 방지),
/// (2) 바꿀 때마다 이유와 함께 로그를 남겨 나중에 원인을 추적할 수 있게 한다.
/// 모든 호출은 `AudioSessionQueue.queue` 위에서 한다(세션 전환이 막힐 수 있어 메인 스레드에서 하지 않는다).
enum AudioSessionCoordinator {
    enum Mode: String {
        /// 실제 재생용: 다른 소리와 섞지 않는다(DAC 로 신호를 그대로 보낸다)
        case exclusive
        /// 대기 중 유지용: 다른 앱(Apple Music)의 재생을 멈추지도, 멈춰지지도 않는다
        case mixable
    }

    @discardableResult
    static func apply(_ mode: Mode, reason: String) -> Bool {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let isMixing = session.categoryOptions.contains(.mixWithOthers)
        if session.category == .playback, isMixing == (mode == .mixable) {
            return false   // 이미 그 상태
        }
        do {
            switch mode {
            case .exclusive: try session.setCategory(.playback, mode: .default)
            case .mixable:   try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            DiagnosticsLog.log("session", "category → \(mode.rawValue) (\(reason))")
            return true
        } catch {
            DiagnosticsLog.log("session", "category → \(mode.rawValue) 실패 (\(reason)): \(error.localizedDescription)")
            return false
        }
        #else
        return false
        #endif
    }
}
