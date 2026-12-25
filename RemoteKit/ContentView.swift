import SwiftUI
import UIKit

/// 앱 버전/빌드 및 제작자 크레딧 문자열
public enum AppInfo {
    public static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
    public static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }
    public static var credit: String { "Developed by JaiSung NOH MD 2026 Dec. ver. \(version) build \(build)" }
}

struct ContentView: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundedAt: Date?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()   // 미니멀 블랙 베이스
            RemoteRootView(app: app, net: app.multipeer)
        }
        #if targetEnvironment(macCatalyst)
        .safeAreaInset(edge: .top, spacing: 0) {
            if app.macAutomationDenied, !app.macAutomationBannerClosed { MacAutomationBanner(app: app) }
        }
        #endif
        .preferredColorScheme(.dark)        // 항상 다크 모드
        .tint(app.themeAccent)              // Classical 이면 마룬, 아니면 앨범아트 포인트 컬러
        // 앱이 다시 활성화되면(백그라운드/잠금 복귀) 끊긴 연결을 재시도한다.
        .onChange(of: scenePhase) { _, phase in
            let keep = BackgroundKeepAlive.isEnabled()
            if phase == .background { backgroundedAt = Date(); app.setBackgroundUI(true) }
            if phase == .active {
                let away = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
                backgroundedAt = nil
                app.setBackgroundUI(false)
                BackgroundKeepAlive.shared.apply(enabled: keep)
                app.onBecomeActive(awayFor: away)
            }
            // 백그라운드 유지가 켜져 있으면 FWPlayer 연결을 끊지 않는다
            if phase == .background, !keep { app.fw.appDidEnterBackground() }
        }
        .onAppear { BackgroundKeepAlive.shared.apply(enabled: BackgroundKeepAlive.isEnabled()) }
    }
}

#if targetEnvironment(macCatalyst)
/// Mac: Music 앱을 제어할 권한이 없을 때 화면 맨 위에 띄우는 안내(전에는 진단 화면에서만 알 수 있었다)
private struct MacAutomationBanner: View {
    @ObservedObject var app: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 2) {
                Text("Music 앱을 제어할 권한이 없습니다").font(.callout.weight(.semibold))
                Text("시스템 설정 › 개인정보 보호 및 보안 › 자동화에서 AllPlayer 아래의 Music 을 켜세요.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                Link("설정 열기", destination: url).font(.callout.weight(.semibold))
            }
            Button { app.macAutomationBannerClosed = true } label: {
                Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("안내 닫기")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.yellow.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }
}
#endif
