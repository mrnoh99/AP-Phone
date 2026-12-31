import SwiftUI
import UIKit

/// 리모컨 모드(아이폰) — Apple Music 재생 화면과 동일한 UX.
/// AirPlay 가 아니라 연결된 이 폰의 Music 앱으로 재생한다(USB DAC → SACD 30n 출력).
struct RemoteControlView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService

    @State private var volume: Float = 0.5
    @State private var draggingVolume = false
    @State private var lastVolumeSend = Date.distantPast
    /// 탭 직후 재생/일시정지 아이콘을 바로 바꾸기 위한 낙관적 상태
    @State private var playOverride: Bool?
    @State private var showLyrics = false
    @State private var showDiag = false
    @State private var showHostSwitch = false
    @State private var showOutputDetail = false
    @State private var showQueue = false
    @State private var showDetail = false
    /// 넓은 화면(iPad·Mac)에서 앨범아트 옆에 펼치는 패널 — Music 앱의 가사/대기열
    enum SidePanel { case lyrics, queue }
    @State private var sidePanel: SidePanel?

    private var isPlaying: Bool { playOverride ?? app.nowPlaying?.isPlaying ?? false }
    private var shuffleOn: Bool { (app.nowPlaying?.shuffleMode ?? 0) == 1 }
    private var repeatMode: Int { app.nowPlaying?.repeatMode ?? 0 }
    private var hasTrack: Bool {
        guard let np = app.nowPlaying else { return false }
        return !np.title.isEmpty && np.title != "재생 중인 곡 없음"
    }

    /// 지금 조종하는 엔진(Apple Music 은 이 폰 PhoneToPad, 외장하드 재생은 FWPlayer)과 연결돼 있는지
    private var linked: Bool { app.engineConnected(net) }

    private var statusColor: Color {
        if linked { return .green }
        if net.statusDetail.contains("연결 중") || net.statusDetail.contains("발견")
            || net.statusDetail.contains("검색") || net.statusDetail.contains("다시") { return .orange }
        return .red
    }

    var body: some View {
        ZStack {
            // 앨범아트 색 기반 배경 그라데이션 (Apple Music 느낌)
            LinearGradient(colors: [app.themeAccent.opacity(0.55), app.themeAccent.opacity(0.12), .black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.6), value: app.themeAccent)

            GeometryReader { geo in
                // 이 폰 가로: 왼쪽 큰 앨범아트 + 오른쪽 컨트롤 (iPad Music 앱 레이아웃)
                if geo.size.width > 740 && geo.size.width > geo.size.height {
                    wideLayout(geo)
                } else {
                    verticalLayout(geo)
                }
            }
        }
        // 재생 화면을 아래로 내려 닫는 그래버 + (Classical) 워드마크
        .overlay(alignment: .top) {
            VStack(spacing: 2) {
                Button { app.showNowPlaying = false } label: {
                    Image(systemName: "chevron.compact.down")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("재생 화면 닫기")
                .buttonStyle(.plain)
                if app.isClassical {
                    Text("Classical")
                        .font(.system(.subheadline, design: .serif).weight(.semibold))
                        .tracking(3)
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
        }
        .sheet(isPresented: $showLyrics) { LyricsSheet(app: app) }
        .sheet(isPresented: $showDetail) { DetailSheet(app: app) }
        .sheet(isPresented: $showDiag) { DiagnosticsView(app: app, net: net) }
        .sheet(isPresented: $showHostSwitch) { HostSwitchSheet(fw: app.fw) }
        .sheet(isPresented: $showOutputDetail) { outputDetailSheet }
        .sheet(isPresented: $showQueue) {
            if app.activeEngine == .files {
                FilesQueueView(app: app, fw: app.fw)
            } else {
                QueueView(app: app, title: "재생 대기열", items: []) { _, _ in }
            }
        }
        .onChange(of: app.nowPlaying?.volume) { _, newValue in
            if let v = newValue, !draggingVolume { volume = v }
        }
        .onChange(of: app.nowPlaying?.isPlaying) { _, _ in playOverride = nil }
        // 곡이 바뀌거나 화면이 열리면 별표 상태를 플레이어에게 확인한다
        .onChange(of: app.nowPlaying?.storeID) { _, new in
            if let new, !new.isEmpty { app.requestFavorite(storeID: new) }
        }
        .onAppear {
            if let sid = app.nowPlaying?.storeID, !sid.isEmpty { app.requestFavorite(storeID: sid) }
        }
    }

    // MARK: - 레이아웃

    /// 아이폰 · 이 폰 세로: 수직 (큰 아트 → 제목 → 진행바 → 컨트롤 → 하단)
    private func verticalLayout(_ geo: GeometryProxy) -> some View {
        let compact = geo.size.height < 740
        let artFull = max(150, min(geo.size.width - 56, geo.size.height * (compact ? 0.40 : 0.48)))
        let playIcon: CGFloat = compact ? 46 : 54
        let sideIcon: CGFloat = compact ? 30 : 34
        let colWidth: CGFloat = geo.size.width > 600 ? 600 : 520

        return VStack(spacing: compact ? 12 : 20) {
            if !linked { disconnectedBanner }
            Spacer(minLength: 0)
            artwork(size: artFull)
            titleRow
            ProgressBar(app: app, accent: .white)
                .opacity(app.playback != nil ? 1 : 0)
            transport(playIcon: playIcon, sideIcon: sideIcon)
            volumeRow
            NextUpRow(app: app)
            bottomRow
            Spacer(minLength: 0)
            Text(AppInfo.credit).font(.system(size: 9)).foregroundStyle(.white.opacity(0.35))
        }
        .padding(.horizontal, compact ? 22 : 28)
        .padding(.top, compact ? 10 : 18)
        .padding(.bottom, compact ? 6 : 12)
        .frame(maxWidth: colWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// iPad·Mac 넓은 화면(Music 앱 방식): 왼쪽에 앨범아트·제목·진행바·컨트롤을 한 줄기로 세우고,
    /// 가사나 대기열을 누르면 오른쪽에 패널이 펼쳐진다. 패널이 없으면 컨트롤 줄기가 가운데에 온다.
    private func wideLayout(_ geo: GeometryProxy) -> some View {
        let panelOpen = sidePanel != nil
        let columnWidth = min(panelOpen ? geo.size.width * 0.42 : 560, 560)
        let artSize = max(200, min(columnWidth, geo.size.height * 0.5))

        return HStack(spacing: 40) {
            VStack(spacing: 20) {
                if !linked { disconnectedBanner }
                Spacer(minLength: 0)
                artwork(size: artSize)
                titleRow
                ProgressBar(app: app, accent: .white)
                    .opacity(app.playback != nil ? 1 : 0)
                transport(playIcon: 56, sideIcon: 36)
                volumeRow
                bottomButtons(togglesPanel: true)
                Spacer(minLength: 0)
            }
            .frame(width: columnWidth)

            if let panel = sidePanel {
                sidePanelView(panel)
                    .frame(maxWidth: 640, maxHeight: .infinity)
                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 48)
        .padding(.vertical, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.25), value: sidePanel)
        .overlay(alignment: .bottom) {
            Text(AppInfo.credit).font(.system(size: 10)).foregroundStyle(.white.opacity(0.35))
                .padding(.bottom, 10)
        }
    }

    @ViewBuilder private func sidePanelView(_ panel: SidePanel) -> some View {
        switch panel {
        case .lyrics:
            LyricsSheet(app: app, embedded: true)
        case .queue:
            if app.activeEngine == .files {
                FilesQueueView(app: app, fw: app.fw, embedded: true)
            } else {
                QueueView(app: app, title: "재생 대기열", items: [], onPlay: { _, _ in }, embedded: true)
            }
        }
    }

    // MARK: - 앨범아트 (재생 중이면 크게+그림자, 일시정지면 축소 — Apple Music breathing)

    private func artwork(size: CGFloat) -> some View {
        let scale: CGFloat = isPlaying ? 1 : 0.82
        return AlbumArtView(data: hasTrack ? app.nowPlaying?.artworkJPEG : nil)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 1))
            .scaleEffect(scale)
            .shadow(color: .black.opacity(isPlaying ? 0.45 : 0.0),
                    radius: isPlaying ? 22 : 0, y: 12)
            .overlay {
                if app.awaitingPlayback {
                    ProgressView().tint(.white).scaleEffect(1.2)
                }
            }
            .opacity(app.awaitingPlayback ? 0.6 : 1)
            .animation(.spring(response: 0.42, dampingFraction: 0.72), value: isPlaying)
            .animation(.easeInOut(duration: 0.2), value: app.awaitingPlayback)
    }

    // MARK: - 제목/아티스트 + ⋯

    /// 곡 아래 형식 배지: 파일은 이 폰가 알려 준 "FLAC · 96 kHz", Apple Music 은 이름만
    private var formatBadgeText: String? {
        guard let np = app.nowPlaying, !np.title.isEmpty, np.title != "재생 중인 곡 없음" else { return nil }
        if app.activeEngine == .files {
            if let out = np.output, out.portType == "FWPlayer", let f = out.portName, !f.isEmpty { return f }
            return nil
        }
        if let q = np.catalog?.badgeQuality { return "Apple Music · \(q) 제공" }
        return "Apple Music"
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(app.nowPlaying?.title ?? "재생 중인 곡 없음")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let artist = app.nowPlaying?.artist, !artist.isEmpty {
                    Text(artist)
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
                if let badge = formatBadgeText {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                        .padding(.top, 3)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            // 별표: 즐겨찾기(좋아하는 음악)에 추가/해제. Apple Music 카탈로그 곡 ID 가 있는 곡만(로컬 파일은 불가)
            if let sid = app.nowPlaying?.storeID, !sid.isEmpty {
                let loved = app.isFavorite(sid, itemID: app.nowPlaying?.itemID)
                Button { app.toggleFavorite(storeID: sid, title: app.nowPlaying?.title) } label: {
                    Image(systemName: loved ? "star.fill" : "star")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(loved ? Color.yellow : Color.white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.white.opacity(0.18)))
                }
                .buttonStyle(.plain)
                .disabled(!net.isConnected)
                .accessibilityLabel(loved ? "즐겨찾기 해제" : "즐겨찾기에 추가")
            } else if app.activeEngine == .files, let t = app.fw.currentTrack.flatMap(FWMapping.queueTrack(from:)) {
                // 외장하드(파일) 재생 중: FWPlayer 의 즐겨찾기 — 해제도 된다
                FilesNowPlayingStar(fw: app.fw, track: t)
            }
            Menu {
                Button { app.toggleRemoteShuffle() } label: {
                    Label(shuffleOn ? "셔플 끄기" : "셔플 켜기", systemImage: "shuffle")
                }
                Button { app.toggleRemoteRepeat() } label: {
                    Label(repeatLabel, systemImage: repeatMode == 1 ? "repeat.1" : "repeat")
                }
                Divider()
                Button { showDetail = true } label: { Label("상세 정보", systemImage: "info.circle") }
                Button { showLyrics = true } label: { Label("가사", systemImage: "quote.bubble") }
                if app.activeEngine == .files {
                    Button { app.openCurrentFolder() } label: { Label("폴더로 이동", systemImage: "folder") }
                    if let t = app.fw.currentTrack.flatMap(FWMapping.queueTrack(from:)) {
                        PlayOriginalButton(app: app, track: t)
                    }
                } else {
                    Button { app.openCurrentAlbum() } label: { Label("앨범으로 이동", systemImage: "square.stack") }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.white.opacity(0.18)))
            }
            .disabled(!linked)
        }
    }

    private var repeatLabel: String {
        switch repeatMode {
        case 1: return "반복: 한 곡"
        case 2: return "반복: 전체"
        default: return "반복 켜기"
        }
    }

    // MARK: - 트랜스포트

    private func transport(playIcon: CGFloat, sideIcon: CGFloat) -> some View {
        HStack(spacing: 0) {
            transportButton("backward.fill", size: sideIcon, label: "이전 곡") { Haptics.light(); app.sendCommand(.prev) }
            Spacer(minLength: 0)
            transportButton(isPlaying ? "pause.fill" : "play.fill", size: playIcon, label: isPlaying ? "일시정지" : "재생") {
                Haptics.light()
                playOverride = !isPlaying
                app.sendPlayPause()
            }
            Spacer(minLength: 0)
            transportButton("forward.fill", size: sideIcon, label: "다음 곡") { Haptics.light(); app.sendCommand(.next) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 28)
        .disabled(!linked)
        .opacity(linked ? 1 : 0.4)
    }

    private func transportButton(_ system: String, size: CGFloat, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: size, weight: .regular))
                .contentTransition(.symbolEffect(.replace))
                .frame(minWidth: 56, minHeight: 56)   // 손가락으로 누르기 쉬운 크기
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }

    // MARK: - 볼륨

    private var volumeRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill").font(.footnote).foregroundStyle(.white.opacity(0.5))
            AccentSlider(value: $volume, accent: .white) { editing in
                draggingVolume = editing
                if editing { Haptics.light() }   // 손을 댄 순간(슬라이더를 잡음). 뗄 때는 sendVolume 이 울린다
                if !editing { app.sendVolume(volume, final: true) }
            }
            Image(systemName: "speaker.wave.3.fill").font(.footnote).foregroundStyle(.white.opacity(0.5))
        }
        // 드래그 중에도 초당 약 16회까지 중간값을 보내 소리가 따라오게 한다(손을 떼면 최종값 1회 확정)
        .onChange(of: volume) { _, v in
            guard draggingVolume, Date().timeIntervalSince(lastVolumeSend) >= 0.06 else { return }
            lastVolumeSend = Date()
            app.sendVolume(v, final: false)
        }
        .disabled(!linked)
        .opacity(linked ? 1 : 0.4)
    }

    // MARK: - 하단: 가사 / 출력(이 폰) / 대기열

    /// 지금 곡의 앨범으로 이동 (보관함의 앨범 화면)
    private var albumButton: some View {
        let isFiles = app.activeEngine == .files
        return Button { Haptics.light(); isFiles ? app.openCurrentFolder() : app.openCurrentAlbum() } label: {
            VStack(spacing: 2) {
                Image(systemName: isFiles ? "folder" : "square.stack").font(.system(size: 20)).frame(width: 30, height: 26)
                Text(isFiles ? "폴더" : "앨범").font(.system(size: 10, weight: .semibold))
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(hasTrack ? 0.85 : 0.35))
        .disabled(!hasTrack)
        .accessibilityLabel(isFiles ? "폴더로 이동" : "앨범으로 이동")
    }

    /// 슬립 타이머: 정해 둔 시간 뒤에 재생을 멈춘다. 켜져 있으면 강조색으로 표시한다.
    private var sleepButton: some View {
        Menu {
            ForEach([15, 30, 45, 60, 90], id: \.self) { m in
                Button { app.setSleepTimer(minutes: m) } label: { Label("\(m)분 뒤 멈춤", systemImage: "moon.zzz") }
            }
            if app.sleepTimerEnd != nil {
                Button(role: .destructive) { app.setSleepTimer(minutes: nil) } label: { Label("슬립 타이머 끄기", systemImage: "moon.zzz.fill") }
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: app.sleepTimerEnd != nil ? "moon.zzz.fill" : "moon.zzz").font(.system(size: 20)).frame(width: 30, height: 26)
                if let end = app.sleepTimerEnd {
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text("\(max(1, Int(ceil(end.timeIntervalSinceNow / 60))))분").font(.system(size: 10, weight: .semibold))
                    }
                } else {
                    Text("타이머").font(.system(size: 10, weight: .semibold))
                }
            }
        }
        .menuOrder(.fixed)
        .foregroundStyle(app.sleepTimerEnd != nil ? app.themeAccent : .white.opacity(0.85))
        .accessibilityLabel("슬립 타이머")
    }

    private var bottomRow: some View { bottomButtons(togglesPanel: false) }

    /// `togglesPanel`: 넓은 화면에서는 가사·대기열이 시트 대신 옆 패널을 켜고 끈다(켜진 것은 강조색)
    private func bottomButtons(togglesPanel: Bool) -> some View {
        HStack {
            Spacer()
            Button {
                Haptics.light()
                if togglesPanel { sidePanel = sidePanel == .lyrics ? nil : .lyrics } else { showLyrics = true }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "quote.bubble").font(.system(size: 20)).frame(width: 30, height: 26)
                    Text("가사").font(.system(size: 10, weight: .semibold))
                }
            }
            .accessibilityLabel("가사")
            .buttonStyle(.plain)
            .foregroundStyle(togglesPanel && sidePanel == .lyrics ? app.themeAccent : .white.opacity(0.85))

            Spacer()
            albumButton
            Spacer()
            sleepButton
            Spacer()
            outputButton
            Spacer()

            // Apple Music 처럼 이 위치는 재생 대기열 (보관함으로 가려면 옆의 '앨범' 버튼)
            Button {
                Haptics.light()
                if togglesPanel { sidePanel = sidePanel == .queue ? nil : .queue } else { showQueue = true }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "list.bullet").font(.system(size: 20)).frame(width: 30, height: 26)
                    Text("대기열").font(.system(size: 10, weight: .semibold))
                }
            }
            .accessibilityLabel("재생 대기열")
            .buttonStyle(.plain)
            .foregroundStyle(togglesPanel && sidePanel == .queue ? app.themeAccent : .white.opacity(0.85))
            Spacer()
        }
        .padding(.top, 2)
    }

    /// 출력 경로 — AirPlay 가 아니라 "이 아이폰 Music → USB DAC(SACD 30n)" 임을 나타낸다.
    private var outputButton: some View {
        Menu {
            Text(linked
                 ? (app.activeEngine == .files
                    ? (LocalLoopback.isOn ? "출력: 이 기기(외장하드 파일)" : "출력: \(app.fw.playerName ?? "본체")")
                    : (LocalLoopback.isOn ? "출력: 이 기기 Music" : "출력: \(net.connectedPeerNames.first ?? app.fw.playerName ?? "본체") Music"))
                 : (LocalLoopback.isOn ? "이 기기의 플레이어 연결 안 됨" : "본체 연결 안 됨"))
            if linked {
                if app.activeEngine == .files, let info = app.fw.state?.outputInfo {
                    ForEach(info.components(separatedBy: "\n"), id: \.self) { Text($0) }
                } else if app.activeEngine == .files, let dev = app.fw.state?.outputDevice {
                    Text("출력 장치: \(dev)")   // 재생 전에도 본체의 DAC 를 보여 준다
                }
                // 긴 안내 문구(※ …)는 메뉴를 화면보다 길게 만들어 아래 항목을 못 누르게 하므로 뺀다(연결 진단 화면에서 볼 수 있다)
                ForEach((app.nowPlaying?.outputLines ?? []).filter { !$0.hasPrefix("※") }, id: \.self) { Text($0) }
            }
            if app.activeEngine == .appleMusic, net.isConnected, !net.connectedPeerNames.isEmpty {
                Text("연결: \(net.connectedPeerNames.joined(separator: ", "))")
            }
            Divider()
            Button { showOutputDetail = true } label: { Label("출력 정보 자세히", systemImage: "info.circle") }
            Button { showDiag = true } label: { Label("연결 진단", systemImage: "stethoscope") }
            Button { net.rescan() } label: { Label("다시 연결", systemImage: "arrow.clockwise") }
            if !LocalLoopback.isOn {
                Button { showHostSwitch = true } label: { Label("본체 바꾸기", systemImage: "externaldrive.connected.to.line.below") }
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: linked ? "hifispeaker.2.fill" : "hifispeaker")
                    .font(.system(size: 20)).frame(width: 30, height: 26)
                Text(linked ? outputBadgeText : "연결")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(linked ? (outputIsConverted ? Color.orange : app.themeAccent) : .white.opacity(0.55))
        }
        // 화면 아래쪽 버튼의 메뉴는 기본적으로 항목 순서가 뒤집혀 보일 수 있다 — 출력 정보가 항상 맨 위에 오도록 순서를 고정한다
        .menuOrder(.fixed)
    }

    /// 출력 정보 전체(메뉴에는 짧은 줄만 두고, 긴 설명은 여기서 본다)
    private var outputDetailSheet: some View {
        NavigationStack {
            List {
                Section("지금 출력") {
                    if !LocalLoopback.isOn, let host = app.fw.playerName {
                        Label("본체: \(host)", systemImage: "hifispeaker.fill")
                    }
                    Text(outputBadgeText)
                    if app.activeEngine == .files, let info = app.fw.state?.outputInfo {
                        ForEach(info.components(separatedBy: "\n"), id: \.self) { Text($0) }
                    } else {
                        ForEach(app.nowPlaying?.outputLines ?? [], id: \.self) { Text($0).font(.callout) }
                    }
                }
                if app.activeEngine == .files, outputIsConverted {
                    Section {
                        Text("곡의 샘플레이트와 출력 장치의 샘플레이트가 달라 변환되어 나가고 있습니다. USB DAC 를 직접 연결했는지, DAC 가 해당 샘플레이트를 지원하는지 확인하세요.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Text("DAC 표시창에 나오는 샘플레이트가 실제로 들어간 신호입니다. 이 화면의 값은 재생하는 기기가 읽은 참고 값입니다.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("출력 정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("완료") { showOutputDetail = false } } }
        }
        .presentationDetents([.medium, .large])
    }

    /// 스피커 아래 한 줄 배지: 파일 재생이면 실제 출력 샘플레이트(곡과 다르면 ⚠️), Apple Music 이면 기존 값
    private var outputBadgeText: String {
        if app.activeEngine == .files {
            if let info = app.fw.state?.outputInfo,
               let line = info.components(separatedBy: "\n").first(where: { $0.hasPrefix("출력 샘플레이트: ") }) {
                var t = line.replacingOccurrences(of: "출력 샘플레이트: ", with: "")
                if let r = t.range(of: " ⚠️") { t = String(t[..<r.lowerBound]) + " ⚠️" }
                else if let r = t.range(of: " (곡과") { t = String(t[..<r.lowerBound]) }
                return t
            }
            return "파일"
        }
        return app.nowPlaying?.output?.rateText ?? (LocalLoopback.isOn ? "이 기기" : (net.connectedPeerNames.first ?? app.fw.playerName ?? "본체"))
    }

    /// 출력이 곡의 샘플레이트와 달라 변환되고 있는가(배지를 주황색으로)
    private var outputIsConverted: Bool {
        app.activeEngine == .files && (app.fw.state?.outputInfo?.contains("⚠️") ?? false)
    }

    // MARK: - 미연결 배너

    private var disconnectedBanner: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(net.statusDetail)
                .font(.caption).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
            Spacer(minLength: 0)
            if net.startFailed, let url = URL(string: UIApplication.openSettingsURLString) {
                Link("설정", destination: url).font(.caption)
            }
            Button { net.rescan() } label: { Image(systemName: "arrow.clockwise") }.font(.caption).accessibilityLabel("다시 찾기")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.1), in: Capsule())
    }
}

/// 앨범아트 — 데이터가 바뀔 때만 1회 디코드.
struct AlbumArtView: View {
    let data: Data?
    @State private var img: UIImage?

    var body: some View {
        Group {
            if let img {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.08)
                    Image(systemName: "music.note")
                        .font(.system(size: 44, weight: .thin))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .task(id: data) {
            let d = data
            img = await Task.detached(priority: .userInitiated) { d.flatMap { UIImage(data: $0) } }.value
        }
    }
}

/// 상세 정보 시트 (⋯ 메뉴에서 열림)
struct DetailSheet: View {
    @ObservedObject var app: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                if let np = app.nowPlaying {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(np.title).font(.title3.bold())
                        if !np.artist.isEmpty { Text(np.artist).foregroundStyle(.secondary) }
                        Divider()
                        TrackMetaView(np: np, maxWidth: .infinity)
                        if np.catalog != nil || np.lyrics?.isEmpty == false {
                            CatalogInfoView(info: np.catalog, lyrics: np.lyrics, maxWidth: .infinity)
                        }
                        let outputLines = np.outputLines
                        if !outputLines.isEmpty {
                            Divider()
                            Text("음질 · 출력").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(outputLines, id: \.self) {
                                Text($0).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("재생 중인 곡이 없습니다.").foregroundStyle(.secondary).padding(40)
                }
            }
            .navigationTitle("상세 정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }
}

/// 볼륨 슬라이더 — Apple Music 스타일: 손잡이 없는 얇은 막대(터치 시 살짝 두꺼워짐).
struct AccentSlider: View {
    @Binding var value: Float           // 0...1
    var accent: Color = .white
    var onEditingChanged: (Bool) -> Void

    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h: CGFloat = dragging ? 11 : 7          // 터치하면 살짝 두꺼워짐
            let clamped = CGFloat(min(max(value, 0), 1))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: h)
                Capsule()
                    .fill(accent)
                    .frame(width: max(h, clamped * w), height: h)
            }
            .frame(width: w, height: 24, alignment: .center)   // 넉넉한 터치 영역
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.15), value: dragging)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        dragging = true
                        onEditingChanged(true)
                        value = Float(min(max(g.location.x / w, 0), 1))
                    }
                    .onEnded { _ in
                        dragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 24)
    }
}

/// 둥근 트랜스포트 버튼 (지름·아이콘 크기 지정 가능)
struct ControlButton: View {
    let system: String
    var diameter: CGFloat = 64
    var iconSize: CGFloat = 38
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: iconSize, weight: .medium))
                .frame(width: diameter, height: diameter)
        }
        .buttonStyle(.plain)
    }
}

/// 앨범 카드와 재생 버튼 사이: 작곡가 / 앨범 아티스트 / 발매일 (있는 항목만)
struct TrackMetaView: View {
    let np: NowPlayingMessage
    var maxWidth: CGFloat = 300

    var body: some View {
        VStack(spacing: 2) {
            if let c = np.composer, !c.isEmpty { row("작곡", c) }
            if let aa = np.albumArtist, !aa.isEmpty, aa != np.artist { row("앨범 아티스트", aa) }
            if let rd = np.releaseDate, !rd.isEmpty { row("발매", rd) }
        }
        .frame(maxWidth: maxWidth)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(width: 76, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }
}

/// 카탈로그(MusicKit/iTunes) 상세 정보 + (있으면)내장 가사 — 헤더 탭으로 펼치기/접기.
struct CatalogInfoView: View {
    var info: CatalogInfo? = nil
    var lyrics: String? = nil
    var maxWidth: CGFloat = 300
    @State private var expanded = false

    private var hasLyrics: Bool { (lyrics?.isEmpty == false) }

    var body: some View {
        VStack(spacing: 4) {
            // 펼치기/접기 토글 헤더
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text("상세 정보")
                        .font(.caption.weight(.semibold))
                    if hasLyrics {
                        Image(systemName: "quote.bubble").font(.caption2).foregroundStyle(.tertiary)
                    }
                    if let s = info?.source, !s.isEmpty {
                        Text(s).font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(spacing: 2) {
                    if let info {
                        if let v = info.workName, !v.isEmpty { row("작품", v) }
                        if let m = movementText { row("악장", m) }
                        if let v = info.composerName, !v.isEmpty { row("작곡", v) }
                        if let g = info.genres, !g.isEmpty { row("장르", g.joined(separator: ", ")) }
                        if let q = info.qualityText { row("제공 음질", q) }
                        if let v = info.albumTitle, !v.isEmpty { row("앨범", v) }
                        if let t = trackText { row("트랙", t) }
                        if let d = info.durationSeconds, d > 0 { row("길이", timeString(d)) }
                        if let v = info.releaseDate, !v.isEmpty { row("발매", v) }
                        if info.isExplicit == true { row("등급", "Explicit") }
                        if let v = info.isrc, !v.isEmpty { row("ISRC", v) }
                        if let urlStr = info.appleMusicURL, let url = URL(string: urlStr) {
                            HStack(spacing: 8) {
                                Text("Apple Music")
                                    .font(.caption2).foregroundStyle(.tertiary)
                                    .frame(width: 76, alignment: .leading)
                                Link("열기", destination: url).font(.caption)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    if let ly = lyrics, !ly.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("가사")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                            Text(ly)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .padding(.top, 4)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: maxWidth)
    }

    private var movementText: String? {
        guard let info, let name = info.movementName, !name.isEmpty else { return nil }
        if let n = info.movementNumber, let c = info.movementCount { return "\(name) (\(n)/\(c))" }
        if let n = info.movementNumber { return "\(name) (\(n))" }
        return name
    }

    private var trackText: String? {
        guard let info, let t = info.trackNumber else { return nil }
        if let d = info.discNumber, d > 1 { return "Disc \(d) · \(t)" }
        return "\(t)"
    }

    private func timeString(_ t: Double) -> String {
        let total = Int(t.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(width: 76, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }
}

/// 진행바 + 경과/남은 시간. 위치는 1초마다 받고, 그 사이는 로컬에서 보간한다. 드래그로 seek.
struct ProgressBar: View {
    @ObservedObject var app: AppModel
    var accent: Color = .white
    @State private var dragFraction: Double?

    var body: some View {
        let dur = app.playback?.duration ?? 0
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let elapsed = dragFraction.map { $0 * dur } ?? app.currentElapsed()
            let frac = dur > 0 ? min(max(elapsed / dur, 0), 1) : 0
            VStack(spacing: 3) {
                GeometryReader { geo in
                    let w = geo.size.width
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.22)).frame(height: 6)
                        Capsule().fill(accent).frame(width: max(6, CGFloat(frac) * w), height: 6)
                    }
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { g in
                                guard dur > 0 else { return }
                                dragFraction = Double(min(max(g.location.x / w, 0), 1))
                            }
                            .onEnded { _ in
                                if let f = dragFraction, dur > 0 { app.sendSeek(to: f * dur); Haptics.light() }
                                dragFraction = nil
                            }
                    )
                }
                .frame(height: 22)
                HStack {
                    Text(timeString(elapsed))
                    Spacer()
                    Text(dur > 0 ? "-" + timeString(max(0, dur - elapsed)) : "--:--")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(height: 40)
        .opacity(app.playback != nil ? 1 : 0)   // 길이를 아직 모르면(파일 로딩 전) 자리는 유지하고 "--:--" 로 표시
    }

    private func timeString(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let total = Int(t.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}


/// 눌렀을 때 살짝 작아지고 흐려지는 버튼 스타일(카드·재생 버튼 공용).
struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
