import AVFoundation
import Combine
import Foundation
import Network

/// Advertises FWPlayer on the local network and serves connected FWPlayerRemote
/// clients over a length-prefixed JSON protocol.
@MainActor
final class RemoteControlServer: ObservableObject {
    unowned let player: AudioPlayer
    /// 지금 엔진의 대기열이 끝나면 차례로 재생할 곡들. 아이패드가 소유한다(리모컨은 보여 주고 편집 명령만 보낸다).
    @Published var chain: [RemoteChainItem] = []
    /// 파일 곡 → 열리지 않을 때 대신 재생할 Apple Music 곡(음질 우선 재생이 함께 보낸다)
    var fileFallbacks: [String: RemoteChainMusic] = [:]
    /// 방금 시작한 엔진(앱 상태가 따라오기 전의 짧은 구간 동안 쓰는 힌트)
    var engineHint: (engine: ChainEngine, at: Date)?
    /// Apple Music 구간을 재생하는 동작(AllPlayerApp 이 연결)
    var playMusicRun: ((_ songs: [RemoteChainMusic], _ afterFile: Bool) -> Void)?
    /// 듣던 Apple Music 곡을 예약 목록으로 옮겼다('재생한 곡'에 넣지 않게)
    var musicSteppedAway: (() -> Void)?
    /// Apple Music 쪽 동작(AllPlayerApp 이 연결): 지금 엔진인가 / 듣던 곡이 있는가 / 남은 곡을 떼어 내기 / 대기열 앞에 끼워 재생 / 추가
    var activeEngineIsMusic: (() -> Bool)?
    var musicHasCurrent: (() -> Bool)?
    var musicStash: (() -> (current: RemoteChainMusic?, remainder: [RemoteChainMusic]))?
    var musicPlayNowKeepQueue: (([RemoteChainMusic]) -> Void)?
    var musicEnqueue: (([RemoteChainMusic], Bool) -> Void)?
    /// 셔플: 남은 곡을 실제로 섞는다(파일·Apple Music·예약 목록을 한 줄로 보고). 상태와 원래 순서는 여기서만 들고 있다.
    private(set) var shuffleOn = false
    private var shuffleMemory = ShuffleMemory()
    /// Apple Music 쪽(AllPlayerApp 이 연결): 남은 곡 순서를 아는가 / 지금 곡과 남은 곡 / 남은 곡 바꾸기 / 앞쪽의 안 들은 곡 / 시스템 셔플 상태·설정 / 상태 알림
    var musicKnowsUpcoming: (() -> Bool)?
    var musicUpcoming: (() -> (current: RemoteChainMusic, upcoming: [RemoteChainMusic])?)?
    var musicReplaceUpcoming: (([RemoteChainMusic], IndexSet) -> Bool)?
    var musicUnheardEarlier: (() -> (songs: [RemoteChainMusic], positions: IndexSet))?
    var musicSystemShuffle: (() -> Bool)?
    var setMusicSystemShuffle: ((Bool) -> Void)?
    var musicShuffleChanged: (() -> Void)?
    /// 파일로 넘어가며 멈춘 Apple Music 곡을 '재생한 곡'에 넣고 돌려준다 / 그 곡으로 되돌아간다
    var musicInterrupted: (() -> RemoteChainMusic?)?
    var playInterruptedMusic: ((RemoteChainMusic) -> Void)?
    /// 지금 파일 대기열 바로 앞에 듣던 Apple Music 곡과, 그때 시작한 첫 파일. 첫 파일에서 '이전 곡'을 누르면 이 곡으로 돌아간다.
    private var musicBeforeFiles: (song: RemoteChainMusic, firstFile: String)?
    private unowned let registry: SourceRegistry
    private unowned let playlists: PlaylistManager
    private unowned let artwork: ArtworkStore
    /// The track id whose cover was last broadcast, so we send each cover once.
    private var lastArtworkTrackID: String?
    /// The track id whose catalog details were last broadcast, so each track's
    /// details (which resolve asynchronously) are sent once.
    private var lastCatalogTrackID: String?
    /// The last state we sent, and when, so a stream of pure `currentTime` ticks
    /// during playback doesn't flood the link (the remote interpolates time
    /// itself). Meaningful changes still go out immediately.
    private var lastSentState: PlaybackState?
    private var lastTimeSync = Date.distantPast
    /// 예전 리모트에 마지막으로 보낸 재생 기록(새 리모트에는 기록을 보내지 않는다)
    private var lastSentHistory: [Track] = []
    /// 대기열을 보낼 모양으로 바꿔 둔 것. 대기열이 바뀔 때만 다시 만들고 번호를 올린다.
    private var queueSource: [Track] = []
    private var queueWire: [RemoteTrack] = []
    private var queueRevision = 1
    /// 이만큼까지의 대기열 변경은 상태보다 먼저 보낸다. 더 크면 곡 정보가 늦지 않게 상태를 먼저 보낸다.
    private static let smallQueueChange = 40

    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:] {
        didSet { if oldValue.count != clients.count { objectWillChange.send() } }   // 설정 화면의 접속 수 갱신
    }
    /// 지금 연결된 리모컨 수(화면 표시용)
    var connectedRemoteCount: Int { clients.count }
    /// 이 앱 안의 화면(127.0.0.1)을 뺀, 다른 기기에서 붙은 리모트 수(화면이 항상 하나 붙어 있다고 본다)
    var otherRemoteCount: Int { max(0, clients.count - 1) }
    private var cancellables = Set<AnyCancellable>()
    private let queue = DispatchQueue(label: "com.mrnoh99.allplayer.remote.server")
    private let deviceName: String
    private let bonjourName: String
    /// The 4-digit PIN a remote enters once to pair (the remote then remembers it).
    /// Fixed to `fixedPIN`, so the same PIN always works on every FWPlayer.
    @Published private(set) var displayPIN: String
    /// The pairing PIN, always the same on every FWPlayer.
    static let fixedPIN = "4822"
    private static let pinKey = "remotePIN"

    /// When on, a remote must pair with the PIN before it can see or control anything.
    /// On by default: anyone on the same Wi-Fi could otherwise control playback and
    /// browse the library.
    @Published var requiresPIN: Bool {
        didSet {
            UserDefaults.standard.set(requiresPIN, forKey: Self.requiresPINKey)
            // Remotes let in without a PIN must pair now.
            if requiresPIN && !oldValue { disconnectAll() }
        }
    }
    private static let requiresPINKey = "remoteRequiresPIN"

    /// Wrong-PIN lockout and the limit on remotes waiting to pair.
    private var pairingGuard = RemotePairingGuard()

    /// Whether the Bonjour listener is up and advertising. Surfaced in the UI so
    /// a failure to advertise (e.g. Local Network permission not granted on
    /// macOS) is visible instead of silent.
    @Published private(set) var isListening = false
    /// Human-readable reason the listener isn't ready, when it isn't.
    @Published private(set) var networkStatus: String?

    /// Set once the Combine/timer broadcasts are installed, so a listener
    /// restart (after a failure) doesn't stack duplicate subscriptions.
    private var didInstallBroadcasts = false
    private var predownloadTask: Task<Void, Never>?
    /// 받는 도중에 새로 요청한 곡(받는 중인 목록 뒤에 이어 붙인다)
    private var predownloadExtras: [(sourceID: String, path: String)] = []
    private var lastPredownloadProgress: RemotePredownloadProgress?
    private var pdTotal = 0, pdDone = 0, pdFailed = 0, pdIndex = 0
    private var pdCurrent: String?
    private var pdBytes: Int64 = 0, pdBytesTotal: Int64 = 0
    private var pdSpeed: Double = 0
    private var pdPaused: String?
    private var pdSlow: String?
    private var pdLastSend = Date.distantPast
    private var pdLastSample: (at: Date, bytes: Int64)?
    private var predownloadUserCancelled = false
    private var needsKeepSync = false
    /// 연속 실패로 멈춘 미리 받기를 자동으로 다시 시도하는 예약(최대 5번, 5·10·15분 간격)
    private var autoRetryTask: Task<Void, Never>?
    private var autoRetryCount = 0
    private var pdRetryAt: Double?
    /// 미리 받기에 실패한 곡과 이유(앱을 끌 때까지, 최대 100개)
    private var pdFailures: [RemotePredownloadFailure] = []
    /// 마지막으로 확인한 '늘 받아 두기' 곡 목록의 지문 — 재생 기록처럼 상관없는 변경에는 다시 훑지 않는다
    private var keepSignature = ""
    private static let keepKey = "apphone.keepPlaylists"
    private var keptPlaylistIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.keepKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: Self.keepKey) }
    }
    private var isRestarting = false

    // MARK: 늘 받아 두는 폴더 (새 곡 감지)
    private static let keepFoldersKey = "apphone.keepFolders"
    private var keptFolders: [RemoteKeptFolder] {
        get {
            UserDefaults.standard.data(forKey: Self.keepFoldersKey)
                .flatMap { try? JSONDecoder().decode([RemoteKeptFolder].self, from: $0) } ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.keepFoldersKey) }
    }
    private var keepSyncRunning = false
    private var keepSyncPending = false
    private var folderCheckRunning = false
    private var folderCheckAgain = false
    private var folderCheckTimer: Timer?
    /// 새 곡 확인 간격(앱이 켜져 있는 동안)
    private static let folderCheckInterval: TimeInterval = 30 * 60

    private struct Client {
        let link: RemoteLink
        var isAuthenticated = false
        var connectedAt = Date()
        /// 바뀐 것만 받는 리모트(`hello`). 이 연결로 마지막에 보낸 대기열과 보관함을 기억해 차이만 보낸다.
        var lightState = false
        var sentQueue: [RemoteTrack] = []
        var sentQueueRevision = 0
        var sentLibrary: RemoteLibrary?
    }

    /// Until a remote pairs it can only send its PIN, so its frames stay small, at most a
    /// few wait at once (the oldest is dropped for a new one), and each gets a while to pair.
    private static let unpairedMaxFrameLength = 64 << 10
    private static let pairingTimeout: UInt64 = 120

    init(player: AudioPlayer, registry: SourceRegistry, playlists: PlaylistManager, artwork: ArtworkStore) {
        self.player = player
        self.registry = registry
        self.playlists = playlists
        self.artwork = artwork
        self.deviceName = HostDeviceName.current
        self.bonjourName = HostDeviceName.bonjourServiceName
        // PIN: 앱이 역할을 정할 때 만든 본체 PIN(없으면 예전 고정값)
        let saved = UserDefaults.standard.string(forKey: "apphone.hostPIN")
        let pin = (saved?.count == 4) ? saved! : Self.fixedPIN
        UserDefaults.standard.set(pin, forKey: Self.pinKey)
        self.displayPIN = pin
        self.requiresPIN = UserDefaults.standard.object(forKey: Self.requiresPINKey) as? Bool ?? true
    }

    /// 본체 PIN 을 바꾼다(4자리 숫자). 지금 붙은 리모트는 모두 끊어 새 PIN 으로 다시 인증하게 한다.
    func setPIN(_ pin: String) {
        guard pin.count == 4, pin.allSatisfy({ $0 >= "0" && $0 <= "9" }), pin != displayPIN else { return }
        UserDefaults.standard.set(pin, forKey: "apphone.hostPIN")
        UserDefaults.standard.set(pin, forKey: Self.pinKey)
        displayPIN = pin
        disconnectAll()
    }

    func disconnectAllRemotes() { disconnectAll() }

    /// Drops every remote; they reconnect on their own and pair if a PIN is required.
    private func disconnectAll() {
        for client in clients.values { client.link.cancel() }
        clients.removeAll()
    }

    /// 예약된 곡이 남아 있는가
    var hasChainRuns: Bool { !chain.isEmpty }

    /// 파일 재생 또는 Apple Music 재생이 끝까지 재생됐을 때 불린다. 예약된 다음 곡들이 있으면 그 엔진으로 이어 재생한다.
    /// 엔진을 바꿔 다음 곡을 준비하는 동안 true(화면에 "다음 곡 준비 중…" 표시)
    @Published private(set) var handoffInProgress = false
    private var handoffEndWork: DispatchWorkItem?
    private var handoffCancellable: AnyCancellable?

    func beginHandoff(_ engine: ChainEngine) {
        handoffInProgress = true
        handoffEndWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endHandoff() }
        handoffEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (engine == .files ? 8 : 5), execute: work)
        if engine == .files {
            handoffCancellable = player.$isPlaying.dropFirst().filter { $0 }.sink { [weak self] _ in
                Task { @MainActor in self?.endHandoff() }
            }
        }
    }

    func endHandoff() {
        handoffEndWork?.cancel()
        handoffEndWork = nil
        handoffCancellable = nil
        if handoffInProgress { handoffInProgress = false }
    }

    func chainEngineFinished() {
        guard let first = chain.first else { return }
        beginHandoff(Self.engine(of: first))
        let engine = Self.engine(of: first)
        var run: [RemoteChainItem] = []
        while let f = chain.first, Self.engine(of: f) == engine { run.append(chain.removeFirst()) }
        AppLog.shared.add("대기열", "예약 구간으로 넘어감 — \(engine == .files ? "파일" : "Apple Music") \(run.count)곡, 남은 예약 \(chain.count)곡")
        broadcastChain()
        startRun(run)
    }

    /// 파일 재생이 마지막 곡 끝 8초 안쪽이고 이어질 구간이 Apple Music 이면 미리 불러 두게 한다.
    var musicPrepare: (([RemoteChainMusic]) -> Void)?
    private var prefetchTimer: AnyCancellable?

    private func startPrefetchTimer() {
        prefetchTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            Task { @MainActor in self?.prefetchTick() }
        }
    }

    /// 파일이 재생 중일 때 systemMusicPlayer 를 미리 준비하면 오디오 세션이 끼어들어 파일 소리가 곡 끝 전에 끊기는
    /// 증상이 보고되어(아이패드) 끈다. 다시 켜려면 기기에서 끊김이 없는지 확인한 뒤 true 로 바꾼다.
    static let prefetchWhileFilePlaying = false

    private func prefetchTick() {
        guard Self.prefetchWhileFilePlaying, player.isPlaying, player.repeatMode == .off,
              let idx = player.currentIndex, idx == player.queue.count - 1,
              player.duration > 0, player.duration - player.currentTime < 8,
              chain.first?.music != nil else { return }
        var songs: [RemoteChainMusic] = []
        for item in chain { guard let m = item.music else { break }; songs.append(m) }
        musicPrepare?(songs)
    }

    func start() {
        startPrefetchTimer()
        guard listener == nil else { return }
        TrackCache.shared.trimPartials()
        // 늘 받아 두기로 한 플레이리스트의 곡을 앱을 켠 뒤 잠시 있다가 확인한다
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            self?.syncKeptPlaylists()
            self?.checkKeptFolders(force: false)
        }
        folderCheckTimer?.invalidate()
        folderCheckTimer = Timer.scheduledTimer(withTimeInterval: Self.folderCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkKeptFolders(force: false) }
        }
        startListener()
        installBroadcasts()
    }

    /// Creates and starts the Bonjour listener. Split out from `start()` so it
    /// can be retried on failure (e.g. after the user grants Local Network
    /// permission on macOS) without re-installing the broadcast subscriptions.
    private func startListener() {
        guard listener == nil else { return }
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 4
            tcpOptions.keepaliveInterval = 2
            tcpOptions.keepaliveCount = 3
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            // Advertise on every available interface (Wi‑Fi *and* wired
            // Ethernet on a multi-homed Mac) plus peer-to-peer, so a remote on
            // any of them can find and reach the player.
            let localOnly = !UserDefaults.standard.bool(forKey: "apphone.advertise")   // AP-Phone: 본체가 아니면 같은 앱 안의 화면만 접속
            params.includePeerToPeer = false   // 리모트는 같은 네트워크로만 붙는다. AWDL 을 켜 두면 와이파이 전송이 자주 멈춘다
            let listener = try NWListener(using: params)
            if !localOnly { listener.service = NWListener.Service(name: bonjourName, type: fwRemoteServiceType) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    // 이미 교체된 옛 리스너의 늦은 신호(.cancelled 등)가 새 리스너의 .ready 를 덮어쓰지 않게 한다
                    guard let self, let listener, self.listener === listener else { return }
                    self.handleListenerState(state)
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            NSLog("[RemoteServer] listener creation failed: \(error)")
            networkStatus = "연결 준비 실패: \(error.localizedDescription)"
            isListening = false
            scheduleListenerRestart()
        }
    }

    /// Reacts to listener lifecycle. On macOS the listener sits in `.waiting`
    /// until Local Network permission is granted, then flips to `.ready` on its
    /// own; a hard `.failed` gets a delayed restart.
    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            // AP-Phone: 같은 앱 안의 리모컨 화면이 127.0.0.1 로 붙을 수 있도록 포트를 적어 둔다
            if let port = listener?.port { UserDefaults.standard.set(Int(port.rawValue), forKey: "apphone.local.filePort") }
            isListening = true
            networkStatus = nil
            AppLog.shared.add("파일 연결", "리스너 준비됨 — 광고 중")
            NSLog("[RemoteServer] advertising \"\(bonjourName)\" \(fwRemoteServiceType)")
        case .waiting(let error):
            isListening = false
            AppLog.shared.add("파일 연결", "리스너 대기 — \(error.localizedDescription)")
            networkStatus = "네트워크나 로컬 네트워크 권한을 기다리는 중: \(error.localizedDescription)"
            NSLog("[RemoteServer] waiting: \(error)")
        case .failed(let error):
            isListening = false
            networkStatus = "네트워크 오류: \(error.localizedDescription)"
            NSLog("[RemoteServer] failed: \(error)")
            scheduleListenerRestart()
        case .cancelled:
            isListening = false
        default:
            break
        }
    }

    /// 폴더 바로 아래의 음악 파일들(최대 200개)과, 공유(SMB)에 있으면 그 공유.
    private func folderTracks(sourceID: String, folder: String) async -> (tracks: [Track], share: ArtworkReadingSource?) {
        guard let source = registry.source(for: sourceID, path: folder),
              let items = try? await source.list(path: folder) else { return ([], nil) }
        let tracks = items.filter { $0.kind == .audio }.prefix(200)
            .map { Track(sourceID: sourceID, path: $0.path, title: $0.name) }
        let isLocal = tracks.first.flatMap { source.directURL(forPath: $0.path) } != nil
        return (Array(tracks), isLocal ? nil : source as? ArtworkReadingSource)
    }

    nonisolated static func writeNote(_ write: FolderWrite) -> String {
        switch write {
        case .notShare: return ""
        case .saved: return " · NAS 폴더에 cover.jpg 로 저장했습니다"
        case .notSaved: return " · NAS 폴더에는 쓰지 못했습니다(읽기 전용이거나 이미 다른 이미지가 있음)"
        }
    }

    nonisolated static func removeNote(_ onShare: Bool, _ deleted: Bool) -> String {
        guard onShare else { return "" }
        return deleted ? " · NAS 의 cover.jpg 도 지웠습니다"
                       : " · NAS 폴더의 이미지는 이 앱이 쓴 것이 아니면 그대로 남습니다"
    }

    private lazy var coverScanner = CoverScanner(registry: registry, artwork: artwork, player: player)

    /// 재생이 멈출 때까지 기다린다(최대 30분). 기다리다 포기하면 false.
    private func waitUntilNotPlaying() async -> Bool {
        var waited = 0
        while player.isPlaying {
            if waited > 900 || Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            waited += 1
        }
        return true
    }

    /// 백그라운드에서 돌아왔거나(`force`) 광고가 내려가 있으면 파일용 Bonjour 리스너를 새로 올린다.
    /// 이미 맺은 연결은 그대로 두고, 리스너만 다시 등록한다(백그라운드에서 광고가 조용히 사라지는 경우 대비).
    func refreshListenerAfterBackground(force: Bool) {
        guard listener != nil || !isRestarting else { return }
        guard force || !isListening else { return }
        // 옛 포트는 이제 닫힌다 — 새 리스너가 준비될 때까지 화면이 죽은 포트로 붙지 않게 지운다
        UserDefaults.standard.removeObject(forKey: "apphone.local.filePort")
        listener?.cancel()
        listener = nil
        isRestarting = false
        // 옛 Bonjour 등록이 사라지기 전에 같은 이름으로 다시 등록하면 "이름 (2)" 로 이름이 바뀌어 리모트에 본체가 둘로 보인다.
        // 옛 등록이 내려갈 시간을 준 뒤에 새로 올린다.
        guard !isRelisting else { return }
        isRelisting = true
        // 단독은 Bonjour 광고가 없어 이름이 겹칠 일이 없으므로 거의 바로 올린다(앞으로 올 때마다 2초씩 끊겨 보이지 않게)
        let advertises = UserDefaults.standard.bool(forKey: "apphone.advertise")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: advertises ? 2_000_000_000 : 200_000_000)
            guard let self else { return }
            self.isRelisting = false
            self.startListener()
        }
    }
    private var isRelisting = false

    private func scheduleListenerRestart() {
        guard !isRestarting else { return }
        isRestarting = true
        UserDefaults.standard.removeObject(forKey: "apphone.local.filePort")
        listener?.cancel()
        listener = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self else { return }
            self.isRestarting = false
            self.startListener()
        }
    }

    private func installBroadcasts() {
        guard !didInstallBroadcasts else { return }
        didInstallBroadcasts = true

        player.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.broadcastState()
                self?.broadcastArtworkIfNeeded()
                self?.broadcastCatalogInfoIfNeeded()
            }
            .store(in: &cancellables)

        artwork.objectWillChange
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.broadcastArtworkIfNeeded()
            }
            .store(in: &cancellables)

        // Re-send the library when playlists/favorites change so remotes can
        // reflect favorite state.
        playlists.objectWillChange
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.broadcastLibrary()
            }
            .store(in: &cancellables)

        // 열지 못해 건너뛴 곡을 화면에 알린다
        player.$skipNotice
            .compactMap { $0 }
            .sink { [weak self] text in self?.broadcastNotice(text) }
            .store(in: &cancellables)

        playlists.objectWillChange
            .debounce(for: .seconds(5), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.syncKeptPlaylists() }
            .store(in: &cancellables)

        // 음악 소스(외장하드)가 추가·삭제·이름 변경·연결/해제되면 리모컨에 새 목록을 보낸다
        Publishers.Merge3(registry.$sources.map { _ in () }, registry.$missingFolders.map { _ in () },
                          registry.$unreachableSMB.map { _ in () })
            .dropFirst(3)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.broadcastLibrary() }
            .store(in: &cancellables)

        // Periodic keepalive: resend state every couple of seconds (deduped, so
        // it's cheap) so an idle/paused link stays warm and a remote can tell a
        // dead connection from a quiet one.
        Timer.publish(every: 2, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.broadcastState(); self?.broadcastQueueReady() }
            .store(in: &cancellables)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isListening = false
        networkStatus = nil
        clients.values.forEach { $0.link.cancel() }
        clients.removeAll()
        cancellables.removeAll()
        didInstallBroadcasts = false
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        if LoopbackGuard.shouldRefuse(connection) {
            AppLog.shared.add("파일 연결", "단독 모드 — 이 기기 밖에서 온 접속을 거절")
            connection.cancel()
            return
        }
        let link = RemoteLink(connection: connection)
        AppLog.shared.add("파일 연결", "리모컨이 접속 시도")
        let id = ObjectIdentifier(link)

        link.onMessage = { [weak self] message in
            self?.handle(message, from: id)
        }
        link.onStateChange = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.clients.removeValue(forKey: id)
            default:
                break
            }
        }

        if requiresPIN { link.setMaxFrameLength(Self.unpairedMaxFrameLength) }
        link.start()
        if requiresPIN {
            dropOldestUnpaired()
            // The remote answers with the PIN it saved when it paired, or asks the user for it.
            let opened = Date()
            clients[id] = Client(link: link, isAuthenticated: false, connectedAt: opened)
            link.send(.pairingRequired(PairingRequired(deviceName: deviceName, hostID: LANTransport.hostID)))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.pairingTimeout * 1_000_000_000)
                guard let self, let client = self.clients[id],
                      client.connectedAt == opened, !client.isAuthenticated else { return }
                DiagnosticsLog.log("remote", "a remote didn't pair in time; disconnected")
                client.link.cancel()
                self.clients.removeValue(forKey: id)
            }
        } else {
            clients[id] = Client(link: link, isAuthenticated: true)
            welcome(link)
        }
    }

    /// Disconnects the longest-waiting unpaired remotes so a new one fits.
    private func dropOldestUnpaired() {
        let waiting = clients.filter { !$0.value.isAuthenticated }.map { (id: $0.key, since: $0.value.connectedAt) }
        for id in RemotePairingGuard.toDrop(waiting: waiting) {
            clients[id]?.link.cancel()
            clients.removeValue(forKey: id)
        }
    }

    /// Confirms the connection and sends everything a newly connected remote shows.
    private func welcome(_ link: RemoteLink) {
        link.send(.authResult(AuthResult(success: true, message: nil)))
        pushState(to: link)
        link.send(.chain(chain))
        if let art = currentArtworkMessage() { link.send(.artwork(art)) }
        if let details = currentCatalogMessage() { link.send(.catalogInfo(details)) }
    }

    // MARK: - Commands

    private func handle(_ message: RemoteMessage, from clientID: ObjectIdentifier) {
        guard case .command(let command) = message,
              var client = clients[clientID] else { return }

        switch command {
        case .authenticate(let pin):
            guard !client.isAuthenticated else { return }
            if pairingGuard.isLocked() {
                client.link.send(.authResult(AuthResult(success: false,
                                                        message: "Too many wrong PINs. Try again in a minute.")))
                return
            }
            let normalized = pin.trimmingCharacters(in: .whitespacesAndNewlines)
            if !requiresPIN || normalized == displayPIN {
                client.isAuthenticated = true
                clients[clientID] = client
                client.link.setMaxFrameLength(RemoteLink.defaultMaxFrameLength)
                welcome(client.link)
            } else {
                let failures = pairingGuard.recordFailure()
                DiagnosticsLog.log("remote", "wrong PIN from a remote (\(failures) in the last minute)")
                client.link.send(.authResult(AuthResult(success: false, message: "Incorrect PIN.")))
            }

        case .hello(let lightState):
            // 인증 전에도 받는다(첫 상태부터 가볍게 보내려고). 다시 받으면 처음부터 다시 보낸다.
            client.lightState = lightState
            client.sentQueue = []
            client.sentQueueRevision = 0
            client.sentLibrary = nil
            clients[clientID] = client
            if client.isAuthenticated { pushState(to: client.link) }

        default:
            guard client.isAuthenticated else { return }
            clients[clientID] = client
            handleAuthenticated(command, from: client.link)
        }
    }

    private func handleAuthenticated(_ command: RemoteCommand, from link: RemoteLink) {
        switch command {
        case .requestState:
            pushState(to: link)

        case .togglePlayPause:
            player.togglePlayPause()

        case .play:
            player.resumePlayback()

        case .pause:
            player.pausePlayback()

        case .next:
            // 대기열의 마지막 곡에서 다음으로 가려는데 예약된 구간이 있으면, 처음 곡으로 돌아가지 않고 예약된 쪽으로 넘어간다
            if !chain.isEmpty, player.repeatMode == .off,
               let i = player.currentIndex, i + 1 >= player.queue.count {
                player.pausePlayback()
                chainEngineFinished()
            } else {
                player.next()
            }

        case .previous:
            player.previous()

        case .seek(let time):
            player.seek(to: time)

        case .playIndex(let index, let id):
            guard let position = QueueIndex.position(index, id: id, in: player.queue.map(\.id)) else {
                link.send(.notice("그 곡이 대기열에 없습니다(대기열이 바뀌었습니다)"))
                return
            }
            player.play(at: position)

        case .stop:
            player.stop()

        case .cancelLoading:
            player.cancelLoading()

        case .showNowPlaying:
            player.requestShowPlayer()

        case .search(let query):
            Task { @MainActor in
                let results = await buildSearchResults(query: query)
                link.send(.searchResults(results))
            }

        case .toggleShuffle:
            toggleShuffle()

        case .cycleRepeat:
            player.cycleRepeatMode()

        case .setVolume(let volume):
            player.setVolume(volume)
            // Refused in bit-perfect mode; resync so the remote's slider snaps back.
            if player.bitPerfectMode { pushState(to: link) }

        case .requestLibrary:
            schedulePartialScan()
            sendLibrary(buildLibrary(), to: ObjectIdentifier(link), asked: true)

        case .predownloadFolder(let sourceID, let path):
            guard let smb = registry.source(for: sourceID) as? SMBFileSource else {
                link.send(.notice("이 소스는 미리 받아 둘 수 없습니다(SMB 서버만 가능)"))
                return
            }
            startOrAppendPredownload(link: link) {
                guard let found = try? await smb.audioItems(in: path, recursive: true) else {
                    link.send(.notice("폴더의 곡 목록을 읽지 못했습니다"))
                    return []
                }
                // 2GB 가 넘는 파일은 건너뛴다
                return found.filter { $0.kind == .audio && ($0.size ?? 0) < 2 << 30 }.map { (sourceID, $0.path) }
            }

        case .requestCachedTracks:
            if predownloadTask != nil, let p = lastPredownloadProgress, p.running {
                link.send(.predownloadProgress(p))
            } else {
                let n = Self.loadQueue().count
                if n > 0 {
                    link.send(.predownloadProgress(RemotePredownloadProgress(total: n, done: 0, failed: 0, current: nil, running: false, pending: n, retryAt: pdRetryAt)))
                }
            }
            Task { [weak self] in
                guard let self else { return }
                link.send(.cachedTracks(await self.cachedPayloadResolvingMeta()))
            }
        case .cancelPredownload:
            resetAutoRetry()
            if predownloadTask != nil {
                predownloadUserCancelled = true
                predownloadTask?.cancel()
            } else {
                Self.saveQueue([])
                pdTotal = 0; pdDone = 0; pdFailed = 0
                sendPredownloadProgress(running: false, pending: nil)
            }
        case .estimatePredownload(let key, let sourceID, let path, let tracks, let folders):
            Task { [weak self] in
                guard let self else { return }
                let est = await self.estimatePredownload(key: key, sourceID: sourceID, path: path, tracks: tracks, folders: folders)
                link.send(.predownloadEstimate(est))
            }
        case .requestDiagnostics:
            link.send(.diagnostics(Self.redactedDiagnostics(hostBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String)))
        case .retryFailedPredownload:
            guard predownloadTask == nil else { link.send(.notice("이미 미리 받는 중입니다")); return }
            resetAutoRetry()
            let failed = pdFailures.map { ($0.sourceID, $0.path) }
            guard !failed.isEmpty else { link.send(.notice("다시 받을 실패한 곡이 없습니다")); return }
            predownloadTask = Task { [weak self] in
                await self?.runPredownload(failed, link: link)
            }
        case .resumePredownload:
            guard predownloadTask == nil else { link.send(.notice("이미 미리 받는 중입니다")); return }
            resetAutoRetry()
            let queue = Self.loadQueue()
            guard !queue.isEmpty else { link.send(.notice("이어서 받을 곡이 없습니다")); return }
            predownloadTask = Task { [weak self] in
                await self?.runPredownload(queue.map { ($0.sourceID, $0.path) }, link: link)
            }
        case .setKeepFolder(let sourceID, let path, let title, let on):
            var list = keptFolders
            list.removeAll { $0.sourceID == sourceID && $0.path == path }
            if on { list.append(RemoteKeptFolder(sourceID: sourceID, path: path, title: title)) }
            keptFolders = list
            if on { checkKeptFolders(force: true) } else { syncKeptPlaylists() }
            Task { [weak self] in
                guard let self else { return }
                link.send(.cachedTracks(await self.cachedPayloadResolvingMeta()))
            }
        case .checkKeptFolders:
            if keptFolders.isEmpty { link.send(.notice("늘 받아 두는 폴더가 없습니다")); return }
            link.send(.notice("새 곡을 확인합니다"))
            checkKeptFolders(force: true)
        case .setKeepPlaylist(let id, let on):
            var kept = keptPlaylistIDs
            if on { kept.insert(id) } else { kept.remove(id) }
            keptPlaylistIDs = kept
            broadcastLibrary()
            syncKeptPlaylists()

        case .removeCachedTracks(let ids):
            Task {
                TrackCache.shared.remove(ids: ids)
                link.send(.cachedTracks(await self.cachedPayloadResolvingMeta()))
            }

        case .predownloadSelection(let sourceID, let folders, let tracks):
            guard let smb = registry.source(for: sourceID) as? SMBFileSource else {
                link.send(.notice("이 소스는 미리 받아 둘 수 없습니다(SMB 서버만 가능)"))
                return
            }
            startOrAppendPredownload(link: link) {
                var wanted: [(sourceID: String, path: String)] = tracks.map { (sourceID, $0) }
                for f in folders {
                    guard let found = try? await smb.audioItems(in: f, recursive: true) else {
                        link.send(.notice("폴더의 곡 목록을 읽지 못했습니다: \((f as NSString).lastPathComponent)"))
                        continue
                    }
                    wanted += found.filter { $0.kind == .audio && ($0.size ?? 0) < 2 << 30 }.map { (sourceID, $0.path) }
                }
                return wanted
            }

        case .predownloadTracks(let tracks):
            startOrAppendPredownload(link: link) { tracks.map { ($0.sourceID, $0.path) } }

        case .matchFiles(let tag, let queries):
            Task {
                let started = Date()
                let (index, folders) = await fileMatchIndex()
                let down = registry.unreachableSMB
                // 곡이 많으면 오래 걸릴 수 있으므로 화면과 명령을 막지 않게 뒤에서 찾는다
                let results = await Task.detached(priority: .userInitiated) { () -> [RemoteMatchResult] in
                    queries.map { q in
                        let r = FileFirstMatcher.match(title: q.title, artist: q.artist, in: index) { f in
                            !down.contains(f.sourceID) || TrackCache.shared.hasCopy(sourceID: f.sourceID, path: f.path)
                        }
                        return RemoteMatchResult(status: r.status.rawValue,
                                                 candidates: r.candidates.map { RemoteMatchCandidate(sourceID: $0.sourceID, path: $0.path, name: $0.name) })
                    }
                }.value
                let n = { (s: String) in results.filter { $0.status == s }.count }
                DiagnosticsLog.log("match", "파일 찾기: \(queries.count)곡 요청 · 폴더 \(folders)개/파일 \(index.files.count)개 색인 · 파일 \(n("found"))·여럿 \(n("ambiguous"))·없음 \(n("missing")) · \(String(format: "%.1f", Date().timeIntervalSince(started)))초")
                link.send(.fileMatches(RemoteFileMatches(tag: tag, indexedFolders: folders, results: results)))
            }

        case .requestListingBundle(let sourceID):
            Task {
                guard let smb = registry.source(for: sourceID) as? SMBFileSource else {
                    link.send(.listingBundle(RemoteListingBundle(sourceID: sourceID, part: 0, total: 0, folders: [])))
                    return
                }
                let all = await smb.allCachedListings()
                // 한 조각이 너무 커지지 않게 항목 수(약 3000개)로 나눠 보낸다
                var chunks: [[RemoteListing]] = [[]]
                var count = 0
                for (path, items) in all {
                    let mapped = items.compactMap { item -> RemoteFileItem? in
                        switch item.kind {
                        case .directory: return RemoteFileItem(path: item.path, name: item.name, kind: .directory, size: item.size)
                        case .audio: return RemoteFileItem(path: item.path, name: item.name, kind: .audio, size: item.size)
                        case .other: return nil
                        }
                    }
                    if count > 3000 { chunks.append([]); count = 0 }
                    chunks[chunks.count - 1].append(RemoteListing(sourceID: sourceID, path: path, items: mapped, error: nil))
                    count += mapped.count + 1
                }
                if all.isEmpty { chunks = [] }
                for (i, folders) in chunks.enumerated() {
                    link.send(.listingBundle(RemoteListingBundle(sourceID: sourceID, part: i, total: chunks.count, folders: folders)))
                    await Task.yield()
                }
                if chunks.isEmpty {
                    link.send(.listingBundle(RemoteListingBundle(sourceID: sourceID, part: 0, total: 0, folders: [])))
                }
            }

        case .browse(let sourceID, let path):
            Task {
                let listing = await buildListing(sourceID: sourceID, path: path, forceRefresh: false)
                link.send(.listing(listing))
            }

        case .requestThumbnails(let tracks):
            // 한 번에 너무 많이 읽지 않는다(목록 화면에 보이는 만큼만 온다)
            let wanted = Array(tracks.prefix(40))
            Task {
                var batch: [RemoteThumbnail] = []
                for remote in wanted {
                    let track = Track(sourceID: remote.sourceID, path: remote.path, title: remote.title)
                    let source = registry.source(for: remote.sourceID, path: remote.path)
                    let direct = source?.directURL(forPath: remote.path)
                    let share = direct == nil ? source as? ArtworkReadingSource : nil
                    if share != nil, !artwork.hasCachedImage(for: track) {
                        // 공유(SMB) 곡의 표지는 재생 중인 연결과 겹치지 않게, 재생이 멈춘 동안에만 읽는다
                        guard await waitUntilNotPlaying() else { break }
                    }
                    guard let jpeg = await artwork.thumbnailJPEG(
                        track: track, directURL: direct, remote: share) else { continue }
                    batch.append(RemoteThumbnail(trackID: track.id, jpegBase64: jpeg.base64EncodedString()))
                    if batch.count >= 10 { link.send(.thumbnails(batch)); batch = [] }
                }
                if !batch.isEmpty { link.send(.thumbnails(batch)) }
            }

        case .setFolderArtwork(let sourceID, let folder, let base64):
            guard let jpeg = Data(base64Encoded: base64), jpeg.count < 8 << 20 else { return }
            Task {
                let (tracks, share) = await folderTracks(sourceID: sourceID, folder: folder)
                _ = artwork.setForcedFolderCover(sourceID: sourceID, folder: folder, data: jpeg)
                var batch: [RemoteThumbnail] = []
                var write = FolderWrite.notShare
                for (i, track) in tracks.enumerated() {
                    guard let set = await artwork.setCover(track: track, jpeg: jpeg, remote: share, writeFolder: i == 0) else { continue }
                    if i == 0 { write = set.write }
                    batch.append(RemoteThumbnail(trackID: track.id, jpegBase64: set.preview.base64EncodedString()))
                }
                if !batch.isEmpty { link.send(.thumbnails(batch)) }
                link.send(.notice(batch.isEmpty ? "이 폴더에 적용할 음악 파일이 없습니다"
                                                : "폴더의 \(batch.count)곡에 표지를 적용했습니다" + Self.writeNote(write)))
            }

        case .applyFolderCoverToAll(let sourceID, let folder):
            Task {
                guard let source = registry.source(for: sourceID, path: folder) else { return }
                var data: Data?
                if let url = source.directURL(forPath: folder) {
                    data = await AlbumArtwork.sidecarDeep(in: url)
                } else if let reader = source as? ArtworkReadingSource,
                          let path = try? await AlbumArtwork.findCover(
                              in: folder,
                              images: { try await reader.folderImages(path: $0) },
                              subdirs: { try await reader.folderSubdirs(path: $0) }) {
                    data = try? await reader.readSmallFile(path: path)
                }
                guard let data, artwork.setForcedFolderCover(sourceID: sourceID, folder: folder, data: data) else {
                    link.send(.notice("이 폴더에서 표지로 쓸 그림 파일을 찾지 못했습니다"))
                    return
                }
                let items = ((try? await source.audioItems(in: folder, recursive: true)) ?? []).prefix(200)
                var batch: [RemoteThumbnail] = []
                var applied = 0
                for item in items {
                    let track = Track(sourceID: sourceID, path: item.path, title: item.name)
                    guard let jpeg = artwork.forcedPreviewJPEG(for: track) else { continue }
                    batch.append(RemoteThumbnail(trackID: track.id, jpegBase64: jpeg.base64EncodedString()))
                    applied += 1
                    if batch.count >= 20 { link.send(.thumbnails(batch)); batch = [] }
                }
                if !batch.isEmpty { link.send(.thumbnails(batch)) }
                link.send(.notice("폴더 표지를 \(applied)곡에 적용했습니다"))
            }

        case .removeFolderArtwork(let sourceID, let folder):
            artwork.removeForcedFolderCover(sourceID: sourceID, folder: folder)
            Task {
                let (tracks, share) = await folderTracks(sourceID: sourceID, folder: folder)
                var deleted = false
                for track in tracks { if await artwork.removeCover(track: track, remote: share) { deleted = true } }
                link.send(.notice("폴더 앨범아트를 제거했습니다" + Self.removeNote(share != nil, deleted)))
            }

        case .refreshFolderArtwork(let sourceID, let folder):
            Task {
                let (tracks, share) = await folderTracks(sourceID: sourceID, folder: folder)
                var batch: [RemoteThumbnail] = []
                var folderWrite = FolderWrite.notShare
                for (i, track) in tracks.enumerated() {
                    // 첫 곡이 온라인까지 찾아 폴더에 쓰면, 나머지는 그 폴더 표지를 읽는다
                    let direct = share == nil ? registry.source(for: sourceID, path: track.path)?.directURL(forPath: track.path) : nil
                    var jpeg: Data?
                    if i == 0 {
                        let found = await artwork.refreshJPEG(track: track, directURL: direct, remote: share)
                        jpeg = found?.jpeg
                        folderWrite = found?.write ?? .notShare
                    } else {
                        artwork.forget(track: track)
                        jpeg = await artwork.thumbnailJPEG(track: track, directURL: direct, remote: share)
                    }
                    if let jpeg { batch.append(RemoteThumbnail(trackID: track.id, jpegBase64: jpeg.base64EncodedString())) }
                }
                if !batch.isEmpty { link.send(.thumbnails(batch)) }
                link.send(.notice(batch.isEmpty ? "폴더의 앨범아트를 찾지 못했습니다"
                                                : "폴더의 \(batch.count)곡에서 앨범아트를 찾았습니다" + Self.writeNote(folderWrite)))
            }

        case .setArtwork(let remote, let base64):
            guard let jpeg = Data(base64Encoded: base64), jpeg.count < 8 << 20 else { return }
            Task {
                let track = Track(sourceID: remote.sourceID, path: remote.path, title: remote.title)
                let source = registry.source(for: remote.sourceID, path: remote.path)
                let share = source?.directURL(forPath: remote.path) == nil ? source as? ArtworkReadingSource : nil
                if let set = await artwork.setCover(track: track, jpeg: jpeg, remote: share) {
                    link.send(.thumbnails([RemoteThumbnail(trackID: track.id, jpegBase64: set.preview.base64EncodedString())]))
                    link.send(.notice("앨범아트를 적용했습니다" + Self.writeNote(set.write)))
                } else {
                    link.send(.notice("이미지를 읽을 수 없습니다"))
                }
            }

        case .removeArtwork(let tracks):
            Task {
                for remote in tracks.prefix(10) {
                    let track = Track(sourceID: remote.sourceID, path: remote.path, title: remote.title)
                    let source = registry.source(for: remote.sourceID, path: remote.path)
                    let share = source?.directURL(forPath: remote.path) == nil ? source as? ArtworkReadingSource : nil
                    let deleted = await artwork.removeCover(track: track, remote: share)
                    link.send(.notice("앨범아트를 제거했습니다" + Self.removeNote(share != nil, deleted)))
                }
            }

        case .startCoverScan(let sourceID):
            coverScanner.start(sourceID: sourceID) { link.send(.coverScan($0)) }

        case .cancelCoverScan:
            coverScanner.cancel()

        case .applyCovers(let sourceID, let folders):
            coverScanner.apply(sourceID: sourceID, folders: folders) { link.send(.coverScan($0)) }

        case .refreshArtwork(let tracks):
            let wanted = Array(tracks.prefix(10))
            Task {
                var batch: [RemoteThumbnail] = []
                for remote in wanted {
                    let track = Track(sourceID: remote.sourceID, path: remote.path, title: remote.title)
                    let source = registry.source(for: remote.sourceID, path: remote.path)
                    let direct = source?.directURL(forPath: remote.path)
                    guard let found = await artwork.refreshJPEG(
                        track: track, directURL: direct, remote: source as? ArtworkReadingSource) else {
                        link.send(.notice("앨범아트를 찾지 못했습니다"))
                        continue
                    }
                    batch.append(RemoteThumbnail(trackID: track.id, jpegBase64: found.jpeg.base64EncodedString()))
                    link.send(.notice("앨범아트를 찾았습니다" + Self.writeNote(found.write)))
                }
                if !batch.isEmpty { link.send(.thumbnails(batch)) }
            }

        case .setQueue(let tracks, let startAt, let playlistID):
            let queue = tracks.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
            guard !queue.isEmpty, queue.indices.contains(startAt) else { return }
            let playlistUUID = playlistID.flatMap { UUID(uuidString: $0) }
            startFiles(queue, at: startAt, playlist: playlistUUID)

        case .setChain(let runs):
            // 옛 리모컨 호환: '이어서 재생 예정' 목록 전체로 바꾼다(비어 있으면 예약 취소)
            chain = runs.flatMap { run -> [RemoteChainItem] in
                (run.files ?? []).map { RemoteChainItem(id: UUID().uuidString, file: $0) }
                    + (run.music ?? []).map { RemoteChainItem(id: UUID().uuidString, music: $0) }
            }
            broadcastChain()

        case .chainAdd(let items, let placement):
            chainAdd(items, next: placement == "next")

        case .chainPlayNow(let items, let shuffle):
            chainPlayNow(items, shuffle: shuffle)

        case .chainRemove(let ids):
            chainRemove(Set(ids))

        case .chainMove(let id, let toIndex):
            chainMove(id: id, to: toIndex)

        case .chainClear:
            chainClear()

        case .chainPlay(let id, let fromHere):
            chainPlay(id: id, fromHere: fromHere)

        case .enqueue(let tracks):
            let queue = tracks.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
            player.enqueue(tracks: queue)

        case .playNext(let tracks):
            // Insert in reverse so the list keeps its order right after the
            // current track.
            for remote in tracks.reversed() {
                player.playNext(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title))
            }

        case .removeFromQueue(let indices, let ids):
            guard let offsets = QueueIndex.positions(indices, ids: ids, in: player.queue.map(\.id)) else { return }
            player.removeFromQueue(at: offsets)

        case .clearQueue:
            // 지금 소리를 내는 곡은 계속 재생하고 나머지만 비운다(아이패드 화면의 '모두 지우기'와 같다). 재생 중이 아니면 전부 비운다.
            if player.isPlaying || player.isLoading, let cur = player.currentIndex {
                let others = IndexSet(player.queue.indices.filter { $0 != cur })
                if !others.isEmpty { player.removeFromQueue(at: others) }
            } else {
                shuffleOn = false
                shuffleMemory = ShuffleMemory()
                player.clearQueue()
            }

        case .moveQueue(let from, let to, let ids, let before):
            let now = player.queue.map(\.id)
            guard let offsets = QueueIndex.positions(from, ids: ids, in: now) else { return }
            var target = to
            if ids != nil {
                guard let before else { player.moveQueue(fromOffsets: offsets, toOffset: now.count); return }
                guard let position = QueueIndex.position(to, id: before, in: now) else { return }
                target = position
            }
            player.moveQueue(fromOffsets: offsets, toOffset: target)

        case .playFolder(let sourceID, let path, let recursive, let placement):
            Task {
                await playFolder(sourceID: sourceID, path: path, recursive: recursive, placement: placement)
            }

        case .createPlaylist(let name, let tracks):
            let playlist = playlists.create(name: name)
            for remote in tracks {
                playlists.add(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title), to: playlist.id)
            }

        case .renamePlaylist(let playlistID, let name):
            guard let uuid = UUID(uuidString: playlistID), !PlaylistManager.isBuiltIn(uuid) else { return }
            playlists.rename(uuid, to: name)

        case .deletePlaylist(let playlistID):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            playlists.delete(uuid)

        case .restorePlaylist(let playlistID):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            playlists.restore(uuid)

        case .purgePlaylist(let playlistID):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            playlists.purgeTrash(uuid)

        case .clearPlaylist(let playlistID):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            playlists.removeAll(from: uuid)

        case .addToPlaylist(let playlistID, let tracks):
            guard let uuid = UUID(uuidString: playlistID) else { return }
            for remote in tracks {
                playlists.add(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title), to: uuid)
            }

        case .movePlaylistEntry(let playlistID, let from, let to):
            guard let uuid = UUID(uuidString: playlistID),
                  let offsets = QueueIndex.offsets(from, within: playlists.playlist(for: uuid)?.entries.count ?? 0)
            else { return }
            playlists.moveEntries(from: offsets, to: to, in: uuid)

        case .removePlaylistEntry(let playlistID, let indices):
            guard let uuid = UUID(uuidString: playlistID),
                  let offsets = QueueIndex.offsets(indices, within: playlists.playlist(for: uuid)?.entries.count ?? 0)
            else { return }
            playlists.removeEntries(at: offsets, from: uuid)

        case .toggleFavorite(let remote):
            playlists.toggleFavorite(Track(sourceID: remote.sourceID, path: remote.path, title: remote.title))

        case .authenticate, .hello:
            break
        }
    }

    private var matchIndex = FileFirstMatcher.Index([])
    private var matchIndexFolders = 0
    private var matchIndexKey = ""

    /// 저장해 둔 폴더 목록 전체의 비교용 색인. 저장된 폴더 수가 바뀔 때만 다시 만든다.
    /// 외장하드·이 기기 폴더와 SMB 서버를 함께 넣는다(뽑혀 있는 외장하드는 소스 목록에 없어 빠진다).
    private func fileMatchIndex() async -> (FileFirstMatcher.Index, Int) {
        let smb = registry.sources.compactMap { $0 as? SMBFileSource }
        let local = registry.sources.compactMap { $0 as? LocalFileSource }
        var key = ""
        // 폴더 수가 같아도 새 곡이 늘 수 있으니 마지막 갱신 시각도 열쇠에 넣는다
        for s in smb { key += "\(s.id):\(await s.cachedFolderCount()):\(registry.lastScanDate(s.id)?.timeIntervalSince1970 ?? 0);" }
        for s in local { key += "\(s.id):\(await s.matchFolderCount()):\(registry.lastScanDate(s.id)?.timeIntervalSince1970 ?? 0);" }
        if key == matchIndexKey { return (matchIndex, matchIndexFolders) }
        var all: [(id: String, rank: Int, entries: [String: [FileItem]])] = []
        var folders = 0
        for s in smb {
            let e = await s.allCachedListings()
            folders += e.count
            all.append((s.id, 1, e))
        }
        for s in local {
            let e = await s.matchEntries()
            folders += e.count
            all.append((s.id, 0, e))
        }
        let sources = all
        let built = await Task.detached(priority: .userInitiated) { () -> FileFirstMatcher.Index in
            var out: [FileFirstMatcher.File] = []
            for s in sources { FileFirstMatcher.buildIndex(sourceID: s.id, entries: s.entries, rank: s.rank, into: &out) }
            return FileFirstMatcher.Index(out)
        }.value
        matchIndex = built; matchIndexFolders = folders; matchIndexKey = key
        return (built, folders)
    }

    /// 가장 최근의 폴더 재생 요청
    private var playFolderRequest = 0

    private func playFolder(sourceID: String, path: String, recursive: Bool, placement: String?) async {
        guard let source = registry.source(for: sourceID) else { return }
        let replaces = placement != "next" && placement != "later"
        if replaces { playFolderRequest += 1 }
        let request = playFolderRequest
        // 처음 여는 폴더가 많으면 읽는 데 걸리므로, 기다리는 중임을 알린다
        let waiting = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.broadcastNotice("하위 폴더의 곡을 읽고 있습니다…")
        }
        defer { waiting.cancel() }
        do {
            let items = try await source.audioItems(in: path, recursive: recursive)
            if replaces, request != playFolderRequest { return }   // 읽는 사이에 다른 폴더를 재생하라고 했다
            guard !items.isEmpty else { broadcastNotice("이 폴더에 재생할 곡이 없습니다"); return }
            let tracks = items.map { Track(sourceID: sourceID, item: $0) }
            let wire = tracks.map { RemoteChainItem(file: RemoteQueueTrack(sourceID: $0.sourceID, path: $0.path, title: $0.title)) }
            switch placement {
            case "now": chainPlayNow(wire)
            case "next": chainAdd(wire, next: true)
            case "later": chainAdd(wire, next: false)
            default:
                startFiles(tracks, at: 0, playlist: nil)
            }
        } catch {
            player.errorMessage = SMBFileSource.userFacingMessage(for: error)
        }
    }

    /// 짧은 안내를 연결된 모든 화면에 띄운다.
    private func broadcastNotice(_ text: String) {
        for client in clients.values where client.isAuthenticated { client.link.send(.notice(text)) }
    }

    // MARK: - State push

    private func broadcastState() {
        refreshQueueWire()
        let state = makePlaybackState()
        // Collapse pure time ticks: if nothing but currentTime changed, resync at
        // most once a second so browsing/commands aren't starved during playback.
        var meaningfulChanged = true
        if var last = lastSentState {
            last.currentTime = state.currentTime
            meaningfulChanged = (last != state)
        }
        // 재생 기록은 예전 리모트에만 보내므로, 그런 리모트가 있을 때만 비교한다
        if clients.values.contains(where: { $0.isAuthenticated && !$0.lightState }), player.history != lastSentHistory {
            lastSentHistory = player.history
            meaningfulChanged = true
        }
        let now = Date()
        if !meaningfulChanged && now.timeIntervalSince(lastTimeSync) < 1.0 {
            return
        }
        lastSentState = state
        lastTimeSync = now

        var full: PlaybackState?
        for (id, client) in clients where client.isAuthenticated {
            // 앞서 보낸 것도 아직 못 나간 느린 연결에는 재생 위치만 바뀐 상태를 더 쌓지 않는다
            if !meaningfulChanged, client.link.hasBacklog { continue }
            if client.lightState {
                sendLightState(state, to: id)
            } else {
                let withLists = full ?? addingLists(to: state)
                full = withLists
                client.link.send(.state(withLists))
            }
        }
    }

    /// 대기열이 바뀌었으면 보낼 모양을 다시 만든다. 그대로면 비교가 바로 끝나 거의 비용이 없다.
    private func refreshQueueWire() {
        guard player.queue != queueSource else { return }
        queueSource = player.queue
        queueWire = Self.remoteTracks(queueSource)
        queueRevision += 1
    }

    /// 상태만(대기열·기록 없이) 보낸다. 대기열은 이 리모트가 가진 것과 달라졌을 때 바뀐 부분만 따로 보낸다.
    private func sendLightState(_ state: PlaybackState, to id: ObjectIdentifier) {
        guard var client = clients[id] else { return }
        guard client.sentQueueRevision != queueRevision else {
            client.link.send(.state(state))
            return
        }
        let change = RemoteQueueChange(base: client.sentQueueRevision, revision: queueRevision,
                                       splices: RemoteSplice.changes(from: client.sentQueue, to: queueWire))
        client.sentQueue = queueWire
        client.sentQueueRevision = queueRevision
        clients[id] = client
        if change.trackCount <= Self.smallQueueChange {
            client.link.send(.queueChange(change))
            client.link.send(.state(state))
        } else {
            client.link.send(.state(state))
            client.link.send(.queueChange(change))
        }
    }

    /// 예전 리모트용: 대기열과 재생 기록을 모두 넣은 상태
    private func addingLists(to state: PlaybackState) -> PlaybackState {
        var out = state
        out.queue = queueWire
        out.history = Self.remoteTracks(player.history)
        out.queueRevision = nil
        out.currentTrack = nil
        return out
    }

    private func pushState(to link: RemoteLink) {
        refreshQueueWire()
        let state = makePlaybackState()
        let id = ObjectIdentifier(link)
        if clients[id]?.lightState == true {
            sendLightState(state, to: id)
        } else {
            link.send(.state(addingLists(to: state)))
        }
        if !lastReadySent.isEmpty { link.send(.queueReady(lastReadySent)) }
    }

    // MARK: 대기열 곡 준비 상태

    private var lastReadySent: [RemoteQueueReady] = []
    private var readyComputing = false

    /// 앞으로 재생할 곡(최대 15곡)이 얼마나 준비됐는지 2초마다 확인해 바뀔 때만 리모트에 보낸다.
    private func broadcastQueueReady() {
        guard !readyComputing, clients.values.contains(where: { $0.isAuthenticated }) else { return }
        readyComputing = true
        Task { [weak self] in
            guard let self else { return }
            let list = await self.queueReadiness()
            self.readyComputing = false
            guard list != self.lastReadySent else { return }
            self.lastReadySent = list
            for client in self.clients.values where client.isAuthenticated {
                client.link.send(.queueReady(list))
            }
        }
    }

    private func queueReadiness() async -> [RemoteQueueReady] {
        let q = player.queue
        guard let cur = player.currentIndex, cur + 1 < q.count else { return [] }
        var out: [RemoteQueueReady] = []
        for t in q[(cur + 1)..<min(q.count, cur + 16)] {
            guard let src = registry.source(for: t.sourceID, path: t.path) else { continue }
            if src.directURL(forPath: t.path) != nil { out.append(RemoteQueueReady(id: t.id, percent: 100)); continue }
            guard let smb = src as? SMBFileSource else { continue }   // 다른 서버 종류는 비율을 알 수 없어 표시하지 않는다
            if TrackCache.shared.hasCopy(sourceID: t.sourceID, path: t.path) {
                out.append(RemoteQueueReady(id: t.id, percent: 100)); continue
            }
            let part = TrackCache.shared.partialSize(sourceID: t.sourceID, path: t.path)
            if part > 0, let total = await smb.knownSize(path: t.path), total > 0 {
                out.append(RemoteQueueReady(id: t.id, percent: min(99, Int(Double(part) / Double(total) * 100))))
            } else {
                out.append(RemoteQueueReady(id: t.id, percent: part > 0 ? 1 : -1))
            }
        }
        return out
    }

    // MARK: 한쪽 서버에만 있는 곡 미리 확인

    private var partialCache: [UUID: (signature: String, paths: Set<String>)] = [:]
    private var partialScanRunning = false

    /// 파일 서버가 둘 이상 연결돼 있으면 플레이리스트 곡을 백그라운드로 확인해 캐시한다(바뀐 것만).
    private func schedulePartialScan() {
        guard !partialScanRunning else { return }
        let sources = registry.sources.filter { ($0.kind == .smb || $0.kind == .localFolder) && !registry.unreachableSMB.contains($0.id) }
        let sig = sources.map(\.id).sorted().joined(separator: ",")
        let todo = playlists.playlists.filter {
            !PlaylistManager.isBuiltIn($0.id) && !$0.entries.isEmpty
                && partialCache[$0.id]?.signature != sig + "|" + String($0.entries.hashValue)
        }
        guard sources.count >= 2, !todo.isEmpty else { return }
        partialScanRunning = true
        Task { [weak self] in
            var results: [(UUID, String, Set<String>)] = []
            for p in todo {
                let paths = await PlaylistAvailability.partialPaths(tracks: p.entries, sources: sources)
                results.append((p.id, sig + "|" + String(p.entries.hashValue), paths))
            }
            guard let self else { return }
            var changed = false
            for (id, signature, paths) in results {
                if self.partialCache[id]?.paths != paths { changed = true }
                self.partialCache[id] = (signature, paths)
            }
            self.partialScanRunning = false
            if changed { self.broadcastLibrary() }
        }
    }

    private func broadcastLibrary() {
        schedulePartialScan()
        let library = buildLibrary()
        for id in clients.filter({ $0.value.isAuthenticated }).map(\.key) {
            sendLibrary(library, to: id, asked: false)
        }
    }

    /// 보관함을 보낸다. 바뀐 것만 받는 리모트에는 지난번과 달라진 플레이리스트의 달라진 곡만 보낸다.
    private func sendLibrary(_ library: RemoteLibrary, to id: ObjectIdentifier, asked: Bool) {
        guard let client = clients[id] else { return }
        guard client.lightState else { client.link.send(.library(library)); return }
        if let sent = client.sentLibrary {
            let change = RemoteLibraryChange(from: sent, to: library)
            if change.isEmpty, !asked { return }
            client.link.send(.libraryChange(change))
        } else {
            client.link.send(.library(library))
        }
        clients[id]?.sentLibrary = library
    }

    /// Builds the current track's artwork message, if a cover is cached.
    private func currentArtworkMessage() -> RemoteArtwork? {
        guard let track = player.currentTrack,
              let data = artwork.jpeg(for: track) else { return nil }
        return RemoteArtwork(trackID: track.id, jpegBase64: data.base64EncodedString())
    }

    /// Broadcasts the current cover once per track to every authenticated client.
    private func broadcastArtworkIfNeeded() {
        guard let track = player.currentTrack else { lastArtworkTrackID = nil; return }
        guard track.id != lastArtworkTrackID, let message = currentArtworkMessage() else { return }
        lastArtworkTrackID = track.id
        var messages = [message]
        // 다음 두 곡과 직전 곡의 표지가 이미 있으면 함께 보내 둔다 — 곡을 넘기면 기다리지 않고 바로 뜬다
        if let i = player.currentIndex {
            for j in [i + 1, i + 2, i - 1] where player.queue.indices.contains(j) {
                let next = player.queue[j]
                guard next.id != track.id, let data = artwork.jpeg(for: next) else { continue }
                messages.append(RemoteArtwork(trackID: next.id, jpegBase64: data.base64EncodedString()))
            }
        }
        for client in clients.values where client.isAuthenticated {
            for m in messages { client.link.send(.artwork(m)) }
        }
    }

    /// Builds the current track's catalog-details message, if details have
    /// resolved (they arrive asynchronously after the track starts).
    private func currentCatalogMessage() -> RemoteCatalogInfo? {
        guard let track = player.currentTrack,
              let info = player.currentCatalogInfo,
              info.hasDisplayableDetails else { return nil }
        return RemoteCatalogInfo(
            trackID: track.id,
            albumTitle: info.albumTitle,
            artistName: info.artistName,
            genre: info.genre,
            year: info.year,
            releaseDate: info.releaseDate.map { Self.releaseDateFormatter.string(from: $0) },
            trackCount: info.trackCount,
            recordLabel: info.recordLabel,
            contentRating: info.contentRating,
            editorialNotes: info.editorialNotes,
            copyright: info.copyright,
            lyrics: info.lyrics,
            source: info.source,
            syncedLyrics: info.syncedLyrics?.map { RemoteLyricLine(time: $0.time, text: $0.text) }
        )
    }

    /// Broadcasts the current track's details once they resolve, once per track.
    private func broadcastCatalogInfoIfNeeded() {
        guard let track = player.currentTrack else { lastCatalogTrackID = nil; return }
        guard track.id != lastCatalogTrackID, let message = currentCatalogMessage() else { return }
        lastCatalogTrackID = track.id
        for client in clients.values where client.isAuthenticated {
            client.link.send(.catalogInfo(message))
        }
    }

    private static let releaseDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    /// 지금 상태(대기열과 기록은 빼고, 어느 대기열의 몇 번째 무슨 곡인지만). `refreshQueueWire()` 다음에 부른다.
    private func makePlaybackState() -> PlaybackState {
        PlaybackState(
            deviceName: deviceName,
            isPlaying: player.isPlaying,
            isLoading: player.isLoading,
            currentTime: player.currentTime,
            duration: player.duration,
            currentIndex: player.currentIndex,
            queue: [],
            errorMessage: player.errorMessage,
            audioFormat: player.currentTrack.flatMap { track in
                // 형식 배지: "FLAC · 96 kHz". 낮춰 재생하면 "→ 48 kHz (reduced)"를 덧붙인다
                guard let base = AudioFormatReader.badgeText(path: track.path, sampleRate: track.sampleRate, bitDepth: track.bitDepth,
                                                             dsdLabel: player.dopLabel ?? player.dsdPCMLabel,
                                                             isDoP: player.isDoPPlayback) else { return nil }
                guard let reduction = player.rateReduction else { return base }
                return base + " → " + AudioFormatReader.formatSampleRate(reduction.to) + " (reduced)"
            },
            isShuffled: isShuffleOn,
            repeatMode: player.repeatMode.rawValue,
            volume: player.effectiveVolume,
            outputInfo: outputInfoText(),
            pauseReason: player.pauseReason,
            outputDevice: outputDeviceText(),
            queueRevision: queueRevision,
            currentTrack: player.currentIndex.flatMap { queueWire.indices.contains($0) ? queueWire[$0] : nil }
        )
    }

    /// 지금 실제로 소리가 나가는 장치와 샘플레이트. 곡의 샘플레이트와 다르면 변환되고 있음을 알린다.
    /// 곡이 없어도 알 수 있는 현재 출력 장치("USB 오디오 · 이름"). 리모트가 본체의 DAC 를 보여 주는 데 쓴다.
    private func outputDeviceText() -> String? {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard let out = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return "출력 장치 없음" }
        let kind: String
        switch out.portType {
        case .usbAudio: kind = "USB 오디오"
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: kind = "블루투스"
        case .builtInSpeaker: kind = "내장 스피커"
        case .headphones: kind = "헤드폰(유선)"
        case .airPlay: kind = "AirPlay"
        default: kind = out.portType.rawValue
        }
        return "\(kind) · \(out.portName)"
        #else
        return player.outputDeviceSummary
        #endif
    }

    private func outputInfoText() -> String? {
        guard let track = player.currentTrack else { return nil }
        var lines: [String] = []
        if let device = outputDeviceText() { lines.append("출력 장치: \(device)") }
        if let out = player.outputSampleRate {
            var line = "출력 샘플레이트: " + AudioFormatReader.formatSampleRate(out)
            if let file = track.sampleRate {
                if abs(out - file) > 1 {
                    line += " ⚠️ 곡은 " + AudioFormatReader.formatSampleRate(file) + " — 변환되어 출력됩니다"
                } else {
                    line += " (곡과 같음)"
                }
            }
            lines.append(line)
        }
        if LoudnessNormalizer.isOn {
            if let raw = player.loudnessRawDB {
                if player.bitPerfectMode || player.isDoPPlayback {
                    lines.append(LoudnessNormalizer.advice(rawDB: raw) + " (비트 퍼펙트라 앱은 바꾸지 않음)")
                } else {
                    let f = player.normalizationFactor
                    lines.append(String(format: "음량 자동 조절: %.1f dB 적용", 20 * log10(f)))
                }
            } else if !player.isDoPPlayback {
                lines.append(player.loudnessMeasuring ? "음량 자동 조절: 음량을 재는 중…" : "음량 자동 조절: ReplayGain 태그가 없고 측정값도 없음")
            }
        }
        if let line = playingServerLine(for: track) { lines.append(line) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// 집/사무실처럼 곡을 읽을 수 있는 서버·폴더가 둘 이상일 때: 지금 곡을 읽는 곳과, 대체됐다면 원래 곳.
    private func playingServerLine(for track: Track) -> String? {
        let readable = registry.sources.filter { $0.kind == .smb || $0.kind == .localFolder }
        guard readable.count > 1, let pid = player.playingSourceID,
              let playing = registry.source(for: pid) else { return nil }
        if pid == track.sourceID { return "재생 위치: \(playing.displayName)" }
        let original = registry.source(for: track.sourceID)?.displayName
            ?? registry.missingFolders.first { $0.id == track.sourceID }?.name ?? "연결 안 됨"
        return "재생 위치: \(playing.displayName) (대체 · 원래 \(original))"
    }

    private static func remoteTracks(_ tracks: [Track]) -> [RemoteTrack] {
        tracks.map {
            RemoteTrack(
                id: $0.id, title: $0.title, artist: $0.artist, album: $0.album,
                year: $0.year, genre: $0.genre, duration: $0.duration,
                sourceID: $0.sourceID, path: $0.path,
                composer: $0.composer, work: $0.work
            )
        }
    }

    private func buildLibrary() -> RemoteLibrary {
        RemoteLibrary(
            sources: registry.sources.map {
                RemoteSource(id: $0.id, displayName: $0.displayName, symbolName: $0.symbolName)
            },
            playlists: playlists.playlists.map { playlist in
                RemotePlaylist(
                    id: playlist.id.uuidString,
                    name: playlist.name,
                    tracks: playlist.entries.map {
                        RemoteQueueTrack(sourceID: $0.sourceID, path: $0.path, title: $0.title)
                    },
                    partialPaths: partialCache[playlist.id].map { $0.paths.sorted() },
                    keepCached: keptPlaylistIDs.contains(playlist.id.uuidString) ? true : nil
                )
            },
            missingSources: registry.missingFolders.map {
                RemoteSource(id: $0.id, displayName: $0.name, symbolName: "externaldrive.badge.xmark")
            },
            substitutesMissing: registry.canSubstituteMissingFolders,
            unreachableSources: unreachableSourceIDs(),
            trashedPlaylists: playlists.trash.map { t in
                RemotePlaylist(
                    id: t.playlist.id.uuidString, name: t.playlist.name,
                    tracks: t.playlist.entries.map { RemoteQueueTrack(sourceID: $0.sourceID, path: $0.path, title: $0.title) },
                    deletedAt: t.deletedAt.timeIntervalSince1970)
            }
        )
    }

    /// Folders and files whose names match `query`, per source (the same search as the player's
    /// Search screen, over the cached folder listings).
    private func buildSearchResults(query: String) async -> RemoteSearchResults {
        let terms = LibrarySearch.terms(from: query)
        var groups: [RemoteSearchGroup] = []
        if !terms.isEmpty {
            for source in registry.sources {
                let found = await source.search(terms: terms, limit: 100)
                let items = found.compactMap { item -> RemoteFileItem? in
                    switch item.kind {
                    case .directory:
                        return RemoteFileItem(path: item.path, name: item.name, kind: .directory, size: item.size)
                    case .audio:
                        return RemoteFileItem(path: item.path, name: item.name, kind: .audio, size: item.size)
                    case .other:
                        return nil
                    }
                }
                if !items.isEmpty {
                    groups.append(RemoteSearchGroup(sourceID: source.id, sourceName: source.displayName, items: items))
                }
            }
        }
        return RemoteSearchResults(query: query, groups: groups)
    }

    /// 닿지 않고 대신 쓸 곳도 없는 SMB 서버(곡 재생을 시도해도 실패하므로 화면에서 미리 표시한다)
    private func unreachableSourceIDs() -> [String] {
        guard !registry.sources.contains(where: { $0.kind == .localFolder }) else { return [] }   // 로컬 폴더가 있으면 같은 경로 대체 재생이 가능할 수 있다
        return registry.unreachableSMB
            .filter { registry.browsingAlternative(forUnreachable: $0) == nil }
            .sorted()
    }

    /// 직접 한 미리 받기 요청을 처리한다. 이미 받는 중이면 거절하지 않고 받는 목록 뒤에 이어 붙인다.
    private func startOrAppendPredownload(link: RemoteLink,
                                          collect: @escaping () async -> [(sourceID: String, path: String)]) {
        resetAutoRetry()
        if predownloadTask != nil {
            Task { [weak self] in
                let wanted = await collect()
                guard let self, !wanted.isEmpty else { return }
                // 이어 붙이기 전에 남은 공간을 확인한다
                if let free = TrackCache.freeBytes() {
                    let work = wanted.compactMap { w in
                        (self.registry.source(for: w.sourceID) as? SMBFileSource).map { ($0, w.sourceID, w.path) }
                    }
                    let need = await Self.plannedBytes(work).bytes
                    if need > Int64(Double(free) * 0.8) {
                        let f = ByteCountFormatter()
                        link.send(.notice("저장 공간 부족: 더할 곡 약 \(f.string(fromByteCount: need)) / 남은 공간 \(f.string(fromByteCount: free))"))
                        return
                    }
                }
                if self.predownloadTask != nil {
                    self.predownloadExtras += wanted
                    link.send(.notice("받는 중인 목록 뒤에 \(wanted.count)곡을 더했습니다"))
                } else {
                    self.predownloadTask = Task { [weak self] in await self?.runPredownload(wanted, link: link) }
                }
            }
            return
        }
        predownloadTask = Task { [weak self] in
            let wanted = await collect()
            guard let self else { return }
            guard !wanted.isEmpty else { self.finishPredownloadSlot(); return }
            await self.runPredownload(wanted, link: link)
        }
    }

    /// 받기를 시작하지 못하고 끝났을 때 자리를 비운다. 그 사이 이어 붙이려던 곡이 있으면 새로 받기 시작한다.
    private func finishPredownloadSlot() {
        let rest = predownloadUserCancelled ? [] : predownloadExtras
        predownloadExtras = []
        predownloadTask = nil
        predownloadUserCancelled = false
        if !rest.isEmpty {
            predownloadTask = Task { [weak self] in await self?.runPredownload(rest, link: nil) }
        }
    }

    /// 곡들을 순서대로 받아 캐시에 고정한다. SMB 서버의 곡만 받고(SACD 이미지 안의 곡 제외), 진행은 알림으로 알린다.
    private func runPredownload(_ wanted: [(sourceID: String, path: String)], link: RemoteLink?, auto: Bool = false) async {
        defer {
            finishPredownloadSlot()
            if needsKeepSync { needsKeepSync = false; keepSignature = ""; syncKeptPlaylists() }
        }
        var seen = Set<String>()
        var work: [(smb: SMBFileSource, sourceID: String, path: String)] = []
        var skipped = 0
        for (sourceID, path) in wanted {
            guard seen.insert(sourceID + "\n" + path).inserted else { continue }
            guard SACDVirtualPath.split(path) == nil, let smb = registry.source(for: sourceID) as? SMBFileSource else { skipped += 1; continue }
            work.append((smb, sourceID, path))
        }
        guard !work.isEmpty else {
            link?.send(.notice("미리 받을 수 있는 곡이 없습니다(SMB 서버의 곡만 가능)"))
            Self.saveQueue([])
            return
        }
        if let free = TrackCache.freeBytes() {
            let need = await Self.plannedBytes(work.map { ($0.smb, $0.sourceID, $0.path) }).bytes
            if need > Int64(Double(free) * 0.8) {
                let f = ByteCountFormatter()
                link?.send(.notice("저장 공간 부족: 받을 곡 약 \(f.string(fromByteCount: need)) / 남은 공간 \(f.string(fromByteCount: free)) (남은 공간의 80%까지만 받을 수 있습니다)"))
                Self.saveQueue([])
                return
            }
        }
        link?.send(.notice("미리 받기 시작: \(work.count)곡" + (skipped > 0 ? " (\(skipped)곡은 받을 수 없어 제외)" : "")))
        // 앱이 꺼져도 이어받을 수 있게 남은 목록을 저장해 둔다
        if !auto { work = prioritized(work) }
        var items = work.map { PredownloadItem(sourceID: $0.sourceID, path: $0.path) }
        Self.saveQueue(items)
        pdRetryAt = nil
        pdTotal = work.count; pdDone = 0; pdFailed = 0; pdPaused = nil; pdSpeed = 0
        let thisRun = Set(work.map { $0.sourceID + "\n" + $0.path })
        pdFailures.removeAll { thisRun.contains($0.id) }      // 다시 받는 곡의 지난 실패 기록은 지운다
        var autoFlags = [Bool](repeating: auto, count: work.count)
        /// 받는 도중에 새로 요청한 곡을 목록 뒤에 붙인다(이미 목록에 있고 아직 안 받았으면 직접 요청한 것으로 바꾼다)
        func absorbExtras(from index: Int) {
            guard !predownloadExtras.isEmpty else { return }
            let extra = predownloadExtras
            predownloadExtras = []
            var added = 0
            for (sid, p) in extra {
                let key = sid + "\n" + p
                if seen.contains(key) {
                    if let j = work.indices.dropFirst(index).first(where: { work[$0].sourceID == sid && work[$0].path == p }) { autoFlags[j] = false }
                    continue
                }
                guard SACDVirtualPath.split(p) == nil, let smb = registry.source(for: sid) as? SMBFileSource else { continue }
                seen.insert(key)
                work.append((smb, sid, p))
                items.append(PredownloadItem(sourceID: sid, path: p))
                autoFlags.append(false)
                pdFailures.removeAll { $0.id == key }
                added += 1
            }
            if added > 0 {
                pdTotal = work.count
                Self.saveQueue(Array(items[min(index, items.count)...]))
                sendPredownloadProgress(running: true)
            }
        }
        var stopIndex: Int?
        var stoppedEarly = false
        var hitFailureLimit = false
        var i = 0
        while true {
            absorbExtras(from: i)
            guard i < work.count else { break }
            let idx = i
            let w = work[i]
            if Task.isCancelled { stopIndex = i; stoppedEarly = true; break }
            if let free = TrackCache.freeBytes(), free < 1 << 30 {
                link?.send(.notice("저장 공간이 1GB 미만이라 미리 받기를 멈춥니다"))
                stopIndex = i; stoppedEarly = true; break
            }
            pdIndex = idx
            pdCurrent = (w.path as NSString).lastPathComponent
            pdBytes = 0; pdBytesTotal = 0; pdLastSample = nil
            sendPredownloadProgress(running: true)
            do {
                try await waitWhilePredownloadPaused()
                try await w.smb.pinTrack(
                    path: w.path, auto: autoFlags[idx],
                    gate: { [weak self] in try await self?.waitWhilePredownloadPaused() },
                    progress: { [weak self] done, total in
                        Task { @MainActor in self?.notePredownloadBytes(index: idx, done: done, total: total) }
                    })
                pdDone += 1
                Self.saveQueue(Array(items[(idx + 1)...]))
            } catch {
                if Task.isCancelled || error is CancellationError { stopIndex = i; stoppedEarly = true; break }
                pdFailed += 1
                pdFailures.append(RemotePredownloadFailure(
                    sourceID: w.sourceID, path: w.path, name: (w.path as NSString).lastPathComponent,
                    reason: predownloadFailureReason(error), at: Date().timeIntervalSince1970))
                if pdFailures.count > 100 { pdFailures.removeFirst(pdFailures.count - 100) }
                if pdFailed >= 3 { stopIndex = i + 1; stoppedEarly = true; hitFailureLimit = true; break }
            }
            i += 1
        }
        let remaining = Array(items[min(stopIndex ?? work.count, items.count)...])
        let userStopped = Task.isCancelled && predownloadUserCancelled
        if stoppedEarly && !userStopped && !remaining.isEmpty {
            Self.saveQueue(remaining)           // 다음에 '이어받기'로 계속한다
        } else {
            Self.saveQueue([])
        }
        let pending = (stoppedEarly && !userStopped) ? remaining.count : nil
        pdPaused = nil
        if hitFailureLimit && !userStopped && !remaining.isEmpty {
            pdRetryAt = scheduleAutoRetry()
        } else if !stoppedEarly || userStopped {
            resetAutoRetry()
        }
        sendPredownloadProgress(running: false, pending: pending, retryAt: pdRetryAt)
        if userStopped {
            link?.send(.notice("미리 받기를 취소했습니다: \(pdDone)곡 완료"))
        } else if stoppedEarly {
            link?.send(.notice("미리 받기 중단: \(pdDone)곡 완료, \(remaining.count)곡 남음 (이어받기 가능)"))
        } else {
            link?.send(.notice(pdFailed == 0 ? "미리 받기 완료: \(pdDone)곡" : "미리 받기 완료: \(pdDone)곡 성공, \(pdFailed)곡 실패"))
        }
    }

    /// 받기 전에 새로 받을 곡 수와 용량을 계산한다(이미 받아 둔 곡은 뺀다). 크기는 저장된 폴더 목록에서 읽는다.
    private func estimatePredownload(key: String, sourceID: String?, path: String?, tracks: [RemoteQueueTrack]?,
                                     folders: [String]? = nil) async -> RemotePredownloadEstimate {
        var wanted: [(sourceID: String, path: String)] = []
        var known: [String: Int64] = [:]
        if let folders, !folders.isEmpty, let sourceID {
            // 파일 목록에서 고른 폴더 + 곡
            guard let smb = registry.source(for: sourceID) as? SMBFileSource else {
                return RemotePredownloadEstimate(key: key, count: 0, bytes: 0, unknownCount: 0, alreadyCount: 0,
                                                 freeBytes: TrackCache.freeBytes(), unavailable: true)
            }
            for t in tracks ?? [] { wanted.append((t.sourceID, t.path)) }
            for f in folders {
                guard let found = await smb.completeCachedAudio(in: f) else {
                    return RemotePredownloadEstimate(key: key, count: 0, bytes: 0, unknownCount: 0, alreadyCount: 0,
                                                     freeBytes: TrackCache.freeBytes(), unavailable: true)
                }
                for item in found where item.kind == .audio {
                    wanted.append((sourceID, item.path))
                    if let s = item.size { known[sourceID + "\n" + item.path] = s }
                }
            }
        } else if let tracks {
            wanted = tracks.map { ($0.sourceID, $0.path) }
        } else if let sourceID, let path, let smb = registry.source(for: sourceID) as? SMBFileSource {
            // 저장된 목록이 없으면 서버 전체를 훑어야 해서 한참 걸린다 — 계산하지 않고 바로 알린다
            guard let found = await smb.completeCachedAudio(in: path) else {
                return RemotePredownloadEstimate(key: key, count: 0, bytes: 0, unknownCount: 0, alreadyCount: 0,
                                                 freeBytes: TrackCache.freeBytes(), unavailable: true)
            }
            for item in found where item.kind == .audio {
                wanted.append((sourceID, item.path))
                if let s = item.size { known[sourceID + "\n" + item.path] = s }
            }
        }
        var seen = Set<String>()
        var work: [(SMBFileSource, String, String)] = []
        for (sid, p) in wanted where SACDVirtualPath.split(p) == nil && seen.insert(sid + "\n" + p).inserted {
            if let smb = registry.source(for: sid) as? SMBFileSource { work.append((smb, sid, p)) }
        }
        let r = await Self.plannedBytes(work, known: known)
        return RemotePredownloadEstimate(key: key, count: r.count, bytes: r.bytes, unknownCount: r.unknown,
                                         alreadyCount: r.already, freeBytes: TrackCache.freeBytes())
    }

    /// 받아야 할 곡(이미 고정한 곡 제외)의 수·용량. 크기를 모르면 저장된 폴더 목록에서 찾고, 그래도 없으면 unknown.
    private static func plannedBytes(_ work: [(SMBFileSource, String, String)], known: [String: Int64] = [:])
        async -> (count: Int, bytes: Int64, unknown: Int, already: Int) {
        var count = 0, bytes: Int64 = 0, unknown = 0, already = 0
        for (smb, sid, p) in work {
            if TrackCache.shared.isPinned(sourceID: sid, path: p) { already += 1; continue }
            count += 1
            if let s = known[sid + "\n" + p] { bytes += s }
            else if let s = await smb.knownSize(path: p) { bytes += s }
            else { unknown += 1 }
        }
        return (count, bytes, unknown, already)
    }

    /// 지금 듣는 곡과 대기열의 다음 곡, 그다음 지금 듣는 곡이 있는 폴더의 곡을 먼저 받는다(나머지는 요청 순서 그대로).
    private func prioritized(_ work: [(smb: SMBFileSource, sourceID: String, path: String)])
        -> [(smb: SMBFileSource, sourceID: String, path: String)] {
        let upcoming = Set(player.queue.prefix(8).map { $0.sourceID + "\n" + $0.path })
        let current = player.currentTrack
        let curDir = current.map { $0.sourceID + "\n" + ($0.path as NSString).deletingLastPathComponent }
        func rank(_ w: (smb: SMBFileSource, sourceID: String, path: String)) -> Int {
            if upcoming.contains(w.sourceID + "\n" + w.path) { return 0 }
            if let curDir, curDir == w.sourceID + "\n" + (w.path as NSString).deletingLastPathComponent { return 1 }
            return 2
        }
        return work.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    private func resetAutoRetry() {
        autoRetryTask?.cancel()
        autoRetryTask = nil
        autoRetryCount = 0
        pdRetryAt = nil
    }

    /// 연속 실패로 멈췄을 때 잠시 뒤 남은 곡을 다시 받는다. 다시 해도 소용없는 이유(로그인·권한·공간 부족)면 하지 않는다.
    /// 다시 시도할 시각(초)을 돌려주고, 하지 않으면 nil.
    private func scheduleAutoRetry() -> Double? {
        let hopeless = ["로그인", "권한", "공유 이름", "저장 공간"]
        if pdFailures.suffix(3).allSatisfy({ f in hopeless.contains { f.reason.contains($0) } }) { return nil }
        guard autoRetryCount < 5 else { return nil }
        autoRetryCount += 1
        let seconds = UInt64(min(autoRetryCount, 3) * 5 * 60)
        autoRetryTask?.cancel()
        autoRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.predownloadTask == nil else { return }
            let queue = Self.loadQueue()
            guard !queue.isEmpty else { return }
            self.predownloadTask = Task { [weak self] in
                await self?.runPredownload(queue.map { ($0.sourceID, $0.path) }, link: nil)
            }
        }
        return Date().timeIntervalSince1970 + Double(seconds)
    }

    private func sendPredownloadProgress(running: Bool, pending: Int? = nil, retryAt: Double? = nil) {
        let p = RemotePredownloadProgress(
            total: pdTotal, done: pdDone, failed: pdFailed,
            current: running ? pdCurrent : nil, running: running,
            bytesDone: running && pdBytesTotal > 0 ? pdBytes : nil,
            bytesTotal: running && pdBytesTotal > 0 ? pdBytesTotal : nil,
            bytesPerSecond: running && pdSpeed > 0 ? pdSpeed : nil,
            pausedReason: running ? pdPaused : nil, slowReason: running ? pdSlow : nil, pending: pending, retryAt: retryAt)
        lastPredownloadProgress = p
        pdLastSend = Date()
        for client in clients.values where client.isAuthenticated { client.link.send(.predownloadProgress(p)) }
    }

    private func notePredownloadBytes(index: Int, done: Int64, total: Int64) {
        guard index == pdIndex, predownloadTask != nil else { return }
        let now = Date()
        if let s = pdLastSample {
            let dt = now.timeIntervalSince(s.at)
            if dt >= 1 {
                let inst = max(0, Double(done - s.bytes) / dt)
                pdSpeed = pdSpeed == 0 ? inst : pdSpeed * 0.6 + inst * 0.4
                pdLastSample = (now, done)
            }
        } else {
            pdLastSample = (now, done)
        }
        pdBytes = done; pdBytesTotal = total
        if now.timeIntervalSince(pdLastSend) >= 0.5 { sendPredownloadProgress(running: true) }
    }

    /// 셀룰러·충전·재생 중 조건이면 풀릴 때까지 기다린다(받기가 잠시 멈춘다).
    private func waitWhilePredownloadPaused() async throws {
        while let reason = pauseReasonNow() {
            try Task.checkCancellation()
            if pdPaused != reason { pdPaused = reason; pdSpeed = 0; sendPredownloadProgress(running: true) }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if pdPaused != nil {
            pdPaused = nil
            pdLastSample = nil
            sendPredownloadProgress(running: true)
        }
        // 재생 중이면 조각 사이에 쉬어 재생에 회선을 남긴다
        let slow = PredownloadPolicy.shared.slowReason(playbackActive: playbackUsesNetwork())
        if slow != pdSlow { pdSlow = slow; sendPredownloadProgress(running: true) }
        if slow != nil { try await Task.sleep(nanoseconds: PredownloadPolicy.slowDelay * 1_000_000_000) }
    }

    private func playbackUsesNetwork() -> Bool {
        guard player.isPlaying, let t = player.currentTrack else { return false }
        return registry.source(for: t.sourceID) is SMBFileSource
    }

    private func pauseReasonNow() -> String? {
        PredownloadPolicy.shared.pauseReason(playbackActive: playbackUsesNetwork())
    }

    /// '늘 받아 두기' 를 켠 플레이리스트·폴더의 곡 가운데 아직 고정하지 않은 곡을 받는다.
    func syncKeptPlaylists() {
        guard !keepSyncRunning else { keepSyncPending = true; return }
        keepSyncRunning = true
        Task { [weak self] in
            guard let self else { return }
            await self.syncKept()
            self.keepSyncRunning = false
            if self.keepSyncPending { self.keepSyncPending = false; self.syncKeptPlaylists() }
        }
    }

    private func syncKept() async {
        // 늘 받아 두기 목록에 있는 곡: 플레이리스트의 곡 + 지정한 폴더(저장된 목록 기준)의 곡
        var keepIDs = Set<String>()
        var tracks: [(sourceID: String, path: String)] = []
        for p in playlists.playlists where keptPlaylistIDs.contains(p.id.uuidString) {
            for e in p.entries { tracks.append((e.sourceID, e.path)) }
        }
        var incomplete = false          // 폴더 목록을 아직 못 읽었으면 '빠진 곡' 을 단정할 수 없어 고정을 풀지 않는다
        for f in keptFolders {
            guard let smb = registry.source(for: f.sourceID) as? SMBFileSource,
                  let items = await smb.cachedAudioItems(in: f.path) else { incomplete = true; continue }
            for it in items { tracks.append((f.sourceID, it.path)) }
        }
        for t in tracks { keepIDs.insert(TrackCache.shared.entryID(sourceID: t.sourceID, path: t.path)) }
        let signature = "\(keepIDs.count)|\(keepIDs.sorted().joined().hashValue)|\(incomplete)"
        if signature == keepSignature && !needsKeepSync { return }
        keepSignature = signature
        if !incomplete { Task.detached { TrackCache.shared.releaseAutoPins(keeping: keepIDs) } }
        guard !keptPlaylistIDs.isEmpty || !keptFolders.isEmpty else { return }
        guard predownloadTask == nil else { needsKeepSync = true; return }
        var wanted: [(sourceID: String, path: String)] = []
        for t in tracks where SACDVirtualPath.split(t.path) == nil
            && registry.source(for: t.sourceID) is SMBFileSource
            && !TrackCache.shared.isPinned(sourceID: t.sourceID, path: t.path) {
            wanted.append(t)
        }
        guard !wanted.isEmpty else { return }
        predownloadTask = Task { [weak self] in
            await self?.runPredownload(wanted, link: nil, auto: true)
        }
    }

    /// 늘 받아 두는 폴더를 서버에서 다시 읽어 새 곡을 찾고, 새 곡은 곧 받는다. `force` 가 아니면 간격이 안 지난 폴더는 건너뛴다.
    func checkKeptFolders(force: Bool) {
        guard !keptFolders.isEmpty else { return }
        // 확인하는 중에 새로 지정한 폴더가 빠지지 않게, 끝난 뒤 한 번 더 한다
        guard !folderCheckRunning else { folderCheckAgain = true; return }
        folderCheckRunning = true
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.folderCheckRunning = false
                if self.folderCheckAgain { self.folderCheckAgain = false; self.checkKeptFolders(force: true) }
            }
            var list = self.keptFolders
            let now = Date().timeIntervalSince1970
            for i in list.indices {
                if !force, let last = list[i].lastCheck, list[i].lastError == nil,
                   now - last < Self.folderCheckInterval - 60 { continue }
                guard let smb = self.registry.source(for: list[i].sourceID) as? SMBFileSource else {
                    list[i].lastError = "서버가 연결되어 있지 않음"
                    continue
                }
                if let r = await smb.rescanSubtree(list[i].path) {
                    list[i].lastCheck = Date().timeIntervalSince1970
                    list[i].lastNew = r.new.count
                    list[i].lastError = nil
                    if !r.new.isEmpty {
                        list[i].lastNewAt = list[i].lastCheck
                        list[i].lastNewFound = r.new.count
                        DiagnosticsLog.log("keep", "새 곡 \(r.new.count)곡: \(list[i].title)")
                    }
                } else {
                    list[i].lastError = "서버에 닿지 않음"
                }
            }
            // 확인하는 사이 지정이 바뀌었을 수 있어 같은 폴더만 결과를 옮긴다
            var current = self.keptFolders
            for r in list { if let j = current.firstIndex(where: { $0.id == r.id }) { current[j] = r } }
            self.keptFolders = current
            self.keepSignature = ""
            self.syncKeptPlaylists()
        }
    }

    // MARK: 미리 받기 남은 목록 저장

    private struct PredownloadItem: Codable { var sourceID: String; var path: String }

    private static var queueURL: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("predownload-queue.json")
    }

    private static func saveQueue(_ items: [PredownloadItem]) {
        guard let url = queueURL else { return }
        if items.isEmpty { try? FileManager.default.removeItem(at: url); return }
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: url, options: .atomic) }
    }

    private static func loadQueue() -> [PredownloadItem] {
        guard let url = queueURL, let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([PredownloadItem].self, from: data)) ?? []
    }

    /// 서버·경로를 모르는 옛 받아 둔 곡이 있으면, 저장된 폴더 목록에서 찾아 채운 뒤 목록을 만든다(그래야 재생 메뉴가 생긴다).
    private func cachedPayloadResolvingMeta() async -> RemoteCachedTracks {
        let needs = await Task.detached { TrackCache.shared.list().contains { $0.path == nil } }.value
        if needs {
            var candidates: [(sourceID: String, path: String, size: Int64?)] = []
            for smb in registry.sources.compactMap({ $0 as? SMBFileSource }) {
                for (_, items) in await smb.allCachedListings() {
                    for it in items where it.kind == .audio { candidates.append((smb.id, it.path, it.size)) }
                }
            }
            await Task.detached { _ = TrackCache.shared.fillMissingMeta(candidates: candidates) }.value
        }
        var payload = await Self.cachedTracksPayload()
        payload.freeBytes = TrackCache.freeBytes()
        payload.partialBytes = TrackCache.shared.partialBytes()
        payload.pendingCount = Self.loadQueue().count
        payload.failures = pdFailures
        payload.hostBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        payload.folderTotals = await folderTotals(for: payload.items)
        payload.keptFolders = keptFolders
        payload.hostCheck = hostCheck()
        return payload
    }

    /// 소리 출력 장치(USB DAC 인지)와 외장 디스크(로컬 폴더 소스) 연결 상태
    private func hostCheck() -> RemoteHostCheck {
        var kind = "none"
        var name: String?
        var rate: Double?
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let session = AVAudioSession.sharedInstance()
        if let out = session.currentRoute.outputs.first {
            switch out.portType {
            case .usbAudio: kind = "usb"
            case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: kind = "bluetooth"
            case .builtInSpeaker, .builtInReceiver, .headphones: kind = "builtIn"
            case .airPlay: kind = "airPlay"
            case .HDMI: kind = "hdmi"
            default: kind = "other"
            }
            name = out.portName
            rate = session.sampleRate
        }
        #else
        if MacOutputDevice.isUSBOutput() == true { kind = "usb" } else if player.outputDeviceSummary != nil { kind = "other" }
        name = player.outputDeviceSummary
        rate = player.outputSampleRate
        #endif
        let drives = registry.sources.compactMap { $0 as? LocalFileSource }.filter { $0.kind == .localFolder }.map { s -> RemoteHostDrive in
            let v = s.volumeInfo
            return RemoteHostDrive(name: s.displayName, connected: s.isReachable, removable: v.removable,
                                   freeBytes: v.free, totalBytes: v.total)
        }
        return RemoteHostCheck(outputKind: kind, outputName: name, outputRate: rate, drives: drives)
    }

    private var folderTotalsMemo: [String: (count: Int, at: Date)] = [:]

    /// 받아 둔 곡이 있는 폴더(와 그 상위 폴더)의 전체 곡 수. 폴더 목록을 저장해 두지 않은 서버는 빠진다.
    private func folderTotals(for items: [RemoteCachedTrack]) async -> [String: Int] {
        var dirs: [String: Set<String>] = [:]
        for i in items {
            guard let s = i.sourceID, let p = i.path else { continue }
            var dir = (p as NSString).deletingLastPathComponent
            while !dir.isEmpty {
                dirs[s, default: []].insert(dir)
                dir = (dir as NSString).deletingLastPathComponent
            }
        }
        var out: [String: Int] = [:]
        let now = Date()
        for (sid, set) in dirs {
            guard let smb = registry.source(for: sid) as? SMBFileSource else { continue }
            for dir in set {
                let key = sid + "\n" + dir
                if let m = folderTotalsMemo[key], now.timeIntervalSince(m.at) < 600 { out[key] = m.count; continue }
                if let n = await smb.cachedAudioCount(in: dir) {
                    folderTotalsMemo[key] = (n, now)
                    out[key] = n
                }
            }
        }
        return out
    }

    /// 진단 로그에서 서버 주소·IP·계정처럼 보이는 부분을 가린다(공유하기 전에 한 번 더 훑어 보게 한다).
    static func redactedDiagnostics(hostBuild: String?) -> String {
        var text = DiagnosticsLog.shared.text()
        let rules: [(String, String)] = [
            (#"smb://[^\s,"']+"#, "smb://<서버>"),
            (#"\b\d{1,3}(\.\d{1,3}){3}\b"#, "x.x.x.x"),
            (#"(?i)(password|passwd|pwd|token)\s*[=:]\s*\S+"#, "$1=<가림>"),
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "<메일>"),
        ]
        for (pattern, repl) in rules {
            text = text.replacingOccurrences(of: pattern, with: repl, options: .regularExpression)
        }
        let head = "본체 빌드 \(hostBuild ?? "?") · 프로토콜 \(fwRemoteProtocolVersion)\n"
        return head + (text.isEmpty ? "(기록 없음)" : text)
    }

    private static func cachedTracksPayload() async -> RemoteCachedTracks {
        await Task.detached {
            let items = TrackCache.shared.list().map {
                RemoteCachedTrack(id: $0.id, sourceID: $0.sourceID, path: $0.path, name: $0.name,
                                  size: $0.size, pinned: $0.pinned, date: $0.date.timeIntervalSince1970)
            }
            return RemoteCachedTracks(items: items, limitBytes: TrackCache.shared.limitBytes)
        }.value
    }

    private func buildListing(sourceID: String, path: String, forceRefresh: Bool) async -> RemoteListing {
        guard let original = registry.source(for: sourceID) else {
            return RemoteListing(sourceID: sourceID, path: path, items: [], error: "Source not found.")
        }
        // 이 서버에 닿지 않으면 연결된 다른 SMB 서버의 같은 경로를 대신 보여 준다(곡의 sourceID 는 그대로 둔다)
        let alt = registry.browsingAlternative(forUnreachable: sourceID)
        let source = alt ?? original
        let via: String? = alt.map { $0.displayName }
        // 닿지 않는 서버는 저장해 둔(캐시) 목록을 보여 주지 않는다 — 열 수 있는 것처럼 보이기 때문
        if alt == nil, original.kind == .smb, registry.unreachableSMB.contains(sourceID),
           !registry.sources.contains(where: { $0.kind == .localFolder }) {
            return RemoteListing(sourceID: sourceID, path: path, items: [],
                                 error: "'\(original.displayName)' 서버에 닿지 않습니다. 집이나 사무실 네트워크에 연결해 주세요.")
        }

        do {
            var entries = try await (forceRefresh ? source.refresh(path: path) : source.list(path: path))
            // Retry once from disk when a poisoned cache returns an empty folder that
            // the parent listing still advertises (common after a failed pre-scan).
            // 공유의 맨 위 폴더는 위 폴더가 없어 이 확인을 못 했다 — 비어 있다고 저장된 맨 위는 늘 서버에서 다시 읽는다
            // (Mac 앱이 Home 서버에 다시 닿은 뒤에도 '비어 있는 폴더입니다'만 보였다).
            let isShareRoot = path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
            var retry = false
            if entries.isEmpty, !forceRefresh {
                retry = isShareRoot ? true : await folderAdvertisedInParent(source: source, path: path)
            }
            if retry {
                entries = try await source.refresh(path: path)
            }
            let items = entries.compactMap { item -> RemoteFileItem? in
                switch item.kind {
                case .directory:
                    return RemoteFileItem(path: item.path, name: item.name, kind: .directory, size: item.size)
                case .audio:
                    return RemoteFileItem(path: item.path, name: item.name, kind: .audio, size: item.size)
                case .other:
                    return nil
                }
            }
            return RemoteListing(sourceID: sourceID, path: path, items: items, error: nil, via: via)
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return RemoteListing(
                sourceID: sourceID,
                path: path,
                items: [],
                error: alt != nil
                    ? "'\(original.displayName)' 에 닿지 않아 '\(via ?? "")' 에서 찾았지만 같은 폴더가 없습니다. (\(reason))"
                    : reason
            )
        }
    }

    /// Returns true when the parent folder's cached listing still contains `path`.
    private func folderAdvertisedInParent(source: any FileSource, path: String) async -> Bool {
        guard !path.isEmpty else { return false }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let parentEntries = try? await source.list(path: parent) else { return false }
        return parentEntries.contains { $0.kind == .directory && $0.path == path && $0.name == name }
    }

}

// MARK: - 통합 대기열(아이패드가 소유): 파일 엔진과 Apple Music 엔진을 한 목록으로 이어 재생

/// 소리를 내는 엔진. 한 번에 하나만 재생할 수 있어 곡이 엔진을 넘나들 때는 곡 사이가 끊긴다.
enum ChainEngine { case files, music }

extension RemoteControlServer {
    nonisolated static func engine(of item: RemoteChainItem) -> ChainEngine { item.file != nil ? .files : .music }

    /// 파일 곡이 열리지 않을 때(서버에 못 닿음): 대신할 Apple Music 곡이 있으면 그것을 재생하고,
    /// 남은 파일 곡들은 예약 목록 맨 앞으로 옮겨 Apple Music 곡이 끝난 뒤 이어지게 한다. 처리했으면 true.
    func handleUnplayableFile(_ t: Track) -> Bool {
        guard let m = fileFallbacks[t.sourceID + "\n" + t.path], activeEngine == .files else { return false }
        fileFallbacks[t.sourceID + "\n" + t.path] = nil
        AppLog.shared.add("대기열", "파일을 열지 못해 Apple Music 으로 대신 재생 — \(m.title)")
        broadcastNotice("파일을 열지 못해 Apple Music 으로 재생: \(m.title)")
        let rest = takePlaying(includeCurrent: false)
        chain.insert(contentsOf: rest, at: 0)
        startRun([RemoteChainItem(id: UUID().uuidString, music: m)], afterFile: false)   // 열리지 않은 파일로는 되돌아가지 않는다
        broadcastChain()
        return true
    }

    private func fresh(_ items: [RemoteChainItem]) -> [RemoteChainItem] {
        items.filter { $0.file != nil || $0.music != nil }.map {
            var copy = $0
            copy.id = UUID().uuidString
            if let f = copy.file, let fb = copy.fallback {
                if fileFallbacks.count > 2000 { fileFallbacks.removeAll() }
                fileFallbacks[f.sourceID + "\n" + f.path] = fb
            }
            copy.fallback = nil
            return copy
        }
    }

    private func fileItem(_ t: Track) -> RemoteChainItem {
        RemoteChainItem(id: UUID().uuidString, file: RemoteQueueTrack(sourceID: t.sourceID, path: t.path, title: t.title))
    }

    // MARK: 셔플

    nonisolated private static func shuffleKey(_ item: RemoteChainItem) -> String {
        if let f = item.file { return "f:" + f.sourceID + "\n" + f.path }
        return "m:" + (item.music?.id ?? "")
    }

    /// 화면에 보이는 셔플 상태. 순서를 모르는 Apple Music 재생(Music 앱에서 시작)은 시스템 셔플을 따른다.
    var isShuffleOn: Bool {
        guard !shuffleOn, activeEngine == .music else { return shuffleOn }
        return ShuffleMemory.isOn(own: shuffleOn, knowsOrder: musicKnowsUpcoming?() == true, system: musicSystemShuffle?() == true)
    }

    func toggleShuffle() {
        let on = isShuffleOn
        if activeEngine == .music {
            // 보통 때는 켬/끔 한 줄만 남긴다(버튼을 거듭 누르면 앞의 기록이 밀려난다)
            let system = musicSystemShuffle?() == true, known = musicKnowsUpcoming?() == true
            if system || !known {
                AppLog.shared.add("대기열", "셔플 버튼 — 지금 \(on ? "켜짐" : "꺼짐"), 시스템 \(system ? "켜짐" : "꺼짐"), 순서 \(known ? "앎" : "모름")")
            }
        }
        setShuffle(!on)
    }

    private func setShuffle(_ on: Bool) {
        guard on != isShuffleOn else { return }
        if on {
            if activeEngine == .music, hasCurrentItem, musicKnowsUpcoming?() != true {
                setMusicSystemShuffle?(true)
                AppLog.shared.add("대기열", "셔플 켬 — 이 앱이 만든 대기열이 아니라 시스템 셔플을 씀")
            } else {
                setMusicSystemShuffle?(false)      // 시스템도 섞으면 화면의 순서와 다르게 재생된다
                let earlier = unheardEarlier(), items = remainingItems()
                shuffleMemory.original = earlier.items.map(Self.shuffleKey) + currentAndRemainingKeys(items)
                shuffleOn = true
                replaceRemaining(ShuffleMemory.mixed(items + earlier.items, key: Self.shuffleKey), dropping: earlier.positions)
                AppLog.shared.add("대기열", "셔플 켬 — 남은 \(items.count)곡, 앞쪽의 안 들은 \(earlier.items.count)곡을 섞음")
            }
        } else {
            setMusicSystemShuffle?(false)
            if shuffleOn {
                shuffleOn = false
                let items = remainingItems()
                replaceRemaining(shuffleMemory.restoring(items, current: currentShuffleKey, key: Self.shuffleKey))
                shuffleMemory = ShuffleMemory()
                AppLog.shared.add("대기열", "셔플 끔 — 남은 \(items.count)곡을 원래 순서로")
            }
        }
        announceShuffle()
    }

    /// Apple Music 쪽에서 목록을 새로 재생하며 셔플을 켜거나 껐다. `original` 은 섞기 전 순서의 곡 ID.
    func musicShuffleStarted(_ on: Bool, original: [String]) {
        shuffleOn = on
        shuffleMemory.original = on ? original.map { "m:" + $0 } : []
        announceShuffle()
    }

    private func announceShuffle() {
        broadcastState()
        musicShuffleChanged?()
    }

    private var currentShuffleKey: String? {
        switch activeEngine {
        case .files:
            guard let i = player.currentIndex, player.queue.indices.contains(i) else { return nil }
            return Self.shuffleKey(fileItem(player.queue[i]))
        case .music:
            return (musicUpcoming?()?.current).map { "m:" + $0.id }
        }
    }

    private func currentAndRemainingKeys(_ remaining: [RemoteChainItem]) -> [String] {
        (currentShuffleKey.map { [$0] } ?? []) + remaining.map(Self.shuffleKey)
    }

    /// 지금 곡 뒤에 남은 곡 전부: 엔진 대기열에 남은 곡 + 예약 목록. Apple Music 쪽 순서를 모르면 그쪽은 뺀다.
    private func remainingItems() -> [RemoteChainItem] {
        switch activeEngine {
        case .files:
            guard let i = player.currentIndex, player.queue.indices.contains(i) else { return chain }
            return player.queue[(i + 1)...].map(fileItem) + chain
        case .music:
            guard musicKnowsUpcoming?() == true, let songs = musicUpcoming?()?.upcoming else { return chain }
            return songs.map { RemoteChainItem(id: UUID().uuidString, music: $0) } + chain
        }
    }

    /// 지금 엔진 대기열에서 지금 곡 앞에 있지만 아직 듣지 않은 곡(목록 중간부터 재생했을 때)
    private func unheardEarlier() -> (items: [RemoteChainItem], positions: IndexSet) {
        guard hasCurrentItem else { return ([], []) }
        switch activeEngine {
        case .files:
            let positions = player.unheardEarlier()
            return (positions.map { fileItem(player.queue[$0]) }, positions)
        case .music:
            guard let found = musicUnheardEarlier?() else { return ([], []) }
            return (found.songs.map { RemoteChainItem(id: UUID().uuidString, music: $0) }, found.positions)
        }
    }

    /// 남은 곡을 이 순서로 바꾼다: 앞에서부터 지금 엔진이 재생할 수 있는 곡은 엔진 대기열에, 나머지는 예약 목록에.
    private func replaceRemaining(_ items: [RemoteChainItem], dropping earlier: IndexSet = []) {
        let engine = activeEngine
        let n = hasCurrentItem ? items.prefix { Self.engine(of: $0) == engine }.count : 0
        let run = Array(items[..<n])
        var rest = Array(items[n...])
        if hasCurrentItem {
            switch engine {
            case .files:
                player.replaceUpcoming(run.compactMap { $0.file }.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) },
                                       dropping: earlier)
            case .music:
                if musicKnowsUpcoming?() != true || musicReplaceUpcoming?(run.compactMap { $0.music }, earlier) != true { rest = items }
            }
        }
        chain = rest
        broadcastChain()
    }

    /// 파일 대기열을 새로 만들어 재생한다. 셔플이 켜져 있으면 고른 곡부터 재생하고 나머지는 섞는다.
    private func startFiles(_ tracks: [Track], at start: Int, playlist: UUID?) {
        musicBeforeFiles = nil
        guard shuffleOn else {
            player.play(tracks: tracks, startAt: start, fromPlaylist: playlist)
            return
        }
        shuffleMemory.original = tracks.map { Self.shuffleKey(fileItem($0)) }
        player.play(tracks: ShuffleMemory.startOrder(count: tracks.count, start: start, shuffle: true).map { tracks[$0] }, startAt: 0)
    }

    func broadcastChain() {
        for client in clients.values where client.isAuthenticated {
            client.link.send(.chain(chain))
        }
    }

    /// 지금 소리를 맡은 엔진: 방금 시작시킨 엔진이 있으면 그것(앱 상태가 따라오기 전), 아니면 Apple Music 이 마지막으로 재생했는지.
    var activeEngine: ChainEngine {
        if let hint = engineHint, Date().timeIntervalSince(hint.at) < 8 { return hint.engine }
        return (activeEngineIsMusic?() ?? false) ? .music : .files
    }

    /// 지금 엔진에 듣던(또는 일시정지한) 곡이 있는가
    var hasCurrentItem: Bool {
        switch activeEngine {
        case .files:
            guard let cur = player.currentIndex else { return false }
            return player.queue.indices.contains(cur)
        case .music:
            return musicHasCurrent?() ?? false
        }
    }

    /// 지금 엔진의 대기열에서 남은 곡(과 원하면 지금 곡)을 떼어 낸다. 엔진 대기열에는 지금 곡까지만 남는다.
    private func takePlaying(includeCurrent: Bool) -> [RemoteChainItem] {
        switch activeEngine {
        case .files:
            guard let cur = player.currentIndex, player.queue.indices.contains(cur) else { return [] }
            var items: [RemoteChainItem] = includeCurrent ? [fileItem(player.queue[cur])] : []
            let rest = Array(player.queue[(cur + 1)...])
            items += rest.map(fileItem)
            if !rest.isEmpty { player.removeFromQueue(at: IndexSet((cur + 1)..<player.queue.count)) }
            return items
        case .music:
            guard let taken = musicStash?() else { return [] }
            var items: [RemoteChainItem] = []
            if includeCurrent, let c = taken.current { items.append(RemoteChainItem(id: UUID().uuidString, music: c)) }
            items += taken.remainder.map { RemoteChainItem(id: UUID().uuidString, music: $0) }
            return items
        }
    }

    /// 앞에서부터 같은 엔진인 곡들(한 번에 재생할 구간)
    private func leadingRun(_ items: [RemoteChainItem]) -> (run: [RemoteChainItem], rest: [RemoteChainItem]) {
        guard let first = items.first else { return ([], []) }
        let engine = Self.engine(of: first)
        let n = items.prefix { Self.engine(of: $0) == engine }.count
        return (Array(items[..<n]), Array(items[n...]))
    }

    /// 한 구간을 그 엔진으로 새로 재생한다(그 엔진의 대기열은 이 구간으로 바뀐다).
    /// Apple Music 마지막 곡이 끝나가면, 이어질 첫 파일을 미리 내려받아 둔다.
    func prewarmChainHead() {
        guard let f = chain.first?.file else { return }
        player.prewarm(Track(sourceID: f.sourceID, path: f.path, title: f.title))
    }

    func startRun(_ run: [RemoteChainItem], afterFile: Bool = true) {
        guard let first = run.first else { return }
        AppLog.shared.add("대기열", "구간 시작 — \(Self.engine(of: first) == .files ? "파일" : "Apple Music") \(run.count)곡")
        switch Self.engine(of: first) {
        case .files:
            let interrupted = activeEngine == .music ? musicInterrupted?() : nil
            engineHint = (.files, Date())
            let tracks = run.compactMap { $0.file }.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) }
            musicBeforeFiles = nil
            if let interrupted, let firstTrack = tracks.first { musicBeforeFiles = (song: interrupted, firstFile: firstTrack.id) }
            player.play(tracks: tracks, startAt: 0)
        case .music:
            let heardFile = afterFile && activeEngine == .files && player.currentWasPlayed
            engineHint = (.music, Date())
            if player.isPlaying || player.isLoading { player.pausePlayback() }
            playMusicRun?(run.compactMap { $0.music }, heardFile)
        }
    }

    /// 파일 대기열의 첫 곡에서 '이전 곡': 바로 앞에 Apple Music 곡을 듣고 있었으면 그 곡으로 돌아간다.
    /// 떠나는 파일과 남은 파일은 예약 목록 맨 앞으로 옮겨 그 곡 뒤에 이어지게 한다. 처리했으면 true.
    func stepBackToMusic() -> Bool {
        guard activeEngine == .files, player.currentIndex == 0,
              let before = musicBeforeFiles, player.queue.first?.id == before.firstFile else { return false }
        musicBeforeFiles = nil
        let files = takePlaying(includeCurrent: true)
        chain.insert(contentsOf: files, at: 0)
        AppLog.shared.add("대기열", "이전 곡으로 — 파일에서 Apple Music 곡으로 돌아감: \(before.song.title)")
        engineHint = (.music, Date())
        player.pausePlayback()
        playInterruptedMusic?(before.song)
        broadcastChain()
        return true
    }

    /// 파일에서 넘어온 Apple Music 구간의 첫 곡에서 '이전 곡': 듣던 파일로 돌아간다.
    /// 떠나는 곡과 남은 곡은 예약 목록 맨 앞으로 옮겨 그 파일 뒤에 이어지게 한다. 처리했으면 true.
    func stepBackToFile() -> Bool {
        guard activeEngine == .music, player.currentWasPlayed,
              let index = player.currentIndex, player.queue.indices.contains(index) else { return false }
        let songs = takePlaying(includeCurrent: true)
        guard !songs.isEmpty else { return false }
        chain.insert(contentsOf: songs, at: 0)
        AppLog.shared.add("대기열", "이전 곡으로 — Apple Music 에서 파일로 돌아감: \(player.queue[index].title)")
        musicSteppedAway?()
        engineHint = (.files, Date())
        player.play(at: index)
        broadcastChain()
        return true
    }

    private func appendDirect(_ items: [RemoteChainItem], engine: ChainEngine) {
        switch engine {
        case .files: player.enqueue(tracks: items.compactMap { $0.file }.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) })
        case .music: musicEnqueue?(items.compactMap { $0.music }, false)
        }
    }

    private func nextDirect(_ items: [RemoteChainItem], engine: ChainEngine) {
        switch engine {
        case .files:
            for f in items.compactMap({ $0.file }).reversed() {
                player.playNext(Track(sourceID: f.sourceID, path: f.path, title: f.title))
            }
        case .music: musicEnqueue?(items.compactMap { $0.music }, true)
        }
    }

    /// 다음에 재생(next) / 맨 뒤에 추가. 맨 뒤는 예약 목록의 끝이다(엔진 대기열 끝에 붙이면 예약된 곡들보다 앞에 놓인다).
    func chainAdd(_ incoming: [RemoteChainItem], next: Bool) {
        let items = fresh(incoming)
        guard !items.isEmpty else { return }
        if shuffleOn {
            // 셔플을 끄면 넣은 자리(지금 곡 다음 / 맨 뒤)로 돌아가게 원래 순서에도 넣어 둔다
            let keys = items.map(Self.shuffleKey)
            let place = next ? currentShuffleKey.flatMap { shuffleMemory.original.firstIndex(of: $0) }.map { $0 + 1 } : nil
            shuffleMemory.original.insert(contentsOf: keys, at: place ?? (next ? 0 : shuffleMemory.original.count))
        }
        guard hasCurrentItem || !chain.isEmpty else {
            // 아무것도 재생 중이 아니면 바로 재생한다
            let (run, rest) = leadingRun(items)
            chain.append(contentsOf: rest)
            startRun(run)
            broadcastChain()
            return
        }
        let engine = activeEngine
        let sameEngine = items.allSatisfy { Self.engine(of: $0) == engine }
        if next {
            if sameEngine, hasCurrentItem {
                nextDirect(items, engine: engine)
                return
            }
            // 다른 엔진 곡: 지금 곡 뒤에 남은 곡들을 예약 목록으로 옮기고 그 앞에 새 곡을 둔다 — 지금 곡이 끝나면 새 곡, 그다음 원래 남은 곡
            let remainder = takePlaying(includeCurrent: false)
            chain.insert(contentsOf: items + remainder, at: 0)
        } else {
            if sameEngine, chain.isEmpty, hasCurrentItem {
                appendDirect(items, engine: engine)
                return
            }
            chain.append(contentsOf: items)
        }
        broadcastChain()
    }

    /// 지금 재생: 새 곡을 바로 재생하고, 아직 재생하지 않은 곡들은 그 뒤에 잇는다. 대기열을 지우지 않는다.
    /// 듣던 곡은 다시 넣지 않는다 — 넣으면 '다음 곡'을 눌렀을 때 방금 듣던 곡이 또 나온다.
    /// `shuffle`: true 섞어서(셔플을 켬) / false 순서대로(셔플을 끔) / nil 지금 셔플 상태대로(켜져 있으면 첫 곡만 그대로 두고 섞는다).
    /// `keepOrder`: 이미 정해진 순서라 섞지 않는다(예약 목록의 곡).
    func chainPlayNow(_ incoming: [RemoteChainItem], shuffle: Bool? = nil, keepOrder: Bool = false) {
        var items = fresh(incoming)
        guard !items.isEmpty else { return }
        if shuffle == false { setShuffle(false) }
        if !keepOrder, items.count > 1 {
            // 같은 목록을 다시 재생하면(셔플 재생을 거듭 누르는 등) 아직 남아 있는 같은 곡은 빼고 넣는다. 두면 누를 때마다 목록이 통째로 쌓인다
            let rest = remainingItems()
            let kept = ShuffleMemory.leavingOut(items, from: rest, key: Self.shuffleKey)
            if kept.count != rest.count { replaceRemaining(kept) }
            if shuffleOn {
                shuffleMemory.original = ShuffleMemory.leavingOut(items.map(Self.shuffleKey), from: shuffleMemory.original) { $0 }
            }
        }
        if !keepOrder, shuffle ?? shuffleOn {
            let before = shuffleOn ? shuffleMemory.original : currentAndRemainingKeys(remainingItems())
            shuffleMemory.original = items.map(Self.shuffleKey) + before
            items = shuffle == true ? ShuffleMemory.mixed(items, key: Self.shuffleKey)
                : [items[0]] + ShuffleMemory.mixed(Array(items.dropFirst()), key: Self.shuffleKey)
            if !shuffleOn {
                shuffleOn = true
                announceShuffle()
            }
        }
        let (run, tail) = leadingRun(items)
        guard hasCurrentItem else {
            chain.insert(contentsOf: tail, at: 0)
            startRun(run)
            broadcastChain()
            return
        }
        guard let first = run.first else { return }
        if Self.engine(of: first) == activeEngine {
            switch activeEngine {
            case .files:
                engineHint = (.files, Date())
                player.playNow(tracks: run.compactMap { $0.file }.map { Track(sourceID: $0.sourceID, path: $0.path, title: $0.title) })
            case .music:
                engineHint = (.music, Date())
                musicPlayNowKeepQueue?(run.compactMap { $0.music })
            }
            chain.insert(contentsOf: tail, at: 0)
        } else {
            // 다른 엔진: 남은 곡을 예약 목록 맨 앞으로 옮기고(새 곡들이 끝나면 이어진다), 새 곡을 재생한다
            let stash = takePlaying(includeCurrent: false)
            chain.insert(contentsOf: tail + stash, at: 0)
            startRun(run)
        }
        broadcastChain()
    }

    func chainClear() {
        chain.removeAll()
        broadcastChain()
    }

    func chainRemove(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        chain.removeAll { ids.contains($0.id) }
        broadcastChain()
    }

    func chainMove(id: String, to index: Int) {
        guard let from = chain.firstIndex(where: { $0.id == id }) else { return }
        let to = min(max(index, 0), chain.count - 1)
        guard to != from else { return }
        chain.insert(chain.remove(at: from), at: to)
        broadcastChain()
    }

    /// 예약 목록의 곡을 지금 재생한다. fromHere 면 이 곡부터(같은 엔진 구간까지, 앞쪽 곡은 건너뜀), 아니면 이 곡만.
    func chainPlay(id: String, fromHere: Bool) {
        guard let idx = chain.firstIndex(where: { $0.id == id }) else { return }
        var run: [RemoteChainItem]
        if fromHere {
            let (r, _) = leadingRun(Array(chain[idx...]))
            run = r
            chain = Array(chain[(idx + run.count)...])
        } else {
            run = [chain.remove(at: idx)]
        }
        chainPlayNow(run, keepOrder: true)
    }
}
