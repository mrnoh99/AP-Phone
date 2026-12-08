import Darwin
import Foundation
import UIKit

/// 이 기기의 이름 — 사용자가 정하면 그 이름, 아니면 기기 이름. 본체에서는 리모트에게, 리모트에서는 본체에게 보이는 이름이다.
/// (iOS 는 기기 이름을 앱에 일반 이름("iPhone")으로만 알려 주므로, 여러 대를 구별하려면 직접 정해야 한다.)
/// 엔진 쪽(Sources/Net/HostDeviceName)과 같은 UserDefaults 키를 읽는다.
public enum DeviceName {
    public static let key = "apphone.deviceName"

    public static var stored: String {
        (UserDefaults.standard.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func save(_ name: String) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(String(t.prefix(40)), forKey: key) }
    }

    public static var systemDefault: String {
        #if targetEnvironment(macCatalyst)
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if gethostname(&buffer, buffer.count) == 0 {
            let raw = String(cString: buffer)
            let base = raw.split(separator: ".").first.map(String.init) ?? raw
            if !base.isEmpty, base != "localhost" { return base }
        }
        return "Mac"
        #else
        return UIDevice.current.name
        #endif
    }

    public static var current: String { stored.isEmpty ? systemDefault : stored }
}
