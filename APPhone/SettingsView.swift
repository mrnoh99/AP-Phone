import RemoteKit
import SwiftUI

/// 설정: 음악 소스(외장하드·Files 앱의 폴더, SMB 공유) 추가·이름 변경·삭제, 출력 옵션, 앱 정보.
struct SettingsView: View {
    @State private var confirmClearAll = false
    let server: RemoteControlServer
    let peers: MultipeerService
    let playlists: PlaylistManager
    /// 지켜보지 않는다: 재생 위치가 바뀔 때마다 화면이 다시 그려져 열어 둔 선택 메뉴가 튄다
    let player: AudioPlayer
    let onPINChanged: (String) -> Void
    var onLiveSwitch: ((AppRole) -> Void)? = nil
    @EnvironmentObject private var cloud: CloudSync
    @State private var bitPerfect = false
    @EnvironmentObject private var registry: SourceRegistry
    @Environment(\.dismiss) private var dismiss
    @State private var showingFolderPicker = false
    @State private var showingAddSMB = false
    @State private var confirmHandout = false
    @AppStorage(TrackCache.limitKey) private var cacheLimitMB = TrackCache.defaultLimitMB
    @AppStorage(PredownloadPolicy.wifiOnlyKey) private var predownloadWifiOnly = true
    @AppStorage(PredownloadPolicy.chargingOnlyKey) private var predownloadChargingOnly = false
    @AppStorage(PredownloadPolicy.playModeKey) private var predownloadPlayMode = "slow"
    @AppStorage(PredownloadPolicy.windowOnKey) private var windowOn = false
    @AppStorage("apphone.qualityFirst") private var qualityFirst = false
    @AppStorage("apphone.qualityPrefer") private var qualityPrefer = "pcm"
    @AppStorage("apphone.autoScan") private var autoScan = true
    @State private var rememberedChoices = 0
    @AppStorage("apphone.normMode") private var normMode = "off"
    @AppStorage("apphone.normHeadroom") private var normHeadroom = 6.0
    @AppStorage("apphone.normMeasure") private var normMeasure = true
    @AppStorage(PredownloadPolicy.windowStartKey) private var windowStart = 23
    @AppStorage(PredownloadPolicy.windowEndKey) private var windowEnd = 7
    @AppStorage(NetworkQuality.modeKey) private var slowWifiMode = 0
    @State private var cacheInfo = ""
    @State private var handoutNote: String?
    @State private var showingAddMedia = false
    @State private var editingSMB: SMBServerConfig?
    @State private var editingMedia: MediaServerConfig?
    @State private var errorText: String?
    @State private var renaming: (id: String, name: String)?
    @State private var renameText = ""
    /// 삭제 확인 중인 소스(id, 이름, 연결 안 된 폴더인지)
    @State private var deleting: (id: String, name: String, missing: Bool)?

    var body: some View {
        NavigationStack {
            List {
                RoleSettingsSection(server: server, peers: peers, onPINChanged: onPINChanged, onLiveSwitch: onLiveSwitch)
                Section {
                    NavigationLink { settingsPage("재생·음질") { outputSections } } label: {
                        SettingsRow(icon: "waveform", tint: .blue, title: "재생·음질", subtitle: outputSummary)
                    }
                    NavigationLink { settingsPage("음악 소스") { sourceSections } } label: {
                        SettingsRow(icon: "server.rack", tint: .green, title: "음악 소스", subtitle: sourceSummary)
                    }
                    NavigationLink { settingsPage("받아 두기·느린 와이파이") { cacheSections } } label: {
                        SettingsRow(icon: "arrow.down.circle.fill", tint: .orange, title: "받아 두기·느린 와이파이", subtitle: cacheSummary)
                    }
                    NavigationLink { settingsPage("iCloud") { cloudSections } } label: {
                        SettingsRow(icon: "icloud.fill", tint: .cyan, title: "iCloud 동기화", subtitle: cloud.isAvailable ? "켜짐" : "꺼짐")
                    }
                    NavigationLink { PlaylistBackupView(playlists: playlists, registry: registry) } label: {
                        SettingsRow(icon: "music.note.list", tint: .purple, title: "플레이리스트 백업", subtitle: "파일로 내보내기 · 되돌리기")
                    }
                }
                Section {
                    Button { confirmHandout = true } label: {
                        Label("다른 본체로 재생 넘기기", systemImage: "arrow.up.forward.app")
                    }
                    if let handoutNote { Text(handoutNote).font(.footnote).foregroundStyle(.orange) }
                } footer: {
                    Text("지금 듣던 대기열과 위치를 근처 다른 본체로 보내고, 이 기기는 리모트로 바꿉니다. 바꾼 뒤에는 앱을 완전히 종료하고 다시 열어야 합니다. 다시 열면 본체에 연결되는 대로 이어서 재생합니다.")
                }
                .confirmationDialog("재생을 다른 본체로 넘길까요?", isPresented: $confirmHandout, titleVisibility: .visible) {
                    Button("넘기기", role: .destructive) { handOut() }
                    Button("취소", role: .cancel) {}
                }
                Section("앱 정보") {
                    HStack {
                        Text("AllPlayer")
                        Spacer()
                        Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))")
                            .foregroundStyle(.secondary)
                    }
                    Text(RemoteKit.AppInfo.credit).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("완료") { dismiss() } } }
        }
        .onReceive(player.$bitPerfectMode) { bitPerfect = $0 }
        .alert("이름 바꾸기", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("예: 사무실 드라이브", text: $renameText)
            Button("취소", role: .cancel) { renaming = nil }
            Button("저장") {
                if let r = renaming { registry.renameLocalFolder(id: r.id, to: renameText) }
                renaming = nil
            }
        } message: { Text("사무실/집 드라이브처럼 알아보기 쉬운 이름을 붙이세요.") }
        .confirmationDialog(deleting.map { "'\($0.name)' 등록을 지울까요?" } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("삭제", role: .destructive) {
                if let d = deleting {
                    if d.missing { registry.forgetMissingFolder(id: d.id) }
                    else if let s = registry.sources.first(where: { $0.id == d.id }) { registry.remove(s) }
                }
                deleting = nil
            }
            Button("취소", role: .cancel) { deleting = nil }
        } message: { Text("드라이브의 파일은 지워지지 않고, 이 앱의 등록만 해제됩니다.") }
        .sheet(isPresented: $showingFolderPicker) {
            FolderPicker { url in
                do { try registry.addLocalFolder(url: url); errorText = nil }
                catch { errorText = "폴더를 추가하지 못했습니다: \(error.localizedDescription)" }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showingAddSMB) {
            AddSMBServerView().environmentObject(registry)
        }
        .sheet(isPresented: $showingAddMedia) {
            AddMediaServerView().environmentObject(registry)
        }
        .sheet(item: $editingSMB) { config in
            AddSMBServerView(editing: config).environmentObject(registry)
        }
        .sheet(item: $editingMedia) { config in
            AddMediaServerView(editing: config).environmentObject(registry)
        }
    }

    private func settingsPage<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        List { content() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }

    private var outputSummary: String {
        var parts: [String] = []
        if qualityFirst { parts.append("음질 우선") }
        if normMode != "off" { parts.append(normMode == "album" ? "음량 앨범 기준" : "음량 곡 기준") }
        if bitPerfect { parts.append("비트퍼펙트") }
        return parts.isEmpty ? "기본" : parts.joined(separator: " · ")
    }
    private var sourceSummary: String {
        registry.sources.isEmpty ? "서버·폴더를 추가하세요" : "\(registry.sources.count)개 연결"
    }
    private var cacheSummary: String {
        cacheLimitMB == 0 ? "보관 끔" : "보관 \(cacheLimitMB / 1024)GB" + (predownloadChargingOnly ? " · 충전 중만" : "")
    }

    @ViewBuilder private var outputSections: some View {
        Section("출력") {
                    Toggle(isOn: $qualityFirst) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("음질 우선")
                            HelpText(short: "같은 곡이 외장하드·NAS 파일로 있으면 파일로 재생",
                                     long: "Apple Music 플레이리스트·앨범을 재생할 때 같은 곡이 외장하드나 NAS 파일로 있으면 파일로 재생합니다(둘 다 있으면 외장하드 먼저). 서버에 닿지 않거나 파일이 없으면 Apple Music 으로 재생합니다. 본체와 연결돼 있고, 본체에서 폴더 읽기(다시 스캔)를 해 둔 경우에 동작합니다.")
                        }
                    }
                    if qualityFirst {
                        Picker("같은 곡이 FLAC·DSD 로 둘 다 있을 때", selection: $qualityPrefer) {
                            Text("FLAC 등 PCM 우선").tag("pcm")
                            Text("DSD 우선").tag("dsd")
                            Text("고르지 않음(Apple Music)").tag("ask")
                        }
                        Button(role: .destructive) { UserDefaults.standard.removeObject(forKey: "apphone.qualityChoices"); rememberedChoices = 0 } label: {
                            Text("기억해 둔 곡별 선택 지우기 (\(rememberedChoices)곡)")
                        }
                        .disabled(rememberedChoices == 0)
                        .onAppear { rememberedChoices = (UserDefaults.standard.dictionary(forKey: "apphone.qualityChoices") ?? [:]).count }
                    }
                    Picker("음량 자동 조절 (ReplayGain)", selection: $normMode) {
                        Text("끔").tag("off")
                        Text("앨범 기준").tag("album")
                        Text("곡 기준").tag("track")
                    }
                    if normMode != "off" {
                        Picker("여유(올릴 수 있는 폭)", selection: $normHeadroom) {
                            Text("3 dB").tag(3.0)
                            Text("6 dB (권장)").tag(6.0)
                            Text("9 dB").tag(9.0)
                            Text("12 dB").tag(12.0)
                        }
                        Toggle("태그가 없으면 직접 재기", isOn: $normMeasure)
                        HelpText(short: "곡·앨범마다 다른 음량을 맞춥니다", long: "파일 태그의 ReplayGain 값으로 곡·앨범마다 다른 음량을 맞춥니다. 큰 음악은 줄이고 작은 클래식은 여유만큼 올립니다(전체가 그만큼 작아지니 앰프를 한 번 올려 두세요). 클래식은 '앨범 기준'을 권장합니다. 비트 퍼펙트 모드에서는 신호를 바꾸지 않고 재생 화면에 음량 차이만 안내합니다. 태그가 없는 파일은 받아 둔(또는 이 기기에 있는) 곡만 재생 중에 직접 재서 저장해 두고, 곧바로 적용하며 다음부터는 처음부터 적용됩니다. 직접 잰 값은 곡 기준입니다. DSD 는 그대로입니다.")
                    }
                    PlayerToggles(player: player)
                }

    }

    @ViewBuilder private var sourceSections: some View {
                Section {
                    Button { showingFolderPicker = true } label: {
                        Label("폴더 추가 (외장하드·파일 앱)", systemImage: "externaldrive.badge.plus")
                    }
                    Button { showingAddSMB = true } label: {
                        Label("SMB 서버 추가", systemImage: "network")
                    }
                    Button { showingAddMedia = true } label: {
                        Label("음악 서버 추가 (Jellyfin·DLNA)", systemImage: "server.rack")
                    }
                } footer: {
                    Text("외장하드는 아이폰에 연결한 뒤 '폴더 추가'에서 파일 앱의 해당 드라이브 폴더를 고르세요. 한 번 고르면 기억합니다.")
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red).font(.footnote) }
                }
                if registry.sources.contains(where: SourceRegistry.canScan) {
                    Section {
                        ForEach(registry.sources.filter(SourceRegistry.canScan), id: \.id) { s in
                            ScanStatusRow(registry: registry, source: s)
                        }
                        Toggle("충전 중·Wi-Fi 일 때 자동으로 갱신", isOn: $autoScan)
                    } header: { Text("폴더 목록(미리 읽어 저장)") } footer: {
                        Text("저장해 둔 폴더 목록으로 같은 곡 파일을 찾습니다(음질 우선). 목록이 없으면 처음부터 읽고, 하루가 지나면 다시 읽습니다. 바로 읽으려면 아래 등록된 소스의 ↻ 를 누르세요.")
                    }
                }
                Section("등록된 소스") {
                    if registry.sources.isEmpty {
                        Text("아직 없습니다.").foregroundStyle(.secondary)
                    }
                    ForEach(registry.sources, id: \.id) { s in
                        HStack {
                            Label(s.displayName, systemImage: s.symbolName)
                            Spacer()
                            if s.kind == .localFolder {
                                Button { renaming = (s.id, s.displayName); renameText = s.displayName } label: {
                                    Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityLabel("이름 바꾸기")
                                }
                                .buttonStyle(.borderless)
                            }
                            if SourceRegistry.canScan(s) {
                                if let scan = registry.libraryScans[s.id], scan.isScanning {
                                    ProgressView().controlSize(.small)
                                    Text("\(scan.foldersScanned)폴더").font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Button { registry.rescan(s) } label: {
                                        Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("다시 스캔")
                                }
                            }
                            if let smb = (s as? SMBFileSource)?.config {
                                Button { editingSMB = smb } label: {
                                    Image(systemName: "square.and.pencil").foregroundStyle(.secondary).accessibilityLabel("서버 정보 고치기")
                                }
                                .buttonStyle(.borderless)
                            } else if let media = (s as? MediaServerBacked)?.mediaConfig {
                                Button { editingMedia = media } label: {
                                    Image(systemName: "square.and.pencil").foregroundStyle(.secondary).accessibilityLabel("서버 정보 고치기")
                                }
                                .buttonStyle(.borderless)
                            }
                            if s.kind != .localDocuments {
                                Button { deleting = (s.id, s.displayName, false) } label: {
                                    Image(systemName: "trash").foregroundStyle(.red).accessibilityLabel("등록 지우기")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    .onDelete { offsets in
                        let list = registry.sources
                        for i in offsets { registry.remove(list[i]) }
                    }
                }
                if !registry.missingFolders.isEmpty {
                    Section {
                        ForEach(registry.missingFolders, id: \.id) { m in
                            HStack {
                                Label(m.name, systemImage: "externaldrive.badge.xmark").foregroundStyle(.secondary)
                                Spacer()
                                Button { renaming = (m.id, m.name); renameText = m.name } label: {
                                    Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityLabel("이름 바꾸기")
                                }
                                .buttonStyle(.borderless)
                                Button { deleting = (m.id, m.name, true) } label: {
                                    Image(systemName: "trash").foregroundStyle(.red).accessibilityLabel("등록 지우기")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .onDelete { offsets in
                            let list = registry.missingFolders
                            for i in offsets { registry.forgetMissingFolder(id: list[i].id) }
                        }
                    } header: { Text("연결 안 된 드라이브") } footer: {
                        Text("드라이브를 다시 연결하면 자동으로 돌아옵니다. 밀어서 지우면 등록이 해제됩니다.")
                    }
                }

    }

    @ViewBuilder private var cacheSections: some View {
                Section {
                    HStack {
                        Text("받아 둔 곡 보관 용량")
                        Spacer()
                        TextField("GB", value: Binding(get: { Double(cacheLimitMB) / 1024 },
                                                       set: { cacheLimitMB = max(0, Int(($0 * 1024).rounded())) }),
                                  format: .number.precision(.fractionLength(0...1)))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                        Text("GB").foregroundStyle(.secondary)
                    }
                    HStack {
                        ForEach([0, 10, 50, 100, 500], id: \.self) { gb in
                            Button(gb == 0 ? "끔" : "\(gb)GB") { cacheLimitMB = gb * 1024 }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                    Text(cacheInfo).font(.footnote).foregroundStyle(.secondary)
                    Toggle("셀룰러·핫스팟에서는 미리 받지 않기", isOn: $predownloadWifiOnly)
                    Toggle("충전 중일 때만 미리 받기", isOn: $predownloadChargingOnly)
                    Toggle("정해진 시간대에만 미리 받기", isOn: $windowOn)
                    if windowOn {
                        Picker("시작", selection: $windowStart) { ForEach(0..<24, id: \.self) { Text("\($0)시").tag($0) } }
                        Picker("끝", selection: $windowEnd) { ForEach(0..<24, id: \.self) { Text("\($0)시").tag($0) } }
                    }
                    Picker("느린 와이파이일 때", selection: $slowWifiMode) {
                        Text("자동").tag(0)
                        Text("항상 받은 뒤 재생").tag(1)
                        Text("항상 바로 스트리밍").tag(2)
                    }
                    Picker("재생 중 미리 받기", selection: $predownloadPlayMode) {
                        Text("멈춤").tag("pause")
                        Text("천천히").tag("slow")
                        Text("그대로").tag("full")
                    }
                    Button("보관한 곡 비우기") { TrackCache.shared.clear(includePinned: false); refreshCacheInfo() }
                    Button("미리 받아 둔 곡까지 모두 지우기", role: .destructive) { confirmClearAll = true }
                        .confirmationDialog("미리 받아 둔 곡까지 모두 지울까요?", isPresented: $confirmClearAll, titleVisibility: .visible) {
                            Button("모두 지우기", role: .destructive) { TrackCache.shared.clear(includePinned: true); refreshCacheInfo() }
                            Button("취소", role: .cancel) {}
                        } message: { Text("서버가 끊기면 들을 수 없게 되는 곡도 함께 지워집니다. 되돌릴 수 없습니다.") }
                } header: { Text("느린 와이파이 대비") } footer: {
                    HelpText(short: "보관 용량과 미리 받기 조건을 정합니다.", long: "보관 용량은 원하는 크기를 직접 적을 수 있고, 남은 저장 공간보다 크면 남은 공간의 80%까지만 씁니다. 미리 받아 둔 곡은 이 한도와 별개이며, 남은 공간이 1GB 아래면 미리 받기를 멈춥니다. 한 번 받은 곡은 보관했다가 다시 들을 때 바로 재생합니다(오래 안 들은 곡부터 지움). 폴더 메뉴의 '미리 받아 두기'로 받은 곡은 용량과 상관없이 남습니다. 서버에서 파일을 바꿔도 보관한 곡이 먼저 쓰이므로, 바꾼 곡이 안 바뀌면 비워 주세요.")
                }
                .task { refreshCacheInfo() }

    }

    @ViewBuilder private var cloudSections: some View {
                Section {
                    HStack {
                        Label("iCloud 동기화", systemImage: "icloud")
                        Spacer()
                        Text(cloud.isAvailable ? "켜짐" : "꺼짐").foregroundStyle(.secondary)
                    }
                    Text(cloud.lastMessage + (cloud.lastSync.map { " · " + $0.formatted(date: .omitted, time: .shortened) } ?? ""))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("지금 동기화") { cloud.sync(reason: "수동") }.disabled(!cloud.isAvailable)
                } header: { Text("iCloud") } footer: {
                    Text("같은 Apple 계정의 다른 기기와 SMB 서버 정보·파일 플레이리스트를 맞춥니다. SMB 비밀번호는 iCloud 키체인으로 옮겨지므로 설정 ▸ Apple 계정 ▸ iCloud ▸ 암호 및 키체인이 켜져 있어야 합니다. 외장하드 폴더는 기기마다 따로입니다.")
                }
    }
}

extension SettingsView {
    fileprivate func refreshCacheInfo() {
        Task.detached {
            let u = TrackCache.shared.usage()
            let f = ByteCountFormatter()
            var text = "보관 중 \(f.string(fromByteCount: u.cached)) · 미리 받아 둔 곡 \(f.string(fromByteCount: u.pinned))"
            let part = TrackCache.shared.partialBytes()
            if part > 0 { text += " · 받다 만 파일 \(f.string(fromByteCount: part))" }
            if let free = TrackCache.freeBytes() { text += " · 남은 공간 \(f.string(fromByteCount: free))" }
            let want = TrackCache.shared.requestedLimitBytes, eff = TrackCache.shared.limitBytes
            if want > eff { text += "\n남은 공간보다 커서 실제로는 \(f.string(fromByteCount: eff))(남은 공간의 80%)까지만 보관합니다." }
            await MainActor.run { cacheInfo = text }
        }
    }

    /// 듣던 대기열을 저장하고 이 기기를 리모트로 바꾼다(재시작 뒤 본체에 연결되면 이어 재생).
    fileprivate func handOut() {
        var carried = false
        if let i = player.currentIndex, player.queue.indices.contains(i) {
            PendingHandout.save(
                tracks: player.queue.map { DirectTrackRef(sourceID: $0.sourceID, path: $0.path, title: $0.title) },
                index: i, time: player.currentTime)
            carried = true
        }
        player.pausePlayback()
        player.saveSession(force: true)
        AppRole.save(.remote)
        handoutNote = carried
            ? "리모트로 바꿨고 대기열을 저장했습니다. 앱을 완전히 종료한 뒤 다시 여세요. 본체에 연결되면 이어서 재생합니다."
            : "리모트로 바꿨습니다. 재생 중인 대기열이 없어 넘기지 않았습니다. 앱을 완전히 종료한 뒤 다시 여세요."
    }
}


/// 서버 하나의 폴더 목록 저장 상태: 저장된 폴더 수와 마지막 갱신 시각.
private struct ScanStatusRow: View {
    @ObservedObject var registry: SourceRegistry
    let source: any FileSource
    @State private var folders = 0

    private var scanning: Bool { registry.libraryScans[source.id]?.isScanning == true }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayName)
                Text(statusText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if scanning { ProgressView().controlSize(.small) }
        }
        .task(id: scanning) { folders = await registry.cachedFolderCount(source.id) }
    }

    private var statusText: String {
        if scanning { return "읽는 중… \(registry.libraryScans[source.id]?.foldersScanned ?? 0)폴더" }
        guard folders > 0 else { return registry.lastScanDate(source.id) == nil ? "저장된 목록 없음" : "곡 파일 없음" }
        if let d = registry.lastScanDate(source.id) {
            return "폴더 \(folders)개 저장 · 마지막 갱신 " + d.formatted(.relative(presentation: .named))
        }
        return "폴더 \(folders)개 저장"
    }
}


/// 플레이어를 지켜보는 것은 이 두 스위치뿐 — 재생 중 다시 그려지는 범위를 여기로 좁힌다
private struct PlayerToggles: View {
    @ObservedObject var player: AudioPlayer

    var body: some View {
        Toggle(isOn: $player.bitPerfectMode) {
            Label("비트퍼펙트 모드", systemImage: "waveform")
        }
        HelpText(short: "DAC 로 신호를 그대로 보냄(앱 볼륨 무시)", long: "볼륨을 100%로 고정해 DAC 로 신호를 그대로 보냅니다. 리모컨 볼륨 변경은 무시되므로 듣는 크기는 DAC·앰프에서 맞추고, 아이폰 볼륨은 최대로 두세요.")
        Toggle(isOn: $player.liveDSD) {
            Label("DSD 바로 재생", systemImage: "bolt.fill")
        }
        HelpText(short: "변환하면서 바로 재생", long: "DSD 를 전부 변환할 때까지 기다리지 않고 변환하면서 바로 재생합니다. 시작하지 못하면 예전 방식으로 재생합니다.")
    }
}

/// 설정 첫 화면의 한 줄: 색 아이콘 + 제목 + 현재 상태 한 줄.
private struct SettingsRow: View {
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 짧은 한 줄 설명과 눌러서 펼치는 자세한 설명.
private struct HelpText: View {
    let short: String
    let long: String
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(short).font(.caption).foregroundStyle(.secondary)
                Button(open ? "접기" : "자세히") { withAnimation(.easeInOut(duration: 0.2)) { open.toggle() } }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
            if open {
                Text(long).font(.caption).foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
    }
}
