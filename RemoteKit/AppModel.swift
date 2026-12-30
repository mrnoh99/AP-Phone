import SwiftUI
import Combine
import UIKit
import CoreImage

/// 전송 계층이 상대를 구분하는 역할. 이 앱은 항상 `.remote` 이고 `.player` 는 AllPlayer(이 폰)다.
enum DeviceRole: String {
    case unset
    case player
    case remote
}

/// 리모컨 화면의 탭
enum RemoteTab: String, Hashable {
    case home
    case new        // 새로운 음악
    case library    // 보관함
    case search
    /// Marantz SACD 30n 리모컨 (SACD30nKit)
    case sacd
}

/// 이 폰가 알려 오는 재생 앱 구분(Classical 이면 마룬 테마)
enum MusicAppSource: String {
    case music
    case classical
}

/// 앱 전역 상태 + 네트워크/음악/볼륨 컨트롤러를 연결한다.
final class AppModel: ObservableObject {

    /// 두 기기에 같은 값을 입력하면 그 코드끼리만 연결되는 페어링 코드(PIN). 비우면 같은 앱끼리 연결.
    @Published var pairingCode: String {
        didSet {
            UserDefaults.standard.set(pairingCode, forKey: "pairingCode")
            if !LocalLoopback.isOn { UserDefaults.standard.set(pairingCode, forKey: AppRole.remoteCodeKey) }   // 리모트 역할의 코드를 따로 기억
        }
    }
    /// 리모컨 측에서 표시할, 플레이어가 보내온 현재 곡 정보
    @Published var nowPlaying: NowPlayingMessage?
    /// 지금 재생을 맡은 엔진. 재생 화면·미니 플레이어는 이쪽의 정보를 보여 주고 버튼도 이쪽으로 간다.
    /// 앱을 다시 켜면 마지막에 쓰던 엔진(파일/Apple Music)으로 시작한다.
    @Published var activeEngine: PlaybackEngine = PlaybackEngine(rawValue: UserDefaults.standard.string(forKey: "apphone.lastEngine") ?? "") ?? .appleMusic {
        didSet { UserDefaults.standard.set(activeEngine.rawValue, forKey: "apphone.lastEngine") }
    }
    /// 지금 재생 중인 엔진과 다른 엔진의 곡을 대기열에 더하면 여기에 쌓인다(그 엔진의 대기열이 끝나면 이어서 재생).
    @Published var pendingChain: [PendingItem] = []
    /// 대기열에서 행을 끌어 옮기는 중(목록 스크롤을 잠근다)
    @Published var queueDragActive = false
    /// 이 앱의 플레이어(외장하드 파일 재생)와의 연결
    let fw = FWPlayerClient()
    /// 사용자가 엔진을 직접 바꾼 직후에는 옛 상태가 늦게 도착해 되돌리지 않도록 잠시 자동 전환을 막는다
    var engineGuardUntil = Date.distantPast
    /// 현재 앨범아트에서 추출한 포인트 컬러(곡이 바뀌면 액센트가 바뀜). 아트 없으면 흰색.
    @Published var accent: Color = .white

    /// Apple Music Classical 브랜드 — 깊은 마룬
    static let classicalAccent = Color(red: 0.42, green: 0.07, blue: 0.17)

    /// 지금 Classical 소스인지 — 이 폰가 알려 온 sourceApp 으로 판단
    var isClassical: Bool {
        return nowPlaying?.sourceApp == MusicAppSource.classical.rawValue
    }

    /// 화면 테마 색 — Classical 이면 마룬, 아니면 앨범아트 포인트 컬러
    var themeAccent: Color { isClassical ? Self.classicalAccent : accent }
    /// 리모컨 측 진행 위치(플레이어가 1초마다 보내옴) + 받은 시각(로컬 보간용)
    @Published var playback: PlaybackPosition?
    var playbackReceivedAt = Date()
    /// 화면이 안 보이는 동안 true. 위치 값 같은 초당 갱신을 멈춰 백그라운드 CPU 사용을 줄인다.
    private(set) var isInBackgroundUI = false
    func setBackgroundUI(_ on: Bool) {
        isInBackgroundUI = on
        fw.isBackgroundUI = on
    }

    /// 리모컨: 현재 곡 가사 (없으면 nil) / 조회 중 여부
    /// 슬립 타이머: 이 시각이 되면 재생을 멈춘다(nil 이면 꺼짐)
    @Published var sleepTimerEnd: Date?
    /// Mac: Music 앱 자동화(Apple Events) 권한이 거부됨 — 화면 위에 안내 배너를 띄운다
    @Published var macAutomationDenied = false
    /// 사용자가 배너를 닫았다(앱을 다시 켤 때까지 다시 띄우지 않는다)
    @Published var macAutomationBannerClosed = false
    private var sleepTimerTask: Task<Void, Never>?

    /// 지금부터 `minutes` 분 뒤에 재생을 멈춘다. nil 이면 타이머를 끈다.
    func setSleepTimer(minutes: Int?) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        guard let minutes else { sleepTimerEnd = nil; showToast("슬립 타이머를 껐습니다"); return }
        let end = Date().addingTimeInterval(Double(minutes) * 60)
        sleepTimerEnd = end
        showToast("😴 \(minutes)분 뒤에 재생을 멈춥니다")
        sleepTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                let left = end.timeIntervalSinceNow
                if left <= 0 { break }
                try? await Task.sleep(nanoseconds: UInt64(min(left, 30) * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.fireSleepTimerIfDue() }
        }
    }

    /// 시간이 지났으면 멈춘다(앱이 잠든 사이 지나간 경우를 위해 앞으로 돌아올 때도 부른다)
    func fireSleepTimerIfDue() {
        guard let end = sleepTimerEnd, end <= Date() else { return }
        sleepTimerEnd = nil
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sendCommand(.pause)
        showToast("😴 슬립 타이머: 재생을 멈췄습니다")
    }

    @Published var lyrics: Lyrics?
    @Published var lyricsLoading = false
    private var lyricsKey: String?

    /// 리모컨: 현재 선택된 탭 (홈 / 새로운 음악 / 보관함 / 검색 / 리모콘)
    /// 마지막으로 보던 탭을 기억해 다시 켤 때 복원한다.
    @Published var remoteTab: RemoteTab = RemoteTab(rawValue: UserDefaults.standard.string(forKey: "remoteTab") ?? "") ?? .home {
        didSet { UserDefaults.standard.set(remoteTab.rawValue, forKey: "remoteTab") }
    }
    /// 재생 화면(Now Playing)을 미니플레이어에서 펼쳐 전체화면으로 표시 중인지
    @Published var showNowPlaying = false
    /// iPad(넓은 화면): 오른쪽에 재생 대기열 패널을 펼쳐 둔다
    @Published var showQueuePanel = false
    /// 리모컨: 플레이어에게 받은 라이브러리 목록 (요청별 캐시)
    @Published var libraryLists: [LibraryRequest: LibraryListMessage] = [:]
    /// 리모컨: 응답을 기다리는 요청
    @Published var libraryLoading: Set<LibraryRequest> = []
    /// 요청별 토큰: 이전 요청의 타임아웃이 새 요청의 로딩 표시를 지우지 않도록 구분한다.
    private var libraryLoadingTokens: [LibraryRequest: UUID] = [:]
    /// 리모컨: 라이브러리에서 재생을 요청한 뒤 새 곡 정보가 올 때까지 true (Now Playing 에 '준비 중' 표시)
    @Published var awaitingPlayback = false
    private var awaitingFromTitle: String?
    private var awaitingToken: UUID?
    /// 리모컨: "다음에 재생/맨 뒤에 추가" 확인 토스트(잠깐 표시)
    @Published var enqueueToast: String?
    var enqueueToastToken: UUID?
    /// 리모컨: 받아 둔 앨범아트 (해시 → JPEG). 같은 곡의 반복 전송을 없앤다.
    private let remoteArtwork = BoundedCache<String, Data>(capacity: 30)
    /// 곡 정보에 함께 온 작은 그림(해시 → JPEG). 본체는 같은 그림을 한 번만 싣는다.
    private let remotePreview = BoundedCache<String, Data>(capacity: 30)
    private let directArtwork = DirectArtwork()
    private var directPrefetchToken = UUID()
    private var pendingArtwork: Set<String> = []
    /// 지금 도착을 기다리는 앨범아트
    private var artworkWaitID: String?
    private var artworkWaitSince = Date()
    /// 리모컨: 재생/일시정지 낙관적 갱신 — 이 시각까지는 플레이어가 보낸 낡은 상태가 화면을 되돌리지 않게 한다.
    var optimisticPlayUntil = Date.distantPast
    var optimisticPlaying = false
    var lastNowPlayingAt = Date.distantPast
    /// 리모컨: 곡별 즐겨찾기(별표) 상태 (카탈로그 곡 ID → 즐겨찾기 여부). 플레이어가 알려 준 값.
    /// 이 앱이 방금 바꾼 즐겨찾기 값(서버 목록이 동기화되기 전까지 우선한다)
    @Published var favorites: [String: Bool] = [:] { didSet { favoritesRevision &+= 1 } }
    /// '좋아하는 음악' 목록에 있는 곡들의 카탈로그 ID (플레이어가 알려 준 값)
    @Published var favoriteSet: Set<String> = [] { didSet { favoritesRevision &+= 1 } }
    /// 같은 목록의 보관함 곡 번호(persistentID) — 곡 ID 가 비어 있는 곡도 별을 표시하기 위해
    @Published var favoriteItemSet: Set<String> = [] { didSet { favoritesRevision &+= 1 } }
    /// 별표 표시가 바뀔 때마다 올라가는 번호 — 곡 목록이 이 값이 바뀔 때만 다시 그려지게 한다
    @Published var favoritesRevision = 0
    /// '좋아하는 음악' 목록을 한 번이라도 받았는지(받기 전에는 별표 상태를 모른다)
    var favoriteSetLoaded = false
    var favoriteOverrideTimes: [String: Date] = [:]
    var lastFavoriteSetRequest = Date.distantPast
    /// 리모컨: 상대(플레이어)에게서 받은 최근 진단 로그
    @Published var peerLog: [String] = []
    /// 목록 요청 시각 (응답까지 걸린 시간을 진단 로그에 남기기 위함)
    private var libraryRequestedAt: [LibraryRequest: Date] = [:]
    /// 리모컨: 가장 최근에 '플레이리스트에 추가'를 보낸 플레이리스트 (성공 응답 때 그 목록을 갱신)
    var lastAddedPlaylistID: String?
    /// 리모컨: 목록 썸네일 지연 로딩
    let thumbs = ThumbStore()
    /// 스트리밍(보관함에 없는) 곡의 앨범아트 — 곡 ID 로 Apple 서버에서 직접 받는다
    let catalogArt = CatalogArtStore()
    /// 리모컨: 컬렉션별 '내 순서' (키 "category:id" → 곡 ID 순서). 이 앱 안에서만 유효하며 Music 앱 자체의 순서는 바뀌지 않는다.
    @Published var customOrders: [String: [String]] = {
        guard let d = UserDefaults.standard.data(forKey: "customOrders"),
              let v = try? JSONDecoder().decode([String: [String]].self, from: d) else { return [:] }
        return v
    }()
    /// 리모컨: 플레이어가 알려 준, 이 앱이 관리하는 재생 대기열
    @Published var appQueue: [QueueEntry] = []
    /// 이미 재생한 곡(오래된 것부터) — 대기열 화면에 함께 보여 준다
    @Published var appQueueHistory: [QueueEntry] = []
    /// 대기열을 마지막으로 받은 시각 / 곡이 바뀐 것을 안 시각 / 마지막으로 보여 준 남은 곡 — `displayedUpcoming` 용
    var queueReceivedAt = Date.distantPast
    var trackChangedAt = Date.distantPast
    private var lastUpcoming: [QueueEntry] = []

    /// 화면에 보여 줄 남은 곡(지금 곡부터). 플레이어는 새 곡 정보를 바로 보내고 대기열은 1.2초쯤 뒤에 보내서, 그 사이에는
    /// 새 곡이 아직 옛 대기열에 없어 목록이 비고 '재생한 곡'만 잠깐 보였다(⏮ 로 되돌아갈 때). 새 대기열이 올 때까지(최대 4초) 직전 목록을 둔다.
    var displayedUpcoming: [QueueEntry] {
        let up = QueueLogic.upcoming(appQueue, cur: queueCurrent)
        if !up.isEmpty { lastUpcoming = up; return up }
        if !lastUpcoming.isEmpty, queueReceivedAt < trackChangedAt,
           Date().timeIntervalSince(trackChangedAt) < 4 { return lastUpcoming }
        return up
    }
    /// 리모컨: 곡 메뉴 "앨범으로 이동" 요청 — 보관함 화면이 이 값을 보고 해당 앨범으로 이동한다.
    @Published var pendingAlbumNav: LibraryCollectionRef?
    /// Now Playing 의 "앨범으로 이동" 중 라이브러리 ID 가 없는(스트리밍) 곡: '현재 앨범' 화면으로 이동
    @Published var pendingCurrentAlbumNav = false
    /// 파일(외장하드·SMB) 재생 중인 곡의 "폴더로 이동" 요청 — 보관함 화면이 이 값을 보고 그 폴더를 연다.
    @Published var pendingFolderNav: FilesRoute?
    /// "파일 위치 보기"로 연 폴더에서 스크롤·강조할 곡(몇 초 뒤 스스로 지워진다)
    struct FileLocation: Hashable { let sourceID: String; let path: String }
    @Published var locatedFile: FileLocation?
    /// 리모컨: 가장 최근에 연 플레이리스트 (재생 중인 플레이리스트를 못 찾을 때 대신 연다)
    @Published var lastOpenedPlaylist: LibraryCollectionRef? = {
        guard let data = UserDefaults.standard.data(forKey: "lastOpenedPlaylist") else { return nil }
        return try? JSONDecoder().decode(LibraryCollectionRef.self, from: data)
    }() {
        didSet {
            if let ref = lastOpenedPlaylist, let data = try? JSONEncoder().encode(ref) {
                UserDefaults.standard.set(data, forKey: "lastOpenedPlaylist")
            } else {
                UserDefaults.standard.removeObject(forKey: "lastOpenedPlaylist")
            }
        }
    }
    /// 리모컨: 현재 앨범 목차를 마지막으로 요청한 앨범 키 (앨범이 바뀔 때만 다시 요청)
    var fetchedAlbumKey: String?

    /// 현재 곡의 앨범 식별 키(앨범명 + 앨범 아티스트)
    var currentAlbumKey: String? {
        guard let np = nowPlaying, !np.title.isEmpty else { return nil }
        let artist = (np.albumArtist?.isEmpty == false ? np.albumArtist : nil) ?? np.artist
        return "\(np.album)|\(artist)".lowercased()
    }

    let multipeer = MultipeerService()

    private var cancellables = Set<AnyCancellable>()
    /// 재생한 곡이 "재생한 곡" 목록에 처음 나타난 시각(앱이 켜져 있는 동안 본 것만). 키: playedKey
    var playedStamps: [String: Date] = [:]

    init() {
        pairingCode = UserDefaults.standard.string(forKey: "pairingCode") ?? ""
        fw.onNotice = { [weak self] text in self?.showToast(text) }
        RemoteKitHooks.currentHandoff = { [weak self] in self?.makeHandoff() }
        loadCachedLists()
        wire()
        resumeNetworkingIfNeeded()
        startConnectionWatchdog()
    }

    private var connectionWatchdog: Timer?

    /// 20초마다 연결 상태를 보고, 끊겨 있으면 파일용(AllPlayer)·Apple Music 연결을 다시 시도한다.
    /// 백그라운드(무음 오디오로 살아 있는 동안)에서도 돈다 — 그렇지 않으면 앱을 다시 열어야 붙는다.
    private func startConnectionWatchdog() {
        connectionWatchdog?.invalidate()
        let t = Timer(timeInterval: 20, repeats: true) { [weak self] _ in
            guard let self else { return }
            BackgroundKeepAlive.shared.ensureRunning()
            if !self.fw.isConnected { self.fw.healIfDisconnected() }
            if !self.multipeer.isConnected { self.multipeer.wakeUp() }
        }
        RunLoop.main.add(t, forMode: .common)
        connectionWatchdog = t
    }

    // MARK: - 플레이리스트 목록 디스크 캐시 (리모컨: 오프라인에서도 마지막 목록 표시)

    /// 디스크에서 불러온 뒤 아직 플레이어에게 새로 받지 않은 요청 — 연결되면 다시 받아 갱신한다.
    private var staleCachedRequests: Set<LibraryRequest> = []
    private static func cacheURL(_ category: LibraryCategory) -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("library.\(category.rawValue).cache.json")
    }

    /// 홈 '최근 추가' 그리드 전용 캐시 파일
    private static var homeRecentCacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("library.home.recent.cache.json")
    }

    /// 마지막으로 받은 전체 목록(플레이리스트·앨범·아티스트·곡)을 디스크에서 불러온다.
    private func loadCachedLists() {
        for cat in LibraryCategory.browsable {
            let req = LibraryRequest(category: cat)
            guard let url = Self.cacheURL(cat), let data = try? Data(contentsOf: url),
                  let list = try? JSONDecoder().decode(LibraryListMessage.self, from: data),
                  list.request == req, list.error == nil, !list.items.isEmpty else { continue }
            libraryLists[req] = list
            staleCachedRequests.insert(req)
        }
        // 홈 '최근 추가': 앱을 켜면 이전 결과를 바로 보여 주고, 연결되면 새로 받아 갱신한다
        if let url = Self.homeRecentCacheURL, let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode(LibraryListMessage.self, from: data),
           list.request == .homeRecent, list.error == nil, !list.items.isEmpty {
            libraryLists[.homeRecent] = list
            staleCachedRequests.insert(.homeRecent)
        }
    }

    private func saveCachedList(_ list: LibraryListMessage) {
        let req = list.request
        if req == .homeRecent, list.error == nil, !list.items.isEmpty, let url = Self.homeRecentCacheURL {
            DispatchQueue.global(qos: .utility).async {
                if let data = try? JSONEncoder().encode(list) { try? data.write(to: url, options: .atomic) }
            }
            return
        }
        guard req.collectionID == nil, req.current != true, req.sort == nil, req.limit == nil,
              LibraryCategory.browsable.contains(req.category),
              list.error == nil, !list.items.isEmpty, let url = Self.cacheURL(req.category) else { return }
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(list) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// 마지막으로 쓴 본체의 고정 번호(다음에 켰을 때 그 본체에 먼저 붙는다)
    private static let hostIDKey = "apphone.remote.hostID"

    /// 다른 본체로 바꿨을 때: 이전 본체의 Apple Music 목록·대기열이 새 본체의 것처럼 보이지 않게 비운다.
    private func forgetHostData() {
        libraryLists = [:]
        libraryLoading = []
        libraryLoadingTokens = [:]
        staleCachedRequests = []
        fetchedAlbumKey = nil
        appQueue = []
        appQueueHistory = []
        nowPlaying = nil
        playback = nil
    }

    /// 이 폰(AllPlayer) 탐색을 다시 켠다(이미 찾는 중이면 아무것도 하지 않는다).
    func resumeNetworkingIfNeeded() {
        fw.start()
        guard !multipeer.isActive else { return }
        multipeer.start(role: .remote, code: pairingCode)
    }

    /// 화면 켜짐·포그라운드 복귀 시 연결·곡정보를 복구한다.
    /// - Parameter awayFor: 백그라운드에 있던 시간(초). 몇 초 넘게 멈췄다 오면 LAN 연결을 새로 만든다.
    func onBecomeActive(awayFor: TimeInterval = 0) {
        fireSleepTimerIfDue()
        resumeNetworkingIfNeeded()
        if awayFor > 3 { multipeer.refreshLANAfterBackground() }
        multipeer.wakeUp()
        fw.appDidBecomeActive()
        // wakeUp 이 비동기라 연결 확인을 잠시 뒤에 한다
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.multipeer.isConnected else { return }
            self.sendCommand(.syncNowPlaying)
            self.thumbs.resendMissing()   // 끊긴 동안 못 받은 썸네일 재요청
            self.requestFavoriteSet(force: true)   // 곡 목록의 별표 표시용
        }
    }

    private func wire() {
        // 리모컨: 명령 결과(ack) / 썸네일 / 대기열 수신
        thumbs.send = { [weak self] ids in
            self?.multipeer.send(Packet(command: CommandMessage(command: .requestThumbs, thumbIDs: ids)))
        }
        multipeer.onLinkReady = { [weak self] in
            // 본체는 새로 붙은 리모트에 스스로 곡 정보를 보내지 않으므로(본체 화면이 늘 붙어 있어 '새 연결'로 보이지 않는다) 여기서 요청한다
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.multipeer.isConnected else { return }
                self.sendCommand(.syncNowPlaying)
            }
        }
        multipeer.onThumbs = { [weak self] entries in self?.thumbs.receive(entries) }
        multipeer.onQueue = { [weak self] q in
            self?.queueReceivedAt = Date()
            self?.appQueue = q.entries
            self?.appQueueHistory = q.history ?? []
        }
        multipeer.onAck = { [weak self] ack in self?.handleAck(ack) }
        multipeer.onLog = { [weak self] lines in DispatchQueue.main.async { self?.peerLog = lines } }
        multipeer.onFavoriteSet = { [weak self] msg in
            DispatchQueue.main.async {
                self?.applyFavoriteSet(Set(msg.storeIDs), items: Set(msg.itemIDs), name: msg.playlistName)
            }
        }
        multipeer.onFavorite = { [weak self] state in
            DispatchQueue.main.async {
                guard let self, let loved = state.loved else { return }
                self.favorites[state.storeID] = loved
                self.favoriteOverrideTimes[state.storeID] = Date()
            }
        }
        multipeer.onArtwork = { [weak self] a in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingArtwork.remove(a.id)
                guard let d = a.jpeg, !d.isEmpty else { return }
                self.remoteArtwork.set(d, for: a.id)
                if self.artworkWaitID == a.id {
                    let ms = Int(Date().timeIntervalSince(self.artworkWaitSince) * 1000)
                    if ms > 1000 { AppLog.shared.add("앨범아트", "큰 그림 도착 — \(d.count / 1024)KB · \(ms)ms (\(self.multipeer.transportName))") }
                    self.artworkWaitID = nil
                }
                if var np = self.nowPlaying, np.artworkID == a.id, np.artworkJPEG != d {
                    np.artworkJPEG = d
                    self.nowPlaying = np
                    self.updateAccent(from: d)
                }
            }
        }
        // 플레이어 곡정보 수신 → 리모컨 표시 + 포인트 컬러 갱신
        multipeer.onNowPlaying = { [weak self] np in
            DispatchQueue.main.async {
                guard let self else { return }
                var np = np
                // 외장하드(파일)를 재생 중이면 Apple Music 쪽 정보로 화면을 덮어쓰지 않는다.
                // 단, Apple Music 이 실제로 재생 중이라고 알려 오면(이 폰에서 직접 시작한 경우 등) 엔진을 되돌린다.
                if self.activeEngine == .files {
                    // 파일 쪽에 보여 줄 곡이 있으면(재생 중이든 멈춰 있든) Apple Music 이 실제로 재생 중일 때만 되돌린다.
                    // 파일 쪽에 곡이 하나도 없으면 Apple Music 의 마지막 곡을 그대로 보여 준다.
                    let fileHasItem = self.fw.state.map { st in st.currentIndex.map { st.queue.indices.contains($0) } ?? false } ?? false
                    if fileHasItem {
                        guard np.isPlaying, Date() >= self.engineGuardUntil else { return }
                    }
                    self.activeEngine = .appleMusic
                }
                if Date() < self.optimisticPlayUntil { np.isPlaying = self.optimisticPlaying }
                self.lastNowPlayingAt = Date()
                // 앨범아트는 해시로 온다: 캐시에 있으면 즉시 채우고, 없으면 따로 요청(도착하면 채움)
                var artPending = false
                if let id = np.artworkID, let p = np.artworkPreview { self.remotePreview.set(p, for: id) }
                if np.artworkJPEG == nil {
                    if let id = np.artworkID, let d = self.remoteArtwork.value(for: id) { np.artworkJPEG = d }
                    else if !LocalLoopback.isOn || np.artworkID == nil, let d = self.directArtwork.value(storeID: np.storeID, title: np.title, artist: np.artist) {
                        np.artworkJPEG = d
                    } else {
                        artPending = true
                        self.obtainArtwork(for: np)
                    }
                } else if let d = np.artworkJPEG, let id = np.artworkID {
                    self.remoteArtwork.set(d, for: id)   // 이전 빌드 플레이어처럼 이미지가 같이 온 경우
                }
                // 아트가 오기 전까지, 바로 앞 곡과 같은 앨범이면 그 아트를 그대로 둔다(빈 그림이 깜빡이지 않게)
                if np.artworkJPEG == nil, let old = self.nowPlaying, let d = old.artworkJPEG,
                   !np.album.isEmpty, old.album == np.album, old.artist == np.artist { np.artworkJPEG = d }
                // 큰 그림이 올 때까지는 곡 정보에 함께 온 작은 그림을 보여 준다
                if np.artworkJPEG == nil { np.artworkJPEG = np.artworkPreview ?? np.artworkID.flatMap { self.remotePreview.value(for: $0) } }
                np.artworkPreview = nil
                if np.title != self.nowPlaying?.title { self.scheduleDirectPrefetch() }
                // 곡 정보는 1초마다 온다. 같은 내용이면 다시 알리지 않는다(알리면 이 값을 보는 화면이 전부 다시 그려진다)
                if self.nowPlaying != np {
                    if let old = self.nowPlaying, !QueueLogic.Current(itemID: old.itemID, storeID: old.storeID)
                        .isSame(as: QueueLogic.Current(itemID: np.itemID, storeID: np.storeID)) { self.trackChangedAt = Date() }
                    self.nowPlaying = np
                }
                if !artPending || np.artworkJPEG != nil { self.updateAccent(from: np.artworkJPEG) }   // 대기 중엔 포인트 컬러가 흰색으로 깜빡이지 않게
                self.updateLyrics(for: np)
                if self.awaitingPlayback, np.title != self.awaitingFromTitle {
                    self.awaitingPlayback = false
                }
            }
        }
        // 리모컨: 진행 위치 수신 → 보간용 기준값 저장
        multipeer.onPosition = { [weak self] pos in
            DispatchQueue.main.async {
                guard let self, self.activeEngine == .appleMusic, !self.isInBackgroundUI else { return }
                var pos = pos
                if Date() < self.optimisticPlayUntil { pos.isPlaying = self.optimisticPlaying }
                self.applyPlayback(pos)
            }
        }
        // 리모컨: 라이브러리 목록 수신
        multipeer.onLibrary = { [weak self] list in
            guard let self else { return }
            self.libraryLists[list.request] = list
            if let t0 = self.libraryRequestedAt.removeValue(forKey: list.request) {
                AppLog.shared.add("목록", "\(list.request.category.rawValue) \(list.items.count)개 · 응답까지 "
                                  + String(format: "%.1f초", Date().timeIntervalSince(t0)))
            }
            // 곡 목록을 전부 받았으면, 저장된 '내 순서'에서 삭제된 곡을 걷어낸다
            if let cid = list.request.collectionID, list.error == nil, list.totalCount == list.items.count {
                let key = self.orderKey(list.request.category, cid)
                if let order = self.customOrders[key] {
                    let pruned = CustomOrder.prune(order, keeping: Set(list.items.map { $0.id }))
                    if pruned.count != order.count {
                        if pruned.isEmpty { self.resetOrder(key: key) } else { self.setOrder(pruned, key: key) }
                    }
                }
            }
            self.staleCachedRequests.remove(list.request)
            self.saveCachedList(list)
            self.libraryLoading.remove(list.request)
            self.libraryLoadingTokens[list.request] = nil
            // '현재' 요청의 결과는 찾아낸 컬렉션 ID 로도 캐시해 상세 화면이 바로 쓰게 한다.
            if list.request.current == true, let cid = list.collectionID, list.error == nil {
                var concrete = list
                concrete.request = LibraryRequest(category: list.request.category, collectionID: cid)
                self.libraryLists[concrete.request] = concrete
            }
        }
        wireFilesBridge()
    }

    /// FWPlayer 의 상태·앨범아트가 바뀌면 파일 재생 중인 화면을 갱신한다(@Published 는 값이 바뀌기 직전에 알리므로 한 박자 뒤에 읽는다)
    private func wireFilesBridge() {
        // 같은 앱 안의 엔진(단독·본체)에는 본체 PIN 으로 자동 인증한다. 리모트는 본체의 PIN 을 직접 입력한다.
        fw.autoPIN = LocalLoopback.isOn ? AppRole.hostPIN() : nil
        // 리모트: 본체에서 인증받은 PIN 을 Apple Music 연결 코드로도 쓴다
        // 본체 PIN 이 바뀌면(설정) 같은 앱 안의 Apple Music 연결 코드도 맞춘다
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in LocalLoopback.isOn ? AppRole.hostPIN() : "" }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] pin in
                guard let self, !pin.isEmpty, self.pairingCode != pin else { return }
                self.pairingCode = pin
                self.multipeer.start(role: .remote, code: pin)
            }
            .store(in: &cancellables)
        // PIN 이 같은 본체가 둘일 수 있으므로 본체 번호도 맞춘다: Apple Music 연결은 파일 연결과 같은 본체로만 붙는다
        if !LocalLoopback.isOn {
            _ = multipeer.setHost(UserDefaults.standard.string(forKey: Self.hostIDKey), confirmed: false)
        }
        fw.onAuthenticated = { [weak self] pin in
            guard let self, !LocalLoopback.isOn else { return }
            let host = self.fw.hostID
            let previous = UserDefaults.standard.string(forKey: Self.hostIDKey)
            let restart = self.multipeer.setHost(host, confirmed: true)
            UserDefaults.standard.set(host, forKey: Self.hostIDKey)
            if let previous, let host, previous != host { self.forgetHostData() }
            guard restart || self.pairingCode != pin else { return }
            if self.pairingCode != pin { self.pairingCode = pin }
            self.multipeer.start(role: .remote, code: pin)
        }
        fw.onPlayerError = { [weak self] message in
            DispatchQueue.main.async { self?.showToast("⚠️ AllPlayer 재생 오류: \(message)") }
        }
        fw.$state
            .sink { [weak self] _ in DispatchQueue.main.async { self?.fwStateChanged(); self?.stampPlayed() } }
            .store(in: &cancellables)
        fw.positionTick
            .sink { [weak self] in DispatchQueue.main.async { self?.fwStateChanged() } }
            .store(in: &cancellables)
        $appQueueHistory
            .sink { [weak self] _ in DispatchQueue.main.async { self?.stampPlayed() } }
            .store(in: &cancellables)
        // 재생이 스스로 멈춘 이유(전화·장치 분리 등)를 알려 준다
        fw.$state
            .map { $0?.pauseReason }
            .removeDuplicates()
            .compactMap { $0 }
            .sink { [weak self] reason in DispatchQueue.main.async { self?.showToast("⏸ \(reason)") } }
            .store(in: &cancellables)
        // 예정 목록은 이 폰가 소유한다: 이 폰가 보낸 목록을 그대로 화면에 반영한다
        NotificationCenter.default.publisher(for: MacAutomationStatus.changed)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let denied = (note.userInfo?["denied"] as? Bool) ?? false
                MacAutomationStatus.denied = denied
                if self?.macAutomationDenied != denied { self?.macAutomationDenied = denied }
            }
            .store(in: &cancellables)
        fw.$chain
            .sink { [weak self] items in
                DispatchQueue.main.async { self?.pendingChain = items.map(PendingItem.init(item:)) }
            }
            .store(in: &cancellables)
        fw.$artworkByTrack
            .dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.applyFilesNowPlayingIfActive() } }
            .store(in: &cancellables)
        fw.$status
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.objectWillChange.send() } }
            .store(in: &cancellables)
        fw.$status
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.applyPendingHandout() } }
            .store(in: &cancellables)
        fw.$catalogByTrack
            .dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.applyFilesNowPlayingIfActive() } }
            .store(in: &cancellables)
    }

    // MARK: - 리모컨 → 명령 전송
    private static let userCommands: Set<RemoteCommand> =
        [.play, .pause, .playPause, .next, .prev, .toggleRepeat, .toggleShuffle]
    func sendCommand(_ c: RemoteCommand) {
        // 외장하드(파일)를 재생 중이면 재생 관련 명령은 FWPlayer 로 보낸다
        if activeEngine == .files, routeToFiles(c) { return }
        // 연결이 없으면 조용히 사라지지 않고 바로 알린다(재생·이동·반복·셔플 같은 사용자 조작만)
        if Self.userCommands.contains(c) {
            guard requireConnection() else { return }
            Haptics.light()
        }
        multipeer.send(Packet(command: CommandMessage(command: c, volume: nil),
                              nowPlaying: nil))
        if c == .next || c == .prev { verifyTrackChangeArrives() }
    }

    private var skipVerifyToken = UUID()
    /// 곡 넘기기 뒤 1.5초 안에 새 곡 정보가 하나도 안 왔으면(빠르게 넘길 때 중간 갱신을 놓친 경우) 본체에 곡 정보를 다시 요청한다.
    private func verifyTrackChangeArrives() {
        let skipAt = Date()
        let token = UUID()
        skipVerifyToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.skipVerifyToken == token, self.activeEngine == .appleMusic else { return }
            if self.lastNowPlayingAt < skipAt {
                AppLog.shared.add("곡 정보", "곡을 넘겼는데 1.5초 동안 새 곡 정보가 없어 본체에 다시 요청")
                self.multipeer.send(Packet(command: CommandMessage(command: .syncNowPlaying, volume: nil), nowPlaying: nil))
                // 다시 요청해도 2초 안에 답이 없고 핑 응답까지 멎었으면 막힌 연결이다(다시 붙으면 지금 곡을 새로 받는다)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.lastNowPlayingAt < skipAt, !LocalLoopback.isOn else { return }
                    self.multipeer.reconnectIfSilent(for: 3)
                }
            }
        }
    }

    /// final == false: 드래그 중간값(unreliable, 에코 없음). true: 손을 뗀 최종값(reliable, 정확한 상태 에코).
    func sendVolume(_ v: Float, final: Bool = true) {
        if final { Haptics.light() }
        if activeEngine == .files {
            // FWPlayer 가 비트퍼펙트·DSD(DoP) 중이면 앱 볼륨을 100% 로 고정하므로, 그 판단은 FWPlayer 에 맡기고 값만 보낸다
            fw.setVolume(Double(v))
            return
        }
        multipeer.send(Packet(command: CommandMessage(command: .setVolume, volume: v, quiet: final ? nil : true)),
                       reliable: final)
    }

    /// 진행바 드래그 → 구간 이동.
    func sendSeek(to time: Double) {
        if activeEngine == .files {
            fw.seek(to: time)
            return
        }
        multipeer.send(Packet(command: CommandMessage(command: .seek, seekTime: time)))
    }

    // MARK: - 리모컨: 가사

    /// 곡이 바뀌면 가사를 다시 찾는다: 곡 내장 가사 → LRCLIB.
    func updateLyrics(for np: NowPlayingMessage) {
        guard !np.title.isEmpty, np.title != "재생 중인 곡 없음" else { return }
        let key = LyricsService.key(title: np.title, artist: np.artist)

        // 내장 가사는 곡 정보보다 늦게 실려 올 수 있으므로 같은 곡이어도 반영한다.
        if let embedded = np.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines), !embedded.isEmpty {
            lyricsKey = key
            if lyricsLoading { lyricsLoading = false }   // 같은 값이라도 넣으면 화면이 다시 그려진다
            let synced = LyricsService.parseLRC(embedded)
            let l = Lyrics(plain: synced.isEmpty ? embedded : nil,
                           synced: synced.isEmpty ? nil : synced,
                           source: "곡 내장 가사")
            if lyrics != l { lyrics = l }
            return
        }
        guard key != lyricsKey else { return }
        lyricsKey = key
        lyrics = nil
        lyricsLoading = true
        let title = np.title, artist = np.artist, album = np.album
        // 곡 길이를 알면 같이 보내 정확도를 높인다(진행 위치 패킷이 곡 정보보다 늦을 수 있어 잠시 대기)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self, self.lyricsKey == key else { return }
            let duration = self.playback?.duration
            let found = await LyricsService.shared.lyrics(title: title, artist: artist, album: album,
                                                          duration: duration)
            guard self.lyricsKey == key else { return }   // 그새 곡이 바뀌었으면 폐기
            self.lyrics = found
            self.lyricsLoading = false
        }
    }

    // MARK: - 리모컨 → 라이브러리 목록 요청 / 재생

    /// 라이브러리 목록을 요청한다. 이미 받아둔 목록이 있으면 force 일 때만 다시 요청.
    func requestLibrary(_ request: LibraryRequest, force: Bool = false) {
        guard multipeer.isConnected else { return }
        if !force, libraryLists[request] != nil, !staleCachedRequests.contains(request) { return }
        if libraryLoading.contains(request) { return }
        libraryLoading.insert(request)
        libraryRequestedAt[request] = Date()
        let token = UUID()
        libraryLoadingTokens[request] = token
        multipeer.send(Packet(command: CommandMessage(command: .requestLibrary, library: request)))
        // 응답이 오지 않으면(연결 끊김 등) 로딩 표시를 풀어 다시 시도할 수 있게 한다.
        // 그사이 같은 요청을 다시 보냈다면 그 요청의 타이머가 처리하므로 건드리지 않는다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.libraryLoadingTokens[request] == token else { return }
            self.libraryLoadingTokens[request] = nil
            self.libraryLoading.remove(request)
        }
    }

    /// '현재 앨범' / '현재 플레이리스트' 를 이전 결과를 지우고 새로 요청한다.
    func requestCurrent(_ category: LibraryCategory) {
        let req = LibraryRequest(category: category, current: true)
        libraryLists[req] = nil
        libraryLoading.remove(req)
        libraryLoadingTokens[req] = nil
        requestLibrary(req, force: true)
    }

    /// 지정한 곡들을 이 순서의 재생 큐로 만들어 첫 곡부터 재생한다('지금 재생' / '여기서부터 재생').
    func playEntries(_ entries: [QueueEntry], qualityFirst: Bool = true) {
        guard !entries.isEmpty else { return }
        if qualityFirst, qualityFirstOn, fw.isConnected {
            Task { @MainActor in
                if await playQualityFirst(entries) { return }
                playEntries(entries, qualityFirst: false)
            }
            return
        }
        playLibrary(PlayLibraryRequest(category: .songLibrary, queue: entries))
    }

    /// 지금 재생 중인(또는 일시정지한) 곡이 있는지
    var hasCurrentTrack: Bool {
        guard let np = nowPlaying else { return false }
        return !np.title.isEmpty && np.title != "재생 중인 곡 없음"
    }

    /// 곡 행을 탭해 재생: 이미 재생 중인 곡이 있으면 고른 곡을 바로 재생하고, 아직 재생하지 않은 곡들은
    /// 그 뒤에 이어진다(대기열이 지워지지 않는다). 듣던 곡은 다시 나오지 않는다.
    /// 대기열을 아는지는 이 기기(리모컨)가 판단하지 않는다 — 아이폰이 가진 대기열 사본은 앱을 켠 직후나 다시 연결한 직후에는
    /// 비어 있어서, 그걸로 판단하면 대기열을 덮어쓰게 됐다. 순서를 아는지 모르는지는 이 폰가 정한다.
    /// 아무것도 재생 중이 아니면 예전처럼 fromHere(목록에서 그 곡부터 끝까지 재생)를 실행한다.
    func playNow(_ item: LibraryItem, fromHere: () -> Void) {
        guard hasPlayingQueue else {
            fromHere()
            return
        }
        playEntriesNow([queueEntry(item)])
    }

    /// 재생한 곡 목록의 index 번째 곡부터 가장 최근 곡까지를 대기열 맨 앞에 넣어 다시 재생한다.
    /// 남은 대기열은 그 뒤에 이어진다. 옮겨진 곡들은 재생한 곡 목록에서 빠진다.
    func playFromHistory(at index: Int) {
        guard index >= 0, index < appQueueHistory.count else { return }
        let entries = Array(appQueueHistory[index...])
        appQueueHistory = Array(appQueueHistory[..<index])   // 화면은 먼저 바꾸고 이 폰가 확정한다
        playLibrary(PlayLibraryRequest(category: .songLibrary, queue: entries, keepQueue: true, trimHistoryFrom: index))
    }

    /// 목록 곡 → 대기열 항목
    func queueEntry(_ item: LibraryItem) -> QueueEntry {
        QueueEntry(id: item.id, title: item.title, artist: item.artistName, storeID: item.storeID)
    }

    func playLibrary(_ request: PlayLibraryRequest, showNowPlaying: Bool = true) {
        prepareAppleMusicEngine()
        multipeer.send(Packet(command: CommandMessage(command: .playLibrary, play: request)))
        markAwaitingPlayback()
        if showNowPlaying { withAnimation { self.showNowPlaying = true } }
    }

    /// 새 곡 정보가 올 때까지 이전 곡이 그대로 보이지 않도록 '재생 준비 중' 으로 표시한다.
    func markAwaitingPlayback() {
        awaitingPlayback = true
        awaitingFromTitle = nowPlaying?.title
        let token = UUID()
        awaitingToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            // 같은 곡을 다시 고른 경우 등 제목이 안 바뀌어도 3초 뒤에는 해제
            guard let self, self.awaitingToken == token else { return }
            self.awaitingPlayback = false
        }
    }

    /// 리모컨에서 보간한 현재 경과 시간(초) — 재생 중이면 받은 시점부터 흐른 시간을 더함
    /// 받은 진행 위치를 반영한다. 위치는 1초마다 오지만 화면은 받은 값에서 스스로 시간을 더해 그리므로(TimelineView),
    /// 그렇게 짐작한 값과 거의 같으면 그대로 둔다. 매번 바꾸면 이 모델을 보는 화면이 전부 1초마다 다시 그려진다
    /// (구형 iPad 에서 대기열 화면이 5초에 15번 다시 그려졌다).
    func applyPlayback(_ pos: PlaybackPosition) {
        if let p = playback, p.isPlaying == pos.isPlaying, abs(p.duration - pos.duration) < 0.5,
           abs(currentElapsed() - pos.elapsed) < 1.5 { return }
        playback = pos
        playbackReceivedAt = Date()
    }

    func currentElapsed() -> Double {
        guard let p = playback else { return 0 }
        let extra = p.isPlaying ? Date().timeIntervalSince(playbackReceivedAt) : 0
        return min(p.duration, max(0, p.elapsed + extra))
    }

    /// 캐시에 없는 앨범아트를 이 폰에 요청. 5초 안에 못 받으면 다음 곡 정보에서 다시 요청할 수 있게 푼다.
    private func requestArtwork(_ id: String) {
        guard !pendingArtwork.contains(id) else { return }
        pendingArtwork.insert(id)
        multipeer.send(Packet(command: CommandMessage(command: .requestArtwork, artworkID: id)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.pendingArtwork.remove(id)
        }
    }

    /// 지금 곡의 큰 그림을 구한다. 본체 안의 화면이고 엔진이 그림을 갖고 있으면 바로 엔진에 요청하고,
    /// 다른 기기의 리모트이거나 엔진도 아직 그림이 없으면 Apple 에서 직접 받아 본다. 못 받거나 4초가 지나면 본체에 요청한다.
    private func obtainArtwork(for np: NowPlayingMessage) {
        let id = np.artworkID
        if LocalLoopback.isOn, let id { requestArtworkUntilArrived(id); return }
        guard !np.title.isEmpty, np.title != "재생 중인 곡 없음", !PlaceholderTitle.isPlaceholder(np.title) else { return }
        let start = directArtwork.fetch(storeID: np.storeID, title: np.title, artist: np.artist, album: np.album,
                                        knownURL: np.storeID.flatMap { catalogArt.url(for: $0) }) { [weak self] data in
            guard let self, var cur = self.nowPlaying, cur.title == np.title, cur.artist == np.artist, self.activeEngine == .appleMusic else { return }
            guard let data else { self.requestHostArtworkIfMissing(); return }
            if let id = cur.artworkID, self.remoteArtwork.contains(id) { return }   // 본체 그림이 먼저 왔다
            self.artworkWaitID = nil
            cur.artworkJPEG = data
            self.nowPlaying = cur
            self.updateAccent(from: data)
        }
        switch start {
        case .started, .running:   // 받는 중(미리 받기 포함)이어도 실패할 수 있으니 4초 뒤 한 번 확인한다
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, self.nowPlaying?.title == np.title else { return }
                self.requestHostArtworkIfMissing()
            }
        case .recentlyFailed: if let id { requestArtworkUntilArrived(id) }
        }
    }

    private func requestHostArtworkIfMissing() {
        guard let cur = nowPlaying, activeEngine == .appleMusic, let id = cur.artworkID, artworkWaitID != id, !remoteArtwork.contains(id),
              directArtwork.value(storeID: cur.storeID, title: cur.title, artist: cur.artist) == nil else { return }
        AppLog.shared.add("앨범아트", "Apple 에서 직접 받지 못해 본체에 요청 — \(cur.title)")
        requestArtworkUntilArrived(id)
    }

    /// 곡이 바뀌고 1초 뒤, 다음 곡들의 그림을 미리 받아 둔다(대기열에 곡 ID 가 있는 것만).
    private func scheduleDirectPrefetch() {
        guard !LocalLoopback.isOn else { return }
        let token = UUID()
        directPrefetchToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.directPrefetchToken == token else { return }
            for e in self.appQueue.prefix(3) {
                guard let sid = e.storeID, self.directArtwork.value(storeID: sid, title: e.title, artist: e.artist ?? "") == nil else { continue }
                self.directArtwork.fetch(storeID: sid, title: e.title, artist: e.artist ?? "", album: "",
                                         knownURL: self.catalogArt.url(for: sid)) { [weak self] data in
                    // 받는 사이 이 곡으로 넘어왔으면 바로 보여 준다
                    guard let self, let data, var cur = self.nowPlaying, self.activeEngine == .appleMusic,
                          cur.title == e.title, cur.storeID == sid else { return }
                    self.artworkWaitID = nil
                    cur.artworkJPEG = data
                    self.nowPlaying = cur
                    self.updateAccent(from: data)
                }
            }
        }
    }

    /// 지금 곡의 큰 그림이 올 때까지 2.5초마다 다시 요청한다(최대 8번). 곡이 바뀌면 그만둔다.
    private func requestArtworkUntilArrived(_ id: String) {
        guard artworkWaitID != id else { return }
        artworkWaitID = id
        artworkWaitSince = Date()
        requestArtwork(id)
        retryArtwork(id, startedAt: Date(), left: 8)
    }

    private func retryArtwork(_ id: String, startedAt: Date, left: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.artworkWaitID == id else { return }
            guard self.nowPlaying?.artworkID == id, !self.remoteArtwork.contains(id) else { self.artworkWaitID = nil; return }
            AppLog.shared.add("앨범아트", "\(Int(Date().timeIntervalSince(startedAt)))초째 큰 그림이 오지 않음 (\(self.multipeer.transportName))")
            guard left > 1 else { self.artworkWaitID = nil; return }
            self.pendingArtwork.remove(id)
            self.requestArtwork(id)
            self.retryArtwork(id, startedAt: startedAt, left: left - 1)
        }
    }

    // MARK: - 포인트 컬러(앨범아트 → 액센트)
    private static let ciContext = CIContext(options: [.workingColorSpace: NSNull()])
    /// 같은 곡정보가 반복 수신될 때(볼륨 변경 등) 재계산을 피하기 위한 캐시
    private var lastArtwork: Data?

    /// 앨범아트의 평균색을 구해 채도/밝기를 보정한 포인트 컬러로 갱신. 아트 없으면 흰색.
    func updateAccent(from data: Data?) {
        guard data != lastArtwork else { return }   // 아트가 그대로면 스킵
        lastArtwork = data
        let color = data.flatMap { Self.dominantColor(from: $0) } ?? .white
        withAnimation(.easeInOut(duration: 0.5)) { accent = color }
    }

    /// CIAreaAverage 로 대표색을 뽑고, 너무 칙칙하지 않도록 HSB 보정
    private static func dominantColor(from data: Data) -> Color? {
        guard let ui = UIImage(data: data), let cg = ui.cgImage else { return nil }
        let input = CIImage(cgImage: cg)
        let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: input,
            kCIInputExtentKey: CIVector(cgRect: input.extent)
        ])
        guard let output = filter?.outputImage else { return nil }

        var px = [UInt8](repeating: 0, count: 4)
        ciContext.render(output, toBitmap: &px, rowBytes: 4,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                         format: .RGBA8, colorSpace: nil)

        let base = UIColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255,
                           blue: CGFloat(px[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        base.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // 어두운 배경에서 또렷하게 보이도록 채도·밝기 하한 보정
        s = min(1, max(s, 0.55))
        b = min(1, max(b, 0.75))
        return Color(hue: Double(h), saturation: Double(s), brightness: Double(b))
    }
}
