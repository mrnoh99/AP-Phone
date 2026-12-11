import AVFoundation
import Foundation

/// 백그라운드 유지 — 무음 오디오를 다른 앱과 섞어(mixWithOthers) 반복 재생해 iOS 가 앱을 멈추지 않게 한다.
/// 리모컨(아이폰)은 소리 경로가 아니라 켜 두어도 안전하다.
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()
    private static let key = "backgroundKeepAlive.v1"

    private var player: AVAudioPlayer?
    private var observing = false

    /// 끼어들기(전화·Siri·다른 앱 소리)나 미디어 서비스 재설정으로 무음 재생이 멈춘 채 남으면 iOS 가 앱을 곧 멈춘다.
    /// 그때를 알아채 다시 켜고, 주기 점검(`ensureRunning`)으로도 되살린다.
    private func observeOnce() {
        guard !observing else { return }
        observing = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw == AVAudioSession.InterruptionType.ended.rawValue { self?.ensureRunning() }
        }
        nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            self?.player = nil
            self?.ensureRunning()
        }
    }

    /// 켜져 있어야 하는데 멈췄다면 세션을 다시 활성화하고 재생한다(백그라운드 점검용).
    func ensureRunning() {
        // AP-Phone: 이 앱의 재생 엔진이 오디오 세션과 백그라운드 유지를 직접 맡는다. 여기서 세션을 또 건드리면 서로 충돌한다.
        guard !LocalLoopback.isOn else { return }
        guard Self.isEnabled() else { return }
        if player == nil { start(); return }
        if let p = player, !p.isPlaying {
            AppLog.shared.add("백그라운드", "무음 오디오가 멈춰 있어 다시 켬")
            Self.sessionQueue.async { [weak self] in
                try? AVAudioSession.sharedInstance().setActive(true)
                if !p.play() {
                    DispatchQueue.main.async {
                        guard let self, self.player === p else { return }
                        self.player = nil
                        self.start()
                    }
                }
            }
        }
    }

    /// 사용자가 정한 값. 없으면 기본값(켜짐).
    static var stored: Bool? {
        UserDefaults.standard.object(forKey: key) as? Bool
    }

    static func isEnabled() -> Bool {
        stored ?? true
    }

    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
    }

    func apply(enabled: Bool) {
        guard !LocalLoopback.isOn else { return }
        enabled ? start() : stop()
    }

    private static let sessionQueue = DispatchQueue(label: "keepalive.session", qos: .userInitiated)
    private var starting = false

    private func start() {
        if let existing = player {
            if !existing.isPlaying { Self.sessionQueue.async { existing.play() } }
            return
        }
        guard !starting else { return }
        starting = true
        // setActive 는 메인 스레드를 막을 수 있어 백그라운드 큐에서 호출한다.
        Self.sessionQueue.async { [weak self] in
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                // 플레이어를 만들고 prepareToPlay/play 하는 일도 메인 스레드를 막을 수 있어 이 큐에서 한다
                let p = try AVAudioPlayer(data: Self.silentWAV())
                p.numberOfLoops = -1
                p.volume = 1   // 데이터가 무음이라 소리는 나지 않는다. 볼륨 0 은 iOS 가 '재생 안 함'으로 보고 앱을 멈출 수 있다
                p.prepareToPlay()
                p.play()
                DispatchQueue.main.async {
                    guard let self else { p.stop(); return }
                    self.starting = false
                    guard self.player == nil else { p.stop(); return }
                    self.observeOnce()
                    self.player = p
                }
            } catch {
                DispatchQueue.main.async {
                    self?.starting = false
                    AppLog.shared.add("백그라운드", "유지 시작 실패: \(error.localizedDescription)")
                }
            }
        }
    }

    private func stop() {
        let old = player
        player = nil
        Self.sessionQueue.async {
            old?.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// 1초짜리 무음 16-bit 모노 8kHz WAV
    private static func silentWAV() -> Data {
        let rate: UInt32 = 8000
        let samples = Int(rate)
        let dataSize = UInt32(samples * 2)
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(36 + dataSize)
        d.append("WAVEfmt ".data(using: .ascii)!); u32(16)
        u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(dataSize)
        d.append(Data(count: Int(dataSize)))
        return d
    }
}
