import Darwin
import Foundation
import Security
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
        let t = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if t.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(t, forKey: key) }
        keychainWrite(t)   // 앱을 지웠다 다시 깔아도 남도록 키체인에도 둔다
    }

    /// 앱을 다시 설치해 설정이 지워졌으면 키체인에 남은 이름을 되살린다(앱 시작 때 부른다).
    public static func restoreIfNeeded() {
        guard stored.isEmpty, let saved = keychainRead(), !saved.isEmpty else { return }
        UserDefaults.standard.set(saved, forKey: key)
    }

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "apphone.deviceName",
         kSecAttrAccount as String: "name"]
    }
    private static func keychainWrite(_ value: String) {
        SecItemDelete(query() as CFDictionary)
        guard !value.isEmpty else { return }
        var q = query()
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly   // 다른 기기로 옮겨 가지 않는다
        SecItemAdd(q as CFDictionary, nil)
    }
    private static func keychainRead() -> String? {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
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
