import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

/// 미리 받기를 언제 잠시 멈출지 정한다(셀룰러·충전 여부·재생 중). 설정 화면의 스위치와 연결된다.
@MainActor
final class PredownloadPolicy {
    static let shared = PredownloadPolicy()
    /// 셀룰러·개인 핫스팟처럼 데이터 요금이 드는 연결에서는 받지 않는다(기본 켬)
    static let wifiOnlyKey = "apphone.predownloadWifiOnly"
    /// 충전 중일 때만 받는다(기본 끔)
    static let chargingOnlyKey = "apphone.predownloadChargingOnly"
    /// 정해진 시간대에만 받는다(기본 끔). 시작·끝 시각(0~23시). 끝이 시작보다 작으면 자정을 넘기는 시간대(예: 23시~7시)
    static let windowOnKey = "apphone.predownloadWindowOn"
    static let windowStartKey = "apphone.predownloadWindowStart"
    static let windowEndKey = "apphone.predownloadWindowEnd"
    /// 곡을 재생하는 동안의 동작: pause(멈춤) / slow(천천히, 기본) / full(그대로)
    static let playModeKey = "apphone.predownloadPlayMode"
    /// 천천히 받을 때 4MB 조각마다 쉬는 시간(초). 대략 초당 1MB 이하가 된다.
    static let slowDelay: UInt64 = 4

    private let monitor = NWPathMonitor()
    private var expensive = false
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let costly = path.isExpensive || path.usesInterfaceType(.cellular)
            Task { @MainActor in self?.expensive = costly }
        }
        monitor.start(queue: DispatchQueue(label: "predownload.path"))
        #if canImport(UIKit)
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
    }

    static func bool(_ key: String, default value: Bool) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? value
    }

    /// 지금 멈춰야 하면 그 이유(화면에 보여 줌), 아니면 nil
    func pauseReason(playbackActive: Bool) -> String? {
        start()
        if Self.bool(Self.wifiOnlyKey, default: true), expensive { return "셀룰러 연결이라 멈춤" }
        #if canImport(UIKit)
        if Self.bool(Self.chargingOnlyKey, default: false) {
            let s = UIDevice.current.batteryState
            if s == .unplugged { return "충전 중이 아니라 멈춤" }
        }
        #endif
        if playbackActive, mode == "pause" { return "재생 중이라 잠시 멈춤" }
        if let r = Self.windowReason() { return r }
        return nil
    }

    /// 받는 시간대 밖이면 그 이유(`hour` 는 시험용으로 넘길 수 있음)
    static func windowReason(now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard bool(windowOnKey, default: false) else { return nil }
        let d = UserDefaults.standard
        let start = (d.object(forKey: windowStartKey) as? Int) ?? 23
        let end = (d.object(forKey: windowEndKey) as? Int) ?? 7
        let h = calendar.component(.hour, from: now)
        return inWindow(hour: h, start: start, end: end) ? nil : "받는 시간대(\(start)시~\(end)시) 밖이라 멈춤"
    }

    nonisolated static func inWindow(hour h: Int, start: Int, end: Int) -> Bool {
        if start == end { return true }                    // 같으면 하루 종일
        return start < end ? (h >= start && h < end) : (h >= start || h < end)
    }

    /// 폴더 목록 자동 갱신을 해도 되는가: 셀룰러가 아니고 충전 중이어야 한다.
    func canAutoScan() -> Bool {
        start()
        if expensive { return false }
        #if canImport(UIKit)
        let s = UIDevice.current.batteryState
        return s == .charging || s == .full
        #else
        return true
        #endif
    }

    var mode: String { UserDefaults.standard.string(forKey: Self.playModeKey) ?? "slow" }

    /// 재생 중 천천히 받는 모드면 그 이유, 아니면 nil
    func slowReason(playbackActive: Bool) -> String? {
        playbackActive && mode == "slow" ? "재생 중이라 천천히 받는 중" : nil
    }
}
