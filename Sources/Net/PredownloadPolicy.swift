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
    /// 곡을 재생하는 동안에는 잠시 멈춰 재생에 회선을 양보한다(기본 켬)
    static let yieldKey = "apphone.predownloadYieldToPlayback"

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
        if playbackActive, Self.bool(Self.yieldKey, default: true) { return "재생 중이라 잠시 멈춤" }
        return nil
    }
}
