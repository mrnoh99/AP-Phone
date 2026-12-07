import Combine
import RemoteKit
import SwiftUI

/// AP-Phone: AllPlayerRemote 와 같은 화면(RemoteKit)을 쓰되, 재생은 이 아이폰 안의 AllPlayer 엔진이 한다.
/// 엔진(파일 재생·Apple Music·대기열 = RemoteControlServer/AppleMusicHost)은 AllPlayer 의 코드를 그대로 쓰고,
/// 리모컨 화면은 같은 기기의 엔진을 평소의 네트워크 경로로 찾아 연결한다.
@main
struct APPhoneApp: App {
    private let services: Services
    private var registry: SourceRegistry { services.registry }
    private var playlists: PlaylistManager { services.playlists }
    private var player: AudioPlayer { services.player }
    private var remoteServer: RemoteControlServer { services.remoteServer }
    private var appleMusic: AppleMusicHost { services.appleMusic }
    private var cloud: CloudSync { services.cloud }
    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundedAt: Date?

    init() {
        // 리모컨 화면은 같은 앱 안의 엔진에만(127.0.0.1) 붙는다 — 근처 다른 기기를 찾지 않는다.
        UserDefaults.standard.set(true, forKey: "apphone.localMode")
        UserDefaults.standard.removeObject(forKey: "apphone.local.filePort")
        UserDefaults.standard.removeObject(forKey: "apphone.local.lanPort")
        let registry = SourceRegistry()
        let playlists = PlaylistManager()
        let artwork = ArtworkStore()
        let player = AudioPlayer(registry: registry, playlists: playlists, artwork: artwork)
        services = Services(
            registry: registry, playlists: playlists, artwork: artwork, player: player,
            remoteServer: RemoteControlServer(player: player, registry: registry,
                                              playlists: playlists, artwork: artwork),
            appleMusic: AppleMusicHost())
        let reg = registry
        let audio = player
        let cl = services.cloud
        RemoteKitHooks.manageSources = { AnyView(SettingsView().environmentObject(reg).environmentObject(audio).environmentObject(cl)) }
    }

    var body: some Scene {
        WindowGroup {
            RemoteKitRoot()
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
                    appleMusic.onAppleMusicQueueFinished = { [weak remoteServer] in remoteServer?.chainEngineFinished() }
                    remoteServer.musicPrepare = { [weak appleMusic] songs in appleMusic?.prepareChainedMusic(songs) }
                    appleMusic.prewarmNextFile = { [weak remoteServer] in remoteServer?.prewarmChainHead() }
                    appleMusic.chainPending = { [weak remoteServer] in remoteServer?.hasChainRuns ?? false }
                    remoteServer.playMusicRun = { [weak appleMusic] songs in appleMusic?.playChainedMusic(songs) }
                    remoteServer.activeEngineIsMusic = { [weak appleMusic] in appleMusic?.appleMusicActive ?? false }
                    remoteServer.musicHasCurrent = { [weak appleMusic] in appleMusic?.chainHasCurrent() ?? false }
                    remoteServer.musicStash = { [weak appleMusic] in appleMusic?.chainStash() ?? (nil, []) }
                    remoteServer.musicPlayNowKeepQueue = { [weak appleMusic] songs in appleMusic?.playChainedMusic(songs, keepQueue: true) }
                    remoteServer.musicEnqueue = { [weak appleMusic] songs, next in appleMusic?.chainEnqueue(songs, next: next) }
                    appleMusic.healExtra = { [weak remoteServer] in remoteServer?.refreshListenerAfterBackground(force: false) }
                    appleMusic.start()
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
