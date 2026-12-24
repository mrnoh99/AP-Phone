import Foundation
import AVFoundation
import MediaPlayer
import Combine
#if os(iOS)
import UIKit
#endif

/// Where audio is currently being sent (iPhone/iPad), so the UI can tell a USB
/// DAC apart from outputs that can never be bit-perfect (speaker, Bluetooth, …).
struct OutputRoute: Equatable {
    enum Kind { case builtIn, usb, bluetooth, airPlay, hdmi, other }
    var name: String
    var kind: Kind

    /// False for outputs that run at a fixed rate or through a lossy codec.
    var canBeBitPerfect: Bool {
        switch kind {
        case .builtIn, .bluetooth, .airPlay: return false
        case .usb, .hdmi, .other: return true
        }
    }

    var kindDescription: String {
        switch kind {
        case .builtIn: return "built-in"
        case .usb: return "USB"
        case .bluetooth: return "Bluetooth"
        case .airPlay: return "AirPlay"
        case .hdmi: return "HDMI"
        case .other: return "external"
        }
    }
}

/// Repeat behavior, cycled Apple Music–style: off → all (loop queue) → one (loop track).
enum RepeatMode: Int {
    case off, all, one
}

/// Drives playback of FLAC/WAV tracks using `AVAudioPlayer`. Maintains a queue,
/// resolves tracks to local files through the `SourceRegistry` (downloading
/// from SMB when needed), and integrates with the system Now Playing UI and
/// remote (lock-screen / control-center) commands.
@MainActor
final class AudioPlayer: NSObject, ObservableObject {
    @Published var queue: [Track] = []
    @Published private(set) var currentIndex: Int?
    @Published var isPlaying = false {
        didSet {
            updateBackgroundKeepAlive()
            if isPlaying { pauseReason = nil }
        }
    }
    /// 재생이 스스로(사용자가 누르지 않았는데) 멈춘 이유. 다시 재생하면 지워진다. 리모컨 화면이 안내로 보여 준다.
    @Published var pauseReason: String?
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isLoading = false {
        didSet { if !isLoading { loadingDetail = nil } }
    }
    /// What a long load is doing (e.g. "Converting DSD… 42%"); nil otherwise.
    @Published private(set) var loadingDetail: String?
    /// Software output volume, 0.0…1.0. Defaults to unity (1.0) so the signal to
    /// a DAC/amp is untouched until the user chooses to attenuate it, e.g. from
    /// the remote. Applied to the active player and every new one.
    @Published var volume: Double = {
        if UserDefaults.standard.object(forKey: "outputVolume") == nil { return 1.0 }
        return UserDefaults.standard.double(forKey: "outputVolume")
    }()
    @Published var errorMessage: String?
    /// Bumped on play/pause, skip, seek, and stop so list views can snap focus back to the playing row.
    @Published private(set) var transportEventID = 0
    /// Bumped when something (the remote) asks for the full Now Playing screen to come up.
    @Published private(set) var showPlayerRequest = 0

    func requestShowPlayer() { showPlayerRequest += 1 }
    /// Apple Music Catalog (MusicKit) details for the current track, resolved
    /// asynchronously after it starts. Drives the player's detail panel and is
    /// forwarded to the remote. Cleared whenever the track changes.
    @Published var currentCatalogInfo: MusicKitCatalog.AlbumInfo?

    var currentTrack: Track? {
        guard let i = currentIndex, queue.indices.contains(i) else { return nil }
        return queue[i]
    }

    /// Called when the queue plays out (repeat off). Used to hand over to Apple Music.
    var onQueueFinished: (() -> Void)?
    /// 곡을 열지 못했을 때 먼저 부른다. true 를 돌려주면(대신 재생할 곡이 있음) 건너뛰기를 하지 않는다.
    var onTrackUnplayable: ((Track) -> Bool)?
    /// 대기열의 첫 곡에서 '이전 곡'을 눌렀을 때 부른다. true 를 돌려주면(앞서 듣던 곡으로 돌아감) 이 곡을 처음부터 재생하지 않는다.
    var onPreviousAtStart: (() -> Bool)?

    /// When set, next/previous follow the live playlist order.
    @Published private(set) var activePlaylistID: UUID?

    /// Apple Music–style shuffle and repeat.
    @Published var repeatMode: RepeatMode = .off
    @Published private(set) var isShuffled = false
    /// The pre-shuffle (sequential) order, so shuffle can be turned back off.
    /// 셔플 중일 때 각 자리의 곡이 원래 몇 번째였는지. 셔플이 꺼져 있으면 nil.
    private var shuffleOrder: ShuffleOrder?

    /// Recently played tracks, most recent first (session history).
    @Published private(set) var history: [Track] = []

    /// 리모컨이 예약해 둔 이어서 재생할 구간이 있는지 (파일 대기열이 끝나도 다음으로 넘어갈 곳이 있다)
    var chainPendingProvider: (() -> Bool)?

    var canGoNext: Bool {
        guard let i = currentIndex, queue.indices.contains(i) else { return false }
        if chainPendingProvider?() == true, repeatMode == .off, i + 1 >= queue.count { return true }
        return queue.count > 1
    }

    var canGoPrevious: Bool {
        guard let i = currentIndex, queue.indices.contains(i) else { return false }
        return true   // 첫 곡이면 처음부터 다시 듣거나, 그 앞에 듣던 Apple Music 곡으로 돌아간다
    }

    unowned let registry: SourceRegistry
    /// Album-artwork cache, used to enrich the playing track and feed the UI.
    let artwork: ArtworkStore
    private unowned let playlists: PlaylistManager
    var player: (any PlaybackBackend)?
    private var ticker: AnyCancellable?

    // Gapless: the next streamed FLAC, opened ahead and handed to the running engine.
    private struct GaplessNext {
        let track: Track
        var index: Int
        let duration: TimeInterval
        let tags: [String: String]
        let source: any FileSource
        let streaming: ByteStreamingSource?     // set for a share
        let localURL: URL?                      // set for a file on this device
        let picture: Data?
        let lyrics: String?
    }
    private var coverProbedFolders = Set<String>()
    /// Why streaming a track couldn't start (kept for the error shown if playing it fails).
    private var lastStreamFailure: String?
    private var gaplessNext: GaplessNext?
    private var gaplessTask: Task<Void, Never>?
    /// The last explicit "play this queue entry" request, to swallow double-clicks.
    private var lastPlayRequest: (id: Track.ID, time: TimeInterval)?
    private var gaplessHandled = 0
    private var gaplessEpoch = 0
    /// Resources backing the current track: the source file (an SMB download, to
    /// be released) and any decoder-produced temp file (to be deleted).
    private var activeResource: (sourceID: String, sourceURL: URL, decodedTempURL: URL?, trackID: String)?
    private var loadTask: Task<Void, Never>?
    /// Pre-downloaded local copies of upcoming queue tracks (keyed by track id) so
    /// playback starts instantly when their turn comes, instead of waiting on a
    /// fresh SMB download. `prefetchTasks` holds the in-flight downloads.
    private var prefetched: [String: (sourceID: String, url: URL)] = [:]
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    /// How many upcoming tracks to pre-download.
    private let prefetchDepth = 5
    /// Recently played tracks' downloaded files, kept after playback so replaying
    /// them (e.g. from History or going back) is instant. Bounded LRU.
    private var recentlyPlayed: [String: (sourceID: String, url: URL)] = [:]
    private var recentlyPlayedOrder: [String] = []
    private let recentlyPlayedCap = 10

    /// Whether the player should stay resident (and remote-controllable) while
    /// backgrounded with the screen off, even when nothing is actively playing.
    /// Persisted so the choice survives relaunch; defaults on so a remote can
    /// wake the iPad's player without anyone touching it. Set to `false` to let
    /// iOS suspend the app normally when paused (saves battery).
    @Published var backgroundRemoteEnabled: Bool {
        didSet {
            UserDefaults.standard.set(backgroundRemoteEnabled, forKey: Self.backgroundRemoteKey)
            updateBackgroundKeepAlive()
        }
    }
    private static let backgroundRemoteKey = "backgroundRemoteEnabled"

    /// Pins the software volume at unity so samples reach the DAC unscaled; the
    /// user's stored level is kept and restored when the mode is turned off.
    @Published var bitPerfectMode: Bool {
        didSet {
            UserDefaults.standard.set(bitPerfectMode, forKey: Self.bitPerfectKey)
            player?.volume = Float(effectiveVolume)
        }
    }
    private static let bitPerfectKey = "bitPerfectMode"

    /// Play DSD while converting it (no temporary file, no wait), instead of
    /// converting the whole file first. On by default; falls back to the old path.
    @Published var liveDSD: Bool {
        didSet { UserDefaults.standard.set(liveDSD, forKey: Self.liveDSDKey) }
    }
    private static let liveDSDKey = "liveDSD"

    /// When a track can't be opened (its drive or server is gone, the file moved), go on to the
    /// next one instead of stopping with an alert. On by default.
    @Published var skipUnplayable: Bool {
        didSet { UserDefaults.standard.set(skipUnplayable, forKey: Self.skipUnplayableKey) }
    }
    private static let skipUnplayableKey = "skipUnplayable"
    /// A short note shown on the player for a few seconds after a track was skipped.
    @Published private(set) var skipNotice: String?
    private var consecutiveSkips = 0
    private var skipNoticeTask: Task<Void, Never>?

    /// Play FLAC from a network share while it is read, instead of downloading the
    /// whole file first. On by default; falls back to the download.
    @Published var streamFLAC: Bool {
        didSet { UserDefaults.standard.set(streamFLAC, forKey: Self.streamFLACKey) }
    }
    private static let streamFLACKey = "streamFLAC"

    /// Send DSD64/128 to a USB DAC as DoP (bit-exact DSD). Only for a DAC that decodes
    /// DoP: on one that doesn't, DoP is loud noise. On by default on iPad; off on Mac
    /// (turn it on when the Mac's DAC supports DSD).
    @Published var dsdOverDoP: Bool {
        didSet { UserDefaults.standard.set(dsdOverDoP, forKey: Self.dsdOverDoPKey) }
    }
    private static let dsdOverDoPKey = "dsdOverDoP"

    /// Mac only: switch the output device (e.g. a USB DAC) to each track's native
    /// sample rate automatically. On by default.
    @Published var autoSampleRate: Bool {
        didSet { UserDefaults.standard.set(autoSampleRate, forKey: Self.autoSampleRateKey) }
    }
    private static let autoSampleRateKey = "autoSampleRate"

    /// Look up lyrics on LRCLIB for tracks whose files carry none. On by default.
    @Published var onlineLyrics: Bool {
        didSet { UserDefaults.standard.set(onlineLyrics, forKey: Self.onlineLyricsKey) }
    }
    private static let onlineLyricsKey = "onlineLyrics"

    /// Album details and online lyrics already found this run, so replaying a track doesn't
    /// repeat the network lookups. A nil lyrics value means LRCLIB has none for the track.
    var catalogCache: [String: MusicKitCatalog.AlbumInfo] = [:]
    var onlineLyricsCache: [String: LyricsLookup.Lyrics?] = [:]
    static let metadataCacheLimit = 500

    /// The hardware output rate after the last format request. On Mac Catalyst
    /// this is the default output device's nominal rate (Core Audio).
    @Published private(set) var outputSampleRate: Double?
    /// Set while a high-rate file plays reduced to the device's lower rate (the output wouldn't switch):
    /// not bit-perfect, so the player says so.
    struct RateReduction: Equatable {
        var from: Double
        var to: Double
    }
    @Published private(set) var rateReduction: RateReduction?
    /// Mac: the output device's name and its highest sample rate, for the mismatch notice.
    @Published private(set) var outputDeviceSummary: String?
    @Published private(set) var outputDeviceMaxRate: Double?

    /// iPhone/iPad system output volume (0…1). iOS applies it digitally to USB
    /// DACs that have no hardware volume, so anything below 1.0 alters the
    /// samples. Nil where it doesn't apply (Mac Catalyst).
    @Published var systemVolume: Float?
    /// The current output route (iPhone/iPad). Nil on Mac Catalyst.
    @Published private(set) var outputRoute: OutputRoute?
    /// "DSD64" / "DSD128" while a DSD file is playing as DoP, else nil. DoP only
    /// survives unity gain, so the volume is locked at 100% for these tracks and
    /// a system volume below maximum turns the stream into loud noise.
    @Published private(set) var dopLabel: String?
    var isDoPPlayback: Bool { dopLabel != nil }
    /// "DSD64" etc. while a DSD file plays converted to PCM (no DoP), else nil.
    @Published private(set) var dsdPCMLabel: String?
    /// Length of the DSD-silence padding inside the current DoP file (0 otherwise);
    /// the player's visible timeline starts after it.
    private var timeOffset: TimeInterval = 0
    #if os(iOS) && !targetEnvironment(macCatalyst)
    var systemVolumeObservation: NSKeyValueObservation?
    #endif

    /// The gain actually applied to the signal.
    var effectiveVolume: Double {
        if bitPerfectMode || isDoPPlayback { return 1.0 }
        return volume * normalizationFactor
    }

    /// 지금 곡의 음량 보정값(dB, ReplayGain 태그). 없거나 자동 조절이 꺼져 있으면 nil.
    @Published private(set) var loudnessRawDB: Double?
    /// 음량 자동 조절로 곱하는 크기(1 = 그대로). 비트 퍼펙트·DSD 에서는 쓰지 않는다.
    var normalizationFactor: Double {
        guard LoudnessNormalizer.isOn, let raw = loudnessRawDB else { return 1 }
        return LoudnessNormalizer.factor(rawDB: raw, headroom: LoudnessNormalizer.headroom)
    }

    /// 재생을 시작하기 전에 파일 태그에서 음량 보정값을 읽는다(헤더만 읽는다).
    func loadLoudness(from url: URL, track: Track, sourceID: String) {
        loudnessMeasuring = false
        guard LoudnessNormalizer.isOn else { loudnessRawDB = nil; return }
        // 태그 → 전에 직접 잰 값 → (받아 둔 파일이면) 지금 재서 곧 적용
        if let g = LoudnessNormalizer.rawGain(tags: FlacTags.read(from: url), mode: LoudnessNormalizer.mode) {
            loudnessRawDB = g; return
        }
        if let g = LoudnessStore.shared.value(path: track.path) { loudnessRawDB = g; return }
        loudnessRawDB = nil
        guard LoudnessNormalizer.measureUntagged,
              TrackCache.shared.hasCopy(sourceID: sourceID, path: track.path) || registry.source(for: sourceID)?.kind == .localFolder,
              !DSDDoPDecoder.supportedExtensions.contains(url.pathExtension.lowercased()) else { return }
        loudnessMeasuring = true
        let trackID = track.id, path = track.path
        Task.detached(priority: .utility) { [weak self] in
            guard let lufs = LoudnessAnalyzer.analyze(url: url) else {
                await MainActor.run { self?.loudnessMeasuring = false }
                return
            }
            let raw = max(-30, min(30, -18 - lufs))
            LoudnessStore.shared.set(raw, path: path)
            await MainActor.run {
                guard let self else { return }
                self.loudnessMeasuring = false
                guard self.currentTrack?.id == trackID else { return }
                self.loudnessRawDB = raw
                self.player?.volume = Float(self.effectiveVolume)
            }
        }
    }
    /// 태그가 없어 지금 음량을 재는 중
    @Published private(set) var loudnessMeasuring = false

    /// True when the hardware isn't running at the track's native rate, i.e. the
    /// system is resampling (usually because the DAC doesn't support that rate).
    var isOutputRateMismatched: Bool {
        guard let output = outputSampleRate, let file = currentTrack?.sampleRate else { return false }
        return abs(output - file) > 1
    }

    /// Tracks whether the app is currently backgrounded (screen off / another
    /// app foregrounded), so the keep-alive only runs when it's actually needed.
    var isInBackground = false
    #if os(iOS)
    var backgroundPulse: DispatchSourceTimer?
    #endif
    /// Whether playback was interrupted by the system (a phone call, Siri,
    /// another audio app) while it was playing, so it can be resumed when the
    /// interruption ends — the behavior users expect from the Music app.
    var wasPlayingBeforeInterruption = false
    #if os(iOS)
    let keepAlive = BackgroundAudioKeepAlive()
    #endif

    init(registry: SourceRegistry, playlists: PlaylistManager, artwork: ArtworkStore) {
        self.registry = registry
        self.playlists = playlists
        self.artwork = artwork
        // 리모컨이 늘 닿도록 백그라운드 유지는 항상 켠다(이전에 꺼 둔 값도 무시한다).
        self.backgroundRemoteEnabled = true
        self.bitPerfectMode = UserDefaults.standard.bool(forKey: Self.bitPerfectKey)
        self.autoSampleRate = UserDefaults.standard.object(forKey: Self.autoSampleRateKey) as? Bool ?? true
        self.onlineLyrics = UserDefaults.standard.object(forKey: Self.onlineLyricsKey) as? Bool ?? true
        // On unless the user has switched it off.
        self.liveDSD = UserDefaults.standard.object(forKey: Self.liveDSDKey) as? Bool ?? true
        self.skipUnplayable = UserDefaults.standard.object(forKey: Self.skipUnplayableKey) as? Bool ?? true
        self.streamFLAC = UserDefaults.standard.object(forKey: Self.streamFLACKey) as? Bool ?? true
        #if targetEnvironment(macCatalyst)
        self.dsdOverDoP = UserDefaults.standard.object(forKey: Self.dsdOverDoPKey) as? Bool ?? false
        #else
        self.dsdOverDoP = UserDefaults.standard.object(forKey: Self.dsdOverDoPKey) as? Bool ?? true
        #endif
        super.init()
        configureAudioSession()
        observeSystemVolume()
        refreshOutputRoute()
        configureRemoteCommands()
        observeAppLifecycle()
        observeAudioSessionEvents()
    }

    // MARK: - 이어 듣기 (마지막 대기열·곡·위치 복원)

    /// 복원한 곡을 처음 재생할 때 옮겨 갈 위치
    var pendingResume: (trackID: String, time: TimeInterval)?
    private var lastSessionSave = Date.distantPast
    private static let sessionKey = "apphone.lastSession.v1"

    private struct SessionSnapshot: Codable {
        var queue: [Track]
        var index: Int
        var time: TimeInterval
    }

    /// 대기열·현재 곡·위치를 저장한다. `force` 가 아니면 10초에 한 번만(큰 대기열을 자주 인코딩하지 않도록).
    func saveSession(force: Bool = false) {
        guard let index = currentIndex, queue.indices.contains(index) else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastSessionSave) < 10 { return }
        lastSessionSave = now
        // 너무 큰 대기열은 현재 곡 앞뒤만 저장한다
        var tracks = queue
        var idx = index
        if tracks.count > 1500 {
            let lo = max(0, index - 200), hi = min(tracks.count, lo + 1500)
            tracks = Array(tracks[lo..<hi]); idx = index - lo
        }
        let snap = SessionSnapshot(queue: tracks, index: idx, time: currentTime)
        if let data = try? JSONEncoder().encode(snap) { UserDefaults.standard.set(data, forKey: Self.sessionKey) }
    }

    /// 리모트에서 넘겨받은 대기열을 다음 실행 때 `restoreLastSession()` 이 되살리도록 저장한다.
    static func storeHandoff(tracks: [Track], index: Int, time: TimeInterval) {
        guard tracks.indices.contains(index) else { return }
        var list = tracks
        var idx = index
        if list.count > 1500 {
            let lo = max(0, index - 200), hi = min(list.count, lo + 1500)
            list = Array(list[lo..<hi]); idx = index - lo
        }
        let snap = SessionSnapshot(queue: list, index: idx, time: time)
        if let data = try? JSONEncoder().encode(snap) { UserDefaults.standard.set(data, forKey: sessionKey) }
    }

    /// 앱을 켠 직후 마지막 대기열을 멈춘 상태로 되살린다(재생을 누르면 그 곡의 저장된 위치부터 이어진다).
    func restoreLastSession() {
        guard queue.isEmpty, currentIndex == nil,
              let data = UserDefaults.standard.data(forKey: Self.sessionKey),
              let snap = try? JSONDecoder().decode(SessionSnapshot.self, from: data),
              snap.queue.indices.contains(snap.index) else { return }
        queue = snap.queue
        shuffleOrder = isShuffled ? ShuffleOrder(count: queue.count) : nil
        currentIndex = snap.index
        pendingResume = (snap.queue[snap.index].id, snap.time)
        currentTime = snap.time
        DiagnosticsLog.log("session", "마지막 대기열 복원: \(snap.queue.count)곡, \(snap.index + 1)번째, \(Int(snap.time))초")
    }

    // MARK: - Public transport

    /// Replaces the queue with `tracks` and starts playback at `index`.
    /// Pass `fromPlaylist` when starting from a playlist so next/previous stay in sync.
    func play(tracks: [Track], startAt index: Int, fromPlaylist playlistID: UUID? = nil) {
        guard tracks.indices.contains(index) else { return }
        if isShuffled {
            // Shuffle stays on across new queues; play the chosen track first.
            activePlaylistID = nil
            let order = ShuffleOrder.shuffled(count: tracks.count, first: index)
            shuffleOrder = order
            queue = order.original.map { tracks[$0] }
            loadAndPlay(index: 0)
        } else {
            activePlaylistID = playlistID
            queue = tracks
            loadAndPlay(index: index)
        }
    }

    /// Cycles repeat off → all → one (Apple Music order).
    func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
        // 이미 이어 붙여 둔 다음 곡이 새 반복 모드와 맞지 않을 수 있어 다시 정한다.
        refreshGaplessNext()
        updateNowPlaying()
    }

    /// Toggles shuffle, keeping the current track playing.
    func toggleShuffle() {
        if isShuffled {
            // 지금 곡은 곡 이름이 아니라 자리로 찾는다(같은 곡이 두 번 있거나, 재생하며 곡 정보가 채워져도 어긋나지 않게)
            if let order = shuffleOrder, let restored = order.restoring(queue) {
                let place = currentIndex.flatMap { queue.indices.contains($0) ? order.original[$0] : nil }
                queue = restored
                currentIndex = place
            }
            shuffleOrder = nil
            isShuffled = false
        } else {
            activePlaylistID = nil      // detach from live playlist order
            let playing = currentIndex.flatMap { queue.indices.contains($0) ? $0 : nil }
            let order = ShuffleOrder.shuffled(count: queue.count, first: playing)
            let before = queue
            queue = order.original.map { before[$0] }
            if playing != nil { currentIndex = 0 }
            shuffleOrder = order
            isShuffled = true
        }
        queueEdited()
        updateNowPlaying()
        noteTransportEvent()
    }

    func togglePlayPause() {
        if isLoading { pausePlayback(); return }     // 불러오는 중에 누르면 멈춘다(처음부터 다시 불러오지 않는다)
        guard let player else {
            if let i = currentIndex { loadAndPlay(index: i) }
            noteTransportEvent()
            return
        }
        if player.isPlaying {
            pausePlayback()
        } else {
            resumePlayback()
        }
    }

    func resumePlayback() {
        if isLoading { return }                      // 다 불러오면 저절로 재생된다
        guard let player else {
            if let i = currentIndex { loadAndPlay(index: i) }
            noteTransportEvent()
            return
        }
        guard !player.isPlaying else { return }
        if let problem = doPPlaybackProblem() {
            errorMessage = problem
            return
        }
        player.play()
        isPlaying = true
        startTicker()
        updateNowPlaying()
        noteTransportEvent()
    }

    /// Non-nil when DSD (DoP) can't be played safely. Unless a DAC recognises the
    /// markers, DoP is just full-scale PCM noise, so it must only go to a USB DAC
    /// (not a speaker, headphones, Bluetooth, AirPlay, …) and at unity gain —
    /// below-maximum system volume corrupts the markers too.
    func doPPlaybackProblem(assumingDoP: Bool = false) -> String? {
        guard isDoPPlayback || assumingDoP else { return nil }
        if assumingDoP, !dsdOverDoP { return "설정에서 DoP 가 꺼져 있습니다(DSD 를 PCM 으로 바꿔 재생)." }
        #if targetEnvironment(macCatalyst)
        if MacOutputDevice.isUSBOutput() != true {
            return Self.doPRouteMessage
        }
        #elseif os(iOS)
        refreshOutputRoute()
        if outputRoute?.kind != .usb {
            return Self.doPRouteMessage
        }
        #endif
        if let volume = systemVolume, volume < 0.999 {
            return "DSD(DoP)는 기기 볼륨이 최대여야 합니다. 아니면 큰 잡음으로 들립니다. 볼륨을 100%로 올린 뒤 다시 재생하세요."
        }
        return nil
    }

    private static let doPRouteMessage = "DSD(DoP)는 USB DAC 로만 재생할 수 있습니다. 스피커·헤드폰·블루투스·AirPlay 로는 큰 잡음이 납니다. DAC 를 연결하고 입력을 USB 로 맞춘 뒤 다시 재생하세요."


    func pausePlayback() {
        // 아직 불러오는 중이면 그만둔다. 두면 다 불러온 뒤 저절로 재생돼, 멈춤을 눌렀거나 Apple Music 으로 넘어간 뒤에 끼어든다.
        if isLoading { cancelLoading(); return }
        defer { saveSession(force: true) }
        guard let player, player.isPlaying else { return }
        player.pause()
        isPlaying = false
        updateNowPlaying()
        noteTransportEvent()
    }

    /// Starts playback at an existing queue index.
    func play(at index: Int) {
        guard queue.indices.contains(index) else { return }
        loadAndPlay(index: index)
        noteTransportEvent()
    }

    /// Appends tracks to the current queue without interrupting playback.
    func enqueue(tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        if queue.isEmpty {
            play(tracks: tracks, startAt: 0, fromPlaylist: nil)
            return
        }
        activePlaylistID = nil
        queue.append(contentsOf: tracks)
        shuffleOrder?.append(tracks.count)
        queueEdited()
    }

    /// Inserts a track to play immediately after the current one ("Play Next").
    /// If nothing is playing, starts it right away.
    func playNext(_ track: Track) {
        guard currentIndex != nil, !queue.isEmpty else {
            play(tracks: [track], startAt: 0)
            return
        }
        activePlaylistID = nil
        let insertAt = min((currentIndex ?? -1) + 1, queue.count)
        shuffleOrder?.insert(1, after: insertAt - 1)
        queue.insert(track, at: insertAt)
        queueEdited()
        noteTransportEvent()
    }

    /// 지금 재생: 새 곡들을 지금 곡 바로 뒤에 넣고 그리로 넘어간다. 듣던 곡은 '재생한 곡'으로 남고 다시 나오지 않으며,
    /// 아직 재생하지 않은 곡들이 새 곡들 뒤에 그대로 이어진다. 셔플 중에도 이미 재생한 곡을 다시 섞어 넣지 않는다.
    func playNow(tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        guard let current = currentIndex, queue.indices.contains(current) else {
            play(tracks: tracks, startAt: 0)
            return
        }
        activePlaylistID = nil
        let edit = QueueIndex.playingNow(tracks, in: queue, current: current)
        shuffleOrder?.insert(tracks.count, after: current)
        queue = edit.queue
        loadAndPlay(index: edit.start)
    }

    /// 지금 곡 앞에 있지만 아직 듣지 않은 곡의 자리(목록 중간부터 재생했을 때)
    func unheardEarlier() -> IndexSet {
        guard let current = currentIndex, queue.indices.contains(current) else { return [] }
        return ShuffleMemory.unheard(before: current, in: queue.map(\.id), heard: history.prefix(current + 1).map(\.id))
    }

    /// 지금 곡 뒤에 남은 곡들을 이 곡들로 바꾼다(지금 곡은 그대로, `earlier` 자리의 앞쪽 곡은 뺀다).
    func replaceUpcoming(_ tracks: [Track], dropping earlier: IndexSet) {
        guard let current = currentIndex, queue.indices.contains(current) else { return }
        activePlaylistID = nil
        let known = Dictionary(queue.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })   // 읽어 둔 곡 정보를 지킨다
        let before = queue.indices.filter { $0 < current && !earlier.contains($0) }.map { queue[$0] }
        queue = before + [queue[current]] + tracks.map { known[$0.id] ?? $0 }
        currentIndex = before.count
        if isShuffled { shuffleOrder = ShuffleOrder(count: queue.count) }
        queueEdited()
        noteTransportEvent()
    }

    /// Reorders queued tracks (Queue editor), keeping the current track current.
    func moveQueue(fromOffsets source: IndexSet, toOffset destination: Int) {
        // A remote can send stale indices; ignore anything out of range instead of trapping.
        guard !source.isEmpty, source.allSatisfy({ queue.indices.contains($0) }),
              (0...queue.count).contains(destination) else { return }
        activePlaylistID = nil       // 두면 다음 곡으로 갈 때 플레이리스트 순서로 되돌아간다
        // 같은 곡이 두 번 있어도 지금 재생 중인 그 자리를 따라간다
        let places = QueueIndex.moving(Array(queue.indices), from: source, to: destination)
        let before = queue
        let current = currentIndex
        queue = places.map { before[$0] }
        shuffleOrder?.reorder(places)
        if let current { currentIndex = places.firstIndex(of: current) }
        queueEdited()
        noteTransportEvent()
    }

    /// Empties the queue and stops playback ("Clear").
    func clearQueue() {
        stop()
        shuffleOrder = nil
        isShuffled = false
    }

    // MARK: - Play history

    /// Records a track as just-played at the top of the history (deduped, capped).
    private func recordHistory(_ track: Track) {
        consecutiveSkips = 0                      // a track started, so the skipping streak is over
        history.removeAll { $0.id == track.id }
        history.insert(track, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
    }

    func removeFromHistory(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
    }

    func clearHistory() {
        history.removeAll()
    }

    /// Removes tracks at the given indices. Stops playback if the queue becomes empty.
    func removeFromQueue(at offsets: IndexSet) {
        guard !offsets.isEmpty, !queue.isEmpty else { return }
        activePlaylistID = nil

        let oldIndex = currentIndex ?? 0
        let removingCurrent = offsets.contains(oldIndex)

        var updated = queue
        for index in offsets.sorted(by: >) where updated.indices.contains(index) { updated.remove(at: index) }

        guard !updated.isEmpty else {
            stop()
            return
        }

        let removedBefore = offsets.filter { $0 < oldIndex }.count
        let newIndex = removingCurrent
            ? min(oldIndex, updated.count - 1)
            : oldIndex - removedBefore

        queue = updated
        shuffleOrder?.remove(offsets)

        if removingCurrent {
            if isPlaying || isLoading {
                loadAndPlay(index: newIndex)
            } else {
                selectTrack(at: newIndex)
            }
        } else {
            currentIndex = newIndex
            updateNowPlaying()
        }
        queueEdited()
        noteTransportEvent()
    }

    func next() {
        // 대기열의 마지막 곡에서 다음으로 가려는데 예약된 구간이 있으면, 처음으로 돌아가지 않고 예약된 쪽으로 넘어간다
        if let i = currentIndex, queue.indices.contains(i), i + 1 >= queue.count,
           repeatMode == .off, chainPendingProvider?() == true {
            pausePlayback()
            onQueueFinished?()
            return
        }
        guard let i = resolvedCurrentIndex() ?? currentIndex,
              queue.indices.contains(i) else { return }

        // 반복이 꺼져 있으면 마지막 곡에서 처음으로 돌아가지 않는다(방금 듣던 곡이 또 나온다)
        guard let nextIndex = QueueIndex.next(after: i, count: queue.count, wraps: repeatMode != .off) else {
            if repeatMode == .off { showSkipNotice("대기열의 마지막 곡입니다") }
            return
        }
        // 불러오는 중에 또 누르면 그다음 곡을 이어서 불러온다(멈춘 것으로 보면 빨리 넘길 때 재생이 끊긴다)
        if isPlaying || isLoading {
            loadAndPlay(index: nextIndex)
        } else {
            selectTrack(at: nextIndex)
        }
        noteTransportEvent()
    }

    func previous() {
        guard let i = resolvedCurrentIndex() ?? currentIndex,
              queue.indices.contains(i) else { return }

        // 첫 곡에서는 전체 반복일 때만 맨 끝 곡으로 간다. 아니면 그 앞에 듣던 Apple Music 곡으로, 그것도 없으면 이 곡의 처음으로.
        let target = QueueIndex.previous(before: i, count: queue.count, wraps: repeatMode == .all)
        if isPlaying || isLoading {
            if let target, i == 0 || currentTime <= 3 {
                loadAndPlay(index: target)
            } else if target == nil, currentTime <= 3, onPreviousAtStart?() == true {
                return
            } else {
                seek(to: 0)
            }
        } else if let target {
            selectTrack(at: target)
        } else if currentTime > 0 {
            seek(to: 0)
        }
        noteTransportEvent()
    }

    /// Sets the software output volume (0.0…1.0) and applies it to the current
    /// player. Persisted so it survives relaunch.
    func setVolume(_ newValue: Double) {
        guard !bitPerfectMode, !isDoPPlayback else { return }
        let clamped = min(max(newValue, 0), 1)
        guard clamped != volume else { return }
        volume = clamped
        player?.volume = Float(clamped)
        UserDefaults.standard.set(clamped, forKey: "outputVolume")
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        // DoP files carry DSD silence before and after the music; the track's own
        // timeline excludes it.
        let duration = max(0, player.duration - 2 * timeOffset)
        guard duration.isFinite, duration > 0 else {
            player.currentTime = 0
            currentTime = 0
            updateNowPlaying()
            return
        }
        let clamped = max(0, min(time, duration))
        guard clamped.isFinite else { return }
        player.currentTime = clamped + timeOffset
        currentTime = max(0, player.currentTime - timeOffset)
        updateNowPlaying()
        noteTransportEvent()
    }

    func stop() {
        loadTask?.cancel()
        clearPrefetch()
        tearDownPlayback(keepQueue: false)
        clearRecentlyPlayed()
        isLoading = false
        currentCatalogInfo = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        noteTransportEvent()
    }

    // MARK: - Prefetch

    /// The next queue indices that will play after the current one (with repeat-all
    /// wraparound), used to pre-download upcoming tracks.
    private func upcomingIndices() -> [Int] {
        guard let current = currentIndex, !queue.isEmpty else { return [] }
        var result: [Int] = []
        var idx = current
        while result.count < prefetchDepth {
            let nextIdx: Int
            if idx + 1 < queue.count {
                nextIdx = idx + 1
            } else if repeatMode == .all {
                nextIdx = 0
            } else {
                break
            }
            if nextIdx == current { break }   // repeat-one / single-item queue
            result.append(nextIdx)
            idx = nextIdx
        }
        return result
    }

    private func upcomingTrackIDs() -> Set<String> {
        Set(upcomingIndices().map { queue[$0].id })
    }

    /// Pre-downloads upcoming tracks to local temp files (and releases prefetched
    /// files no longer upcoming). Local sources are skipped — they're already instant.
    private func prefetchUpcoming() {
        let wanted = upcomingTrackIDs()

        for (trackID, task) in prefetchTasks where !wanted.contains(trackID) {
            task.cancel()
            prefetchTasks[trackID] = nil
        }
        for (trackID, resource) in prefetched where !wanted.contains(trackID) {
            registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
            prefetched[trackID] = nil
        }

        for (position, index) in upcomingIndices().enumerated() {
            let track = queue[index]
            guard prefetched[track.id] == nil, prefetchTasks[track.id] == nil,
                  recentlyPlayed[track.id] == nil else { continue }   // already cached
            guard let source = registry.source(for: track.sourceID, path: track.path) else { continue }
            // Never read ahead on an optical drive: ripping upcoming tracks while
            // the current one plays makes the drive seek-thrash and macOS can
            // eject the disc as unreadable. CD tracks are ripped just-in-time.
            if source.kind == .audioCD { continue }
            if source.directURL(forPath: track.path) != nil { continue }   // local: no download
            // DSD from a share streams when it starts; don't download it ahead.
            let upcomingExt = (track.path as NSString).pathExtension.lowercased()
            // 와이파이가 느리면 스트리밍 곡도 미리 받아 둔다(재생 때 스트리밍하지 않고 받은 파일로 재생)
            if !NetworkQuality.shared.preferDownloadFirst(need: Self.streamNeed(track)) {
                if liveDSD, source is ByteStreamingSource, Self.isDSDPath(track.path, ext: upcomingExt) { continue }
                // 스트리밍 가능한 FLAC 이라도 바로 다음 두 곡은 조용히 받아 둔다(와이파이가 흔들려도 끊기지 않게 하는 보험).
                // 속도가 이미 아슬아슬하면 지금 듣는 곡의 대역폭을 뺏지 않도록 하지 않고, DSD 는 파일이 커서 받아 두지 않는다.
                let aheadInsurance = position < 2 && !NetworkQuality.shared.isMarginal
                if streamFLAC, source is ByteStreamingSource, StreamedPCM.extensions.contains(upcomingExt), !aheadInsurance { continue }
            }

            // 한 번에 한 곡만 미리 받는다: 약한 와이파이에서 여러 곡이 대역폭을 나눠 쓰면
            // 지금 듣는 곡과 다음 곡이 모두 늦어진다. 한 곡이 끝나면 다음 곡을 이어서 받는다.
            if !prefetchTasks.isEmpty { break }
            prefetchTasks[track.id] = Task { [weak self] in
                let url = try? await source.fileURL(forPath: track.path)
                await MainActor.run {
                    guard let self else {
                        if let url { source.releaseTemporaryURL(url) }
                        return
                    }
                    self.prefetchTasks[track.id] = nil
                    guard let url else { return }
                    if self.upcomingTrackIDs().contains(track.id) {
                        self.prefetched[track.id] = (source.id, url)
                        self.prefetchUpcoming()     // 성공했을 때만 다음 곡으로(실패한 곡을 끝없이 다시 받지 않도록)
                    } else {
                        source.releaseTemporaryURL(url)   // no longer upcoming
                    }
                }
            }
        }
    }

    /// Apple Music 에서 파일 재생으로 넘어가기 직전에, 다음에 재생할 첫 파일을 미리 내려받아 둔다
    /// (공유 폴더 파일의 다운로드 대기를 없앤다). 로컬·CD·스트리밍 재생 파일은 건너뛴다.
    func prewarm(_ track: Track) {
        guard prefetched[track.id] == nil, prefetchTasks[track.id] == nil,
              let source = registry.source(for: track.sourceID, path: track.path),
              source.kind != .audioCD, source.directURL(forPath: track.path) == nil else { return }
        let ext = (track.path as NSString).pathExtension.lowercased()
        if !NetworkQuality.shared.preferDownloadFirst(need: Self.streamNeed(track)) {
            let streams = (liveDSD && Self.isDSDPath(track.path, ext: ext)) || (streamFLAC && StreamedPCM.extensions.contains(ext))
            if source is ByteStreamingSource, streams { wake(source, for: track); return }
        }
        prefetchTasks[track.id] = Task { [weak self] in
            let url = try? await source.fileURL(forPath: track.path)
            await MainActor.run {
                guard let self else { if let url { source.releaseTemporaryURL(url) }; return }
                self.prefetchTasks[track.id] = nil
                guard let url else { return }
                if self.prefetched[track.id] == nil { self.prefetched[track.id] = (source.id, url) }
                else { source.releaseTemporaryURL(url) }
            }
        }
    }

    /// 바로 스트리밍할 파일은 내려받지 않고 앞부분만 한 번 읽어 둔다: 쉬던 서버 디스크는 깨어나는 데 10초 가까이 걸려,
    /// 곡이 넘어간 뒤에 읽기 시작하면 그동안 소리가 비었다.
    private func wake(_ source: any FileSource, for track: Track) {
        guard let readable = source as? ArtworkReadingSource,
              wokenTrack?.id != track.id || Date().timeIntervalSince(wokenTrack?.at ?? .distantPast) > 120 else { return }
        wokenTrack = (track.id, Date())
        Task.detached(priority: .utility) {
            let started = ProcessInfo.processInfo.systemUptime
            let data = try? await readable.readArtworkBytes(path: track.path, offset: 0, length: 4 * 1024 * 1024)
            DiagnosticsLog.log("stream", String(format: "다음 파일 미리 읽기 %.1f초%@", ProcessInfo.processInfo.systemUptime - started, data == nil ? " (실패)" : ""))
        }
    }
    private var wokenTrack: (id: String, at: Date)?

    /// Cancels in-flight prefetches and releases every prefetched temp file.
    private func clearPrefetch() {
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks.removeAll()
        for resource in prefetched.values {
            registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
        }
        prefetched.removeAll()
    }

    private func noteTransportEvent() {
        transportEventID += 1
    }

    /// Advances when the current track finishes playing, honoring the repeat mode.
    private func advanceAfterPlaybackEnded() {
        switch repeatMode {
        case .one:
            if let i = currentIndex, queue.indices.contains(i) {
                loadAndPlay(index: i)            // replay the same track
            }
        case .all:
            if queue.count <= 1 {
                if let i = currentIndex { loadAndPlay(index: i) }
            } else {
                next()                            // wraps to the start at the end
            }
        case .off:
            let current = resolvedCurrentIndex() ?? currentIndex
            if let current, current + 1 < queue.count {
                loadAndPlay(index: current + 1)
            } else {
                // End of queue: stop advancing but keep the queue and selection.
                isPlaying = false
                ticker?.cancel()
                updateNowPlaying()
                onQueueFinished?()
            }
        }
    }

    // MARK: - Loading

    /// Keeps the queue aligned with the active playlist and returns the current index.
    private func resolvedCurrentIndex() -> Int? {
        guard let playlistID = activePlaylistID,
              let playlist = playlists.playlist(for: playlistID) else {
            return currentIndex
        }

        let tracks = playlist.tracks
        guard !tracks.isEmpty else {
            Task { @MainActor [weak self] in self?.stop() }
            return nil
        }

        let playingID = currentTrack?.id
        queue = tracks

        let resolved: Int
        if let playingID, let index = tracks.firstIndex(where: { $0.id == playingID }) {
            resolved = index
        } else if let i = currentIndex, tracks.indices.contains(i) {
            resolved = i
        } else {
            resolved = 0
        }

        currentIndex = resolved
        return resolved
    }

    func loadAndPlay(index: Int) {
        guard queue.indices.contains(index) else { return }
        // A double-click (or double-tap) sends the same request twice within a fraction of a
        // second; restarting the track that just began only makes a second gap and a second load.
        let now = ProcessInfo.processInfo.systemUptime
        let id = queue[index].id
        if let last = lastPlayRequest, last.id == id, now - last.time < 0.6 {
            DiagnosticsLog.log("play", "ignored a repeated request for \"\(queue[index].title)\"")
            return
        }
        lastPlayRequest = (id, now)
        loadTask?.cancel()
        tearDownPlayback(keepQueue: true)
        currentIndex = index
        currentCatalogInfo = nil   // resolved fresh for the new track
        let track = queue[index]
        isLoading = true
        errorMessage = nil
        lastStreamFailure = nil
        DiagnosticsLog.log("play", "load \"\(track.title)\" [\((track.path as NSString).pathExtension.lowercased())] source \(track.sourceID)")

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                // 받아 둔 곡이면 원래 곡의 서버 정보로 재생한다 — 서버가 안 닿아 다른 소스로 바뀌면 캐시를 못 찾기 때문
                let cachedHere = TrackCache.shared.lookup(sourceID: track.sourceID, path: track.path, expectedSize: nil) != nil
                let resolved = (cachedHere ? self.registry.source(for: track.sourceID) : nil)
                    ?? self.registry.source(for: track.sourceID, path: track.path)
                guard let source = resolved else {
                    // A folder you added (external drive, iCloud…) vs a server: say which.
                    throw track.sourceID.hasPrefix("local:") ? FileSourceError.folderUnavailable
                                                             : FileSourceError.notConnected
                }
                // Instant DSD from a network share: play straight from ranged reads, with no
                // download first (a cached or prefetched copy is used as before).
                let streamExt = (track.path as NSString).pathExtension.lowercased()
                // Skipping through tracks quickly: let the last one win before any engine,
                // decoder or network read is set up for the ones in between.
                if source is ByteStreamingSource,
                   (self.streamFLAC && StreamedPCM.extensions.contains(streamExt)) || (self.liveDSD && Self.isDSDPath(track.path, ext: streamExt)) {
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                // 와이파이가 느리면(또는 설정이 '항상 받은 뒤 재생') 스트리밍하지 않고 먼저 받는다
                let slowNet = NetworkQuality.shared.preferDownloadFirst(need: Self.streamNeed(track))
                if slowNet, source is ByteStreamingSource,
                   (self.streamFLAC && StreamedPCM.extensions.contains(streamExt)) || (self.liveDSD && Self.isDSDPath(track.path, ext: streamExt)),
                   self.prefetched[track.id] == nil, self.recentlyPlayed[track.id] == nil,
                   TrackCache.shared.lookup(sourceID: track.sourceID, path: track.path) == nil {
                    self.loadingDetail = "와이파이가 느려 먼저 받는 중…"
                    DiagnosticsLog.log("play", "slow network: downloading \"\(track.title)\" before playing")
                }
                if !slowNet, self.liveDSD, let streaming = source as? ByteStreamingSource,
                   Self.isDSDPath(track.path, ext: streamExt),
                   self.prefetched[track.id] == nil, self.recentlyPlayed[track.id] == nil {
                    if await self.startStreamedDSD(source: source, streaming: streaming, track: track) { return }
                    try Task.checkCancellation()
                }

                // FLAC / WAV / AIFF from a share plays from ranged reads, with no download first.
                if !slowNet, self.streamFLAC, let streaming = source as? ByteStreamingSource,
                   StreamedPCM.extensions.contains(streamExt),
                   self.prefetched[track.id] == nil, self.recentlyPlayed[track.id] == nil {
                    if await self.startStreamedFLAC(source: source, streaming: streaming, track: track) { return }
                    try Task.checkCancellation()
                }

                // Use a pre-downloaded copy if we prefetched this track; otherwise
                // fetch it now (downloading from SMB).
                let sourceURL: URL
                if let prefetchedResource = self.prefetched[track.id] {
                    self.prefetched[track.id] = nil   // ownership transfers to playback
                    sourceURL = prefetchedResource.url
                } else if let cached = self.takeRecentlyPlayed(track.id) {
                    sourceURL = cached.url             // replayed from cache — no re-download
                } else {
                    let downloadStart = ProcessInfo.processInfo.systemUptime
                    DiagnosticsLog.log("download", "fetching \"\(track.title)\" from \(track.sourceID)" + (self.lastStreamFailure.map { " (stream unavailable: \($0))" } ?? ""))
                    sourceURL = try await source.fileURL(forPath: track.path)
                    let size = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path))?[.size] as? Int64
                    DiagnosticsLog.log("download", "fetched \"\(track.title)\" " + (size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) + " " } ?? "")
                                       + "in \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - downloadStart)) s")
                }
                try Task.checkCancellation()
                if Task.isCancelled { source.releaseTemporaryURL(sourceURL); return }

                // Decode formats Core Audio can't play natively (e.g. Ogg/Opus)
                // to a temporary PCM file off the main thread.
                let ext = (track.path as NSString).pathExtension.lowercased()

                // A FLAC / WAV / AIFF on this device (e.g. an external drive) plays with the
                // built-in decoder too: it rides out a drive that stalls, and joins tracks
                // without a gap. A file the decoder can't open falls through to Core Audio.
                if self.streamFLAC, StreamedPCM.extensions.contains(ext),
                   source.directURL(forPath: track.path) != nil,
                   // Opening reads the file's header off the main thread: an external drive may have to spin up.
                   let decoder = try? await Self.blocking({
                       try StreamedPCM.open(source: try FileByteSource(url: sourceURL), fileExtension: ext)
                   }),
                   let backend = await self.makeLivePCM(decoder: decoder, ext: ext) {
                    if Task.isCancelled { backend.stop() }
                    try Task.checkCancellation()
                    self.beginLiveDSD(backend, sourceURL: sourceURL, track: track, sourceID: source.id)
                    return
                }

                // Instant DSD: play it while converting, with no temporary file.
                if self.liveDSD,
                   DSDDoPDecoder.supportedExtensions.contains(ext) || ext == SACDVirtualPath.trackExtension {
                    let mode: DSDOutputMode = self.doPPlaybackProblem(assumingDoP: true) == nil ? .dop : .pcm
                    if let backend = await self.makeLiveDSD(sourceURL: sourceURL, mode: mode) {
                        if Task.isCancelled { backend.stop() }
                        try Task.checkCancellation()
                        self.beginLiveDSD(backend, sourceURL: sourceURL, track: track, sourceID: source.id)
                        return
                    }
                    // Couldn't start live (e.g. the output can't carry it): convert instead.
                }

                DiagnosticsLog.log("play", "decoding \"\(track.title)\" [\(ext)] with Core Audio")
                let playable: PlayableAudio
                do {
                    // DSD goes out as DoP only to a USB DAC at full volume;
                    // anywhere else it's converted to PCM (safe on any output).
                    let dsdMode: DSDOutputMode = self.doPPlaybackProblem(assumingDoP: true) == nil ? .dop : .pcm
                    let isDSD = DSDDoPDecoder.supportedExtensions.contains(ext) || ext == SACDVirtualPath.trackExtension
                    if isDSD { self.loadingDetail = "Converting DSD…" }
                    playable = try await AudioDecoderRegistry.shared.prepare(sourceURL: sourceURL, fileExtension: ext,
                                                                              dsdMode: dsdMode) { [weak self] fraction in
                        let percent = Int(fraction * 100)
                        Task { @MainActor in self?.loadingDetail = "Converting DSD… \(percent)%" }
                    }
                } catch {
                    source.releaseTemporaryURL(sourceURL)
                    throw error
                }
                try Task.checkCancellation()
                if Task.isCancelled { playable.cleanup(); source.releaseTemporaryURL(sourceURL); return }
                await self.startPlayback(playable: playable, sourceURL: sourceURL, track: track, sourceID: source.id, autoPlay: true)
            } catch is CancellationError {
                // ignored
            } catch {
                if Task.isCancelled { return }     // 그만둔 곡의 읽기 오류로 다음 곡을 건너뛰거나 다시 시작하지 않는다
                // 공유 서버가 안 닿아서 실패했고 같은 구조의 다른 서버가 있으면, 그쪽으로 한 번 다시 시도한다.
                if self.alternateRetryTrackID != track.id, self.registry.markUnreachableIfAlternativeExists(track.sourceID) {
                    self.alternateRetryTrackID = track.id
                    // 읽기가 바로 실패하면(공유 폴더가 없음 등) 0.6초 안에 다시 오므로 '두 번 누름'으로 무시되어 불러오는 중에 갇혔다
                    self.lastPlayRequest = nil
                    self.loadAndPlay(index: index)
                    return
                }
                self.failedToLoad(SMBFileSource.userFacingMessage(for: error),
                                  trackIndex: index)
            }
        }
    }

    /// 지금 재생 중인 곡을 실제로 읽는 소스(서버가 안 닿아 대체됐으면 원래 곡의 소스와 다르다)
    private(set) var playingSourceID: String?

    /// 다른 서버로 다시 시도한 곡(같은 곡을 되풀이해 시도하지 않게)
    private var alternateRetryTrackID: String?

    /// A track couldn't be opened. Either skip to the next one (with a short note) or, when
    /// skipping is off, there is nothing left to try, or every track in the queue has failed in a
    /// row, stop and say why.
    private func failedToLoad(_ message: String, trackIndex: Int) {
        isLoading = false
        lastPlayRequest = nil        // 이어서 여는 곡이 같은 곡이어도 '두 번 누름'으로 무시하지 않는다
        DiagnosticsLog.log("error", message)
        let title = queue.indices.contains(trackIndex) ? queue[trackIndex].title : "곡"
        if queue.indices.contains(trackIndex), onTrackUnplayable?(queue[trackIndex]) == true { return }
        switch UnplayableStep.after(index: trackIndex, count: queue.count, skips: consecutiveSkips, skipping: skipUnplayable,
                                    repeatsAll: repeatMode == .all, repeatsOne: repeatMode == .one,
                                    chainPending: chainPendingProvider?() == true) {
        case .track(let next):
            consecutiveSkips += 1
            DiagnosticsLog.log("skip", "skipping \"\(title)\"; next is #\(next + 1)")
            showSkipNotice("열 수 없는 곡을 건너뜀: \(title)")
            loadAndPlay(index: next)
        case .chain:
            consecutiveSkips = 0
            DiagnosticsLog.log("skip", "skipping \"\(title)\"; moving on to the chained run")
            showSkipNotice("열 수 없는 곡을 건너뜀: \(title)")
            isPlaying = false
            onQueueFinished?()
        case .stop:
            let streak = consecutiveSkips
            consecutiveSkips = 0
            errorMessage = streak > 0 ? "\(streak + 1)곡을 잇달아 열 수 없어 재생을 멈췄습니다. 마지막 이유: \(message)" : message
        }
    }

    private func showSkipNotice(_ text: String) {
        skipNotice = text
        skipNoticeTask?.cancel()
        skipNoticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if !Task.isCancelled { self?.skipNotice = nil }
        }
    }

    /// 지금 곡이 실제로 소리를 낸 적이 있는지(골라 두기만 했거나 불러오다 만 곡은 아니다)
    var currentWasPlayed: Bool { player != nil && !isLoading }

    /// Gives up on a track that is still being fetched (e.g. the server can't be reached
    /// from this network). The queue and the selected track stay as they are.
    func cancelLoading() {
        guard isLoading else { return }
        DiagnosticsLog.log("play", "loading cancelled by the user")
        loadTask?.cancel()
        loadTask = nil
        clearPrefetch()
        isLoading = false
        loadingDetail = nil
        errorMessage = nil
        lastPlayRequest = nil        // 곧바로 다시 재생을 눌러도 '두 번 누름'으로 무시하지 않는다
        updateNowPlaying()
        noteTransportEvent()
    }

    /// Stops the active player without clearing the queue or current index.
    private func tearDownPlayback(keepQueue: Bool) {
        gaplessTask?.cancel()
        gaplessTask = nil
        gaplessNext = nil
        gaplessHandled = 0
        gaplessEpoch = 0
        player?.stop()
        player?.detach()
        player = nil
        dopLabel = nil
        dsdPCMLabel = nil
        rateReduction = nil
        timeOffset = 0
        ticker?.cancel()
        cleanupTemp()
        isPlaying = false
        currentTime = 0
        duration = 0
        if !keepQueue {
            currentIndex = nil
            activePlaylistID = nil
            queue = []
            shuffleOrder = isShuffled ? ShuffleOrder(count: 0) : nil
            // Fully stopped: let audio-CD detection resume touching the drive.
            registry.setCDWatchSuspended(false)
        }
    }

    /// Moves the playhead to another queue entry without starting playback.
    private func selectTrack(at index: Int) {
        guard queue.indices.contains(index) else { return }
        loadTask?.cancel()
        tearDownPlayback(keepQueue: true)
        currentIndex = index
        currentCatalogInfo = nil
        isLoading = false
        updateNowPlaying()
    }

    private func startPlayback(playable: PlayableAudio, sourceURL: URL, track: Track, sourceID: String, autoPlay: Bool = true) async {
        cleanupTemp()
        let isCD = registry.source(for: sourceID)?.kind == .audioCD
        // 유지용 무음 재생이 mixWithOthers 로 남겨 둔 세션을, 실제 재생 전에 배타 카테고리로 되돌린다
        configureAudioSession()
        // Suspend the audio-CD detection poll BEFORE we touch the disc (the
        // header read below, then streaming): probing the drive concurrently
        // with reads ejects the disc.
        if isCD { registry.setCDWatchSuspended(true) }
        do {
            // Match the hardware (USB DAC) to the file's native sample rate so the
            // system performs no resampling — bit-perfect output for the amp.
            // (The header read and the session calls run off the main thread: an external
            // drive may still be waking up, and a USB DAC may be switching rate.)
            if let format = await Self.nativeFormat(of: playable.url) {
                await applyPreferredHardwareRateAsync(format.rate, channels: format.channels)
            }
            guard !Task.isCancelled else {
                playable.cleanup()
                registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
                return
            }

            // DSD arrives as DoP inside 24-bit PCM: refuse to start it where the
            // system volume would corrupt the stream (loud noise).
            dopLabel = playable.isDoP ? (playable.dsdLabel ?? Self.dsdLabel(forDoPFileAt: playable.url)) : nil
            dsdPCMLabel = playable.isDoP ? nil : playable.dsdLabel
            timeOffset = playable.isDoP ? DSDDoPDecoder.silenceSeconds : 0
            if let problem = doPPlaybackProblem() {
                dopLabel = nil
                playable.cleanup()
                registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
                isLoading = false
                errorMessage = problem
                return
            }

            let newPlayer: AVAudioPlayer
            do {
                newPlayer = try AVAudioPlayer(contentsOf: playable.url)
            } catch {
                DiagnosticsLog.log("play", "Core Audio refused the file: \(error.localizedDescription)")
                // Core Audio refused the file (e.g. an unusual WAV header it won't open):
                // try our own FLAC / WAV / AIFF decoder on the local copy before giving up.
                if !playable.isDoP, let backend = await makeLivePCM(fileURL: playable.url) {
                    guard !Task.isCancelled else {
                        backend.stop()
                        playable.cleanup()
                        registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
                        return
                    }
                    beginLiveDSD(backend, sourceURL: sourceURL, track: track, sourceID: sourceID)
                    return
                }
                throw error
            }
            newPlayer.delegate = self
            loadLoudness(from: playable.url, track: track, sourceID: sourceID)
            newPlayer.volume = Float(effectiveVolume)
            newPlayer.enableRate = false // no time-stretch/rate resampling in the path
            newPlayer.prepareToPlay()
            player = newPlayer
            duration = max(0, newPlayer.duration - 2 * timeOffset)
            currentTime = 0
            if let resume = pendingResume, resume.trackID == track.id {
                pendingResume = nil
                if resume.time > 1, resume.time < duration - 2 {
                    newPlayer.currentTime = resume.time + timeOffset
                    currentTime = resume.time
                }
            }
            isLoading = false
            playingSourceID = sourceID
            activeResource = (sourceID, sourceURL, playable.temporaryURL, track.id)
            if autoPlay {
                if newPlayer.play() {
                    isPlaying = true
                    startTicker()
                } else {
                    // The output refused (a USB DAC still switching rate or mode). Retry off the
                    // main thread; the rest of the setup continues meanwhile.
                    isPlaying = false
                    retryStartOutput(newPlayer, playable: playable, sourceID: sourceID, sourceURL: sourceURL)
                }
            } else {
                isPlaying = false
            }
            recordHistory(track)
            playlists.recordPlayed(track)
            refreshOutputSampleRateSoon()
            // A DoP file's rate is its PCM carrier (e.g. 352.8 kHz for DSD128), which is
            // what the hardware must match; AVAudioPlayer's own `format` can report a
            // different (capped) processing rate, which made the rate check cry wolf.
            var trackRate = newPlayer.format.sampleRate
            if playable.isDoP, let carrier = (try? AVAudioFile(forReading: playable.url))?.fileFormat.sampleRate,
               carrier > 0 {
                trackRate = carrier
            }
            updateTrackSampleRate(trackID: track.id, sampleRate: trackRate)
            updateNowPlaying()
            // Audio CDs carry no embedded tags, and reading the file for tags
            // would seek against AVAudioPlayer streaming the same track off the
            // disc. Instead pull album/artist/titles from the MusicBrainz disc
            // lookup (network only, no disc read).
            if isCD {
                #if targetEnvironment(macCatalyst)
                loadCDMetadata(trackID: track.id, sourceID: sourceID)
                #endif
            } else {
                // DSD tags live in the source file (the converted WAV has none).
                let isDSD = DSDDoPDecoder.supportedExtensions.contains(sourceURL.pathExtension.lowercased())
                loadMetadata(for: isDSD ? sourceURL : playable.url, trackID: track.id)
            }
            prefetchUpcoming()   // get the next track(s) ready while this one plays
        } catch {
            playable.cleanup()
            registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
            failedToLoad("'\(track.title)' 을(를) 재생하지 못했습니다: \(error.localizedDescription)"
                         + (lastStreamFailure.map { " (바로 재생 실패: \($0))" } ?? ""),
                         trackIndex: queueIndexOfPlaying(track.id) ?? currentIndex ?? 0)
        }
    }

    /// Lyrics from a Vorbis-style tag map.
    private static func embeddedLyrics(in tags: [String: String]) -> String? {
        ["LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS"].compactMap { tags[$0] }.first { !$0.isEmpty }
    }

    /// Plays a local FLAC / WAV / AIFF with our own decoder on the live engine.
    private func makeLivePCM(fileURL: URL) async -> DSDLivePlayback? {
        let ext = fileURL.pathExtension.lowercased()
        guard StreamedPCM.extensions.contains(ext),
              let source = try? FileByteSource(url: fileURL),
              let decoder = try? StreamedPCM.open(source: source, fileExtension: ext) else { return nil }
        return await makeLivePCM(decoder: decoder, ext: ext)
    }

    /// The live engine for an already-open decoder; the session's rate change happens off the main thread.
    private func makeLivePCM(decoder: StreamedPCMDecoder, ext: String) async -> DSDLivePlayback? {
        await applyPreferredHardwareRateAsync(Double(decoder.sampleRate), channels: 2)
        return buildLivePCM(decoder: decoder, ext: ext)
    }

    /// Engine setup once the hardware rate has been requested.
    private func buildLivePCM(decoder: StreamedPCMDecoder, ext: String) -> DSDLivePlayback? {
        let rate = Double(decoder.sampleRate)
        let pcm = PCMSource(sampleRate: rate, durationSeconds: decoder.durationSeconds,
                            label: StreamedPCM.label(forExtension: ext),
                            next: { try decoder.nextSamples() },
                            seek: { try decoder.seek(toSeconds: $0) })
        guard let backend = try? preparedPCMBackend(pcm) else { return nil }
        return backend
    }

    /// Builds and starts the live engine for `pcm`. The output rate the file is reduced to comes from the session, which can
    /// still report an older value while a USB DAC has already switched; once the engine is running its own rate is the
    /// truth, so if it turns out to be as fast as the file the engine is rebuilt without the reduction (bit-perfect).
    private func preparedPCMBackend(_ pcm: PCMSource) throws -> DSDLivePlayback {
        var backend = DSDLivePlayback(pcm: pcm, hardwareRate: outputSampleRate)
        do {
            try backend.prepare()
        } catch DSDLiveError.hardwareFaster(let rate) {
            DiagnosticsLog.log("rate", "session said \(outputSampleRate.map { String(Int($0)) } ?? "unknown") Hz but the output runs at \(Int(rate)) Hz — playing at the file's full rate")
            outputSampleRate = rate
            backend.stop()
            backend = DSDLivePlayback(pcm: pcm, hardwareRate: rate)
            do { try backend.prepare() } catch { backend.stop(); throw error }
        } catch {
            backend.stop()
            throw error
        }
        return backend
    }

    /// A file's native sample rate and channel count, read off the main thread.
    private nonisolated static func nativeFormat(of url: URL) async -> (rate: Double, channels: Int)? {
        await withCheckedContinuation { (done: CheckedContinuation<(rate: Double, channels: Int)?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let file = try? AVAudioFile(forReading: url) else { done.resume(returning: nil); return }
                done.resume(returning: (file.fileFormat.sampleRate, Int(file.fileFormat.channelCount)))
            }
        }
    }

    /// Asks the output hardware to run at `rate` (and `channels`), verifying that it did. The
    /// AVAudioSession calls run on the audio-session queue so the main thread
    /// never waits on a USB DAC switching rate.
    private func applyPreferredHardwareRateAsync(_ rate: Double, channels: Int) async {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        // The background keep-alive is a silent 44.1 kHz stream; left running it would pin the
        // hardware to that rate (and block re-activation). It stops on the same serial queue.
        keepAlive.stop()
        // Another app's session (e.g. Apple Music, just paused) can keep the hardware at its own rate
        // for a while, so one request isn't always enough: ask again a few times, briefly apart,
        // before giving up (the live engine then has to reduce the file to the device's rate).
        for attempt in 0..<Self.rateRequestAttempts {
            let reached = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                AudioSessionQueue.queue.async {
                    Self.setSessionRate(rate, channels: channels)
                    done.resume(returning: abs(AVAudioSession.sharedInstance().sampleRate - rate) <= 1)
                }
            }
            if reached || Task.isCancelled { break }
            if attempt + 1 < Self.rateRequestAttempts {
                DiagnosticsLog.log("rate", "output still at \(Int(AVAudioSession.sharedInstance().sampleRate)) Hz, asked for \(Int(rate)) — asking again (\(attempt + 2)/\(Self.rateRequestAttempts))")
                try? await Task.sleep(nanoseconds: Self.rateRequestRetryDelay)
            }
        }
        #elseif targetEnvironment(macCatalyst)
        // Core Audio applies the device's new rate asynchronously and `match` polls for it,
        // so it runs off the main thread.
        let matchRate = autoSampleRate
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                if matchRate { _ = MacOutputDevice.match(trackRate: rate) }
                // A bigger I/O buffer keeps a USB DAC (especially behind the system's
                // sample-rate conversion, e.g. 192 → 96 kHz) from ticking.
                if let frames = MacOutputDevice.raiseBufferSize() {
                    DiagnosticsLog.log("rate", "output buffer \(frames) frames")
                }
                done.resume()
            }
        }
        #endif
        finishHardwareRateRequest(rate)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private nonisolated static func setSessionRate(_ rate: Double, channels: Int) {
        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredSampleRate(rate)
        if channels > 0 {
            try? session.setPreferredOutputNumberOfChannels(min(channels, session.maximumOutputNumberOfChannels))
        }
        try? session.setActive(true)
        // The rate change is applied when the route is reconfigured, so verify it.
        // If the hardware didn't follow (e.g. a USB DAC still at the previous
        // track's rate), re-activate the session — no player is running at this
        // point — and ask again.
        if abs(session.sampleRate - rate) > 1 {
            try? session.setActive(false)
            try? session.setPreferredSampleRate(rate)
            try? session.setActive(true)
        }
    }
    #endif

    /// How many times the output rate is requested before the file is reduced to whatever the device runs at.
    private static let rateRequestAttempts = 5
    private static let rateRequestRetryDelay: UInt64 = 350_000_000

    private func finishHardwareRateRequest(_ rate: Double) {
        refreshOutputSampleRate()
        DiagnosticsLog.log("rate", "asked for \(Int(rate)) Hz; output is \(outputSampleRate.map { String(Int($0)) } ?? "unknown") Hz")
    }

    // MARK: - Starting output

    /// Second attempt at starting `newPlayer`: re-activates the audio session on the session
    /// queue, waits briefly without blocking the main thread, and plays again. If that fails
    /// too, says why.
    private func retryStartOutput(_ newPlayer: AVAudioPlayer, playable: PlayableAudio,
                                  sourceID: String, sourceURL: URL) {
        Task { @MainActor [weak self] in
            #if os(iOS) && !targetEnvironment(macCatalyst)
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                AudioSessionQueue.queue.async {
                    let session = AVAudioSession.sharedInstance()
                    try? session.setActive(false)
                    try? session.setActive(true)
                    done.resume()
                }
            }
            #endif
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, self.player === newPlayer else { return }   // the user moved on
            newPlayer.prepareToPlay()
            if newPlayer.play() {
                self.isPlaying = true
                self.startTicker()
                return
            }
            // Couldn't get sound out even after re-activating the session: say why.
            self.player = nil
            self.isPlaying = false
            playable.cleanup()
            self.activeResource = nil
            self.registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL)
            self.errorMessage = "소리 출력이 시작되지 않았습니다. \(self.outputDiagnostics()) DAC 를 다시 연결하거나 출력을 바꾼 뒤 다시 재생하세요."
        }
    }

    /// "(Output: SACD 30n, USB, 44100 Hz.)" for error messages.
    private func outputDiagnostics() -> String {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs.first.map { "\($0.portName) (\($0.portType.rawValue))" } ?? "없음"
        return "(출력: \(route), \(Int(session.sampleRate)) Hz.)"
        #else
        return ""
        #endif
    }

    // MARK: - Live DSD

    /// Opens a DSD source and brings up the live engine; nil if it can't be played live.
    private func makeLiveDSD(sourceURL: URL, mode: DSDOutputMode) async -> DSDLivePlayback? {
        let reader: DSDStreamReader
        do {
            reader = try await Task.detached(priority: .userInitiated) {
                try DSDDoPDecoder.makeReader(sourceURL: sourceURL)
            }.value
        } catch {
            return nil
        }
        return await makeLiveDSD(reader: reader, mode: mode)
    }

    private func makeLiveDSD(reader: DSDStreamReader, mode: DSDOutputMode) async -> DSDLivePlayback? {
        guard let plan = try? DSDDoPDecoder.plan(for: reader, mode: mode) else { return nil }
        await applyPreferredHardwareRateAsync(Double(plan.outputRate), channels: 2)
        let backend = DSDLivePlayback(reader: reader, plan: plan)
        do {
            try backend.prepare()
        } catch {
            backend.stop()
            // DoP needs the hardware to run at the carrier rate (e.g. 176.4 kHz for DSD64). If the
            // output refused it, play the same file as ordinary PCM instead of giving up.
            if mode == .dop {
                DiagnosticsLog.log("play", "DoP not possible on this output (\(error.localizedDescription)); falling back to PCM")
                return await makeLiveDSD(reader: reader, mode: .pcm)
            }
            return nil
        }
        return backend
    }

    /// 이 곡을 스트리밍하려면 필요한 속도(바이트/초) 추정
    private static func streamNeed(_ track: Track) -> Double {
        let ext = (track.path as NSString).pathExtension.lowercased()
        return NetworkQuality.streamNeed(isDSD: isDSDPath(track.path, ext: ext), sampleRate: track.sampleRate, bitDepth: track.bitDepth)
    }

    /// DSF / DFF or an SACD image track.
    private static func isDSDPath(_ path: String, ext: String) -> Bool {
        DSDDoPDecoder.supportedExtensions.contains(ext) || ext == SACDVirtualPath.trackExtension
    }

    /// Starts a DSD track straight from a share's ranged reads. False if it can't
    /// (the caller then downloads the file as before).
    private func startStreamedDSD(source: any FileSource, streaming: ByteStreamingSource, track: Track) async -> Bool {
        configureAudioSession()   // 유지용 무음 재생이 남긴 mixWithOthers 세션을 배타 카테고리로 되돌린다
        let ext = (track.path as NSString).pathExtension.lowercased()
        let mode: DSDOutputMode = doPPlaybackProblem(assumingDoP: true) == nil ? .dop : .pcm
        let reader: DSDStreamReader
        var tags: [String: String] = [:]
        var hybridStream: HybridByteSource?
        do {
            if let virtual = SACDVirtualPath.split(track.path) {
                let stream = try await streaming.openByteStream(forPath: virtual.image)
                reader = try await Self.blocking {
                    try SACDTrackReader(source: SACDByteSectorSource(source: stream), trackNumber: virtual.track)
                }
            } else {
                let raw = try await openCachedOrStream(source: source, streaming: streaming, path: track.path)
                let stream = hybrid(raw, source: source, track: track)
                hybridStream = stream as? HybridByteSource
                tags = (try? await Self.blocking {
                    DSDTags.read(from: stream, fileExtension: ext)
                }) ?? [:]
                reader = try await Self.blocking {
                    try DSDDoPDecoder.makeReader(stream: stream, fileExtension: ext)
                }
            }
        } catch {
            return false
        }
        guard !Task.isCancelled, let backend = await makeLiveDSD(reader: reader, mode: mode) else { return false }
        // Preparing the engine waits on the DAC's rate change; the user may have moved on meanwhile.
        guard !Task.isCancelled else { backend.stop(); return false }
        backend.onDry = { [weak hybridStream] _ in hybridStream?.requestLocalCopy() }
        beginLiveDSD(backend, sourceURL: nil, track: track, sourceID: source.id)
        if !tags.isEmpty { applyStreamedTags(tags, trackID: track.id) }
        loadStreamedMetadata(trackID: track.id, picture: nil, lyrics: nil, source: source, streaming: streaming,
                             folderPath: SACDVirtualPath.split(track.path)?.image ?? track.path)
        return true
    }

    /// 서버에서 읽는 스트림이면, 소리가 끊길 때 곡 전체를 받아 로컬 파일로 바꿀 수 있게 감싼다. 이미 로컬이면 그대로 둔다.
    private func hybrid(_ stream: ByteSource, source: any FileSource, track: Track) -> ByteSource {
        guard !(stream is FileByteSource), source is SMBFileSource else { return stream }
        let h = HybridByteSource(remote: stream)
        let id = source.id, path = track.path, title = track.title
        h.fetch = {
            DiagnosticsLog.log("stream", "dropout: downloading \"\(title)\" to finish from a local copy")
            return try? await source.fileURL(forPath: path)
        }
        h.onSwitched = { DiagnosticsLog.log("stream", "\"\(title)\" now plays from the local copy (\(id))") }
        return h
    }

    /// Runs blocking work (network reads that wait on a semaphore) on its own thread.
    /// Swift's cooperative pool has few threads; several of these waiting at once —
    /// easy when skipping tracks quickly — would starve the reads they wait for.
    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    /// Starts a FLAC / WAV / AIFF file straight from a share's ranged reads. False if it
    /// can't (the caller then downloads the file as before).
    private func startStreamedFLAC(source: any FileSource, streaming: ByteStreamingSource, track: Track) async -> Bool {
        configureAudioSession()   // 유지용 무음 재생이 남긴 mixWithOthers 세션을 배타 카테고리로 되돌린다
        let decoder: StreamedPCMDecoder
        var hybridStream: HybridByteSource?
        let ext = (track.path as NSString).pathExtension.lowercased()
        let openStart = ProcessInfo.processInfo.systemUptime
        DiagnosticsLog.log("stream", "opening \(ext) stream for \"\(track.title)\"")
        do {
            let raw = try await openCachedOrStream(source: source, streaming: streaming, path: track.path)
            let stream = hybrid(raw, source: source, track: track)
            hybridStream = stream as? HybridByteSource
            decoder = try await Self.blocking {
                try StreamedPCM.open(source: stream, fileExtension: ext)
            }
        } catch {
            lastStreamFailure = error.localizedDescription      // shown if the download path fails too
            DiagnosticsLog.log("stream", "\(ext) stream could not start: \(error.localizedDescription)")
            return false
        }
        DiagnosticsLog.log("stream", "\(ext) opened in \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - openStart)) s: \(Int(decoder.sampleRate)) Hz, \(Int(decoder.durationSeconds)) s")
        guard !Task.isCancelled else {
            DiagnosticsLog.log("stream", "\(ext) stream cancelled before it started")
            return false
        }
        let rate = Double(decoder.sampleRate)
        let pcm = PCMSource(sampleRate: rate, durationSeconds: decoder.durationSeconds,
                            label: StreamedPCM.label(forExtension: ext),
                            next: { try decoder.nextSamples() },
                            seek: { try decoder.seek(toSeconds: $0) })
        await applyPreferredHardwareRateAsync(rate, channels: 2)
        guard !Task.isCancelled else {
            DiagnosticsLog.log("stream", "\(ext) stream cancelled while setting the output rate")
            return false
        }
        let backend: DSDLivePlayback
        do { backend = try preparedPCMBackend(pcm) } catch {
            lastStreamFailure = error.localizedDescription
            DiagnosticsLog.log("stream", "\(ext) engine could not start (output \(outputSampleRate.map { Int($0) } ?? 0) Hz): \(error.localizedDescription)")
            return false
        }
        DiagnosticsLog.log("stream", "\(StreamedPCM.label(forExtension: ext)) streaming, \(Int(rate)) Hz, \(Int(decoder.durationSeconds)) s")
        backend.onDry = { [weak hybridStream] _ in hybridStream?.requestLocalCopy() }
        beginLiveDSD(backend, sourceURL: nil, track: track, sourceID: source.id)
        if !decoder.tags.isEmpty { applyStreamedTags(decoder.tags, trackID: track.id) }
        let picture = decoder.pictureBlock.flatMap { AlbumArtwork.parseFlacPicture($0) }
        let lyrics = Self.embeddedLyrics(in: decoder.tags)
        loadStreamedMetadata(trackID: track.id, picture: picture, lyrics: lyrics, source: source,
                             streaming: streaming, folderPath: track.path)
        return true
    }

    /// Cover art and album details for a track streamed from a share: there's no local
    /// file to read, so use the cover embedded in the stream (FLAC) or look it up online
    /// by artist and album, and fill the details panel from the Apple Music / iTunes catalog.
    private func loadStreamedMetadata(trackID: String, picture: Data?, lyrics: String?, source: any FileSource,
                                      streaming: ByteStreamingSource, folderPath: String) {
        guard let idx = queueIndexOfPlaying(trackID) else { return }
        let track = queue[idx]
        if artwork.hasCachedImage(for: track) {
            artwork.resolveStreamed(track: track, embedded: nil)          // loads it from the cache
        } else if let picture {
            artwork.resolveStreamed(track: track, embedded: picture)
        } else {
            // No embedded cover: a cover.jpg / folder.jpg next to the file, then the online lookup.
            // Each folder is probed once per run: every probe is a request to the server.
            let folderKey = "\(source.id)|\((folderPath as NSString).deletingLastPathComponent)"
            let probe = coverProbedFolders.insert(folderKey).inserted
            Task { [weak self] in
                let cover = probe ? await Self.sidecarCover(streaming: streaming, trackPath: folderPath) : nil
                self?.artwork.resolveStreamed(track: track, embedded: cover)
            }
        }
        Task { [weak self] in
            await self?.publishDetails(trackID: trackID, artist: track.artist, album: track.album,
                                       genre: track.genre, year: track.year, lyrics: { lyrics })
        }
    }

    /// A cover image (cover / folder / front .jpg, .png) in the track's folder on
    /// the share, read through ranged reads. Nil if there is none or it's over 16 MB.
    private static func sidecarCover(streaming: ByteStreamingSource, trackPath: String) async -> Data? {
        // The share's listings leave images out, so probe the usual names directly.
        let parent = (trackPath as NSString).deletingLastPathComponent
        var located: ByteSource?
        search: for name in ["cover", "folder", "front"] {
            for ext in ["jpg", "png", "jpeg"] {
                if Task.isCancelled { return nil }
                let path = parent.isEmpty ? "\(name).\(ext)" : "\(parent)/\(name).\(ext)"
                if let found = try? await streaming.openByteStream(forPath: path) {
                    located = found
                    break search
                }
            }
        }
        guard let stream = located else { return nil }
        let size = stream.size
        guard size > 0, size <= 16 << 20 else { return nil }
        return try? await Self.blocking { try stream.read(at: 0, length: Int(size)) }
    }

    /// Fills artist / album / year / genre from tags read over the stream.
    private func applyStreamedTags(_ tags: [String: String], trackID: String) {
        guard let idx = queueIndexOfPlaying(trackID) else { return }
        var track = queue[idx]
        if track.artist == nil { track.artist = tags["ARTIST"] ?? tags["ALBUMARTIST"] }
        if track.album == nil { track.album = tags["ALBUM"] }
        if track.year == nil { track.year = Self.releaseYear(from: tags["DATE"]) }
        if track.genre == nil { track.genre = tags["GENRE"] }
        if track.composer == nil { track.composer = tags["COMPOSER"] }
        if track.work == nil { track.work = tags["WORK"] }
        var updated = queue
        updated[idx] = track
        queue = updated
        if currentIndex == idx { updateNowPlaying() }
    }

    /// Makes `backend` the current playback and updates the player state like
    /// `startPlayback` does for a converted file.
    /// 공유(SMB) 에서 읽던 곡이 중간에 끊기면(와이파이 순간 끊김 등) 멈추기 전에 같은 곡을 그 위치부터 두 번까지 다시 연다.
    /// 그래도 안 되면 지금까지처럼 이유를 보여 주고 멈춘다.
    private var streamRetryTrackID: String?
    private var streamRetryCount = 0
    private var streamRetryAt = Date.distantPast

    private func handleStreamFailure(_ message: String, track: Track, sourceID: String) {
        let networked = registry.source(for: sourceID) is ByteStreamingSource
        if streamRetryTrackID != track.id || Date().timeIntervalSince(streamRetryAt) > 120 {
            streamRetryTrackID = track.id; streamRetryCount = 0      // 다른 곡이거나 한참 지난 뒤의 끊김은 새로 센다
        }
        guard networked, streamRetryCount < 2, currentTrack?.id == track.id,
              let index = currentIndex, queue.indices.contains(index) else {
            errorMessage = message
            return
        }
        streamRetryCount += 1
        streamRetryAt = Date()
        let position = currentTime
        DiagnosticsLog.log("stream", "공유 읽기가 끊겨 \(streamRetryCount)번째 재연결 시도 (\(Int(position))초 위치)")
        pendingResume = (track.id, position)
        loadAndPlay(index: index)
    }

    private func beginLiveDSD(_ backend: DSDLivePlayback, sourceURL: URL?, track: Track, sourceID: String) {
        // Normally torn down before the load; a start that raced a skip must not leave two playing.
        if let previous = player, previous !== backend {
            previous.detach()
            previous.stop()
            player = nil
        }
        cleanupTemp()
        let plan = backend.plan
        let isDSD = plan.dsdRate > 0
        dopLabel = plan.useDoP ? plan.label : nil
        dsdPCMLabel = isDSD && !plan.useDoP ? plan.label : nil
        timeOffset = 0
        if let problem = doPPlaybackProblem() {
            backend.stop()
            dopLabel = nil
            dsdPCMLabel = nil
            if let sourceURL { registry.source(for: sourceID)?.releaseTemporaryURL(sourceURL) }
            isLoading = false
            errorMessage = problem
            return
        }
        backend.onFinished = { [weak self] in
            Task { @MainActor in self?.advanceAfterPlaybackEnded() }
        }
        backend.onFailed = { [weak self] message in
            Task { @MainActor in self?.handleStreamFailure(message, track: track, sourceID: sourceID) }
        }
        loudnessRawDB = nil
        backend.volume = Float(effectiveVolume)
        DiagnosticsLog.log("play", "live engine: \(plan.label), output \(plan.outputRate) Hz\(plan.useDoP ? ", DoP" : "")"
                           + (backend.decimation > 1 ? " (file \(Int(backend.sourceRate)) Hz reduced ÷\(backend.decimation) to match the device)" : ""))
        if backend.decimation > 1 {
            rateReduction = RateReduction(from: backend.sourceRate, to: Double(plan.outputRate))
            DiagnosticsLog.log("rate", "WARNING: \(Int(backend.sourceRate)) Hz file reduced to \(plan.outputRate) Hz — the output did not switch, so this is not bit-perfect")
        } else {
            rateReduction = nil
        }
        player = backend
        duration = backend.duration
        currentTime = 0
        isLoading = false
        playingSourceID = sourceID
        if let sourceURL {
            activeResource = (sourceID, sourceURL, nil, track.id)
        } else {
            activeResource = nil            // streamed: nothing local to release
        }
        backend.play()
        isPlaying = true
        startTicker()
        // 이어 듣기: 복원한 곡이면 저장된 위치로 옮긴다(이 장치의 FLAC·WAV·DSD 는 이 경로로 재생된다)
        if let resume = pendingResume, resume.trackID == track.id {
            pendingResume = nil
            if resume.time > 1, resume.time < backend.duration - 2 {
                seek(to: resume.time)
                DiagnosticsLog.log("session", "이어 듣기: \(Int(resume.time))초 위치로 이동")
            }
        }
        scheduleGaplessNext()
        recordHistory(track)
        playlists.recordPlayed(track)
        refreshOutputSampleRateSoon()
        updateTrackSampleRate(trackID: track.id, sampleRate: backend.sourceRate)
        updateNowPlaying()
        if let sourceURL { loadMetadata(for: sourceURL, trackID: track.id) }   // DSD tags live in the source file
        prefetchUpcoming()
    }

    /// "DSD64" / "DSD128" for a DoP carrier file, from its PCM rate.
    private static func dsdLabel(forDoPFileAt url: URL) -> String {
        guard let rate = (try? AVAudioFile(forReading: url))?.fileFormat.sampleRate else { return "DSD" }
        let multiple = Int((rate * 16 / 2_822_400).rounded())      // 44.1 kHz family
        let multiple48 = Int((rate * 16 / 3_072_000).rounded())    // 48 kHz family
        let isFamily44 = abs(rate * 16 - 2_822_400 * Double(multiple)) < 1
        return isFamily44 ? "DSD\(64 * multiple)" : "DSD\(64 * multiple48) (48 kHz)"
    }

    /// Re-reads the hardware rate shortly after playback starts: a USB DAC can
    /// take a moment to settle, so the value read before play() may be stale.
    private func refreshOutputSampleRateSoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self?.refreshOutputSampleRate()
            // The engine may finish starting a moment later; read once more.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.refreshOutputSampleRate()
        }
    }

    func refreshOutputSampleRate() {
        #if targetEnvironment(macCatalyst)
        outputSampleRate = MacOutputDevice.currentRate()
        outputDeviceSummary = MacOutputDevice.deviceSummary()
        outputDeviceMaxRate = MacOutputDevice.maxRate()
        #elseif os(iOS)
        // While our own engine runs, its output node is the truth; the session value can lag behind it.
        if let live = player as? DSDLivePlayback, let rate = live.hardwareSampleRate {
            outputSampleRate = rate
        } else {
            outputSampleRate = AVAudioSession.sharedInstance().sampleRate
        }
        #endif
        refreshOutputRoute()
    }

    /// Reads where the session is currently routed (speaker, USB DAC, …).
    private func refreshOutputRoute() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else {
            outputRoute = nil
            return
        }
        let kind: OutputRoute.Kind
        switch port.portType {
        case .builtInSpeaker, .builtInReceiver, .headphones: kind = .builtIn
        case .usbAudio: kind = .usb
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: kind = .bluetooth
        case .airPlay: kind = .airPlay
        case .HDMI: kind = .hdmi
        default: kind = .other
        }
        outputRoute = OutputRoute(name: port.portName, kind: kind)
        #endif
    }

    private func startTicker() {
        ticker?.cancel()
        var tick = 0
        ticker = Timer.publish(every: 0.5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, let player = self.player else { return }
                // 백그라운드(화면이 안 보임)에서는 화면을 다시 그릴 일이 없다. 0.5초마다 값을 바꾸면 SwiftUI 가 계속 갱신을
                // 계산해 CPU 를 쓰고, iOS 가 백그라운드 CPU 한도 초과로 앱을 종료한다. 4초에 한 번만 갱신한다.
                tick += 1
                if self.isInBackground, tick % 8 != 0 { self.checkGapless(); return }
                self.currentTime = max(0, player.currentTime - self.timeOffset)
                self.checkGapless()
            }
    }

    // MARK: - Gapless (streamed FLAC)

    /// Opens the next queued FLAC in the background and queues it on the running engine,
    /// so the join has no gap. Only when it's a streamed FLAC at the same sample rate.
    private func scheduleGaplessNext(delay: UInt64 = 0) {
        gaplessTask?.cancel()
        gaplessTask = nil
        // 한 곡 반복(또는 곡이 하나뿐인 전체 반복)이면 지금 곡을 다시 이어 붙인다.
        let repeatsSame = repeatMode == .one || (repeatMode == .all && queue.count == 1)
        guard streamFLAC,
              let backend = player as? DSDLivePlayback, backend.isPCM, backend.wantsNext,
              let current = currentTrack,
              let index = repeatsSame ? currentIndex : upcomingIndices().first,
              queue.indices.contains(index) else { return }
        let track = queue[index]
        let ext = (track.path as NSString).pathExtension.lowercased()
        // (The same song queued twice in a row is a different entry and joins gaplessly like any other.)
        guard repeatsSame || index != currentIndex, StreamedPCM.extensions.contains(ext),
              let source = registry.source(for: track.sourceID, path: track.path) else { return }
        // Where the next track's bytes come from: a share's ranged reads, or a file here.
        let streaming = source as? ByteStreamingSource
        let localURL = streaming == nil ? source.directURL(forPath: track.path) : nil
        guard streaming != nil || localURL != nil else { return }
        // A track already downloaded for a share plays from that copy. A file on this device has
        // nothing cached, so having played it recently (or the same song twice) doesn't rule out joining it.
        if localURL == nil, prefetched[track.id] != nil || recentlyPlayed[track.id] != nil { return }
        let currentID = current.id
        gaplessTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return }
            let opened: ByteSource?
            if let streaming { opened = try? await openCachedOrStream(source: source, streaming: streaming, path: track.path) }
            else if let localURL { opened = try? FileByteSource(url: localURL) }
            else { opened = nil }
            guard let stream = opened,
                  let decoder = try? await Self.blocking({ try StreamedPCM.open(source: stream, fileExtension: ext) }),
                  !Task.isCancelled else { return }
            let pcm = PCMSource(sampleRate: Double(decoder.sampleRate),
                                durationSeconds: decoder.durationSeconds, label: StreamedPCM.label(forExtension: ext),
                                next: { try decoder.nextSamples() },
                                seek: { try decoder.seek(toSeconds: $0) })
            await MainActor.run {
                guard let self, self.currentTrack?.id == currentID,
                      let backend = self.player as? DSDLivePlayback, backend.wantsNext,
                      backend.queueNext(pcm) else { return }
                DiagnosticsLog.log("gapless", "next queued: \(track.title)")
                self.gaplessNext = GaplessNext(
                    track: track, index: index, duration: decoder.durationSeconds, tags: decoder.tags,
                    source: source, streaming: streaming, localURL: localURL,
                    picture: decoder.pictureBlock.flatMap { AlbumArtwork.parseFlacPicture($0) },
                    lyrics: Self.embeddedLyrics(in: decoder.tags))
            }
        }
    }

    /// 대기열을 고친 뒤 부른다: 미리 받아 둘 곡과, 끊김 없이 이으려고 재생 엔진에 붙여 둔 다음 곡을 새 순서에 맞춘다.
    private func queueEdited() {
        prefetchUpcoming()
        refreshGaplessNext()
    }

    /// 붙여 둔 다음 곡이 이제 다음 곡이 아니면 떼고 다시 붙인다. 두면 '다음에 재생'으로 넣은 곡을 건너뛰고 옛 다음 곡이 나온다.
    private func refreshGaplessNext() {
        guard let backend = player as? DSDLivePlayback, backend.isPCM else { return }
        checkGapless()
        let repeatsSame = repeatMode == .one || (repeatMode == .all && queue.count == 1)
        let wanted = repeatsSame ? currentIndex : upcomingIndices().first
        if let queued = gaplessNext {
            if let wanted, queue.indices.contains(wanted), queue[wanted].id == queued.track.id {
                gaplessNext?.index = wanted
                return
            }
            gaplessNext = nil
            backend.dropNext()
        }
        scheduleGaplessNext(delay: 200_000_000)     // 여러 곡을 잇달아 넣을 때 매번 열지 않게 조금 모은다
    }

    /// Called every tick: follows the engine into the next track, or re-queues the next
    /// one after a seek pulled playback back.
    private func checkGapless() {
        guard let backend = player as? DSDLivePlayback, backend.isPCM else { return }
        let epoch = backend.rewindEpoch
        if epoch != gaplessEpoch {
            gaplessEpoch = epoch
            gaplessNext = nil
            scheduleGaplessNext()
        }
        while backend.completedSegments > gaplessHandled {
            gaplessHandled += 1
            guard let next = gaplessNext else { continue }
            gaplessNext = nil
            let id = next.track.id
            DiagnosticsLog.log("gapless", "advanced to: \(next.track.title)")
            // The same song can be in the queue twice: take the copy that was queued, not the first.
            guard let index = QueueIndex.ofGaplessNext(id: id, queuedAt: next.index, in: queue.map(\.id),
                                                       current: currentIndex) else { continue }
            currentIndex = index
            currentCatalogInfo = nil
            backend.segmentDuration = next.duration
            duration = next.duration
            currentTime = 0
            if let url = next.localURL {
                loadMetadata(for: url, trackID: id)                 // tags, cover, details and lyrics from the file
            } else if let streaming = next.streaming {
                if !next.tags.isEmpty { applyStreamedTags(next.tags, trackID: id) }
                loadStreamedMetadata(trackID: id, picture: next.picture, lyrics: next.lyrics, source: next.source,
                                     streaming: streaming, folderPath: next.track.path)
            }
            updateTrackSampleRate(trackID: id, sampleRate: backend.sourceRate)
            recordHistory(queue[index])
            playlists.recordPlayed(queue[index])
            updateNowPlaying()
            prefetchUpcoming()
            scheduleGaplessNext()
        }
    }

    /// The queue position of the track `id` that is playing (or being loaded): with the same song
    /// in the queue twice, the copy at the current position rather than the first one.
    func queueIndexOfPlaying(_ id: String) -> Int? {
        QueueIndex.ofPlaying(id: id, in: queue.map(\.id), current: currentIndex)
    }

    private func cleanupTemp() {
        if let active = activeResource {
            // Keep the downloaded source file for fast replay (History / back),
            // instead of releasing it right away. Decoder temp files are transient.
            retainRecentlyPlayed(trackID: active.trackID, sourceID: active.sourceID, url: active.sourceURL)
            if let decoded = active.decodedTempURL {
                try? FileManager.default.removeItem(at: decoded)
            }
        }
        activeResource = nil
    }

    /// Adds a just-played file to the recently-played cache, evicting the oldest
    /// (and deleting its temp) once the cap is exceeded.
    private func retainRecentlyPlayed(trackID: String, sourceID: String, url: URL) {
        recentlyPlayedOrder.removeAll { $0 == trackID }
        recentlyPlayed[trackID] = (sourceID, url)
        recentlyPlayedOrder.append(trackID)
        while recentlyPlayedOrder.count > recentlyPlayedCap {
            let evicted = recentlyPlayedOrder.removeFirst()
            if let resource = recentlyPlayed.removeValue(forKey: evicted) {
                registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
            }
        }
    }

    /// Removes and returns a cached recently-played file, if present (ownership
    /// transfers back to active playback).
    private func takeRecentlyPlayed(_ trackID: String) -> (sourceID: String, url: URL)? {
        recentlyPlayedOrder.removeAll { $0 == trackID }
        return recentlyPlayed.removeValue(forKey: trackID)
    }

    private func clearRecentlyPlayed() {
        for resource in recentlyPlayed.values {
            registry.source(for: resource.sourceID)?.releaseTemporaryURL(resource.url)
        }
        recentlyPlayed.removeAll()
        recentlyPlayedOrder.removeAll()
    }

}

extension AudioPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            if !flag {
                self?.errorMessage = "재생이 갑자기 멈췄습니다. \(self?.outputDiagnostics() ?? "")"
            }
            self?.advanceAfterPlaybackEnded()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            self?.errorMessage = error?.localizedDescription ?? "이 파일을 해석하지 못했습니다."
            self?.next()
        }
    }
}

/// One serial queue for everything that activates or reconfigures the audio session, so those
/// calls stay off the main thread (Xcode's "AVAudioSession Hang Risk") and in order.
enum AudioSessionQueue {
    static let queue = DispatchQueue(label: "com.mrnoh99.allplayer.audiosession", qos: .userInitiated)
}

extension AVAudioPlayer: PlaybackBackend {
    func detach() { delegate = nil }
}

#if os(iOS)
/// Keeps the app resident in the background — and therefore reachable by the
/// AllPlayerRemote — when it would otherwise be suspended.
///
/// Once the app is backgrounded with the screen off and nothing is actively
/// playing, iOS suspends the process within a few seconds, which tears down the
/// remote-control network listener. Playing an inaudible, looping buffer through
/// the app's already-active `.playback` audio session keeps iOS treating the app
/// as "playing audio", so it stays alive and the remote can start/stop playback
/// at any time without anyone touching the device. Real playback replaces this
/// stream (there's no need to run both), and it's torn down the moment the app
/// returns to the foreground.
final class BackgroundAudioKeepAlive {
    private var player: AVAudioPlayer?
    private var active = false
    /// Building and starting the silent player activates the audio session, which can block:
    /// all of it runs on the audio-session queue, not the main thread.
    private let queue = AudioSessionQueue.queue

    func start() {
        queue.async { [self] in
            // `active` can be stale: another app's audio (e.g. Apple Music started from the remote)
            // interrupts the silent player without telling us. Trust the player, not the flag.
            if active, player?.isPlaying == true { return }
            active = true
            // Stay mixable while idle so another app's playback neither stops us nor gets stopped by us.
            // Real playback restores the exclusive category in `stop()` / `configureAudioSession()`.
            let session = AVAudioSession.sharedInstance()
            AudioSessionCoordinator.apply(.mixable, reason: "background keep-alive")
            try? session.setActive(true)
            if player == nil { player = Self.makeSilentPlayer() }
            player?.numberOfLoops = -1
            player?.volume = 1   // 데이터가 무음이라 소리는 없다. 볼륨 0 은 iOS 가 '재생 안 함'으로 보고 앱을 멈출 수 있다
            if player?.isPlaying == false { player?.play() }
            DiagnosticsLog.log("background", "keep-alive started — silent player playing=\(player?.isPlaying ?? false), session mixWithOthers=\(session.categoryOptions.contains(.mixWithOthers))")
            startHeartbeat()
        }
    }

    /// Writes a line every 20 s while the keep-alive runs. After backgrounding, a gap in these lines means iOS
    /// suspended the app anyway (so the remote can't reach it); continuous lines mean the app stayed awake.
    private var heartbeat: DispatchSourceTimer?

    private func startHeartbeat() {
        heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // 끼어들기·시스템 정지로 무음 재생이 멈춰 있으면 바로 되살린다(멈춘 채 두면 iOS 가 앱을 곧 멈춘다)
            if self.player?.isPlaying == false {
                try? AVAudioSession.sharedInstance().setActive(true)
                if self.player?.play() != true { self.player = Self.makeSilentPlayer(); self.player?.numberOfLoops = -1; self.player?.play() }
                DiagnosticsLog.log("background", "heartbeat — 무음 재생이 멈춰 있어 다시 켬")
            } else {
                DiagnosticsLog.log("background", "heartbeat — silent player playing=true")
            }
        }
        timer.resume()
        heartbeat = timer
    }

    /// The system stopped the silent player for us (interruption); allow `start()` to run again.
    func markStopped() {
        queue.async { [self] in active = false }
    }

    /// `restoreExclusive`: false 면 mixWithOthers 를 그대로 둔다. Apple Music 이 재생 중일 때 배타 카테고리로 바꾸면
    /// 그 재생이 끼어들기로 멈추기 때문이다(백그라운드 → 포그라운드로 돌아오는 순간 음악이 멈추던 원인).
    /// 파일 재생을 시작할 때 `configureAudioSession()` 이 배타 카테고리를 다시 맞춘다.
    func stop(restoreExclusive: Bool = true) {
        queue.async { [self] in
            if heartbeat != nil { DiagnosticsLog.log("background", "keep-alive stopped"); heartbeat?.cancel(); heartbeat = nil }
            let wasMixing = AVAudioSession.sharedInstance().categoryOptions.contains(.mixWithOthers)
            guard active || wasMixing else { return }
            active = false
            player?.stop()
            // Keep the (cheap) player instance around for fast restarts.
            player?.currentTime = 0
            // Back to the exclusive category real playback needs (bit-perfect output to the DAC).
            if wasMixing && restoreExclusive { AudioSessionCoordinator.apply(.exclusive, reason: "keep-alive stopped") }
        }
    }

    private static func makeSilentPlayer() -> AVAudioPlayer? {
        guard let data = silentWAV(seconds: 1),
              let player = try? AVAudioPlayer(data: data) else { return nil }
        player.prepareToPlay()
        return player
    }

    /// Synthesizes a short mono 16-bit PCM WAV of pure silence in memory, so no
    /// audio asset needs to ship in the bundle.
    private static func silentWAV(seconds: Double) -> Data? {
        let sampleRate = 44_100
        let channels = 1
        let bitsPerSample = 16
        let frameCount = max(1, Int(Double(sampleRate) * seconds))
        let dataSize = frameCount * channels * bitsPerSample / 8
        let byteRate = sampleRate * channels * bitsPerSample / 8
        let blockAlign = channels * bitsPerSample / 8

        var d = Data()
        func appendLE32(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func appendLE16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }

        d.append(contentsOf: Array("RIFF".utf8))
        appendLE32(36 + dataSize)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        appendLE32(16)                 // PCM fmt chunk size
        appendLE16(1)                  // audio format = PCM
        appendLE16(channels)
        appendLE32(sampleRate)
        appendLE32(byteRate)
        appendLE16(blockAlign)
        appendLE16(bitsPerSample)
        d.append(contentsOf: Array("data".utf8))
        appendLE32(dataSize)
        d.append(Data(count: dataSize)) // silence
        return d
    }
}
#endif

/// 받아 둔(캐시) 곡이 있으면 그 파일에서, 없으면 서버에서 읽는다. 미리 받아 둔 곡은 FLAC 같은
/// 스트리밍 재생에서도 와이파이 없이 재생된다.
private func openCachedOrStream(source: any FileSource, streaming: ByteStreamingSource, path: String) async throws -> ByteSource {
    if let smb = source as? SMBFileSource,
       let hit = TrackCache.shared.lookup(sourceID: smb.id, path: path, expectedSize: await smb.knownSize(path: path)),
       let local = try? FileByteSource(url: hit) {
        return local
    }
    return try await streaming.openByteStream(forPath: path)
}

/// 곡을 열지 못했을 때 할 일 — 순수 로직(단위 테스트 대상).
enum UnplayableStep: Equatable {
    /// 대기열의 이 곡으로 건너뛴다
    case track(Int)
    /// 대기열의 마지막 곡이었다: 예약해 둔 다음 구간(Apple Music 등)으로 넘어간다
    case chain
    case stop

    /// `skips`: 바로 앞에서 잇달아 건너뛴 곡 수(대기열 전체가 안 열리면 멈춘다)
    static func after(index: Int, count: Int, skips: Int, skipping: Bool, repeatsAll: Bool, repeatsOne: Bool,
                      chainPending: Bool) -> UnplayableStep {
        guard skipping else { return .stop }
        if index + 1 >= count, chainPending, !repeatsAll, !repeatsOne { return .chain }
        guard count > 1, skips < count - 1 else { return .stop }
        if index + 1 < count { return .track(index + 1) }
        return repeatsAll && index != 0 ? .track(0) : .stop
    }
}
