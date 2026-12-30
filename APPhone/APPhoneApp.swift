import Combine
import RemoteKit
import SwiftUI

/// AP-Phone: AllPlayerRemote 와 같은 화면(RemoteKit)을 쓰되, 재생은 이 아이폰 안의 AllPlayer 엔진이 한다.
/// 엔진(파일 재생·Apple Music·대기열 = RemoteControlServer/AppleMusicHost)은 AllPlayer 의 코드를 그대로 쓰고,
/// 역할(AppRole): 단독·본체는 이 기기의 엔진으로 재생하고(본체는 근처 리모트도 받는다), 리모트는 엔진 없이 근처 본체를 조작한다.
@main
struct APPhoneApp: App {
    /// 이 기기의 역할(처음엔 없음 → 역할 선택 화면). 바꾼 역할은 앱을 다시 열면 적용된다.
    @State private var role: AppRole?
    /// 단독·본체일 때만 만든다. 리모트는 오디오 엔진을 만들지 않는다.
    @State private var services: Services?
    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundedAt: Date?

    init() {
        DeviceName.restoreIfNeeded()   // 재설치로 지워진 기기 이름을 키체인에서 되살린다(엔진이 이름을 읽기 전에)
        let stored = AppRole.stored()
        _role = State(initialValue: stored)
        if let stored {
            _services = State(initialValue: Self.activate(stored))
        }
    }

    /// 역할에 맞는 플래그를 맞추고, 엔진이 필요한 역할이면 엔진 묶음을 만든다. 설정 화면 연결도 여기서 한다.
    @MainActor private static func activate(_ role: AppRole) -> Services? {
        AppRole.applyFlags(role)
        guard role.runsEngine else {
            RemoteKitHooks.manageTitle = "설정 · 역할 · 연결"
            RemoteKitHooks.manageSources = { AnyView(RemoteRoleSettings()) }
            RemoteLite.start()      // 같은 NAS 서버가 이 기기에도 있으면 목록·표지를 본체 없이 직접 읽는다
            return nil
        }
        let registry = SourceRegistry()
        let playlists = PlaylistManager()
        let artwork = ArtworkStore()
        let player = AudioPlayer(registry: registry, playlists: playlists, artwork: artwork)
        let s = Services(
            registry: registry, playlists: playlists, artwork: artwork, player: player,
            remoteServer: RemoteControlServer(player: player, registry: registry,
                                              playlists: playlists, artwork: artwork),
            appleMusic: AppleMusicHost())
        let host = s.appleMusic
        RemoteKitHooks.connectedRemotes = host.multipeer.$remoteNames.removeDuplicates().eraseToAnyPublisher()
        RemoteKitHooks.manageSources = { [weak s] in
            guard let s else { return AnyView(EmptyView()) }
            return AnyView(SettingsView(server: s.remoteServer, peers: s.appleMusic.multipeer, playlists: s.playlists, player: s.player, onPINChanged: { host.setPairingCode($0) },
                                    onLiveSwitch: { [weak s] _ in
                                        s?.appleMusic.restartNetworking()
                                        s?.remoteServer.refreshListenerAfterBackground(force: true)
                                    })
                .environmentObject(s.registry).environmentObject(s.cloud))
        }
        return s
    }

    var body: some Scene {
        WindowGroup {
            if role == nil {
                RolePickerView { picked in
                    AppRole.save(picked)
                    services = Self.activate(picked)
                    role = picked
                }
            } else if let services {
                engineRoot(services)
            } else {
                RemoteKitRoot()
            }
        }
    }

    /// 단독·본체: 리모컨 화면 + 이 기기의 엔진
    private func engineRoot(_ services: Services) -> some View {
        let registry = services.registry, playlists = services.playlists, player = services.player
        let remoteServer = services.remoteServer, appleMusic = services.appleMusic, cloud = services.cloud
        return RemoteKitRoot()
                .onAppear {
                    guard !services.started else { return }
                    services.started = true
                    registry.loadPersisted()
                    playlists.load()
                    cloud.start()      // iCloud: SMB 서버 정보·파일 플레이리스트 동기화(받은 것을 먼저 반영)
                    player.restoreLastSession()
                    remoteServer.start()
                    // 한 번에 한 엔진: 파일 재생 ↔ Apple Music
                    appleMusic.fileEngineIsActive = { [weak player] in (player?.isPlaying ?? false) || (player?.isLoading ?? false) }
                    appleMusic.appleMusicWillStart = { [weak player] in player?.pausePlayback() }
                    // 한 엔진의 재생이 끝나면 예약해 둔 다른 엔진으로 이어 간다
                    player.chainPendingProvider = { [weak remoteServer] in remoteServer?.hasChainRuns ?? false }
                    player.onQueueFinished = { [weak remoteServer] in remoteServer?.chainEngineFinished() }
                    player.onTrackUnplayable = { [weak remoteServer] t in remoteServer?.handleUnplayableFile(t) ?? false }
                    appleMusic.onAppleMusicQueueFinished = { [weak remoteServer] in remoteServer?.chainEngineFinished() }
                    remoteServer.musicPrepare = { [weak appleMusic] songs in appleMusic?.prepareChainedMusic(songs) }
                    appleMusic.prewarmNextFile = { [weak remoteServer] in remoteServer?.prewarmChainHead() }
                    appleMusic.chainPending = { [weak remoteServer] in remoteServer?.hasChainRuns ?? false }
                    remoteServer.playMusicRun = { [weak appleMusic] songs, afterFile in appleMusic?.playChainedMusic(songs, afterFile: afterFile) }
                    remoteServer.musicSteppedAway = { [weak appleMusic] in appleMusic?.chainSteppedAway() }
                    appleMusic.stepBackToFile = { [weak remoteServer] in remoteServer?.stepBackToFile() ?? false }
                    remoteServer.musicInterrupted = { [weak appleMusic] in appleMusic?.chainInterrupted() }
                    remoteServer.playInterruptedMusic = { [weak appleMusic] song in appleMusic?.playInterrupted(song) }
                    player.onPreviousAtStart = { [weak remoteServer] in remoteServer?.stepBackToMusic() ?? false }
                    remoteServer.activeEngineIsMusic = { [weak appleMusic] in appleMusic?.appleMusicActive ?? false }
                    remoteServer.musicHasCurrent = { [weak appleMusic] in appleMusic?.chainHasCurrent() ?? false }
                    remoteServer.musicStash = { [weak appleMusic] in appleMusic?.chainStash() ?? (nil, []) }
                    remoteServer.musicPlayNowKeepQueue = { [weak appleMusic] songs in appleMusic?.playChainedMusic(songs, keepQueue: true) }
                    remoteServer.musicEnqueue = { [weak appleMusic] songs, next in appleMusic?.chainEnqueue(songs, next: next) }
                    // 셔플은 두 엔진을 합친 대기열 전체에 하나로
                    remoteServer.musicKnowsUpcoming = { [weak appleMusic] in appleMusic?.chainKnowsUpcoming ?? false }
                    remoteServer.musicUpcoming = { [weak appleMusic] in appleMusic?.chainUpcoming() }
                    remoteServer.musicReplaceUpcoming = { [weak appleMusic] songs, earlier in appleMusic?.chainReplaceUpcoming(songs, dropping: earlier) ?? false }
                    remoteServer.musicUnheardEarlier = { [weak appleMusic] in appleMusic?.chainUnheardEarlier() ?? ([], []) }
                    remoteServer.musicSystemShuffle = { [weak appleMusic] in appleMusic?.isSystemShuffleOn ?? false }
                    remoteServer.setMusicSystemShuffle = { [weak appleMusic] on in appleMusic?.setSystemShuffle(on) }
                    remoteServer.musicShuffleChanged = { [weak appleMusic] in appleMusic?.shuffleDidChange() }
                    appleMusic.toggleWholeShuffle = { [weak remoteServer] in remoteServer?.toggleShuffle() }
                    appleMusic.connectShuffle(isOn: { [weak remoteServer] in remoteServer?.shuffleOn ?? false },
                                              started: { [weak remoteServer] on, original in remoteServer?.musicShuffleStarted(on, original: original) })
                    appleMusic.healExtra = { [weak remoteServer] in remoteServer?.refreshListenerAfterBackground(force: false) }
                    appleMusic.start()
                }
                .onReceive(NotificationCenter.default.publisher(for: .apphoneRestartLocalListener)) { _ in
                    remoteServer.refreshListenerAfterBackground(force: true)
                }
                .onReceive(player.$isPlaying.removeDuplicates()) { playing in
                    if playing { appleMusic.fileEngineDidStart() }
                }
                // 외장하드를 꽂거나 뽑으면 앞에 있는 동안 몇 초 안에 알아챈다
                .onReceive(Timer.publish(every: 4, on: .main, in: .common).autoconnect()) { _ in
                    if scenePhase == .active { registry.refreshLocalFolders() }
                }
                // 집/사무실 SMB 서버 중 지금 닿는 쪽을 알아 둔다(곡이 있던 서버에 못 닿으면 다른 서버의 같은 경로로 재생)
                .onReceive(Timer.publish(every: 20, on: .main, in: .common).autoconnect()) { _ in
                    if scenePhase == .active {
                        registry.refreshSMBPasswords()      // iCloud 키체인으로 비밀번호가 뒤늦게 도착했으면 다시 연결
                        Task { await registry.refreshSMBReachability() }
                        registry.autoScanIfNeeded(isPlaying: { player.isPlaying || player.isLoading })
                    }
                }
                .task { await registry.refreshSMBReachability() }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .background:
                        backgroundedAt = Date()
                        appleMusic.setBackground(true)
                    case .active:
                        registry.refreshLocalFolders()
                        cloud.sync(reason: "앱 활성화")
                        Task { await registry.refreshSMBReachability() }
                        appleMusic.setBackground(false)
                        let away = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
                        appleMusic.onBecomeActive(awayFor: away)
                        remoteServer.refreshListenerAfterBackground(force: away > 3)
                        backgroundedAt = nil
                    default:
                        break
                    }
                }
    }
}

/// 앱 전체가 공유하는 객체 보관함. ObservableObject 가 아니므로 App 이 변경을 구독하지 않는다.
private final class Services {
    let registry: SourceRegistry
    let playlists: PlaylistManager
    let artwork: ArtworkStore
    let player: AudioPlayer
    let remoteServer: RemoteControlServer
    let appleMusic: AppleMusicHost
    let cloud: CloudSync
    var started = false
    init(registry: SourceRegistry, playlists: PlaylistManager, artwork: ArtworkStore,
         player: AudioPlayer, remoteServer: RemoteControlServer, appleMusic: AppleMusicHost) {
        self.registry = registry; self.playlists = playlists; self.artwork = artwork
        self.player = player; self.remoteServer = remoteServer; self.appleMusic = appleMusic
        self.cloud = CloudSync(registry: registry, playlists: playlists)
    }
}
