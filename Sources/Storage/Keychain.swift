import Foundation
import Security

/// Minimal Keychain wrapper for storing SMB passwords as generic passwords.
enum Keychain {
    private static let service = "com.mrnoh99.allplayer.smb"

    static func setPassword(_ password: String, for account: String) {
        let data = Data(password.utf8)
        // Remove any existing item first so we can cleanly re-add.
        delete(account: account)
        guard !password.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            // iCloud 키체인으로 다른 기기(집/사무실 아이폰·아이패드)와 종단간 암호화되어 동기화된다
            kSecAttrSynchronizable as String: true
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func password(for account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,   // 예전(동기화 안 되는) 항목도 읽는다
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// 예전에 이 기기에만 저장한 비밀번호를 iCloud 키체인 동기화 항목으로 다시 저장한다(한 번 실행해도 안전하다).
    static func migrateToSynchronizable(account: String) {
        if let pw = password(for: account), !pw.isEmpty { setPassword(pw, for: account) }
    }
}
