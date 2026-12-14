import Foundation

/// 이 기기의 역할. 기기마다 따로 저장하며 iCloud 로 맞추지 않는다.
/// - 단독: 이 기기 안에서 엔진과 화면이 함께 재생한다(네트워크에 나서지 않음).
/// - 본체: 단독처럼 재생하면서, 근처 리모트가 PIN 으로 붙어 조작할 수 있게 알린다(USB DAC 를 꽂아 두는 쪽).
/// - 리모트: 이 기기는 재생하지 않고, 근처 본체를 찾아 조작한다.
public enum AppRole: String, CaseIterable, Identifiable {
    case standalone, host, remote
    public var id: String { rawValue }

    public static let key = "apphone.role"
    /// 엔진(Sources)이 읽는 키: 본체일 때만 Bonjour 로 알린다
    public static let advertiseKey = "apphone.advertise"
    public static let hostPINKey = "apphone.hostPIN"
    public static let remoteCodeKey = "apphone.remoteCode"

    /// 이 기기에서 재생 엔진(오디오·소스·Apple Music)을 돌리는가
    public var runsEngine: Bool { self != .remote }
    /// 같은 앱 안의 화면이 127.0.0.1 로 엔진에 붙는가(리모트는 근처 본체를 찾는다)
    public var usesLoopback: Bool { self != .remote }
    /// 근처 기기가 찾을 수 있게 알리는가
    public var advertises: Bool { self == .host }

    public var title: String {
        switch self {
        case .standalone: return "단독"
        case .host: return "본체"
        case .remote: return "리모트"
        }
    }

    public var summary: String {
        switch self {
        case .standalone: return "이 기기에서 음악을 재생합니다. 다른 기기와 연결하지 않습니다."
        case .host: return "이 기기에서 재생하고, 근처의 다른 아이폰·아이패드(리모트)가 PIN 으로 붙어 조작할 수 있습니다. USB DAC 를 꽂아 두는 기기에 알맞습니다."
        case .remote: return "이 기기로는 재생하지 않고, 근처 '본체'로 설정한 기기를 찾아 조작합니다."
        }
    }

    public var symbol: String {
        switch self {
        case .standalone: return "iphone"
        case .host: return "hifispeaker.fill"
        case .remote: return "av.remote"
        }
    }

    // MARK: 저장 · 적용

    public static func stored(_ d: UserDefaults = .standard) -> AppRole? {
        d.string(forKey: key).flatMap(AppRole.init(rawValue:))
    }

    public static func save(_ role: AppRole, to d: UserDefaults = .standard) {
        d.set(role.rawValue, forKey: key)
    }

    /// 4자리 숫자인가
    public static func isValidPIN(_ s: String) -> Bool {
        s.count == 4 && s.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    /// 본체 PIN(없으면 무작위 4자리를 만들어 저장). 엔진·화면이 같은 값을 읽는다.
    public static func hostPIN(_ d: UserDefaults = .standard) -> String {
        if let p = d.string(forKey: hostPINKey), isValidPIN(p) { return p }
        let p = String(format: "%04d", Int.random(in: 0...9999))
        d.set(p, forKey: hostPINKey)
        return p
    }

    /// 단독 ↔ 본체: 재시작 없이 광고 여부만 바꾼다(엔진이 이미 돌고 있을 때). 포트·코드는 건드리지 않는다.
    public static func applyAdvertise(_ role: AppRole, to d: UserDefaults = .standard) {
        d.set(role.advertises, forKey: advertiseKey)
    }

    /// 앱을 다시 열지 않고 바꿀 수 있는 전환인가(양쪽 다 엔진이 도는 역할끼리)
    public static func canSwitchLive(from a: AppRole, to b: AppRole) -> Bool { a.runsEngine && b.runsEngine }

    /// 역할에 맞게 엔진·화면이 읽는 플래그를 맞춘다(앱 시작·역할 선택 때, 엔진과 화면을 만들기 전에 부른다).
    public static func applyFlags(_ role: AppRole, to d: UserDefaults = .standard) {
        d.set(role.usesLoopback, forKey: LocalLoopback.modeKey)
        d.set(role.advertises, forKey: advertiseKey)
        d.removeObject(forKey: LocalLoopback.filePortKey)
        d.removeObject(forKey: LocalLoopback.lanPortKey)
        // Apple Music 연결 코드: 같은 앱 안(단독·본체)은 본체 PIN, 리모트는 본체에서 인증받은 PIN
        d.set(role.usesLoopback ? hostPIN(d) : (d.string(forKey: remoteCodeKey) ?? ""), forKey: "pairingCode")
    }
}

import SwiftUI

public extension AppRole {
    /// 화면에 보이는 한 줄 설명(칩 옆에 붙인다)
    var shortHint: String {
        switch self {
        case .standalone: return "이 기기에서 재생"
        case .host: return "이 기기에서 재생 · 리모트가 붙을 수 있음"
        case .remote: return "재생은 본체에서"
        }
    }
    var tint: Color {
        switch self {
        case .standalone: return .blue
        case .host: return .orange
        case .remote: return .purple
        }
    }
}

/// 이 기기의 역할(단독/본체/리모트)을 한눈에 보여 주는 칩
public struct RoleChip: View {
    let role: AppRole
    public init(role: AppRole = AppRole.stored() ?? .standalone) { self.role = role }
    public var body: some View {
        Label(role.title, systemImage: role.symbol)
            .font(.caption.weight(.bold))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .foregroundStyle(role.tint)
            .background(role.tint.opacity(0.15), in: Capsule())
            .accessibilityLabel("이 기기의 역할: \(role.title)")
    }
}
