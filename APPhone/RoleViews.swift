import AVFoundation
import RemoteKit
import SwiftUI

/// 지금 이 기기의 오디오 출력(예: "USB DAC 이름")과 USB DAC 여부
enum OutputRouteInfo {
    static var names: String {
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outs.isEmpty ? "연결된 출력 없음" : outs.map(\.portName).joined(separator: ", ")
    }
    static var hasUSBDAC: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .usbAudio }
    }
}

/// 처음 실행할 때 역할을 고르는 화면
struct RolePickerView: View {
    let onPick: (AppRole) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("이 기기를 어떻게 쓸까요?").font(.title2.bold())
                    Text("설정에서 언제든 바꿀 수 있습니다(바꾼 뒤에는 앱을 다시 열어야 합니다).")
                        .font(.footnote).foregroundStyle(.secondary)
            Label("현재 출력: \(OutputRouteInfo.names)", systemImage: OutputRouteInfo.hasUSBDAC ? "cable.connector" : "speaker.wave.2")
                        .font(.footnote)
                    if OutputRouteInfo.hasUSBDAC {
                        Text("USB DAC 가 연결돼 있습니다. 이 기기에서 재생하려면 '본체'(다른 기기에서도 조작하려면) 또는 '단독'을 고르세요.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    ForEach(AppRole.allCases) { role in
                        Button { onPick(role) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: role.symbol).font(.title2).frame(width: 34)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(role.title).font(.headline)
                                    Text(role.summary).font(.footnote).foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
            }
            .navigationTitle("AllPlayer")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
    }
}

/// 설정 안의 "역할" 구역(본체 PIN·연결된 리모트 포함). `server` 가 없으면(리모트) 역할 변경만 보인다.
struct RoleSettingsSection: View {
    let server: RemoteControlServer?
    var peers: MultipeerService? = nil
    let onPINChanged: (String) -> Void
    /// 단독 ↔ 본체 전환을 재시작 없이 적용(엔진 쪽 네트워크를 새로 시작)
    var onLiveSwitch: ((AppRole) -> Void)? = nil
    @State private var pending: AppRole?
    @State private var changed = false
    @State private var liveNote: String?
    @State private var showPIN = false
    @State private var pinText = ""
    @State private var current = AppRole.stored() ?? .standalone
    @State private var nameText = DeviceName.stored
    @State private var nameChanged = false

    var body: some View {
        Section {
            Picker("역할", selection: Binding(get: { current }, set: { if $0 != current { pending = $0 } })) {
                ForEach(AppRole.allCases) { Text($0.title).tag($0) }
            }
            Text(current.summary).font(.footnote).foregroundStyle(.secondary)
                    HStack {
                Label("이 기기 이름", systemImage: "tag")
                TextField(DeviceName.systemDefault, text: $nameText)
                    .multilineTextAlignment(.trailing)
                    .submitLabel(.done)
                    .onSubmit { DeviceName.save(nameText); nameChanged = true }
                    .onChange(of: nameText) { _, v in DeviceName.save(v); nameChanged = true }   // 입력하는 대로 저장(엔터를 안 눌러도 남는다)
            }
            Text(current == .remote
                 ? "본체에 이 이름으로 표시됩니다. 여러 기기를 구별할 수 있게 정해 두세요."
                 : "리모트에 이 이름으로 표시됩니다. 여러 기기를 구별할 수 있게 정해 두세요.")
                .font(.caption2).foregroundStyle(.secondary)
            if nameChanged {
                Text("이름을 바꿨습니다. 앱을 완전히 종료한 뒤 다시 열면 적용됩니다.").font(.footnote).foregroundStyle(.orange)
            }
            Label("현재 출력: \(OutputRouteInfo.names)", systemImage: OutputRouteInfo.hasUSBDAC ? "cable.connector" : "speaker.wave.2")
                .font(.footnote)
            if changed {
                Text("역할을 바꿨습니다. 앱을 완전히 종료한 뒤 다시 여세요.").font(.footnote).foregroundStyle(.orange)
            }
            if let note = liveNote {
                Text(note).font(.footnote).foregroundStyle(.green)
            }
            if current == .host, let server {
                HostPINRows(server: server, peers: peers, showPIN: $showPIN, pinText: $pinText)
            }
        } header: { Text("역할") } footer: {
            if current == .host { Text("리모트로 쓰는 기기에서 이 본체를 고르고 위의 PIN 을 입력하면 연결됩니다. 같은 와이파이에 있어야 합니다.") }
        }
        .confirmationDialog(pending.map { "'\($0.title)' 로 바꿀까요?" } ?? "",
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            Button("바꾸기", role: .destructive) {
                if let r = pending {
                    let live = AppRole.canSwitchLive(from: current, to: r) && onLiveSwitch != nil
                    AppRole.save(r)
                    if live {
                        AppRole.applyAdvertise(r)
                        current = r
                        onLiveSwitch?(r)
                        liveNote = r == .host ? "본체로 바꿨습니다. 근처 리모트가 이 기기를 찾을 수 있습니다." : "단독으로 바꿨습니다. 다른 기기의 접속을 받지 않습니다."
                        changed = false
                    } else {
                        changed = true; liveNote = nil
                    }
                }
                pending = nil
            }
            Button("취소", role: .cancel) { pending = nil }
        } message: {
            Text(pending.map { AppRole.canSwitchLive(from: current, to: $0) && onLiveSwitch != nil }  == true
                 ? "재생은 계속됩니다. 이 앱 안의 연결이 잠깐 다시 맺어질 수 있습니다."
                 : "재생 중이면 멈춥니다. 바꾼 역할은 앱을 다시 열면 적용됩니다.")
        }
        .alert("PIN 바꾸기", isPresented: $showPIN) {
            TextField("4자리 숫자", text: $pinText).keyboardType(.numberPad)
            Button("바꾸기") {
                if AppRole.isValidPIN(pinText) { server?.setPIN(pinText); onPINChanged(pinText) }
            }
            Button("취소", role: .cancel) {}
        } message: { Text("지금 연결된 리모트는 모두 끊기고 새 PIN 으로 다시 연결해야 합니다.") }
    }
}

/// 지금 붙어 있는 리모트 이름(Apple Music 연결 기준 — 파일 연결만 있는 리모트는 이름이 나오지 않을 수 있다)
private struct ConnectedRemoteNames: View {
    @ObservedObject var peers: MultipeerService
    var body: some View {
        if !peers.remoteNames.isEmpty {
            ForEach(peers.remoteNames, id: \.self) { n in
                Label(n, systemImage: "iphone.gen3.radiowaves.left.and.right").font(.footnote)
            }
        }
    }
}

private struct HostPINRows: View {
    @ObservedObject var server: RemoteControlServer
    var peers: MultipeerService?
    @Binding var showPIN: Bool
    @Binding var pinText: String

    var body: some View {
        HStack {
            Label("본체 PIN", systemImage: "key.fill")
            Spacer()
            Text(server.displayPIN).font(.system(.title3, design: .monospaced)).foregroundStyle(.secondary)
        }
        Button("PIN 바꾸기") { pinText = ""; showPIN = true }
        Button("연결된 리모트 모두 끊기") { server.disconnectAllRemotes() }
            .disabled(server.otherRemoteCount == 0)
        Text("다른 기기에서 연결된 리모트: \(server.otherRemoteCount)대").font(.footnote).foregroundStyle(.secondary)
        if let peers { ConnectedRemoteNames(peers: peers) }
    }
}

/// 리모트 역할의 설정 시트: 역할 변경만 있다(음악 소스는 본체에서 관리)
struct RemoteRoleSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var confirmTakeOver = false
    @State private var tookOver: String?
    var body: some View {
        NavigationStack {
            List {
                RoleSettingsSection(server: nil, onPINChanged: { _ in })
                Section {
                    Button { confirmTakeOver = true } label: {
                        Label("이 기기로 재생 넘겨받기", systemImage: "iphone.and.arrow.forward")
                    }
                    if let tookOver { Text(tookOver).font(.footnote).foregroundStyle(.orange) }
                } footer: {
                    Text("본체에서 듣던 대기열과 위치를 이 기기로 옮기고, 이 기기를 단독으로 바꿉니다. 본체는 멈춥니다. 바꾼 뒤에는 앱을 완전히 종료하고 다시 열어야 합니다.")
                }
                .confirmationDialog("이 기기로 재생을 넘겨받을까요?", isPresented: $confirmTakeOver, titleVisibility: .visible) {
                    Button("넘겨받기", role: .destructive) { takeOver() }
                    Button("취소", role: .cancel) {}
                }
                Section { Text("음악 소스(외장하드·SMB)와 플레이리스트는 본체에서 관리합니다.").font(.footnote).foregroundStyle(.secondary) }
                Section { Text(RemoteKit.AppInfo.credit).font(.caption2).foregroundStyle(.secondary) }
            }
            .navigationTitle("역할 · 연결")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } } }
        }
    }

    private func takeOver() {
        var carried = false
        if let h = RemoteKitHooks.currentHandoff?() {
            let tracks = h.tracks.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
            AudioPlayer.storeHandoff(tracks: tracks, index: h.index, time: h.time)
            h.pauseRemote()
            carried = true
        }
        AppRole.save(.standalone)
        tookOver = carried
            ? "단독으로 바꿨고 대기열(\(RemoteKitHooks.currentHandoff?()?.tracks.count ?? 0)곡)을 옮겼습니다. 앱을 완전히 종료한 뒤 다시 여세요. 재생 버튼을 누르면 이어집니다."
            : "단독으로 바꿨습니다. 본체에 연결돼 있지 않아 대기열은 옮기지 못했습니다. 앱을 완전히 종료한 뒤 다시 여세요."
    }
}
