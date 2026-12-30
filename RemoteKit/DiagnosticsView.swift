import SwiftUI
import UIKit

/// 연결 진단 — 안 붙을 때 원인(경로·권한·PIN·Mac 자동화)을 구분해 보여주고, 최근 로그를 복사할 수 있다.
struct DiagnosticsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    @ObservedObject private var log = AppLog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var keepAlive = false

    var body: some View {
        NavigationStack {
            List {
                Section("연결") {
                    row("상태", net.isConnected ? "연결됨" : "연결 안 됨")
                    row("사용 중인 경로", net.transportName.isEmpty ? "-" : net.transportName)
                    row("LAN 직접 연결", net.lanStatus.isEmpty ? "-" : net.lanStatus)
                    row("Multipeer", net.statusDetail)
                    if net.isConnected {
                        // 지연·송수신량은 화면에 알리지 않는 값이라 2초마다 스스로 읽는다
                        TimelineView(.periodic(from: .now, by: 2)) { _ in
                            VStack(alignment: .leading, spacing: 6) {
                                if let ms = net.rttMs { row("지연", String(format: "%.0f ms", ms)) }
                                ForEach(net.netSummaryLines, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    if !net.connectedPeerNames.isEmpty { row("상대 기기", net.connectedPeerNames.joined(separator: ", ")) }
                }

                Section {
                    Toggle("백그라운드에서도 계속 작동", isOn: $keepAlive)
                        .onChange(of: keepAlive) { _, on in
                            BackgroundKeepAlive.setEnabled(on)
                            BackgroundKeepAlive.shared.apply(enabled: on)
                        }
                } header: { Text("백그라운드") } footer: {
                    Text("무음 오디오로 앱이 멈추지 않게 합니다(다른 앱 소리와 섞임). 리모트로 쓰는 기기는 소리 경로가 아니라 켜 두어도 안전합니다.")
                }

                Section("앱 정보") {
                    row("이 기기", "v\(AppInfo.version) (\(AppInfo.build)) · 리모컨")
                    if let peer = net.peerBuild {
                        row("본체 앱 빌드", peer)
                    } else if net.isConnected {
                        row("본체 앱 빌드", "확인 중…")
                    }
                    if net.isConnected {
                        Button("상대 기기(이 폰) 로그 가져오기") { app.sendCommand(.requestLog) }
                    }
                }

                if !app.peerLog.isEmpty {
                    Section("상대 기기 로그 (\(app.peerLog.count))") {
                        ForEach(Array(app.peerLog.enumerated().reversed()), id: \.offset) { _, line in
                            Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                        Button("상대 기기 로그 복사") { UIPasteboard.general.string = app.peerLog.joined(separator: "\n") }
                            .font(.footnote)
                    }
                }

                Section("점검 안내") {
                    tip("두 기기의 PIN(페어링 코드)이 같은지", "다르면 '인증 시간 초과' 또는 '복호화 실패'가 LAN 줄에 나타납니다.")
                    tip("로컬 네트워크 권한", "거부되면 LAN 줄에 권한 안내가 나옵니다. 설정 › 개인정보 보호 › 로컬 네트워크.")
                    tip("같은 Wi-Fi 인지, 공유기 'AP/클라이언트 격리'가 꺼져 있는지", "켜져 있으면 LAN 직접 연결이 안 되고 Multipeer 로 폴백합니다.")
                }

                #if targetEnvironment(macCatalyst)
                Section("Mac 자동화 권한") {
                    row("Music 앱 제어", MacAutomationStatus.denied ? "거부됨 (-1743)" : "정상 또는 미확인")
                    if MacAutomationStatus.denied {
                        Text("시스템 설정 › 개인정보 보호 및 보안 › 자동화 에서 AllPlayer › Music 을 켜세요. 목록에 없으면 터미널에서 `tccutil reset AppleEvents com.mrnoh99.apphone` 후 앱을 다시 실행하세요.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                            Link("자동화 설정 열기", destination: url)
                        }
                    }
                }
                #endif

                Section {
                    if log.lines.isEmpty {
                        Text("기록된 로그가 없습니다.").foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(log.lines.enumerated().reversed()), id: \.offset) { _, line in
                            Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("최근 로그 (\(log.lines.count))")
                } footer: {
                    HStack {
                        Button(copied ? "복사됨" : "로그 복사") {
                            UIPasteboard.general.string = log.text
                            copied = true
                        }
                        Spacer()
                        ShareLink("전체 로그 공유", item: log.text + (app.peerLog.isEmpty ? "" : "\n\n[이 폰 엔진·연결 로그]\n" + app.peerLog.joined(separator: "\n")))
                        Spacer()
                        Button("지우기", role: .destructive) { log.clear(); copied = false }
                    }
                    .font(.footnote)
                    .padding(.top, 6)
                }
            }
            .navigationTitle("연결 진단")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                keepAlive = BackgroundKeepAlive.isEnabled()
                if net.isConnected { app.sendCommand(.requestLog) }   // 열 때 이 폰 엔진 로그도 함께 가져온다
            }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } } }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout)
        }
    }

    private func tip(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
}
