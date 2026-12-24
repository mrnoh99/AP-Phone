import AVFoundation
import Combine
import CryptoKit
import MediaPlayer
import SwiftUI
import UIKit

// PhoneToPad 의 '아이패드(플레이어)' 역할을 AllPlayer 안으로 옮긴 것이다.
// 아이폰 리모컨(AllPlayerRemote)이 보내는 Apple Music 명령을 받아 시스템 음악 플레이어를 제어한다.
// 전송·메시지 형식(Messages.swift, MultipeerService, LANTransport)은 PhoneToPad 와 같다.
// 파일 재생(AudioPlayer) 쪽과는 `yieldToAppleMusic` / `appleMusicWillStart` 로만 맞물린다 — 한 번에 한 엔진만 소리를 낸다.

enum DeviceRole: String {
    case unset
    case player
    case remote
}

/// 재생·제어 대상 앱 (Music / Classical)
enum MusicAppSource: String, CaseIterable {
    case music
    case classical

    var label: String {
        switch self {
        case .music: return "Music"
        case .classical: return "Classical"
        }
    }
}

enum AppInfo {
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }
}

/// Apple Music 재생·리모컨 응답을 맡는 플레이어 쪽 모델 (PhoneToPad 의 AppModel 중 플레이어 부분).
final class AppleMusicHost: ObservableObject {

    let multipeer = MultipeerService()
    let music = MusicController()
    let volume = VolumeController()
    let library = MusicLibraryProvider()

    @Published var nowPlaying: NowPlayingMessage? {
        didSet { if nowPlaying?.isPlaying == true { appleMusicActive = true } }
    }
    /// 지금 소리를 내는 쪽이 Apple Music 인지 (iPad 하단 재생 바가 파일곡 대신 이 곡을 보여준다)
    @Published var appleMusicActive = false
    @Published var playback: PlaybackPosition?
    @Published var musicSource: MusicAppSource = MusicAppSource(
        rawValue: UserDefaults.standard.string(forKey: "musicSource") ?? "") ?? .music
    @Published var pairingCode: String = UserDefaults.standard.string(forKey: "pairingCode") ?? ""
    @Published var favorites: [String: Bool] = [:]
    @Published private(set) var started = false

    /// 파일 재생(AudioPlayer)이 소리를 내는 중이면 true 를 돌려주도록 AllPlayerApp 이 채운다.
    var fileEngineIsActive: (() -> Bool)?
    private var lastIgnoredTitle: String?
    /// Apple Music 재생을 시작하기 직전에 불린다 — 파일 재생을 멈추는 데 쓴다.
    var appleMusicWillStart: (() -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private var positionTimer: Timer?
    private var volumeQuietUntil = Date.distantPast
    private var outputRefreshToken = UUID()
    private var lastOutputTrackKey = ""
    private var lastOutputWasPlaying = false
    private let wireArtwork = BoundedCache<String, Data>(capacity: 30)
    /// 곡 정보에 함께 싣는 아주 작은 그림(같은 해시)
    private let wirePreview = BoundedCache<String, Data>(capacity: 40)
    private let catalogByTrack = BoundedCache<String, CatalogInfo>(capacity: 200)
    private let artworkByTrack = BoundedCache<String, Data>(capacity: 40)
    private var lastRealArtwork: Data?
    /// 앨범별 아트. 같은 앨범의 다음 곡은 새로 찾지 않고 이것을 바로 쓴다.
    private let artworkByAlbum = BoundedCache<String, Data>(capacity: 20)
    private var prefetchToken = UUID()

    init() {
        wire()
    }

    // MARK: - 시작 / 복구

    func start() {
        started = true
        music.preferredSource = musicSource
        multipeer.start(role: .player, code: pairingCode)
        music.requestAuthAndStart()
        startPositionUpdates()
    }

    /// 단독 ↔ 본체 전환: 광고 여부가 바뀌었으니 LAN·Multipeer 를 새로 시작한다(이 앱 안의 화면은 자동으로 다시 붙는다).
    func restartNetworking() {
        guard started else { return }
        multipeer.start(role: .player, code: pairingCode)
    }

    // MARK: - 백그라운드 자가 복구

    private var healTimer: Timer?
    /// 백그라운드 점검 때 함께 부르는 추가 복구(파일용 리스너 등)
    var healExtra: (() -> Void)?

    /// 앱이 백그라운드로 가면(무음 오디오로 살아 있는 동안) 리모컨이 없는 상태에서 15초마다 LAN 광고를 다시 등록한다.
    /// 백그라운드에서 Bonjour 광고가 조용히 사라지면 리모컨이 아무리 찾아도 이 기기를 못 찾기 때문이다.
    private var isInBackgroundUI = false

    func setBackground(_ background: Bool) {
        isInBackgroundUI = background
        healTimer?.invalidate()
        healTimer = nil
        guard background, started else { return }
        var ticks = 0
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            self?.healExtra?()
            guard let self, self.started, !self.multipeer.isConnected else { return }
            // 광고가 정상으로 올라와 있으면 1분에 한 번만 새로 등록한다 — 15초마다 내렸다 올리면
            // 접속하려는 리모컨의 연결을 끊거나 찾기를 방해할 수 있다.
            ticks += 1
            guard !self.multipeer.lanIsReady || ticks % 4 == 0 else { return }
            AppLog.shared.add("백그라운드", "리모컨 미연결 — LAN 광고를 다시 등록")
            self.multipeer.refreshLANAfterBackground()
        }
        RunLoop.main.add(t, forMode: .common)
        healTimer = t
    }

    /// 포그라운드 복귀 시: 네트워크 대기를 되살리고 곡 정보를 다시 읽는다.
    func onBecomeActive(awayFor: TimeInterval = 0) {
        guard started else { return }
        if !multipeer.isActive {
            multipeer.start(role: .player, code: pairingCode)
            music.requestAuthAndStart()
        }
        startPositionUpdates()
        if awayFor > 3 { multipeer.refreshLANAfterBackground() }
        multipeer.wakeUp()
        if multipeer.isConnected { music.invalidateAndRefresh() }
    }

    /// 페어링 코드 변경(비우면 코드 없이 연결)
    func setPairingCode(_ code: String) {
        pairingCode = code
        UserDefaults.standard.set(code, forKey: "pairingCode")
        guard started else { return }
        multipeer.start(role: .player, code: code)
    }

    func selectMusicSource(_ source: MusicAppSource) {
        musicSource = source
        UserDefaults.standard.set(source.rawValue, forKey: "musicSource")
        music.preferredSource = source
        nowPlaying = nil
        catalogByTrack.removeAll()
        artworkByTrack.removeAll()
        artworkByAlbum.removeAll()
        music.invalidateAndRefresh()
    }

    /// 파일 재생이 소리를 내기 시작하면 Apple Music(시스템 플레이어)을 멈춘다 — 한 번에 한 엔진.
    /// Apple Music 재생이 끝까지 재생되어 멈췄을 때(사용자가 일시정지한 경우는 제외) 불린다.
    var onAppleMusicQueueFinished: (() -> Void)?
    /// 예약된 구간이 남아 있는지(AllPlayerApp 이 연결)
    var chainPending: (() -> Bool)?
    private var appleMusicWasPlaying = false
    private var queueEndCheck: DispatchWorkItem?

    /// 예약된 구간의 Apple Music 곡들을 재생한다.
    /// 파일 재생이 끝나갈 때 이어질 Apple Music 구간을 미리 불러 둔다(재생은 하지 않는다)
    func prepareChainedMusic(_ songs: [RemoteChainMusic]) {
        guard fileEngineIsActive?() == true else { return }
        library.prepareQueue(songs.map { QueueEntry(id: $0.id, title: $0.title, artist: $0.artist, storeID: $0.storeID) })
    }

    /// `afterFile`: 파일을 듣다가 넘어온 것이면 true — 이 구간의 첫 곡에서 '이전 곡'을 누르면 그 파일로 돌아간다.
    func playChainedMusic(_ songs: [RemoteChainMusic], keepQueue: Bool = false, afterFile: Bool = false) {
        if !keepQueue {
            fileBefore = nil
            if afterFile, let first = songs.first {
                library.noteInterrupted()      // 파일보다 먼저 듣던 곡이 아직 안 적혔으면 지금 적는다(곧 적힐 것이라 아래 기준이 어긋난다)
                fileBefore = (song: first.id, historyLast: library.history.last?.id)
            }
        }
        handoffWork?.cancel(); handoffWork = nil
        amStartedAt = Date()
        appleMusicWasPlaying = false
        let entries = songs.map { QueueEntry(id: $0.id, title: $0.title, artist: $0.artist, storeID: $0.storeID) }
        var request = PlayLibraryRequest(category: .songLibrary, queue: entries)
        if keepQueue { request.keepQueue = true }
        library.play(request)
    }

    // MARK: - 통합 대기열(RemoteControlServer)이 쓰는 Apple Music 동작

    private func chainMusic(_ e: QueueEntry) -> RemoteChainMusic {
        RemoteChainMusic(id: e.id, title: e.title, artist: e.artist, storeID: e.storeID)
    }

    /// 이 iPad 화면(홈·검색 등)에서 Apple Music 곡을 재생한다 — 리모컨이 보내는 playLibrary 명령과 같은 경로
    func playLocal(_ request: PlayLibraryRequest) {
        handle(CommandMessage(command: .playLibrary, play: request))
    }

    /// 대기열 모두 지우기(Apple Music 쪽): 재생을 멈추고 대기열 기록을 비운다. 화면과 리모컨에도 '재생 중인 곡 없음'을 알린다.
    func uiClearAppleMusic() {
        handoffWork?.cancel(); handoffWork = nil
        queueEndCheck?.cancel()
        appleMusicWasPlaying = false
        lastUserPauseAt = Date()          // 멈춘 것을 곡 끝으로 오인해 예약 구간으로 넘어가지 않게
        let sp = MPMusicPlayerController.systemMusicPlayer
        sp.stop()
        library.clearManagedQueue()
        appleMusicActive = false
        nowPlaying = nil
        library.onQueueChanged?()
        music.invalidateAndRefresh()
    }

    /// 지금 소리를 내는 Apple Music 곡은 그대로 두고 그 뒤에 남은 곡만 비운다.
    func uiTrimAppleMusicToCurrent() {
        handoffWork?.cancel(); handoffWork = nil
        guard let cur = library.currentAndUpcoming()?.current ?? currentFromNowPlaying() else { return }
        if !library.setQueueOrder([cur.id]) { library.replaceManagedQueue([cur]) }
        library.onQueueChanged?()
    }

    /// 이 화면의 다음/이전 버튼: 리모컨 명령과 같은 경로를 거쳐, Apple Music 대기열 끝에서 '이어서 재생 예정'으로 넘어가게 한다
    func uiTogglePlayPause() { lastUserPauseAt = Date(); music.togglePlayPause(); macNote(.playPause) }
    func uiNext() { handle(CommandMessage(command: .next)) }
    func uiPrev() { handle(CommandMessage(command: .prev)) }

    /// 대기열 화면용: 지금 곡과 뒤에 남은 곡(읽기만 한다)
    func uiCurrentAndUpcoming() -> (current: QueueEntry, upcoming: [QueueEntry])? {
        guard appleMusicActive else { return nil }
        if let r = library.currentAndUpcoming() { return r }
        // Mac: systemMusicPlayer 가 곡을 못 돌려줘도 화면에 올라온 곡은 대기열에 보인다
        guard let np = nowPlaying, !np.title.isEmpty, np.title != "재생 중인 곡 없음" else { return nil }
        let id = np.itemID ?? np.storeID.map { QueueLogic.storePrefix + $0 } ?? "np:" + np.title
        return (QueueEntry(id: id, title: np.title, artist: np.artist.isEmpty ? nil : np.artist, storeID: np.storeID), [])
    }

    /// 파일로 넘어가면서 멈춘 Apple Music 곡(재생한 곡에 넣는다). 없으면 nil.
    func chainInterrupted() -> RemoteChainMusic? { library.noteInterrupted().map(chainMusic) }

    /// 파일을 듣다가 넘어온 구간의 첫 곡과, 그때 '재생한 곡'의 마지막 곡(그 뒤로 다른 곡을 들었는지 알아보려고).
    private var fileBefore: (song: String, historyLast: String?)?
    /// 듣던 파일로 되돌아간다(AllPlayerApp 이 연결). 되돌아갔으면 true.
    var stepBackToFile: (() -> Bool)?

    /// 파일에서 넘어온 첫 곡을 듣고 있는지
    private var isFirstAfterFile: Bool {
        guard let before = fileBefore, library.history.last?.id == before.historyLast else { return false }
        if library.justSteppedBack, library.managedQueue.first?.id == before.song { return true }
        let sp = MPMusicPlayerController.systemMusicPlayer
        if let item = sp.nowPlayingItem {
            return QueueLogic.Current(itemID: String(item.persistentID), storeID: item.playbackStoreID).matches(before.song)
        }
        return currentFromNowPlaying()?.id == before.song
    }

    /// 듣던 곡이 예약 목록으로 옮겨졌다: '재생한 곡'에 넣지 않는다.
    func chainSteppedAway() { library.leaveCurrent() }

    /// 파일로 넘어가기 직전에 듣던 곡으로 되돌아간다.
    func playInterrupted(_ song: RemoteChainMusic) {
        library.takeBackFromHistory(song.id)
        playChainedMusic([song])
    }

    /// Apple Music 에 듣던(또는 일시정지한) 곡이 있는가
    /// Mac 에서는 systemMusicPlayer 가 Music 앱의 곡을 못 돌려주는 일이 있어, 화면에 올라온 곡 정보(nowPlaying)도 함께 본다.
    func chainHasCurrent() -> Bool {
        if MPMusicPlayerController.systemMusicPlayer.nowPlayingItem != nil || currentFromNowPlaying() != nil { return true }
        // Mac: 화면에 곡 제목만 올라오고 곡 번호·ID 가 없는 경우도 '듣던 곡이 있음'이다.
        // 아니라고 하면 '다음에 재생'으로 추가한 파일이 곧바로 재생을 시작해 버린다.
        guard appleMusicActive, let np = nowPlaying else { return false }
        return !np.title.isEmpty && np.title != "재생 중인 곡 없음"
    }

    /// 화면(리모컨)에 올라와 있는 Apple Music 곡 정보로 만든 지금 곡. Apple Music 이 지금 엔진일 때만.
    private func currentFromNowPlaying() -> QueueEntry? {
        guard appleMusicActive, let np = nowPlaying, !np.title.isEmpty, np.title != "재생 중인 곡 없음" else { return nil }
        let id = np.itemID ?? np.storeID.map { QueueLogic.storePrefix + $0 }
        guard let id, !id.isEmpty else { return nil }
        return QueueEntry(id: id, title: np.title, artist: np.artist.isEmpty ? nil : np.artist, storeID: np.storeID)
    }

    /// 지금 곡과 남은 곡을 돌려주고, Apple Music 대기열에는 지금 곡만 남긴다(곡이 넘어가는 순간 적용되는 편집으로).
    func chainStash() -> (current: RemoteChainMusic?, remainder: [RemoteChainMusic]) {
        guard let taken = library.currentAndUpcoming() else {
            // systemMusicPlayer 에서 지금 곡을 못 읽는 경우(Mac): 화면의 곡 정보와 앱이 만든 대기열로 대신한다
            guard let cur = currentFromNowPlaying() else { return (nil, []) }
            let c = QueueLogic.Current(itemID: cur.id, storeID: cur.storeID)
            let rest: [QueueEntry] = QueueLogic.index(of: c, in: library.managedQueue).map { Array(library.managedQueue[($0 + 1)...]) } ?? []
            return (chainMusic(cur), rest.map(chainMusic))
        }
        if !taken.upcoming.isEmpty { _ = library.setQueueOrder([taken.current.id]) }
        return (chainMusic(taken.current), taken.upcoming.map(chainMusic))
    }

    /// 곡들을 다음에 재생(next) / 맨 뒤에 추가. '다음'은 순서가 유지되도록 거꾸로 하나씩 넣는다.
    func chainEnqueue(_ songs: [RemoteChainMusic], next: Bool) {
        for s in (next ? Array(songs.reversed()) : songs) {
            _ = library.enqueue(itemID: s.id, next: next, title: s.title, artist: s.artist, storeID: s.storeID)
        }
    }

    /// systemMusicPlayer 가 '재생 중' 이었다가 '정지'(.stopped) 로 바뀌면 큐가 끝난 것이다.
    /// 일시정지(.paused)나 다른 곡으로 바뀌는 순간의 일시적 정지를 거르려고 잠시 뒤 한 번 더 확인한다.
    private func observeAppleMusicQueueEnd() {
        NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let sp = MPMusicPlayerController.systemMusicPlayer
            switch sp.playbackState {
            case .playing:
                self.appleMusicWasPlaying = true
                self.queueEndCheck?.cancel()
            case .stopped where self.appleMusicWasPlaying:
                self.queueEndCheck?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let state = MPMusicPlayerController.systemMusicPlayer.playbackState
                    guard state == .stopped, self.appleMusicWasPlaying else { return }
                    guard !self.inAppleMusicStartGrace else { return }   // 시작 직후의 일시적 정지(폴링이 나중에 다시 본다)
                    self.appleMusicWasPlaying = false
                    self.fireAppleMusicQueueFinished()
                }
                self.queueEndCheck = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
            case .paused, .interrupted:
                self.appleMusicWasPlaying = false
                self.queueEndCheck?.cancel()
            default:
                break
            }
        }
    }

    /// iPad 화면: 지금 곡의 즐겨찾기 상태(없으면 조회)와 토글
    func uiIsFavorite(_ storeID: String) -> Bool { favorites[storeID] ?? false }
    func uiRefreshFavorite(_ storeID: String) {
        if favorites[storeID] == nil { performRequestFavorite(storeID: storeID) }
    }
    func uiToggleFavorite(storeID: String, title: String?) {
        let wanted = !(favorites[storeID] ?? false)
        favorites[storeID] = wanted   // 낙관적 반영 (실패하면 결과로 되돌아온다)
        performSetFavorite(FavoriteRequest(storeID: storeID, loved: wanted, title: title), wanted: wanted)
    }

    /// iPad 화면(전체 플레이어)에서 직접 조작할 때 쓴다.
    func uiSeek(to t: Double) {
        MPMusicPlayerController.systemMusicPlayer.currentPlaybackTime = t
        sendPosition()
    }
    func uiToggleShuffle() { toggleShuffle() }

    /// 셔플은 파일과 Apple Music 이 섞인 대기열 전체에 하나로 걸린다(RemoteControlServer 가 맡는다. AllPlayerApp 이 연결).
    var toggleWholeShuffle: (() -> Void)?
    var isWholeShuffleOn: (() -> Bool)?

    private func toggleShuffle() {
        if let toggleWholeShuffle { toggleWholeShuffle() } else { setSystemShuffle(!isSystemShuffleOn) }
        sendEnrichedNowPlaying()
    }

    /// 시스템 플레이어의 셔플: Music 앱에서 시작한 재생처럼 이 앱이 순서를 모를 때만 쓴다.
    var isSystemShuffleOn: Bool {
        let mode = MPMusicPlayerController.systemMusicPlayer.shuffleMode
        return mode == .songs || mode == .albums      // .default 는 켜졌다는 뜻이 아니다
    }
    func setSystemShuffle(_ on: Bool) {
        guard on != isSystemShuffleOn else { return }
        MPMusicPlayerController.systemMusicPlayer.shuffleMode = on ? .songs : .off
    }
    func shuffleDidChange() { sendEnrichedNowPlaying() }

    /// 남은 곡의 순서를 아는가 / 남은 곡 / 남은 곡 바꾸기
    var chainKnowsUpcoming: Bool { library.knowsUpcoming }
    func chainUpcoming() -> (current: RemoteChainMusic, upcoming: [RemoteChainMusic])? {
        library.knownCurrentAndUpcoming().map { (current: chainMusic($0.current), upcoming: $0.upcoming.map(chainMusic)) }
    }
    func chainUnheardEarlier() -> (songs: [RemoteChainMusic], positions: IndexSet) {
        let found = library.unheardEarlier()
        return (songs: found.entries.map(chainMusic), positions: found.positions)
    }
    func chainReplaceUpcoming(_ songs: [RemoteChainMusic], dropping earlier: IndexSet) -> Bool {
        let entries = songs.map { QueueEntry(id: $0.id, title: $0.title, artist: $0.artist, storeID: $0.storeID) }
        guard library.replaceUpcoming(entries, dropping: earlier) else { return false }
        if let index = library.playingIndex { macFallbackIndex = index }
        return true
    }
    func connectShuffle(isOn: @escaping () -> Bool, started: @escaping (_ on: Bool, _ original: [String]) -> Void) {
        isWholeShuffleOn = isOn
        library.shuffleWanted = isOn
        library.shuffleStarted = started
    }
    func uiCycleRepeat() {
        let sp = MPMusicPlayerController.systemMusicPlayer
        sp.repeatMode = Self.nextRepeat(sp.repeatMode)
        sendEnrichedNowPlaying()
    }

    func fileEngineDidStart() {
        let wasActive = appleMusicActive || macFallbackOn
        if wasActive { library.noteInterrupted() }
        appleMusicActive = false
        macFallbackOn = false
        if Platform.isMacLike {
            // Mac: systemMusicPlayer 의 재생 상태를 믿을 수 없어 playbackState 로는 멈춰야 하는지 알 수 없다.
            // Music 앱이 재생 중이었다고 보이면 멈춘다.
            // MediaRemote 의 pause 는 '지금 재생 중인 앱'에 가는데, 파일이 막 재생을 시작해 그 앱이 이 앱이 되어 있을 수 있다 —
            // 그래서 Music 앱을 직접 조작하는 시스템 플레이어로 멈춘다(조금 뒤 한 번 더).
            if wasActive || appleMusicWasPlaying || music.current?.isPlaying == true {
                let sp = MPMusicPlayerController.systemMusicPlayer
                sp.pause()
                AppLog.shared.add("대기열", "Mac: 파일 재생 시작 — Music 앱 재생을 멈춤")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { sp.pause() }
            }
        } else {
            let sp = MPMusicPlayerController.systemMusicPlayer
            if sp.playbackState == .playing { sp.pause() }
        }
        // 파일이 재생을 맡았으니 'Apple Music 재생 중이었다' 기억을 지운다. 지우지 않으면 파일 재생 중에 Apple Music 곡을
        // '다음에 재생'으로 추가하는 순간(예약 구간이 생김) 폴링이 멈춰 있는 Apple Music 을 '끝났다'로 오판해 즉시 넘어간다.
        appleMusicWasPlaying = false
        amEndTicks = 0
        amLastWasLastOfQueue = false
        queueEndCheck?.cancel()
        handoffWork?.cancel(); handoffWork = nil
    }

    /// Apple Music 대기열이 끝났음을 알린다. 파일 엔진이 재생·로딩 중이면 Apple Music 의 끝이 아니므로 무시한다.
    private func fireAppleMusicQueueFinished() {
        if fileEngineIsActive?() == true {
            AppLog.shared.add("대기열", "Apple Music 끝 신호 무시 — 파일이 재생 중")
            return
        }
        onAppleMusicQueueFinished?()
    }

    // MARK: - 연결 (PhoneToPad AppModel.wire 의 플레이어 부분)

    private func wire() {
        library.nowPlayingHint = { [weak self] in self?.music.current }
        library.macCurrent = { [weak self] in
            guard let self, self.appleMusicActive, let np = self.nowPlaying else { return nil }
            return (cur: QueueLogic.Current(itemID: np.itemID, storeID: np.storeID), playing: np.isPlaying)
        }
        music.fallbackNowPlaying = { [weak self] in self?.macFallbackMessage() }
        // 큐를 다시 만드는 동안의 '정지'를 대기열 끝으로 오인하면, 남은 Apple Music 곡을 건너뛰고 예약된 파일로 넘어간다
        library.onQueueRebuilding = { [weak self] in
            self?.amStartedAt = Date().addingTimeInterval(10)     // 준비가 늦어도 끝날 때까지 기다린다(준비되면 아래에서 다시 정한다)
            self?.queueEndCheck?.cancel()
            self?.handoffWork?.cancel(); self?.handoffWork = nil
        }
        library.onPlaybackStarted = { [weak self] in
            self?.amStartedAt = Date()
            self?.music.publishBurst(force: true)
            self?.sendPosition()
        }
        multipeer.onCommand = { [weak self] cmd in self?.handle(cmd) }
        multipeer.onArtworkRequest = { [weak self] cmd, local in
            guard let self, let id = cmd.artworkID else { return }
            self.answerArtworkRequest(id, fromThisDevice: local)
        }
        observeAppleMusicQueueEnd()
        library.onManagedQueueExhausted = { [weak self] in
            guard let self else { return }
            self.appleMusicWasPlaying = false
            self.queueEndCheck?.cancel()
            AppLog.shared.add("대기열", "Apple Music 대기열 소진 — 예약된 구간으로 넘어감(있으면)")
            self.fireAppleMusicQueueFinished()
        }
        library.onQueueChanged = { [weak self] in self?.sendQueue() }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self, self.started else { return }
            self.sendEnrichedNowPlaying()
            self.scheduleOutputRefresh()
        }
        music.onNowPlayingChanged = { [weak self] np in
            guard let self else { return }
            // 파일 재생 중에는 Apple Music 곡 정보를 받지 않는다. Mac 에서는 시스템 '지금 재생 중'
            // (osascript·MediaRemote·NowPlayingCenter)에 이 앱의 파일 재생이 잡혀 Apple Music 곡으로 오인된다.
            // Apple Music 이 시작되면 appleMusicWillStart 가 먼저 파일을 멈추므로 정상 재생은 막히지 않는다.
            if self.fileEngineIsActive?() == true {
                // 곡 정보가 안 바뀌는 증상을 나중에 읽을 수 있게, 무시한 사실을 곡이 바뀔 때마다 한 번만 남긴다
                if self.lastIgnoredTitle != np.title {
                    self.lastIgnoredTitle = np.title
                    AppLog.shared.add("Apple Music", "곡 정보 무시: 파일 엔진이 재생/로딩 중으로 표시돼 있음 — \(np.title)")
                }
                return
            }
            self.lastIgnoredTitle = nil
            if Platform.isMacLike { self.noteMacPlaybackFlip(np) }
            let enriched = self.enrichNowPlaying(np)
            self.library.passEarlierCopy(itemID: enriched.itemID, storeID: enriched.storeID)
            self.noteAppleMusicItemChange(itemID: enriched.itemID, storeID: enriched.storeID)
            self.library.noteNowPlaying(itemID: enriched.itemID, storeID: enriched.storeID,
                                        title: enriched.title, artist: enriched.artist)
            self.library.applyPendingQueueEdit(itemID: enriched.itemID, storeID: enriched.storeID,
                                               title: enriched.title, playing: enriched.isPlaying)
            self.library.invalidateQueueIfForeign(itemID: enriched.itemID, storeID: enriched.storeID)
            self.sendNowPlayingToRemote(enriched)
            let key = self.trackKey(enriched)
            if enriched.isPlaying, !self.lastOutputWasPlaying || key != self.lastOutputTrackKey {
                self.scheduleOutputRefresh()
            }
            if key != self.lastOutputTrackKey {
                if let at = self.skipRequestedAt {
                    let ms = Int(Date().timeIntervalSince(at) * 1000)
                    if ms > 1500 { AppLog.shared.add("Apple Music", "다음 곡으로 넘긴 뒤 새 곡 정보까지 \(ms)ms") }
                    self.skipRequestedAt = nil
                }
                self.scheduleArtworkPrefetch()
            }
            self.lastOutputTrackKey = key
            self.lastOutputWasPlaying = enriched.isPlaying
            DispatchQueue.main.async {
                self.nowPlaying = enriched
                self.fetchCatalogInfo(for: enriched)
            }
        }
        volume.onVolumeApplied = { [weak self] in
            guard let self, Date() >= self.volumeQuietUntil else { return }
            self.music.publishSoon()
        }
        // 다른 기기가 붙거나 끊기면 먼저 보낸 기록을 지운다(본체 화면이 늘 붙어 있어 isConnected 로는 알 수 없다)
        multipeer.$remoteNames
            .dropFirst()
            .sink { [weak self] _ in self?.forgetSentArtwork() }
            .store(in: &cancellables)
        multipeer.$connectedPeerNames
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.forgetSentArtwork() }
            .store(in: &cancellables)
        multipeer.$isConnected
            .removeDuplicates()
            .sink { [weak self] connected in
                guard let self else { return }
                if connected {
                    self.forgetSentArtwork()   // 새로 붙은 쪽은 아직 아무 아트도 받지 않았다
                    // 세션 핸드셰이크 직후 대용량 전송이 연결을 깨뜨리지 않도록 잠시 대기
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, self.multipeer.isConnected else { return }
                        self.music.invalidateAndRefresh()
                    }
                }
                self.startPositionUpdates()
            }
            .store(in: &cancellables)
    }

    // MARK: - 리모컨 명령 처리 (AppModel.handle 의 플레이어 부분)

    /// Apple Music 을 움직이는 명령이면 먼저 파일 재생을 멈춘다(한 번에 한 엔진).
    private func yieldFileEngineIfNeeded(for command: AMRemoteCommand) {
        if command == .playLibrary || command == .play || command == .playPause {
            amStartedAt = Date()
            if fileEngineIsActive?() == true { appleMusicWasPlaying = false }
        }
        switch command {
        case .play, .playPause, .next, .prev, .playLibrary, .enqueueNext, .enqueueLater:
            if fileEngineIsActive?() == true { appleMusicWillStart?() }
        default:
            break
        }
    }

    // MARK: Mac 대체 곡 정보 · 앱 창 되찾기
    // Mac(iPad 용 앱을 Mac 에서 실행)에서는 Music 앱의 재생 정보를 읽을 수 없다(MediaRemote 차단). 앱이 시작·조작한 곡을 관리 대기열에서 찾아 대신 보여 준다.
    private var macFallbackOn = false
    private var macFallbackIndex = 0
    private var macFallbackPlaying = false

    private func macNote(_ command: AMRemoteCommand) {
        guard Platform.isMacLike else { return }
        switch command {
        case .playLibrary: macFallbackOn = true; macFallbackIndex = 0; macFallbackPlaying = true; reactivateAppWindow()
        case .play: macFallbackPlaying = true
        case .pause: macFallbackPlaying = false
        case .playPause: macFallbackPlaying.toggle()
        case .next: macFallbackIndex = min(macFallbackIndex + 1, max(0, library.managedQueue.count - 1)); macFallbackPlaying = true
        case .prev: macFallbackIndex = max(0, macFallbackIndex - 1); macFallbackPlaying = true
        default: return
        }
        music.publishBurst(force: true)
    }

    func macFallbackMessage() -> NowPlayingMessage? {
        guard Platform.isMacLike, macFallbackOn, !(fileEngineIsActive?() ?? false) else { return nil }
        let q = library.managedQueue
        guard !q.isEmpty else { return nil }
        let e = q[min(macFallbackIndex, q.count - 1)]
        return NowPlayingMessage(title: e.title, artist: e.artist ?? "", album: "", isPlaying: macFallbackPlaying,
                                 volume: AVAudioSession.sharedInstance().outputVolume, artworkJPEG: nil)
    }

    /// Mac: Music 앱이 앞으로 나와 이 앱 창이 가려지면, 재생을 시작한 직후 이 앱 창을 다시 앞으로 가져온다(되도록 몇 번 시도).
    private func reactivateAppWindow() {
        guard Platform.isMacLike else { return }
        for delay in [0.6, 1.6, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let app = UIApplication.shared
                guard let session = app.openSessions.first else { return }
                app.requestSceneSessionActivation(session, userActivity: nil, options: nil, errorHandler: nil)
            }
        }
    }

    private func handle(_ cmd: CommandMessage) {
        defer { macNote(cmd.command) }
        let sp = MPMusicPlayerController.systemMusicPlayer
        if cmd.command == .pause || cmd.command == .playPause { lastUserPauseAt = Date() }
        if cmd.command != .playPause || sp.playbackState != .playing { yieldFileEngineIfNeeded(for: cmd.command) }
        if cmd.command == .playLibrary { skipRequestedAt = nil }   // 다른 목록을 골랐으면 곡 넘김 시간을 재지 않는다
        switch cmd.command {
        case .play:       music.play()
        case .pause:      music.pause()
        case .playPause:  music.togglePlayPause()
        case .next:
            // 관리 대기열의 마지막 곡인데 예약된 구간이 있으면, 시스템 큐에 남은 Music 앱의 다음 곡 대신 예약된 쪽으로 넘어간다
            if chainPending?() == true, !library.hasMoreAfterCurrent {
                appleMusicWasPlaying = false
                queueEndCheck?.cancel()
                sp.pause()
                fireAppleMusicQueueFinished()
            } else {
                let at = Date()
                skipRequestedAt = at
                if library.skipToEditedNext() {
                    amStartedAt = at
                    macFallbackIndex = -1      // 새 대기열의 첫 곡이 되게(macNote 가 1을 더한다)
                } else {
                    library.noteUserSkip()
                    music.next()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, self.skipRequestedAt == at else { return }
                    let left = self.library.currentAndUpcoming()?.upcoming.count
                    AppLog.shared.add("Apple Music", "다음 곡을 누르고 5초째 곡이 그대로 — 아는 남은 곡 \(left.map(String.init) ?? "모름")")
                }
            }
        case .prev:       stepBack()
        case .volumeUp:   volume.changeVolume(by: 0.0625)
        case .volumeDown: volume.changeVolume(by: -0.0625)
        case .setVolume:
            volumeQuietUntil = cmd.quiet == true ? Date().addingTimeInterval(0.4) : .distantPast
            if let v = cmd.volume { volume.setVolume(v) }
        case .syncNowPlaying:
            music.invalidateAndRefresh()
            sendQueue()
        case .toggleRepeat:
            sp.repeatMode = Self.nextRepeat(sp.repeatMode)
            sendEnrichedNowPlaying()
        case .toggleShuffle:
            toggleShuffle()
        case .seek:
            if let t = cmd.seekTime {
                sp.currentPlaybackTime = t
                sendPosition()
            }
        case .requestLibrary:
            guard let req = cmd.library else { return }
            library.list(req) { [weak self] list in
                self?.multipeer.send(Packet(library: list))
            }
        case .playLibrary:
            guard var req = cmd.play else { return }
            if let queue = req.queue, !queue.isEmpty, req.keepQueue != true, req.shuffle == nil, isWholeShuffleOn?() == true {
                // 셔플이 켜져 있으면 고른 곡부터 재생하고 나머지는 섞는다
                library.shuffleStarted?(true, queue.map(\.id))
                req.queue = ShuffleMemory.startOrder(count: queue.count, start: 0, shuffle: true).map { queue[$0] }
            }
            library.play(req)
        case .enqueueNext, .enqueueLater:
            guard let e = cmd.enqueue else { return }
            let ok = library.enqueue(itemID: e.itemID, next: cmd.command == .enqueueNext,
                                     title: e.title, artist: e.artist, storeID: e.storeID)
            multipeer.send(Packet(ack: AckMessage(command: cmd.command, ok: ok,
                                                  message: ok ? nil : "이 곡을 아이패드에서 찾지 못했습니다(보관함에 없고 목록 정보도 없음). 목록을 새로고침한 뒤 다시 시도해 보세요.",
                                                  title: e.title)))
        case .requestThumbs:
            guard let ids = cmd.thumbIDs, !ids.isEmpty else { return }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                let entries = self.library.thumbs(for: ids)
                DispatchQueue.main.async { self.multipeer.send(Packet(thumbs: entries)) }
            }
        case .requestQueue:
            queueSentToRemotes = nil
            sendQueue()
        case .clearQueue:
            library.clearQueue()
        case .saveQueue:
            guard let r = cmd.saveQueue else { return }
            library.saveQueueAsPlaylist(name: r.name, includeHistory: r.includeHistory) { [weak self] saved, total in
                let message: String?
                if saved == 0 { message = total == 0 ? "저장할 곡이 없습니다." : "플레이리스트를 만들지 못했습니다(아이패드 미디어 라이브러리 권한 확인)." }
                else if saved < total { message = "\(total)곡 중 \(saved)곡만 저장했습니다(나머지는 찾지 못함)." }
                else { message = nil }
                self?.multipeer.send(Packet(ack: AckMessage(command: .saveQueue, ok: saved > 0, message: message,
                                                            title: "\(PlaylistNaming.sanitized(r.name, fallback: "대기열")) (\(saved)곡)")))
            }
        case .suspendKeepAlive:
            break   // 한 앱이 되면서 필요 없어졌다(옛 리모컨이 보내도 무시)
        case .setQueueOrder:
            guard let ids = cmd.queueIDs else { return }
            let ok = library.setQueueOrder(ids)
            multipeer.send(Packet(ack: AckMessage(command: .setQueueOrder, ok: ok,
                                                  message: ok ? nil : "대기열을 바꾸지 못했습니다(이 앱에서 시작한 재생이 아니거나 곡을 찾지 못함).",
                                                  title: nil)))
        case .requestLog:
            // 이 폰의 연결 로그 + 파일 재생 엔진 로그(세션 끼어들기·경로 변경·백그라운드 기록 등)
            let engine = DiagnosticsLog.shared.text().split(separator: "\n").suffix(80).map { "[엔진] " + $0 }
            multipeer.send(Packet(log: Array(AppLog.shared.lines.suffix(80)) + engine))
        case .requestFavoriteSet:
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                let r = self.library.favoriteSongIDs()
                DispatchQueue.main.async {
                    self.multipeer.send(Packet(favoriteSet: FavoriteSetMessage(storeIDs: r.ids, playlistName: r.name,
                                                                                  itemIDs: r.items)))
                }
            }
        case .requestFavorite:
            if let f = cmd.favorite { performRequestFavorite(storeID: f.storeID) }
        case .setFavorite:
            if let f = cmd.favorite, let wanted = f.loved { performSetFavorite(f, wanted: wanted) }
        case .requestArtwork:
            break   // onArtworkRequest 가 처리한다
        case .addToPlaylist:
            if let a = cmd.addToPlaylist {
                let label = [a.songTitle, a.playlistTitle].compactMap { $0 }.joined(separator: " → ")
                library.addToPlaylist(itemID: a.itemID, playlistID: a.playlistID, storeID: a.storeID) { [weak self] ok in
                    self?.multipeer.send(Packet(ack: AckMessage(
                        command: .addToPlaylist, ok: ok,
                        message: ok ? nil : "플레이리스트(스마트/구독 목록 등)에는 추가할 수 없을 수 있습니다.",
                        title: label.isEmpty ? nil : label)))
                }
            }
        }
    }

    private func stepBack() {
        skipRequestedAt = nil
        let player = MPMusicPlayerController.systemMusicPlayer
        if player.currentPlaybackTime > 3, !library.justSteppedBack {
            player.skipToBeginning()
            return
        }
        if isFirstAfterFile, stepBackToFile?() == true { return }
        // Mac: 지금 Music 이 무슨 곡을 재생하는지 이 앱이 알 수 없다(nowPlayingItem 이 비어 있음). 그 상태로 '재생한 곡'에서
        // 되돌아가면 대기열을 그 한 곡으로 새로 만들어 버려, 그 곡을 못 틀면 Music 이 정지·곡 없음이 됐다. 다음 곡처럼 Music 의 이전 곡을 쓴다.
        if Platform.isMacLike {
            music.prev()
            return
        }
        if library.playPreviousFromHistory() { return }
        music.prev()
    }

    // MARK: - 즐겨찾기

    private func performRequestFavorite(storeID: String) {
        Task { [weak self] in
            let loved = try? await FavoriteService.isLoved(storeID: storeID)
            await MainActor.run {
                guard let self else { return }
                if let loved { self.favorites[storeID] = loved }
                self.multipeer.send(Packet(favorite: FavoriteState(storeID: storeID, loved: loved)))
            }
        }
    }

    private func performSetFavorite(_ f: FavoriteRequest, wanted: Bool) {
        Task { [weak self] in
            var failure: String?
            var how: String?
            do {
                how = try await FavoriteService.setLoved(storeID: f.storeID, loved: wanted)
            } catch {
                var detail = ""
                if case FavoriteService.Failure.all(let d) = error { detail = " — " + d }
                failure = "즐겨찾기를 바꾸지 못했습니다" + String(detail.prefix(160))
            }
            let state: Bool? = failure == nil ? wanted : (try? await FavoriteService.isLoved(storeID: f.storeID))
            let name = (wanted ? "즐겨찾기에 추가: " : "즐겨찾기에서 해제: ") + (f.title ?? "")
            await MainActor.run {
                guard let self else { return }
                if let state { self.favorites[f.storeID] = state }
                self.multipeer.send(Packet(ack: AckMessage(command: .setFavorite, ok: failure == nil,
                                                           message: failure ?? how, title: name)))
                self.multipeer.send(Packet(favorite: FavoriteState(storeID: f.storeID, loved: state)))
            }
        }
    }

    // MARK: - 대기열 / 진행 위치 송신

    func sendQueue() {
        guard started else { return }
        multipeer.send(Packet(queue: QueueMessage(entries: library.managedQueue, history: library.history)), to: .thisDevice)
        // 다른 기기에는 곡 정보가 먼저 가도록 조금 뒤에, 연달아 바뀌면 마지막 것만 보낸다(재생한 곡까지 수십 KB 라 앞에 서면 제목이 막힌다)
        queueSendWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.started else { return }
            let q = QueueMessage(entries: self.library.managedQueue, history: self.library.history)
            guard q != self.queueSentToRemotes else { return }
            self.queueSentToRemotes = q
            self.multipeer.send(Packet(queue: q), to: .otherDevices)
        }
        queueSendWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }
    private var queueSendWork: DispatchWorkItem?
    /// 다른 기기들에 마지막으로 보낸 대기열(같으면 다시 보내지 않는다. 새로 붙으면 지운다)
    private var queueSentToRemotes: QueueMessage?

    private func startPositionUpdates() {
        stopPositionUpdates()
        guard started else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.sendPosition() }
        RunLoop.main.add(t, forMode: .common)
        positionTimer = t
        sendPosition()
    }

    private func stopPositionUpdates() {
        positionTimer?.invalidate()
        positionTimer = nil
    }

    /// 1초마다: 알림(상태 변경)을 놓쳤거나 시스템이 '일시정지' 로 끝내는 경우에도 Apple Music 대기열이 끝난 것을 알아챈다.
    /// 예약된 구간이 있을 때만 본다. 정지/곡 없음/(마지막 곡이 끝에서 멈춤) 상태가 2초 이어지면 끝난 것으로 본다.
    private var amEndTicks = 0
    /// Apple Music 재생을 막 시작한(요청한) 시각. 시작 직후에는 큐를 갈아 끼우느라 상태가 잠깐 '정지/일시정지' 로 보이므로,
    /// 이 시간 동안은 '끝났다' 판정을 하지 않는다(오판하면 예약해 둔 파일 곡이 곧바로 다시 시작된다).
    private var amStartedAt = Date.distantPast
    private static let amStartGrace: TimeInterval = 6
    private var inAppleMusicStartGrace: Bool { Date().timeIntervalSince(amStartedAt) < Self.amStartGrace }
    /// 마지막 Apple Music 곡이 끝나기 직전이면, '정지' 상태가 되길 기다리지 않고 끝나는 시각에 맞춰 바로 다음 구간(파일)으로 넘긴다.
    /// (정지를 감지하고 2초를 더 확인하던 때는 곡 사이에 2~3초의 빈 소리가 있었다.)
    private var handoffWork: DispatchWorkItem?
    /// 마지막 곡이 끝나가면 다음 파일을 미리 준비하는 동작(AllPlayerApp 이 연결)
    var prewarmNextFile: (() -> Void)?

    /// 끝나기 몇 초 전부터 다음 파일을 준비할지(쉬던 서버 디스크가 깨어나는 시간보다 넉넉히)
    private static let prewarmLead: TimeInterval = 25

    /// Mac 의 '끝 임박' 처리. systemMusicPlayer 로는 위치를 알 수 없어 Music 앱에서 읽은 위치로 한다.
    /// 관리 대기열에 지금 곡 하나만 남은 것이 분명할 때만 한다(아니면 남은 곡을 건너뛸 수 있다. 정지를 보고 넘어가는 감지가 뒤를 받친다).
    private func scheduleMacHandoffIfNearEnd(_ p: MacNowPlayingFetcher.MusicPosition) {
        guard p.isPlaying, p.duration > 0, !inAppleMusicStartGrace, macOnlyCurrentLeft, chainPending?() == true else { return }
        let remain = p.duration - p.elapsed
        if remain > 0, remain < Self.prewarmLead { prewarmNextFile?() }
        guard handoffWork == nil, remain > 0.2, remain < 2.5 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handoffWork = nil
            guard let now = MacNowPlayingFetcher.shared.currentPosition(), now.isPlaying, now.duration - now.elapsed < 0.8,
                  self.macOnlyCurrentLeft, self.chainPending?() == true,
                  Date().timeIntervalSince(self.lastUserPauseAt) > 3 else { return }
            self.appleMusicWasPlaying = false
            self.queueEndCheck?.cancel()
            MPMusicPlayerController.systemMusicPlayer.pause()
            AppLog.shared.add("대기열", "Mac: Apple Music 마지막 곡 끝 임박 — 예약된 구간으로 바로 넘어감")
            self.fireAppleMusicQueueFinished()
        }
        handoffWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(remain - 0.1, 0.05), execute: work)
    }

    /// 지금 곡이 관리 대기열의 맨 끝인 것이 분명한가. 대기열에는 이미 재생한 곡도 앞에 남아 있으므로 개수가 아니라 위치로 본다.
    private var macOnlyCurrentLeft: Bool {
        guard let i = library.playingIndex else { return false }
        return i + 1 == library.managedQueue.count
    }

    private func scheduleHandoffIfNearEnd(_ sp: MPMusicPlayerController) {
        guard chainPending?() == true, !library.hasMoreAfterCurrent, handoffWork == nil,
              let item = sp.nowPlayingItem else { return }
        let dur = item.playbackDuration
        let remain = dur - sp.currentPlaybackTime
        if dur > 0, remain > 0, remain < Self.prewarmLead { prewarmNextFile?() }
        guard dur > 0, remain > 0.2, remain < 2.5 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handoffWork = nil
            let sp = MPMusicPlayerController.systemMusicPlayer
            let rem = (sp.nowPlayingItem?.playbackDuration ?? 0) - sp.currentPlaybackTime
            // 그 사이 사용자가 멈췄거나 되감았거나 대기열이 바뀌었으면 넘기지 않는다(기존 감지가 처리한다)
            guard sp.playbackState == .playing, rem < 0.8,
                  self.chainPending?() == true, !self.library.hasMoreAfterCurrent else { return }
            self.appleMusicWasPlaying = false
            self.queueEndCheck?.cancel()
            sp.pause()
            AppLog.shared.add("대기열", "Apple Music 마지막 곡 끝 임박 — 예약된 구간으로 바로 넘어감")
            self.fireAppleMusicQueueFinished()
        }
        handoffWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(remain - 0.1, 0.05), execute: work)
    }

    private func pollAppleMusicQueueEnd() {
        if inAppleMusicStartGrace { amEndTicks = 0; return }
        let sp = MPMusicPlayerController.systemMusicPlayer
        if sp.playbackState == .playing {
            appleMusicWasPlaying = true
            amEndTicks = 0
            scheduleHandoffIfNearEnd(sp)
            return
        }
        guard appleMusicWasPlaying, chainPending?() == true else { amEndTicks = 0; return }
        let dur = sp.nowPlayingItem?.playbackDuration ?? 0
        let atEnd = sp.nowPlayingItem == nil
            || sp.playbackState == .stopped
            || (sp.playbackState == .paused && dur > 0 && sp.currentPlaybackTime >= dur - 0.7 && !library.hasMoreAfterCurrent)
        amEndTicks = atEnd ? amEndTicks + 1 : 0
        guard amEndTicks >= 2 else { return }
        amEndTicks = 0
        appleMusicWasPlaying = false
        queueEndCheck?.cancel()
        AppLog.shared.add("대기열", "Apple Music 재생 끝 감지(폴링) — 예약된 구간으로 넘어감")
        fireAppleMusicQueueFinished()
    }

    // MARK: - Mac: 재생이 끝났는지 알려 주는 값이 없을 때의 대체 감지

    private var macLastWasPlaying = false
    /// 사용자가 이 앱에서 멈춤/재생을 누른 시각(직접 멈춘 것과 곡이 끝나 멈춘 것을 구별하려고 쓴다)
    private var lastUserPauseAt = Date.distantPast

    /// Mac 에서는 systemMusicPlayer 의 재생 상태·곡·위치를 믿을 수 없어 기존 끝 감지(폴링·끝 임박 예약)가 동작하지 않는다.
    /// 곡 정보에서 '재생 중 → 멈춤'으로 바뀌었고, 사용자가 멈춘 것이 아니며, 관리 대기열의 마지막 곡이고 예약 구간이 있으면
    /// 끝난 것으로 보고 예약된 구간으로 넘어간다(잠깐 기다려 다시 확인한다).
    /// Mac 은 systemMusicPlayer.nowPlayingItem 이 비어 있어 library.hasMoreAfterCurrent 가 늘 true(모름)가 된다 —
    /// 그래서 화면에 올라온 곡 제목으로 관리 대기열에서 위치를 찾는다. 못 찾거나 대기열이 비었으면 마지막으로 본다.
    private func macIsLastInManagedQueue(_ np: NowPlayingMessage) -> Bool {
        let q = library.managedQueue
        guard !q.isEmpty else { return true }
        let t = np.title.lowercased()
        guard let i = q.lastIndex(where: { $0.title.lowercased() == t }) else { return true }
        return i + 1 >= q.count
    }

    private func noteMacPlaybackFlip(_ np: NowPlayingMessage) {
        defer { macLastWasPlaying = np.isPlaying }
        if np.isPlaying != macLastWasPlaying {
            let sinceUser = Date().timeIntervalSince(lastUserPauseAt)
            AppLog.shared.add("대기열", "Mac: ‘\(np.title)’ 재생 상태 \(macLastWasPlaying ? "재생→멈춤" : "멈춤→재생") (예약 \(chainPending?() == true ? "있음" : "없음"), 유예 \(inAppleMusicStartGrace ? "중" : "아님"), 마지막 곡 \(macIsLastInManagedQueue(np) ? "예" : "아니오"), 사용자 조작 \(Int(min(sinceUser, 999)))초 전)")
        }
        guard macLastWasPlaying, !np.isPlaying, chainPending?() == true, !inAppleMusicStartGrace,
              macIsLastInManagedQueue(np), Date().timeIntervalSince(lastUserPauseAt) > 3 else { return }
        guard MacNowPlayingFetcher.stoppedNearEnd(MacNowPlayingFetcher.shared.lastPlayingPosition) else {
            AppLog.shared.add("대기열", "Mac: 곡 도중에 멈춤 — 예약된 구간으로 넘어가지 않음")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.music.current?.isPlaying != true, self.chainPending?() == true,
                  !self.inAppleMusicStartGrace,
                  self.macIsLastInManagedQueue(np), Date().timeIntervalSince(self.lastUserPauseAt) > 3 else { return }
            self.appleMusicWasPlaying = false
            self.queueEndCheck?.cancel()
            AppLog.shared.add("대기열", "Mac: Apple Music 재생이 멈춤(마지막 곡) — 끝난 것으로 보고 예약된 구간으로 넘어감")
            self.fireAppleMusicQueueFinished()
        }
    }

    /// 곡이 바뀌었는데 이 앱이 관리하는 대기열 밖의 곡이면(마지막 곡이 끝나 시스템이 자동 재생·다음 곡으로 넘어간 경우),
    /// 예약된 구간이 있으면 그 곡을 멈추고 예약된 쪽으로 넘어간다.
    private var amLastWasLastOfQueue = false
    private func noteAppleMusicItemChange(itemID: String?, storeID: String?) {
        guard chainPending?() == true else { amLastWasLastOfQueue = false; return }
        if inAppleMusicStartGrace { return }
        let cur = QueueLogic.Current(itemID: itemID, storeID: storeID)
        if library.managedQueue.contains(where: { cur.matches($0.id) }) {
            amLastWasLastOfQueue = !library.hasMoreAfterCurrent
        } else if amLastWasLastOfQueue {
            amLastWasLastOfQueue = false
            appleMusicWasPlaying = false
            queueEndCheck?.cancel()
            MPMusicPlayerController.systemMusicPlayer.pause()
            AppLog.shared.add("대기열", "대기열 밖의 곡으로 넘어감 — 예약된 구간으로 넘어감")
            fireAppleMusicQueueFinished()
        }
    }

    // MARK: Mac 진행 막대 추정
    // Mac 에서는 systemMusicPlayer 가 재생 위치·길이를 주지 않는다. 길이는 카탈로그 정보(MusicKit)에서 얻고,
    // 경과 시간은 곡이 바뀐 뒤 '재생 중'이던 시간을 세어 추정한다(건너뛰기·되감기는 알 수 없어 오차가 생길 수 있다).
    private var macEstimateKey: String?
    private var macEstimateElapsed: Double = 0
    private var macEstimateAt = Date()
    private var macEstimateFired: String?

    private func estimatedMacPosition() -> PlaybackPosition? {
        guard Platform.isMacLike, appleMusicActive, !(fileEngineIsActive?() ?? false),
              let np = nowPlaying, !np.title.isEmpty else { macEstimateKey = nil; return nil }
        let key = trackKey(np)
        let now = Date()
        if key != macEstimateKey {
            macEstimateKey = key
            macEstimateElapsed = 0
            macEstimateFired = nil
        } else if np.isPlaying {
            macEstimateElapsed += min(now.timeIntervalSince(macEstimateAt), 2)
        }
        macEstimateAt = now
        guard let dur = np.catalog?.durationSeconds, dur > 0 else { return nil }
        // Mac 은 곡이 끝나도 '지금 재생 중' 정보가 멈춤으로 바뀌지 않는 일이 있다(로그에 재생 상태 변화가 하나도 안 남음).
        // 재생 중으로 보이는 채 길이를 1.5초 넘겼고 마지막 곡이며 예약 구간이 있으면 끝난 것으로 본다(곡마다 한 번).
        if np.isPlaying, macEstimateElapsed >= dur + 1.5, macEstimateFired != key,
           chainPending?() == true, !inAppleMusicStartGrace, macIsLastInManagedQueue(np),
           now.timeIntervalSince(lastUserPauseAt) > 3 {
            macEstimateFired = key
            appleMusicWasPlaying = false
            queueEndCheck?.cancel()
            MPMusicPlayerController.systemMusicPlayer.pause()
            AppLog.shared.add("대기열", "Mac: ‘\(np.title)’ 길이(\(Int(dur))초)를 넘겨 끝난 것으로 보고 예약된 구간으로 넘어감")
            fireAppleMusicQueueFinished()
        }
        return PlaybackPosition(elapsed: min(macEstimateElapsed, dur), duration: dur, isPlaying: np.isPlaying)
    }

    private func sendPosition() {
        guard started else { return }
        let sp = MPMusicPlayerController.systemMusicPlayer
        pollAppleMusicQueueEnd()
        if Platform.isMacLike { MacNowPlayingFetcher.shared.refreshPosition() }
        let pos: PlaybackPosition
        if !Platform.isMacLike || !appleMusicActive, let item = sp.nowPlayingItem, item.playbackDuration > 0 {
            macEstimateKey = nil
            pos = PlaybackPosition(elapsed: sp.currentPlaybackTime,
                                   duration: item.playbackDuration,
                                   isPlaying: sp.playbackState == .playing)
        } else if Platform.isMacLike, appleMusicActive, !(fileEngineIsActive?() ?? false),
                  let mp = MacNowPlayingFetcher.shared.currentPosition() {
            // Mac: Music 앱에서 실제 재생 위치를 읽는다 (건너뛰기·되감기도 반영).
            macEstimateKey = nil
            pos = PlaybackPosition(elapsed: mp.elapsed, duration: mp.duration, isPlaying: mp.isPlaying)
            scheduleMacHandoffIfNearEnd(mp)
        } else if let est = estimatedMacPosition() {
            pos = est
        } else {
            return
        }
        if !isInBackgroundUI { playback = pos }   // 백그라운드에서는 화면용 값을 바꾸지 않는다(리모컨에는 계속 보낸다)
        if multipeer.isConnected {
            multipeer.send(Packet(position: pos), reliable: false)
        }
    }

    // MARK: - 곡 정보 보강 / 송신

    private static let releaseYearFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy"; return f
    }()

    private func enrichNowPlaying(_ msg: NowPlayingMessage) -> NowPlayingMessage {
        var r = msg
        let sp = MPMusicPlayerController.systemMusicPlayer
        if let item = sp.nowPlayingItem {
            r.composer = item.composer
            r.albumArtist = item.albumArtist
            if let date = item.releaseDate {
                r.releaseDate = Self.releaseYearFormatter.string(from: date)
            }
            if let ly = item.lyrics, !ly.isEmpty { r.lyrics = ly }
            if (item.title ?? "") == msg.title {
                if item.persistentID != 0 { r.itemID = String(item.persistentID) }
                if item.albumPersistentID != 0 { r.albumID = String(item.albumPersistentID) }
                if !item.playbackStoreID.isEmpty, item.playbackStoreID != "0" { r.storeID = item.playbackStoreID }
            }
        }
        // Mac: 시스템 플레이어가 곡 번호를 주지 않는다. 이 앱의 대기열에서 제목으로 찾아 채운다(대기열 화면·편집·셔플이 지금 곡을 알게).
        if Platform.isMacLike, r.itemID == nil, r.storeID == nil,
           let entry = library.managedEntry(title: msg.title, artist: msg.artist) {
            if entry.id.hasPrefix(QueueLogic.storePrefix) {
                r.storeID = String(entry.id.dropFirst(QueueLogic.storePrefix.count))
            } else {
                r.itemID = entry.id
                r.storeID = entry.storeID
            }
        }
        r.output = msg.isPlaying ? Self.currentOutput() : nil
        r.repeatMode = Self.repeatCode(sp.repeatMode)
        r.shuffleMode = ShuffleMemory.isOn(own: isWholeShuffleOn?() ?? false, knowsOrder: library.knowsUpcoming, system: isSystemShuffleOn) ? 1 : 0
        r.sourceApp = musicSource.rawValue
        if PlaceholderTitle.isPlaceholder(msg.title) {
            r.catalog = nil
            r.artworkJPEG = lastRealArtwork
            return r
        }
        r.catalog = catalogByTrack.value(for: trackKey(msg))
        let key = trackKey(msg)
        if let art = msg.artworkJPEG, !art.isEmpty, !artworkByTrack.contains(key) {
            artworkByTrack.set(art, for: key)
        }
        // 이 곡의 아트를 아직 모르면 같은 앨범에서 받아 둔 것을 바로 쓴다
        if !artworkByTrack.contains(key), let ak = ArtworkPrefetchLogic.albumKey(artist: msg.artist, album: msg.album),
           let art = artworkByAlbum.value(for: ak) {
            artworkByTrack.set(art, for: key)
        }
        if let cached = artworkByTrack.value(for: key) { r.artworkJPEG = cached }
        if let art = r.artworkJPEG, !art.isEmpty { lastRealArtwork = art }
        return r
    }

    private static func currentOutput() -> AudioOutputInfo {
        let session = AVAudioSession.sharedInstance()
        let port = session.currentRoute.outputs.first
        // 샘플레이트는 읽지 않는다: Apple Music 은 별도 프로세스라 이 앱 세션 값이 실제 DAC 입력과 다르다.
        return AudioOutputInfo(portName: port?.portName,
                               portType: port?.portType.rawValue,
                               sampleRate: nil,
                               channels: port?.channels?.count)
    }

    private func sendNowPlayingToRemote(_ np: NowPlayingMessage) {
        var wire = np
        if let art = np.artworkJPEG, !art.isEmpty {
            let id = prepareWire(art)
            wire.artworkID = id
            wire.artworkJPEG = nil
            if !previewSent.contains(id) {
                wire.artworkPreview = wirePreview.value(for: id)
                previewSent.set(true, for: id)
            }
            multipeer.send(Packet(nowPlaying: wire))
            return
        }
        multipeer.send(Packet(nowPlaying: wire))
    }

    /// 다른 기기로 큰 그림을 보낸 시각. 느린 무선에 같은 그림이 겹쳐 쌓이지 않게 한다.
    private var skipRequestedAt: Date?
    private let artworkSentAt = BoundedCache<String, Date>(capacity: 20)
    /// 다른 기기에 이미 보낸 미리보기(곡 정보가 여러 번 갈 때 매번 싣지 않는다)
    private let previewSent = BoundedCache<String, Bool>(capacity: 20)

    /// 큰 그림은 요청한 쪽에만 보낸다. 본체 화면이 요청한 그림을 느린 무선으로 리모트까지 보내지 않는다.
    private func answerArtworkRequest(_ id: String, fromThisDevice: Bool) {
        guard let d = wireArtwork.value(for: id) else { return }
        if !fromThisDevice {
            if let at = artworkSentAt.value(for: id), Date().timeIntervalSince(at) < 8 { return }
            artworkSentAt.set(Date(), for: id)
        }
        multipeer.send(Packet(artwork: ArtworkMessage(id: id, jpeg: d)), to: fromThisDevice ? .thisDevice : .otherDevices)
    }

    private func forgetSentArtwork() {
        queueSentToRemotes = nil
        artworkSentAt.removeAll()
        previewSent.removeAll()
    }

    // MARK: - 다음 곡 아트 미리 준비

    /// 곡이 바뀌고 잠시 뒤(지금 곡의 아트가 먼저 가도록) 다음 두 곡과 직전 곡의 아트를 받아 둔다(본체 화면에 바로 뜨고, 리모컨에는 작은 그림이 곡 정보와 함께 간다).
    /// 연달아 넘기는 동안에는 마지막 곡 기준으로 한 번만 한다.
    private func scheduleArtworkPrefetch() {
        let token = UUID()
        prefetchToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.prefetchToken == token, self.started, self.fileEngineIsActive?() != true,
                  let q = self.library.currentAndUpcoming() else { return }
            for entry in ArtworkPrefetchLogic.targets(upcoming: q.upcoming, history: self.library.history, currentID: q.current.id) {
                self.prefetchArtwork(for: entry)
            }
        }
    }

    private func prefetchArtwork(for entry: QueueEntry) {
        let library = self.library
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let info = library.upcomingInfo(itemID: entry.id)
            DispatchQueue.main.async {
                guard let self, self.started else { return }
                let title = info?.title ?? entry.title
                let artist = info?.artist ?? entry.artist ?? ""
                let album = info?.album ?? ""
                guard !title.isEmpty else { return }
                let key = "\(title)|\(artist)".lowercased()   // trackKey 와 같은 형식
                let albumKey = ArtworkPrefetchLogic.albumKey(artist: artist, album: album)
                if let art = self.artworkByTrack.value(for: key) ?? info?.artwork ?? albumKey.flatMap({ self.artworkByAlbum.value(for: $0) }) {
                    self.storePrefetched(art, key: key)
                    return
                }
                CatalogArtworkFetcher.shared.lookup(title: title, artist: artist, album: album) { [weak self] result in
                    guard let self, self.started else { return }
                    if let info = result.info { self.catalogByTrack.set(info, for: key) }
                    guard let art = result.artwork, !art.isEmpty else { return }
                    if let albumKey, ArtworkPrefetchLogic.sameAlbum(result.info?.albumTitle, album) {
                        self.artworkByAlbum.set(art, for: albumKey)
                    }
                    self.storePrefetched(self.artworkByTrack.value(for: key) ?? art, key: key)
                }
            }
        }
    }

    private func storePrefetched(_ art: Data, key: String) {
        artworkByTrack.set(art, for: key)
        // 줄이고 압축하는 일은 뒤에서 한다(화면을 막지 않게)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let id = Self.artworkHash(art), full = ArtworkWire.full(art), preview = ArtworkWire.preview(art)
            DispatchQueue.main.async {
                guard let self, !self.wireArtwork.contains(id) else { return }
                self.wireArtwork.set(full, for: id)
                if let preview { self.wirePreview.set(preview, for: id) }
            }
        }
    }

    /// 보낼 크기로 줄인 그림과 미리보기를 만들어 둔다(같은 그림은 한 번만 만든다).
    private func prepareWire(_ art: Data) -> String {
        let id = Self.artworkHash(art)
        guard !wireArtwork.contains(id) else { return id }
        wireArtwork.set(ArtworkWire.full(art), for: id)
        if let p = ArtworkWire.preview(art) { wirePreview.set(p, for: id) }
        return id
    }

    private static func artworkHash(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func scheduleOutputRefresh() {
        guard started else { return }
        let token = UUID()
        outputRefreshToken = token
        for delay in [1.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.outputRefreshToken == token, self.started else { return }
                self.sendEnrichedNowPlaying()
            }
        }
    }

    private func sendEnrichedNowPlaying() {
        guard fileEngineIsActive?() != true, let base = music.current else { return }
        let enriched = enrichNowPlaying(base)
        sendNowPlayingToRemote(enriched)
        DispatchQueue.main.async { self.nowPlaying = enriched }
    }

    private func trackKey(_ m: NowPlayingMessage) -> String { "\(m.title)|\(m.artist)".lowercased() }

    private func fetchCatalogInfo(for msg: NowPlayingMessage) {
        guard started else { return }
        let title = msg.title, artist = msg.artist, album = msg.album
        guard !title.isEmpty, title != "재생 중인 곡 없음" else { return }
        guard !PlaceholderTitle.isPlaceholder(title) else { return }
        let k = trackKey(msg)
        if catalogByTrack.contains(k), artworkByTrack.contains(k) { return }

        CatalogArtworkFetcher.shared.lookup(title: title, artist: artist, album: album) { [weak self] result in
            guard let self else { return }
            guard self.nowPlaying?.title == title else { return }
            if let info = result.info { self.catalogByTrack.set(info, for: k) }
            if !self.artworkByTrack.contains(k), let data = result.artwork, !data.isEmpty {
                self.artworkByTrack.set(data, for: k)
            }
            if let data = result.artwork, !data.isEmpty, let ak = ArtworkPrefetchLogic.albumKey(artist: artist, album: album),
               ArtworkPrefetchLogic.sameAlbum(result.info?.albumTitle, album) {
                self.artworkByAlbum.set(self.artworkByTrack.value(for: k) ?? data, for: ak)
            }
            var updated = self.nowPlaying ?? msg
            if let cached = self.artworkByTrack.value(for: k) { updated.artworkJPEG = cached }
            if let info = result.info { updated.catalog = info }
            guard updated != self.nowPlaying else { return }
            self.nowPlaying = updated
            self.sendNowPlayingToRemote(updated)
        }
    }

    private static func nextRepeat(_ mode: MPMusicRepeatMode) -> MPMusicRepeatMode {
        switch mode {
        case .none: return .all
        case .all:  return .one
        default:    return .none   // .one, .default → 없음
        }
    }

    private static func repeatCode(_ mode: MPMusicRepeatMode) -> Int {
        switch mode {
        case .one: return 1
        case .all: return 2
        default:   return 0
        }
    }
}
