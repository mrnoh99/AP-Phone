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
