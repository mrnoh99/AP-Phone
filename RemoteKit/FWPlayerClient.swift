import Foundation
import Network
import Combine
import Security

// 이 앱의 플레이어(외장하드·파일 재생 앱)를 찾아 연결하고 조종한다.
// FWPlayerRemote 의 RemoteBrowser · RemoteSession · PairedPINStore 를 PhoneToPad 용으로 하나로 합친 것:
// 같은 와이파이의 `_allplayer._tcp` 를 찾고, PIN 으로 인증하고(한 번 맞으면 키체인에 저장), 상태를 받고, 명령을 보낸다.
// 화면(재생 화면·미니 플레이어)은 PhoneToPad 의 것을 그대로 쓰므로, 여기서는 연결과 데이터만 다룬다.
// AppModel 이 MainActor 가 아니라서 이 클래스도 MainActor 로 표시하지 않고, 모든 상태 변경을 메인 스레드에서 한다.

struct FWDiscoveredPlayer: Identifiable, Hashable {
    let name: String
    let endpoint: NWEndpoint
    var id: String { name }

    static func == (lhs: FWDiscoveredPlayer, rhs: FWDiscoveredPlayer) -> Bool { lhs.endpoint == rhs.endpoint }
    func hash(into hasher: inout Hasher) { hasher.combine(endpoint) }
}

final class FWPlayerClient: ObservableObject {
    enum Status: Equatable {
        case idle                 // 찾기를 시작하지 않음(리모컨 역할이 아님)
        case searching            // 같은 와이파이에서 찾는 중
        case connecting
        case awaitingPIN
        case authenticating
        case connected
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "사용 안 함"
            case .searching: return "이 앱의 플레이어를 찾는 중…"
            case .connecting: return "AllPlayer에 연결 중…"
            case .awaitingPIN: return "PIN 입력이 필요합니다"
            case .authenticating: return "PIN 확인 중…"
            case .connected: return "연결됨"
            case .failed(let why): return "연결 실패 — \(why)"
            }
        }
    }

    @Published private(set) var status: Status = .idle {
        didSet {
            if status == .connected || status == .awaitingPIN || status == .idle { unattachedSince = nil }
            else if unattachedSince == nil { unattachedSince = Date() }
            if status == .connected { pauseBrowserSoon() } else { resumeBrowser() }
        }
    }
    /// 못 붙은 상태가 시작된 때. 방금 끊긴 것과 오래 못 붙는 것을 구별한다.
    private var unattachedSince: Date?
    @Published private(set) var players: [FWDiscoveredPlayer] = []
    @Published private(set) var playerName: String?
    @Published private(set) var needsPINEntry = false
    private var fallbackTried = Set<String>()
    private var cachedAddressRetried = false
    private static let lastPINAccount = "__last__"
    @Published private(set) var authError: String?
    @Published private(set) var state: FWPlaybackState?
    /// 이 폰가 소유한 '이어서 재생 예정' 목록(이 폰가 보낸 것을 그대로 보여 준다)
    @Published private(set) var chain: [FWRemoteChainItem] = []
    /// 재생 위치. 위치는 계속 바뀌므로 `state` 와 달리 화면에 변경을 알리지 않는다(`state.currentTime` 은 낡은 값일 수 있다).
    private(set) var currentTime: TimeInterval = 0
    /// `state` 는 그대로인데 상태 메시지가 온 때(재생 위치만 바뀌었거나 똑같은 상태)
    let positionTick = PassthroughSubject<Void, Never>()
    /// 대기열 곡의 준비 비율. 받는 동안 자주 바뀌므로 따로 두어, 그 글씨만 다시 그린다.
    let readiness = FWQueueReadiness()
    /// 파일 찾기(`matchFiles`) 답을 기다리는 곳(요청 tag → 이어받기)
    private var matchWaiters: [String: CheckedContinuation<FWRemoteFileMatches?, Never>] = [:]
    /// FWPlayer 가 재생 오류를 알려 올 때(화면에 토스트로 보여 주려고 AppModel 이 건다)
    var onPlayerError: ((String) -> Void)?
    @Published private(set) var library: FWRemoteLibrary?
    @Published private(set) var listings: [String: FWRemoteListing] = [:]
    /// 마지막 이름 검색 결과(외장하드 곡·폴더)
    @Published private(set) var searchResults: FWRemoteSearchResults?
    /// 목록 행용 작은 커버(`sourceID::path` → JPEG). 이 앱의 플레이어 가 읽을 수 있는 로컬 파일만 온다.
    @Published private(set) var thumbByTrack: [String: Data] = [:]
    /// 서버 전체 표지 찾기(찾은 후보와 진행 상황)
    @Published private(set) var coverScan: FWCoverScanState?
    /// 본체가 보낸 짧은 결과 안내(표지를 찾았는지, NAS 에 썼는지 등)를 보여 준다.
    var onNotice: ((String) -> Void)?
    /// 이미 요청한 곡(응답이 없는 곡을 되풀이해 묻지 않는다) · 모아서 보낼 대기 목록
    private var thumbRequested: Set<String> = []
    private var thumbPending: [FWRemoteQueueTrack] = []
    private var thumbFlushTask: Task<Void, Never>?
    /// 곡별 앨범아트(JPEG). 플레이어가 상태와 따로 보내 준다.
    @Published private(set) var artworkByTrack: [String: Data] = [:]
    @Published private(set) var catalogByTrack: [String: FWRemoteCatalogInfo] = [:]
    /// 방금 누른 즐겨찾기(소스+경로 → 켬/끔). FWPlayer 가 목록을 새로 보내 주면 그 값으로 대신한다.
    @Published private(set) var favoriteOverrides: [String: Bool] = [:]

    /// 같은 기기의 FWPlayer 를 지켜보기만 할 때(이 폰 PhoneToPad): 이 이름의 플레이어에만 연결하고,
    /// 저장된 PIN 이 없으면 `autoPIN`(FWPlayer 의 고정 PIN)으로 곧바로 인증한다. 리모컨 역할에서는 쓰지 않는다.
    var monitorPlayerName: String?
    var autoPIN: String?
    /// 인증에 성공했을 때(그때 쓴 PIN). 리모트가 Apple Music 연결 코드를 맞추는 데 쓴다.
    var onAuthenticated: ((String) -> Void)?
    /// 지금 연결한 본체의 고정 번호(본체가 첫 인사로 알려 준다. 예전 본체면 nil)
    private(set) var hostID: String?

    var isConnected: Bool { status == .connected }
    var isPlaying: Bool { state?.isPlaying ?? false }

    /// 마지막으로 연결한 플레이어 이름(여럿이 보일 때 우선 연결)
    private static let lastPlayerKey = "fwplayer.lastPlayer"

    private var browser: NWBrowser?
    private let browserQueue = DispatchQueue(label: "phonetopad.fwbrowser")
    private var endpoint: NWEndpoint?
    private var link: FWLink?
    private var pendingPIN: String?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectDelay: TimeInterval = 1
    private var staleMonitorTask: Task<Void, Never>?
    private var connectWatchdogTask: Task<Void, Never>?
    private var lastMessageDate = Date()
    private var lastResync = Date.distantPast
    /// 본체 대기열의 사본(이 연결)
    private var queueMirror = FWQueueMirror()
    /// 화면의 대기열이 아직 본체와 다른가(바뀐 큰 대기열을 받는 중)
    var isQueueIncomplete: Bool { queueMirror.isWaiting }
    /// 지금 가진 목록들이 어느 본체의 것인지(찾은 이름, 본체가 알려 준 이름)
    private var cacheOwner: String?
    private var cacheDevice: String?
    /// 이번 연결에서 받은 폴더 목록(다시 연결한 뒤에는 보이는 목록을 한 번 새로 받는다)
    private var freshListings: Set<String> = []
    private var isBackgrounded = false
    /// 화면이 안 보이는 동안 true — 화면용 상태 갱신을 줄인다(ContentView 가 설정).
    var isBackgroundUI = false
    private var started = false
    /// 연결하려는 플레이어의 Bonjour 이름(주소가 바뀌어도 같은 플레이어인지 알아보는 기준)
    private var currentPlayerName: String?
    /// Bonjour 로 찾은 최신 주소 / 지난번에 연결했던 주소(IPv4). 첫 시도는 지난번 주소로 바로, 안 되면 Bonjour 주소로.
    private var bonjourEndpoint: NWEndpoint?
    private var directEndpoint: NWEndpoint?
    /// 이번 찾기에서 연결을 시도한 횟수(첫 시도만 지난번 주소를 우선)
    private var attempt = 0
    private var browserBackoff: TimeInterval = 2
    private var browserRestartTask: Task<Void, Never>?

    // MARK: - 시작 · 중지

    /// 리모컨 역할이 시작되면 호출: 같은 와이파이에서 FWPlayer 를 찾아 자동 연결한다.
    func start() {
        guard !started else { return }
        started = true
        status = .searching
        attempt = 0
        if LocalLoopback.isOn { startLocal(); return }
        startBrowser()
        // 지난번에 연결했던 주소가 있으면 찾기를 기다리지 않고 곧바로 붙어 본다 — Bonjour 이름 찾기와 주소 확인에 걸리는 시간을 건너뛴다.
        if endpoint == nil, let direct = Self.cachedDirectEndpoint() {
            directEndpoint = direct.endpoint
            endpoint = direct.endpoint
            currentPlayerName = direct.name
            playerName = direct.name
            AppLog.shared.add("AllPlayer", "지난번 주소로 바로 연결 시도 — \(direct.host)")
            connect()
        }
    }

    /// AP-Phone: 이 앱 안의 엔진이 리스너를 올리면(포트가 적힘) 127.0.0.1 로 바로 붙는다. Bonjour 는 쓰지 않는다.
    private func startLocal() {
        localTask?.cancel()
        localTask = Task { [weak self] in
            while !Task.isCancelled {
                let done: Bool = await MainActor.run {
                    guard let self, self.started else { return true }
                    if self.endpoint != nil { return true }   // 다른 경로(재연결)가 이미 붙는 중 — 계속 돌며 기다리지 않는다
                    guard let port = LocalLoopback.filePort else { return false }
                    self.playerName = "이 기기"
                    self.currentPlayerName = "이 기기"
                    self.endpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
                    self.connect()
                    return true
                }
                if done { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }
    private var localTask: Task<Void, Never>?

    /// Bonjour 찾기. 실패하면(예: DNS-SD 가 일시적으로 NoMemory 를 돌려줌) 멈추지 않고 잠시 뒤 다시 시작한다.
    private func startBrowser() {
        guard started, browser == nil, !browserPaused else { return }
        let params = NWParameters()
        // 원래 FWPlayerRemote 와 같게 P2P(AWDL) 경로도 찾는다: Mac 의 AllPlayer 처럼 네트워크가 다른 기기도 찾아야 한다.
        // 같은 공유기에서는 지난번 IPv4 주소로 먼저 붙으므로(connect) 느려지지 않는다. 연결 자체의 매개변수는 그대로다.
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: fwRemoteServiceType, domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { r -> FWDiscoveredPlayer? in
                guard case let .service(name, _, _, _) = r.endpoint else { return nil }
                return FWDiscoveredPlayer(name: name, endpoint: r.endpoint)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async { self?.playersFound(found) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async { self?.browserStateChanged(state) }
        }
        browser.start(queue: browserQueue)
        self.browser = browser
        AppLog.shared.add("AllPlayer", "AllPlayer 찾기 시작")
    }

    /// 연결된 뒤에는 찾기를 멈춘다. P2P(AWDL) 찾기를 계속 켜 두면 와이파이 전송이 자주 멈춘다. 끊기면 다시 찾는다.
    private var browserPaused = false

    private func pauseBrowserSoon() {
        guard !LocalLoopback.isOn else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.started, self.status == .connected, !self.browserPaused, !self.hostSearching else { return }
            self.browserPaused = true
            self.browserRestartTask?.cancel()
            self.browserRestartTask = nil
            self.browser?.cancel()
            self.browser = nil
        }
    }

    /// "본체 바꾸기" 화면이 떠 있는 동안: 연결을 유지한 채 다른 본체를 찾는다
    private var hostSearching = false

    func beginHostSearch() {
        guard !LocalLoopback.isOn else { return }
        hostSearching = true
        if browserPaused { resumeBrowser() } else { startBrowser() }
    }

    func endHostSearch() {
        guard hostSearching else { return }
        hostSearching = false
        if status == .connected { pauseBrowserSoon() }
    }

    /// 연결한 본체가 목록(`players`)에 보이는 이름. `playerName` 은 본체가 스스로 밝힌 이름이라 다를 수 있다.
    var connectedServiceName: String? { isConnected ? currentPlayerName : nil }

    private func resumeBrowser() {
        guard browserPaused else { return }
        browserPaused = false
        startBrowser()
    }

    private func browserStateChanged(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            browserBackoff = 2
            AppLog.shared.add("AllPlayer", "찾기 준비됨")
        case .waiting(let error):
            AppLog.shared.add("AllPlayer", "찾기 대기 — \(error) (로컬 네트워크 권한을 확인하세요)")
        case .failed(let error):
            AppLog.shared.add("AllPlayer", "찾기 실패 — \(error) (\(Int(browserBackoff))초 뒤 다시 시작)")
            browser?.cancel()
            browser = nil
            scheduleBrowserRestart()
        default:
            break
        }
    }

    private func scheduleBrowserRestart() {
        guard started, browserRestartTask == nil else { return }
        let delay = browserBackoff
        browserBackoff = min(browserBackoff * 2, 10)
        browserRestartTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                self.browserRestartTask = nil
                self.startBrowser()
            }
        }
    }

    /// 역할을 바꾸거나 앱을 끝낼 때: 찾기와 연결을 모두 멈춘다(저장한 PIN 과 지난번 주소는 남긴다).
    func stop() {
        started = false
        localTask?.cancel()
        localTask = nil
        browser?.cancel()
        browser = nil
        browserRestartTask?.cancel()
        browserRestartTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        teardown()
        players = []
        endpoint = nil
        bonjourEndpoint = nil
        directEndpoint = nil
        currentPlayerName = nil
        resetCachedData()
        status = .idle
        needsPINEntry = false
    }

    /// 찾기를 처음부터 다시(연결이 안 될 때 수동으로). 막 취소한 직후 곧바로 새로 만들면 DNS-SD 가 실패할 수 있어 잠깐 쉰다.
    func rescan() {
        guard started else { start(); return }
        if LocalLoopback.isOn {
            AppLog.shared.add("AllPlayer", "이 기기의 엔진에 다시 연결")
            NotificationCenter.default.post(name: .apphoneRestartLocalListener, object: nil)
            reconnectTask?.cancel(); reconnectTask = nil
            endpoint = nil
            teardown()
            status = .connecting
            startLocal()
            return
        }
        AppLog.shared.add("AllPlayer", "다시 찾기")
        browserPaused = false
        browser?.cancel()
        browser = nil
        browserRestartTask?.cancel()
        browserRestartTask = nil
        browserBackoff = 2
        reconnectTask?.cancel()
        reconnectTask = nil
        teardown()   // 보던 목록은 다른 본체에 붙을 때만 비운다(connect)
        endpoint = nil
        bonjourEndpoint = nil
        directEndpoint = nil
        currentPlayerName = nil
        players = []
        attempt = 0
        status = .searching
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.startBrowser() }
    }

    // MARK: - 찾은 플레이어

    private func playersFound(_ found: [FWDiscoveredPlayer]) {
        players = found
        guard started else { return }
        // 이미 연결하려는 플레이어가 보이면 연결을 다시 만들지 않는다(같은 서비스가 주소만 조금 달리 올 수 있음).
        // 최신 Bonjour 주소만 기억해 두고, 지난번 주소로 시도하다 안 되면 다음 시도에서 이것을 쓴다.
        if let name = currentPlayerName, let match = found.first(where: { $0.name == name }) {
            bonjourEndpoint = match.endpoint
            if endpoint == nil {
                endpoint = match.endpoint
                connect()
            }
            return
        }
        // 연결된 채로 찾는 중("본체 바꾸기")에는 목록만 고친다. 쓰던 본체가 늦게 보인다고 다른 본체로 저절로 넘어가지 않는다
        if status == .connected { return }
        // 연결할 플레이어: 마지막에 쓴 것, 없으면 하나뿐일 때 그것
        if let mine = monitorPlayerName {
            // 지켜보기 전용: 이 기기의 FWPlayer 만(다른 기기의 FWPlayer 에는 붙지 않는다)
            if let choice = found.first(where: { $0.name == mine }) ?? found.first(where: { $0.name.hasPrefix(mine) }) { connect(to: choice) }
            return
        }
        let last = UserDefaults.standard.string(forKey: Self.lastPlayerKey)
        var choice = found.first { $0.name == last } ?? (found.count == 1 ? found.first : nil)
        // 본체가 광고를 다시 올리면 "이름 (2)" 로 바뀌어 보일 수 있다. 쓰던 이름이 안 보이고 번호만 다른 것이 하나뿐이면 같은 본체로 본다
        if let last, let same = Self.renumbered(last, in: found.map(\.name)), !found.contains(where: { $0.name == last }),
           let p = found.first(where: { $0.name == same }) {
            AppLog.shared.add("AllPlayer", "쓰던 본체(\(last))가 \(same) 이름으로 보임 — 같은 본체로 연결")
            if FWPINStore.pin(for: same) == nil, let pin = FWPINStore.pin(for: last) { FWPINStore.save(pin, for: same) }
            connect(to: p)
            return
        }
        // 와이파이가 흔들려 쓰던 본체가 잠깐 안 보일 때, 보이는 다른 본체 하나에 멋대로 갈아타지 않는다
        // (그쪽은 PIN 이 저장돼 있지 않아 PIN 을 다시 묻게 된다). 갈아타는 것은 그 본체의 PIN 이 이미 저장돼 있을 때만.
        if let c = choice, c.name != last, !LocalLoopback.isOn, last != nil, FWPINStore.pin(for: c.name) == nil {
            AppLog.shared.add("AllPlayer", "쓰던 본체(\(last ?? ""))가 안 보임 — 다른 본체(\(c.name))로 자동 전환하지 않음")
            choice = nil
        }
        if let choice { connect(to: choice) }
    }

    /// 지정한 플레이어에 연결한다(여럿이 보일 때 사용자가 고른 경우 포함).
    /// 마지막으로 연결했던 본체 이름(여러 대가 보일 때 표시용)
    var lastPlayerName: String? { UserDefaults.standard.string(forKey: Self.lastPlayerKey) }

    /// Bonjour 가 이름이 겹칠 때 붙이는 " (2)" 같은 번호를 뗀 이름
    static func baseName(_ name: String) -> String {
        guard name.hasSuffix(")"), let r = name.range(of: " (", options: .backwards) else { return name }
        let number = name[r.upperBound...].dropLast()
        return !number.isEmpty && number.allSatisfy { $0 >= "0" && $0 <= "9" } ? String(name[..<r.lowerBound]) : name
    }

    /// 보이는 이름 가운데 번호만 다른 같은 이름이 정확히 하나면 그 이름.
    static func renumbered(_ last: String, in names: [String]) -> String? {
        let same = names.filter { $0 != last && baseName($0) == baseName(last) }
        return same.count == 1 ? same[0] : nil
    }

    /// 쓰던 본체는 안 보이고 다른 본체 하나만 보여서 자동으로 붙지 않고 있는 경우의 그 본체.
    /// 처음 연결(쓰던 본체 없음)이나 이미 그 본체에 붙는 중이면 nil — PIN 입력창과 겹쳐 뜨지 않게 한다.
    var otherHostOnly: FWDiscoveredPlayer? {
        guard players.count == 1, let p = players.first, let last = lastPlayerName,
              p.name != last, p.name != currentPlayerName else { return nil }
        return p
    }

    func connect(to player: FWDiscoveredPlayer) {
        UserDefaults.standard.set(player.name, forKey: Self.lastPlayerKey)
        playerName = player.name
        currentPlayerName = player.name
        bonjourEndpoint = player.endpoint
        endpoint = player.endpoint
        attempt = 0
        reconnectDelay = 1
        connect()
    }

    // MARK: - 지난번 주소(빠른 연결)

    private static let cacheHostKey = "fwplayer.lastHost"
    private static let cachePortKey = "fwplayer.lastPort"
    private static let cacheNameKey = "fwplayer.lastName"

    private static func cachedDirectEndpoint() -> (endpoint: NWEndpoint, host: String, name: String)? {
        let d = UserDefaults.standard
        guard let host = d.string(forKey: cacheHostKey), !host.isEmpty, !host.hasPrefix("127."),
              let name = d.string(forKey: cacheNameKey),
              let port = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: d.integer(forKey: cachePortKey))),
              port.rawValue != 0 else { return nil }
        // 지금 쓰는 본체의 주소일 때만. 예전에 쓰던 다른 기기(예: 꺼져 있는 Mac)에 먼저 붙으려다 시간을 버리지 않게
        if let last = d.string(forKey: lastPlayerKey), baseName(last) != baseName(name) { return nil }
        return (.hostPort(host: NWEndpoint.Host(host), port: port), host, name)
    }

    /// 연결이 붙으면 그 주소(IPv4 만)를 기억해 다음에 바로 쓴다. IP 가 바뀌어 안 붙으면 Bonjour 주소로 넘어가고 새 주소로 덮어쓴다.
    private func rememberAddress(of link: FWLink) {
        guard let remote = link.remoteEndpoint, case let .hostPort(host, port) = remote, case let .ipv4(address) = host else { return }
        let text = address.debugDescription
        let ip = text.components(separatedBy: "%").first ?? text
        guard !ip.hasPrefix("127.") else { return }   // 이 기기 안의 엔진(단독) 주소는 다른 기기용 캐시에 남기지 않는다
        let d = UserDefaults.standard
        d.set(ip, forKey: Self.cacheHostKey)
        d.set(Int(port.rawValue), forKey: Self.cachePortKey)
        if let name = currentPlayerName { d.set(name, forKey: Self.cacheNameKey) }
    }

    // MARK: - 연결

    private static var tcpParameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 4
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = false   // 같은 공유기 경로만(AWDL 을 타지 않는다)
        return params
    }

    private func connect() {
        guard started else { return }
        // AP-Phone: 엔진 리스너가 다시 올라와 포트가 바뀌었을 수 있다
        if LocalLoopback.isOn {
            if let port = LocalLoopback.filePort {
                endpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            } else {
                // 엔진 리스너가 아직 준비 안 됨(다시 올리는 중) — 포트가 적힐 때까지 기다렸다가 붙는다
                endpoint = nil
                teardown()
                status = .searching
                startLocal()
                return
            }
        }
        // 첫 시도는 지난번 주소(있으면)로 바로, 그다음부터는 Bonjour 로 찾은 최신 주소를 우선한다
        if attempt > 0, let fresh = bonjourEndpoint { endpoint = fresh }
        guard let endpoint else { return }
        attempt += 1
        teardown()
        // 같은 본체에 다시 붙는 동안에는 보던 화면(곡·대기열·폴더·표지)을 지우지 않는다. 다른 본체면 비운다.
        if let owner = cacheOwner, let name = currentPlayerName, owner != name { resetCachedData() }
        resetLinkData()
        status = .connecting
        authError = nil
        needsPINEntry = false
        AppLog.shared.add("AllPlayer", "연결 중 — \(playerName ?? "")")
        let connection = NWConnection(to: endpoint, using: Self.tcpParameters)
        let link = FWLink(connection: connection)
        link.onStateChange = { [weak self, weak link] state in
            guard let self else { return }
            switch state {
            case .ready:
                AppLog.shared.add("AllPlayer", "TCP 연결됨 — 인사 대기")
                if let link {
                    self.rememberAddress(of: link)
                    // 바뀐 것만 받겠다고 먼저 알린다. 예전 본체는 이 말을 버리고 예전처럼 전부 보낸다.
                    link.send(.command(.hello(lightState: true)))
                }
                self.attempt = 0
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                self.connectWatchdogTask?.cancel()
                self.connectWatchdogTask = nil
                self.reconnectDelay = 1
            case .waiting(let error):
                // 백그라운드에서 돌아온 직후 같은 때: 실패로 끝내지 않고 다시 시도한다
                AppLog.shared.add("AllPlayer", "연결 대기 — \(error)")
                self.status = .connecting
                self.scheduleReconnect()
            case .failed(let error):
                AppLog.shared.add("AllPlayer", "연결 끊김 — \(error)")
                self.teardown()
                self.status = .connecting
                self.scheduleReconnect()
            case .cancelled:
                if self.status != .idle { self.status = .connecting }
                self.reconnectIfNeeded()
            default:
                break
            }
        }
        link.onMessage = { [weak self] message in self?.handle(message) }
        // 큰 목록을 느리게 받는 중이면 다 받기 전이라도 살아 있는 연결이다(끊고 처음부터 다시 받지 않게)
        link.onActivity = { [weak self] in self?.lastMessageDate = Date() }
        self.link = link
        lastMessageDate = Date()
        link.start()
        startStaleMonitor()
        startConnectWatchdog()
    }

    /// 4초 안에 응답이 없으면(도달할 수 없는 주소로 멈춘 경우 등) 새로 시도한다
    private func startConnectWatchdog() {
        connectWatchdogTask?.cancel()
        connectWatchdogTask = Task { [weak self] in
            // 취소되면(새 연결이 옛 감시를 걷어 낼 때) 깨어나자마자 끝낸다. 무시하면 곧바로 다시 연결하는 루프가 된다
            // 이 폰가 곡을 불러오느라 바쁠 때는 인사가 4초보다 늦을 수 있다. 4초마다 계속 끊고 다시 붙으면 영영 못 붙으므로
            // 시도할수록 기다리는 시간을 늘린다(4→6→8…최대 14초).
            let wait = min(4 + 2 * max((self?.attempt ?? 1) - 1, 0), 14)
            do { try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000) } catch { return }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.status == .connecting, !self.isBackgrounded else { return }
                AppLog.shared.add("AllPlayer", "4초 안에 응답이 없어 다시 연결(본체에서 AllPlayer 가 앞에 있는지 확인)")
                self.reconnect()
            }
        }
    }

    /// 플레이어는 2초마다 상태를 보내므로 10초 넘게 아무것도 안 오면 죽은 연결이다 — 다시 연결한다(곡을 불러오는 동안 잠깐 늦어질 수 있어 5초에서 늘림)
    private func startStaleMonitor() {
        staleMonitorTask?.cancel()
        staleMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                let stale: Bool = await MainActor.run {
                    guard let self, self.status == .connected, !self.isBackgrounded else { return false }
                    return Date().timeIntervalSince(self.lastMessageDate) > 10
                }
                if stale {
                    await MainActor.run { self?.reconnect() }
                    return
                }
            }
        }
    }

    /// AllPlayer 가 재생 오류를 알려 오면 로그와 토스트로 보여 준다. 재생·불러오는 중 전환도 로그에 남겨 "재생이 안 된다" 때 단서가 되게 한다.
    private func logPlayerChanges(old: FWPlaybackState?, new: FWPlaybackState) {
        if new.errorMessage != old?.errorMessage, let message = new.errorMessage, !message.isEmpty {
            AppLog.shared.add("AllPlayer", "재생 오류 — \(message)")
            onPlayerError?(message)
        }
        if old == nil || new.isPlaying != old?.isPlaying || new.isLoading != old?.isLoading {
            AppLog.shared.add("AllPlayer", "상태 — \(new.isLoading ? "불러오는 중" : (new.isPlaying ? "재생 중" : "멈춤"))")
        }
    }

    func reconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectDelay = 1
        connect()
    }

    private func scheduleReconnect() {
        guard started, !isBackgrounded, reconnectTask == nil else { return }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 8)
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                self.reconnectTask = nil
                guard !self.isBackgrounded, self.status != .connected else { return }
                self.connect()
            }
        }
    }

    private func reconnectIfNeeded() {
        guard started, !isBackgrounded, link == nil else { return }
        scheduleReconnect()
    }

    /// 앱이 다시 앞으로 오면: 백그라운드에서 소켓이 끊겼을 수 있으니 새로 연결한다
    func appDidBecomeActive() {
        isBackgrounded = false
        guard started else { return }
        // 오래 뒤에 돌아오면 Bonjour 찾기가 죽어 있을 수 있어, 찾은 플레이어가 없을 때는 찾기를 새로 시작한다
        if players.isEmpty, browser != nil { rescan(); return }
        if endpoint != nil { reconnect() }
    }

    /// 백그라운드에서 앱이 살아 있는 동안(무음 오디오 유지) 주기적으로 부른다: 연결이 안 된 채로 찾기만 하고 있으면 다시 시도한다.
    /// 포그라운드로 돌아와야 붙던 문제를 줄이기 위한 것이다. 연결 중·PIN 입력 중에는 건드리지 않는다.
    func healIfDisconnected() {
        guard started, !isBackgrounded else { return }
        // AP-Phone: 15초 넘게 이 기기의 엔진에 못 붙고 있으면 엔진의 접속 창구가 죽은 것일 수 있어 새로 올리게 한다
        // (이 함수는 20초마다 불리므로, 막 붙는 중에 걸린 것이면 멀쩡한 창구를 닫지 않는다)
        if LocalLoopback.isOn, let since = unattachedSince, Date().timeIntervalSince(since) > 15 {
            unattachedSince = Date()
            AppLog.shared.add("AllPlayer", "이 기기의 엔진에 못 붙어 접속 창구를 다시 올림")
            rescan()   // 접속 창구를 새로 올리고 새 포트를 기다렸다가 붙는다
            return
        }
        switch status {
        case .searching, .failed:
            AppLog.shared.add("AllPlayer", "연결이 안 되어 있어 다시 시도")
            if endpoint != nil { reconnect() }
            else if !LocalLoopback.isOn { rescan() }   // 단독·본체는 새 포트를 이미 기다리는 중이다(startLocal)
        default:
            break
        }
    }

    /// 앱이 뒤로 가면: 반쯤 죽은 연결을 두지 않도록 깨끗이 끊는다(마지막 상태는 화면에 남는다)
    func appDidEnterBackground() {
        isBackgrounded = true
        reconnectTask?.cancel()
        reconnectTask = nil
        teardown()
    }

    private func teardown() {
        staleMonitorTask?.cancel()
        staleMonitorTask = nil
        connectWatchdogTask?.cancel()
        connectWatchdogTask = nil
        // 옛 연결의 콜백이 새 연결 상태를 덮어쓰지 않도록 먼저 떼어 낸다
        link?.onStateChange = nil
        link?.onMessage = nil
        link?.onActivity = nil
        link?.cancel()
        link = nil
    }

    /// 연결마다 새로 시작하는 것(보낸 요청의 기억, 진행 중이던 일). 화면에 보이는 목록은 남긴다.
    private func resetLinkData() {
        queueMirror = FWQueueMirror()
        freshListings = []
        thumbRequested = []
        thumbPending = []
        listingBundleAsked = []
        predownload = nil
        predownloadEstimate = nil
    }

    /// 다른 본체로 바꾸거나 역할을 끝낼 때: 본체에서 받은 것을 모두 비운다.
    private func resetCachedData() {
        resetLinkData()
        cacheOwner = nil
        cacheDevice = nil
        state = nil
        currentTime = 0
        chain = []
        library = nil
        listings = [:]
        artworkByTrack = [:]
        catalogByTrack = [:]
        favoriteOverrides = [:]
        thumbByTrack = [:]
        cachedTracks = nil
    }

    /// 받은 변경이 가진 목록과 맞지 않을 때(생기지 않아야 하는 일): 처음부터 다시 받는다.
    private func resync(_ what: String) {
        guard Date().timeIntervalSince(lastResync) > 5 else { return }
        lastResync = Date()
        AppLog.shared.add("AllPlayer", "\(what) 변경이 맞지 않아 전체를 다시 받음")
        queueMirror = FWQueueMirror()
        send(.hello(lightState: true))
        send(.requestLibrary)
    }

    // MARK: - PIN

    func authenticate(with pin: String) {
        guard link != nil else { return }
        authError = nil
        pendingPIN = pin
        status = .authenticating
        send(.authenticate(pin: pin))
    }

    /// 사용자가 직접 입력한 본체 PIN 으로 바꾼다: 저장해 두고, 연결돼 있으면 바로 인증, 아니면 본체를 다시 찾아 그 PIN 으로 붙는다.
    func applyManualPIN(_ pin: String) {
        FWPINStore.save(pin, for: Self.lastPINAccount)
        if let id = playerName { FWPINStore.save(pin, for: id) }
        fallbackTried.removeAll()
        if link != nil { authenticate(with: pin) } else { rescan() }
    }

    func forgetPIN() {
        guard let id = playerName else { return }
        FWPINStore.remove(for: id)
    }

    // MARK: - 받은 메시지

    /// `state` 는 재생 위치 말고 달라진 것이 있을 때만 바꾼다. 같은 값이라도 넣으면 화면이 다시 그려져,
    /// 열어 둔 메뉴의 스크롤이 맨 위로 돌아간다(본체는 멈춰 있어도 2초마다 상태를 보낸다).
    func applyState(_ new: FWPlaybackState) {
        currentTime = new.currentTime
        var comparable = new
        if let old = state { comparable.currentTime = old.currentTime }
        if comparable == state {
            // 백그라운드에서는 위치도 알리지 않는다: 화면을 다시 계산하면 CPU 를 쓰고,
            // iOS 가 백그라운드 CPU 한도 초과로 앱을 종료할 수 있다(AllPlayer 에서 실제로 겪은 문제).
            if !isBackgroundUI { positionTick.send() }
        } else {
            logPlayerChanges(old: state, new: new)
            state = new
        }
        Task { @MainActor [weak self] in self?.requestListingBundlesIfNeeded() }
    }

    private func handle(_ message: FWRemoteMessage) {
        lastMessageDate = Date()
        switch message {
        case .pairingRequired(let pairing):
            playerName = pairing.deviceName
            hostID = pairing.hostID
            if let device = cacheDevice, device != pairing.deviceName { resetCachedData() }
            authError = nil
            if LocalLoopback.isOn {
                // 같은 앱 안의 엔진: 저장된 PIN 이 아니라 지금의 본체 PIN 으로 바로 인증(PIN 을 바꿔도 다시 묻지 않는다)
                needsPINEntry = false
                authenticate(with: AppRole.hostPIN())
            } else if let id = playerName, let saved = FWPINStore.pin(for: id) {
                needsPINEntry = false
                authenticate(with: saved)
            } else if let id = playerName, !fallbackTried.contains(id), let last = FWPINStore.pin(for: Self.lastPINAccount) {
                // 본체 이름을 바꾸면 저장해 둔 PIN 을 못 찾는다 — 마지막으로 성공한 PIN 을 이름마다 한 번만 시도한다(틀리면 입력창)
                fallbackTried.insert(id)
                needsPINEntry = false
                authenticate(with: last)
            } else if let auto = autoPIN {
                needsPINEntry = false
                authenticate(with: auto)
            } else {
                needsPINEntry = true
                status = .awaitingPIN
                AppLog.shared.add("AllPlayer", "PIN 입력 필요")
            }
        case .authResult(let result):
            if result.success {
                if let pin = pendingPIN, let id = playerName {
                    FWPINStore.save(pin, for: id)
                    FWPINStore.save(pin, for: Self.lastPINAccount)
                }
                if let pin = pendingPIN { onAuthenticated?(pin) }
                pendingPIN = nil
                authError = nil
                needsPINEntry = false
                status = .connected
                cacheOwner = currentPlayerName
                cacheDevice = playerName
                AppLog.shared.add("AllPlayer", "연결됨 — \(playerName ?? "")")
                send(.requestLibrary)
                if cachedTracks != nil { requestCachedTracks() }
            } else {
                // 지난번 주소로 바로 붙었는데 PIN 이 거절됐다면, 다른 네트워크에서 그 주소를 쓰는 다른 기기일 수 있다.
                // 기억해 둔 주소를 버리고 Bonjour 로 찾은 본체에 한 번 다시 붙는다(입력창은 그 뒤에도 거절될 때만).
                if !LocalLoopback.isOn, !cachedAddressRetried, let direct = directEndpoint, endpoint == direct {
                    cachedAddressRetried = true
                    let d = UserDefaults.standard
                    [Self.cacheHostKey, Self.cachePortKey, Self.cacheNameKey].forEach { d.removeObject(forKey: $0) }
                    directEndpoint = nil
                    pendingPIN = nil
                    endpoint = bonjourEndpoint
                    AppLog.shared.add("AllPlayer", "지난번 주소에서 PIN 거절 — 주소를 버리고 Bonjour 로 다시 찾음")
                    if endpoint != nil { attempt = max(attempt, 1); connect() } else { teardown(); status = .searching }
                    return
                }
                pendingPIN = nil
                // 잠금("Too many wrong PINs")은 PIN 이 틀린 것이 아니므로 저장된 PIN 을 지우지 않는다
                let locked = result.message?.contains("Too many") == true
                if let id = playerName, !locked { FWPINStore.remove(for: id) }
                authError = locked ? "PIN 을 여러 번 틀려 잠겼습니다. 1분쯤 뒤에 다시 하세요."
                                   : "PIN 이 맞지 않습니다. 본체의 설정 > 역할에 표시된 PIN 을 확인하세요."
                needsPINEntry = true
                status = .awaitingPIN
                AppLog.shared.add("AllPlayer", "PIN 거부 — \(authError ?? "")")
            }
        case .queueChange(let change):
            switch queueMirror.apply(change) {
            case .kept: break
            case .completed(let s): currentTime = s.currentTime; state = s
            case .broken: resync("대기열")
            }
        case .libraryChange(let change):
            guard status == .connected else { return }
            guard let lib = library.flatMap({ change.applied(to: $0) }) else { resync("보관함"); return }
            if lib != library { library = lib }
            // 방금 누른 즐겨찾기는 본체의 즐겨찾기가 바뀌었거나, 물어본 답이 "그대로"일 때 본체 값으로 돌린다
            if change.isEmpty || change.playlists.contains(where: { $0.id == fwFavoritesPlaylistID }), !favoriteOverrides.isEmpty {
                favoriteOverrides = [:]
            }
            if change.info != nil { Task { @MainActor [weak self] in self?.requestListingBundlesIfNeeded() } }
        case .state(let received):
            guard status == .connected || status == .authenticating else { return }
            applyState(queueMirror.fill(received, shown: state))
        case .library(let lib):
            guard status == .connected else { return }
            library = lib
            Task { @MainActor [weak self] in self?.requestListingBundlesIfNeeded() }
            favoriteOverrides = [:]
        case .listing(let listing):
            guard status == .connected else { return }
            listings[Self.key(listing.sourceID, listing.path)] = listing
            freshListings.insert(Self.key(listing.sourceID, listing.path))
        case .predownloadProgress(let p):
            guard status == .connected else { return }
            let finished = predownload?.running == true && !p.running
            let doneChanged = p.running && (p.done != predownload?.done || p.failed != predownload?.failed)
            predownload = (p.running || (p.pending ?? 0) > 0) ? p : nil
            if finished || doneChanged { requestCachedTracks() }
        case .diagnostics(let t):
            guard status == .connected else { return }
            diagnosticsText = t
        case .predownloadEstimate(let e):
            guard status == .connected else { return }
            predownloadEstimate = e
        case .cachedTracks(let c):
            guard status == .connected else { return }
            cachedTracks = c
        case .listingBundle(let bundle):
            guard status == .connected, let direct = RemoteKitHooks.directBrowser, bundle.total > 0 else { return }
            var folders: [String: [DirectEntry]] = [:]
            for f in bundle.folders {
                folders[f.path] = f.items.map { DirectEntry(path: $0.path, name: $0.name, isDirectory: $0.kind == .directory, size: $0.size) }
            }
            let isLast = bundle.part >= bundle.total - 1
            Task { await direct.importListings(sourceID: bundle.sourceID, folders: folders, isLast: isLast) }
        case .artwork(let art):
            guard status == .connected, let data = Data(base64Encoded: art.jpegBase64) else { return }
            if artworkByTrack.count > 16 {
                // 지금 곡의 표지는 남긴다(다음 곡 표지가 미리 오므로, 모두 비우면 보고 있던 표지가 사라진다)
                let current = state.flatMap { s in s.currentIndex.flatMap { s.queue.indices.contains($0) ? s.queue[$0].id : nil } }
                artworkByTrack = artworkByTrack.filter { $0.key == current }
            }
            artworkByTrack[art.trackID] = data
        case .catalogInfo(let info):
            guard status == .connected else { return }
            if catalogByTrack.count > 32 { catalogByTrack.removeAll() }
            catalogByTrack[info.trackID] = info
        case .chain(let items):
            guard status == .connected else { return }
            chain = items
        case .fileMatches(let m):
            guard status == .connected else { return }
            matchWaiters.removeValue(forKey: m.tag)?.resume(returning: m)
        case .queueReady(let list):
            guard status == .connected else { return }
            readiness.update(Dictionary(list.map { ($0.id, $0.percent) }, uniquingKeysWith: { _, b in b }))
        case .thumbnails(let list):
            guard status == .connected else { return }
            if thumbByTrack.count > 600 { thumbByTrack.removeAll(); thumbRequested.removeAll() }
            for t in list { if let d = Data(base64Encoded: t.jpegBase64) { thumbByTrack[t.trackID] = d } }
        case .notice(let text):
            onNotice?(text)
        case .coverScan(let u):
            guard status == .connected else { return }
            var state = coverScan?.sourceID == u.sourceID ? coverScan! : FWCoverScanState(sourceID: u.sourceID)
            state.phase = u.phase
            state.checked = u.checked
            state.total = u.total
            state.written = u.written
            state.failed = u.failed
            state.message = u.message
            for c in u.added where !state.candidates.contains(where: { $0.folder == c.folder }) {
                if let d = Data(base64Encoded: c.jpegBase64) {
                    state.candidates.append(FWCoverFound(folder: c.folder, name: c.name, preview: d))
                }
            }
            coverScan = state
        case .searchResults(let r):
            guard status == .connected else { return }
            searchResults = r
        case .command:
            break
        }
    }

    // MARK: - 명령

    func send(_ command: FWRemoteCommand) {
        guard let link else { return }
        switch command {
        case .authenticate:
            guard status == .awaitingPIN || status == .authenticating else { return }
        default:
            guard status == .connected else { return }
        }
        link.send(.command(command))
    }

    func togglePlayPause() { send(.togglePlayPause) }
    func play() { send(.play) }
    func pause() { send(.pause) }
    func next() { send(.next) }
    func previous() { send(.previous) }
    func seek(to time: TimeInterval) { send(.seek(time: max(0, time))) }
    func toggleShuffle() { send(.toggleShuffle) }
    func cycleRepeat() { send(.cycleRepeat) }
    func setVolume(_ volume: Double) { send(.setVolume(volume: min(max(0, volume), 1))) }
    func requestState() { send(.requestState) }
    func requestLibrary() { send(.requestLibrary) }
    /// 모든 소스에서 폴더·파일 이름으로 찾는다. 결과는 `searchResults` 로 온다.
    func search(_ query: String) { send(.search(query: query)) }
    func clearSearch() { searchResults = nil }

    /// 목록 행에 보이는 곡의 작은 커버를 아직 없으면 요청한다. 행이 나타날 때마다 불리므로
    /// 잠깐 모았다가 한 번에(최대 30곡) 보낸다.
    func requestThumbnail(for track: FWRemoteQueueTrack) {
        let id = Self.thumbID(track)
        guard isConnected, thumbByTrack[id] == nil, !thumbRequested.contains(id) else { return }
        thumbRequested.insert(id)
        thumbPending.append(track)
        if thumbFlushTask == nil { flushThumbnailsLater() }
    }

    /// 고른 이미지를 이 곡의 앨범아트로 쓴다(SMB 곡이면 폴더의 cover.jpg 로도 저장).
    func setArtwork(for track: FWRemoteQueueTrack, jpeg: Data) {
        guard isConnected else { return }
        thumbRequested.insert(Self.thumbID(track))
        send(.setArtwork(track: track, jpegBase64: jpeg.base64EncodedString()))
    }

    /// 폴더 바로 아래 곡들의 앨범아트를 한꺼번에 바꾸거나(고른 이미지), 다시 찾거나, 지운다.
    func setFolderArtwork(sourceID: String, folder: String, jpeg: Data) {
        guard isConnected else { return }
        send(.setFolderArtwork(sourceID: sourceID, folder: folder, jpegBase64: jpeg.base64EncodedString()))
    }
    func refreshFolderArtwork(sourceID: String, folder: String) {
        guard isConnected else { return }
        send(.refreshFolderArtwork(sourceID: sourceID, folder: folder))
    }
    func applyFolderCoverToAll(sourceID: String, folder: String) {
        guard isConnected else { return }
        send(.applyFolderCoverToAll(sourceID: sourceID, folder: folder))
    }
    func removeFolderArtwork(sourceID: String, folder: String) {
        guard isConnected else { return }
        let prefix = sourceID + "::" + (folder.isEmpty ? "" : folder + "/")
        for id in thumbByTrack.keys where id.hasPrefix(prefix) { thumbByTrack[id] = nil; thumbRequested.insert(id) }
        send(.removeFolderArtwork(sourceID: sourceID, folder: folder))
    }

    /// 이 곡의 앨범아트를 지운다(앱이 NAS 에 쓴 cover.jpg 가 있으면 그것도 지움).
    func removeArtwork(for track: FWRemoteQueueTrack) {
        guard isConnected else { return }
        let id = Self.thumbID(track)
        thumbByTrack[id] = nil
        thumbRequested.insert(id)          // 다시 요청하지 않는다
        send(.removeArtwork(tracks: [track]))
    }

    func startCoverScan(sourceID: String) {
        coverScan = FWCoverScanState(sourceID: sourceID)
        send(.startCoverScan(sourceID: sourceID))
    }
    func cancelCoverScan() { send(.cancelCoverScan) }
    func applyCovers(sourceID: String, folders: [String]) { send(.applyCovers(sourceID: sourceID, folders: folders)) }
    func clearCoverScan() { coverScan = nil }

    /// 이 곡의 앨범아트를 본체에서 다시 찾게 한다(캐시·실패 기록을 지우고 온라인까지 시도).
    func refreshArtwork(for track: FWRemoteQueueTrack) {
        guard isConnected else { return }
        send(.refreshArtwork(tracks: [track]))
    }

    @MainActor
    private func flushThumbnails() {
        let batch = Array(thumbPending.prefix(30))
        thumbPending.removeFirst(min(30, thumbPending.count))
        if !batch.isEmpty { requestThumbnailBatch(batch) }
        if !thumbPending.isEmpty { flushThumbnailsLater() }
    }

    /// 이 기기가 직접 읽을 수 있는 서버의 표지는 직접 읽고, 못 읽은 것과 나머지는 본체에 요청한다.
    @MainActor
    private func requestThumbnailBatch(_ batch: [FWRemoteQueueTrack]) {
        guard !LocalLoopback.isOn, let direct = RemoteKitHooks.directBrowser else {
            send(.requestThumbnails(tracks: batch)); return
        }
        let mine = batch.filter { direct.canBrowse(sourceID: $0.sourceID) }
        let rest = batch.filter { !direct.canBrowse(sourceID: $0.sourceID) }
        if !rest.isEmpty { send(.requestThumbnails(tracks: rest)) }
        guard !mine.isEmpty else { return }
        Task { [weak self] in
            let got = await direct.thumbnails(for: mine.map { DirectTrackRef(sourceID: $0.sourceID, path: $0.path, title: $0.title) })
            guard let self else { return }
            for (id, data) in got { self.thumbByTrack[id] = data }
            let missing = mine.filter { got[Self.thumbID($0)] == nil }
            if !missing.isEmpty { self.send(.requestThumbnails(tracks: missing)) }
        }
    }

    private func flushThumbnailsLater() {
        thumbFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            await MainActor.run { self?.thumbFlushTask = nil; self?.flushThumbnails() }
        }
    }

    /// 이 곡의 표지가 아직 안 왔을 때 먼저 보여 줄 그림: 같은 폴더(같은 앨범) 곡의 표지, 없으면 목록에서 받아 둔 작은 표지.
    func placeholderArtwork(for track: FWRemoteTrack, in queue: [FWRemoteTrack]) -> Data? {
        if let mate = queue.first(where: { artworkByTrack[$0.id] != nil && Self.sharesCover($0, track) }) {
            return artworkByTrack[mate.id]
        }
        guard let source = track.sourceID, let path = track.path else { return nil }
        return thumbByTrack[source + "::" + path]
    }

    /// 두 곡이 같은 표지를 쓸 것으로 볼 수 있는지: 같은 폴더에 있고, 둘 다 앨범을 알면 앨범도 같다.
    static func sharesCover(_ a: FWRemoteTrack, _ b: FWRemoteTrack) -> Bool {
        guard let source = a.sourceID, source == b.sourceID, let pa = a.path, let pb = b.path else { return false }
        let folder = (pa as NSString).deletingLastPathComponent
        guard !folder.isEmpty, folder != "/", folder == (pb as NSString).deletingLastPathComponent else { return false }
        if let x = a.album, let y = b.album, !x.isEmpty, !y.isEmpty { return x == y }
        return true
    }

    static func thumbID(_ t: FWRemoteQueueTrack) -> String { t.sourceID + "::" + t.path }

    private var directTasks: [String: Task<Void, Never>] = [:]
    private var listingBundleAsked: Set<String> = []
    /// 본체에 받아 둔(캐시·미리 받은) 곡의 목록. 불러오기 전에는 nil
    @Published private(set) var cachedTracks: FWRemoteCachedTracks?

    /// 받아 둔 곡 목록을 요청한다(프로토콜 18 이상 본체만 답한다).
    /// 본체의 진단 로그를 요청한다(프로토콜 22 이상).
    func requestDiagnostics() {
        guard isConnected, (state?.protocolVersion ?? 0) >= 22 else { return }
        send(.requestDiagnostics)
    }

    func requestCachedTracks() {
        guard isConnected, (state?.protocolVersion ?? 0) >= 18 else { return }
        send(.requestCachedTracks)
    }

    /// 본체가 미리 받는 중이면 그 진행 상황. 아니면 nil
    @Published private(set) var predownload: FWRemotePredownloadProgress?

    /// 미리 받기 전에 본체가 계산해 보낸 예상 용량(요청한 `key` 와 같은 것만 유효)
    @Published private(set) var predownloadEstimate: FWRemotePredownloadEstimate?
    /// 본체가 보내 준 진단 로그(서버 주소는 가려져 있다)
    @Published private(set) var diagnosticsText: String?

    /// 예상 용량을 요청한다. 폴더면 sourceID+path, 곡 목록이면 tracks. 프로토콜 20 미만 본체는 답하지 않는다.
    func requestPredownloadEstimate(key: String, sourceID: String?, path: String?, tracks: [FWRemoteQueueTrack]?,
                                    folders: [String]? = nil) {
        predownloadEstimate = nil
        guard isConnected, (state?.protocolVersion ?? 0) >= 20 else { return }
        send(.estimatePredownload(key: key, sourceID: sourceID, path: path, tracks: tracks, folders: folders))
    }

    /// 중단돼 남은 미리 받기를 이어서 한다(프로토콜 20 이상).
    func resumePredownload() {
        guard isConnected, (state?.protocolVersion ?? 0) >= 20 else { return }
        send(.resumePredownload)
    }

    /// 플레이리스트의 곡을 늘 본체에 받아 두도록 켜고 끈다(프로토콜 20 이상).
    func setKeepPlaylist(id: String, on: Bool) {
        guard isConnected, (state?.protocolVersion ?? 0) >= 20 else { return }
        send(.setKeepPlaylist(playlistID: id, on: on))
    }

    /// 폴더를 늘 본체에 받아 두도록 켜고 끈다(프로토콜 23 이상).
    func setKeepFolder(sourceID: String, path: String, title: String, on: Bool) {
        guard isConnected, (state?.protocolVersion ?? 0) >= 23 else { return }
        send(.setKeepFolder(sourceID: sourceID, path: path, title: title, on: on))
    }

    /// 늘 받아 두는 폴더에 새 곡이 있는지 지금 확인한다(프로토콜 23 이상).
    func checkKeptFolders() {
        guard isConnected, (state?.protocolVersion ?? 0) >= 23 else { return }
        send(.checkKeptFolders)
    }

    /// 이 폴더를 늘 받아 두는 중인가
    func isKeptFolder(sourceID: String, path: String) -> Bool {
        cachedTracks?.keptFolders?.contains { $0.sourceID == sourceID && $0.path == path } ?? false
    }

    /// 실패한 곡만 다시 받는다(프로토콜 21 이상).
    func retryFailedPredownload() {
        guard isConnected, (state?.protocolVersion ?? 0) >= 21 else { return }
        send(.retryFailedPredownload)
    }

    func cancelPredownload() {
        guard isConnected, (state?.protocolVersion ?? 0) >= 19 else { return }
        send(.cancelPredownload)
    }

    func removeCachedTracks(ids: [String]) {
        guard isConnected, !ids.isEmpty else { return }
        send(.removeCachedTracks(ids: ids))
    }

    /// 이 기기가 직접 읽을 수 있는 서버의 저장된 목록이 적으면 본체가 스캔해 둔 목록을 한 번 받아 둔다(프로토콜 15 이상 본체만).
    @MainActor
    private func requestListingBundlesIfNeeded() {
        guard !LocalLoopback.isOn, let direct = RemoteKitHooks.directBrowser,
              let lib = library, (state?.protocolVersion ?? 0) >= 15 else { return }
        for src in lib.sources where !listingBundleAsked.contains(src.id) && direct.canBrowse(sourceID: src.id) {
            listingBundleAsked.insert(src.id)
            let id = src.id
            Task { [weak self] in
                if await direct.wantsListingBundle(sourceID: id) { self?.send(.requestListingBundle(sourceID: id)) }
            }
        }
    }

    /// 폴더 목록을 가져온다. 이 기기가 같은 서버를 직접 읽을 수 있으면 본체를 거치지 않고
    /// (저장해 둔 목록을 먼저 보여 준 뒤 서버에서 새로 읽어 갱신), 안 되면 본체에 물어본다.
    @MainActor
    func browse(sourceID: String, path: String) {
        let key = Self.key(sourceID, path)
        if !LocalLoopback.isOn, let direct = RemoteKitHooks.directBrowser, direct.canBrowse(sourceID: sourceID) {
            directTasks[key]?.cancel()
            directTasks[key] = Task { [weak self] in
                var shownCached = false
                if let cached = await direct.cachedEntries(sourceID: sourceID, path: path), !cached.isEmpty {
                    self?.showDirect(cached, sourceID: sourceID, path: path)
                    shownCached = true
                }
                guard !Task.isCancelled else { return }
                if let fresh = await direct.freshEntries(sourceID: sourceID, path: path) {
                    self?.showDirect(fresh, sourceID: sourceID, path: path)
                } else if !shownCached {
                    self?.askHostToBrowse(sourceID: sourceID, path: path)   // 직접 읽지 못함 → 본체 경유
                }
                self?.directTasks[key] = nil
            }
            return
        }
        forgetListing(key)
        send(.browse(sourceID: sourceID, path: path))
    }

    private func askHostToBrowse(sourceID: String, path: String) {
        forgetListing(Self.key(sourceID, path))
        send(.browse(sourceID: sourceID, path: path))
    }

    /// 새로 받기 전에 지운다. 다시 연결하기 전부터 보이던 목록은 새것이 올 때까지 그대로 둔다.
    private func forgetListing(_ key: String) {
        if freshListings.remove(key) != nil { listings.removeValue(forKey: key) }
    }

    private func showDirect(_ entries: [DirectEntry], sourceID: String, path: String) {
        let items = entries.map {
            FWRemoteFileItem(path: $0.path, name: $0.name, kind: $0.isDirectory ? .directory : .audio, size: $0.size)
        }
        let listing = FWRemoteListing(sourceID: sourceID, path: path, items: items, error: nil)
        let key = Self.key(sourceID, path)
        if listings[key] != listing { listings[key] = listing }
        freshListings.insert(key)
    }

    func setQueue(_ tracks: [FWRemoteQueueTrack], startAt: Int, playlistID: String? = nil) {
        send(.setQueue(tracks: tracks, startAt: startAt, playlistID: playlistID))
    }
    func enqueue(_ tracks: [FWRemoteQueueTrack]) { send(.enqueue(tracks: tracks)) }
    func playNext(_ tracks: [FWRemoteQueueTrack]) { send(.playNext(tracks: tracks)) }
    /// 본체가 저장해 둔 폴더 목록에서 같은 곡 파일을 찾는다. 연결이 없거나 본체가 오래됐거나 시간이 넘으면 nil.
    @MainActor
    func matchFiles(_ queries: [FWRemoteMatchQuery], timeout: Double = 8) async -> FWRemoteFileMatches? {
        guard isConnected, (state?.protocolVersion ?? 0) >= 26, !queries.isEmpty else { return nil }
        let tag = UUID().uuidString
        return await withCheckedContinuation { (cont: CheckedContinuation<FWRemoteFileMatches?, Never>) in
            matchWaiters[tag] = cont
            send(.matchFiles(tag: tag, queries: queries))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.matchWaiters.removeValue(forKey: tag)?.resume(returning: nil)
            }
        }
    }

    func setChain(_ runs: [FWRemoteChainRun]) { send(.setChain(runs: runs)) }
    func chainAdd(_ items: [FWRemoteChainItem], placement: String) { send(.chainAdd(items: items, placement: placement)) }
    /// `shuffle`: true 섞어서 / false 순서대로 / nil 지금 셔플 상태대로. 예전 본체는 이 값을 모르므로 여기서 섞어 보낸다.
    func chainPlayNow(_ items: [FWRemoteChainItem], shuffle: Bool? = nil) {
        let knows = (state?.protocolVersion ?? 0) >= 27
        send(.chainPlayNow(items: shuffle == true && !knows ? items.shuffled() : items, shuffle: knows ? shuffle : nil))
    }
    /// 화면은 먼저 바꾸고(낙관적 갱신) 이 폰에 알린다. 이 폰가 보내는 목록이 곧 정답으로 덮어쓴다.
    func chainRemove(_ ids: [String]) {
        let set = Set(ids)
        chain.removeAll { set.contains($0.id) }
        send(.chainRemove(ids: ids))
    }
    func chainMove(id: String, toIndex: Int) {
        if let from = chain.firstIndex(where: { $0.id == id }) {
            let to = min(max(toIndex, 0), chain.count - 1)
            if to != from { chain.insert(chain.remove(at: from), at: to) }
        }
        send(.chainMove(id: id, toIndex: toIndex))
    }
    func chainClear() { chain = []; send(.chainClear) }
    func chainPlay(id: String, fromHere: Bool) { send(.chainPlay(id: id, fromHere: fromHere)) }
    /// 이 폴더의 곡을 본체에 미리 받아 둔다(느린 와이파이에서도 바로 재생). 프로토콜 16 이상 본체만 된다.
    func predownload(sourceID: String, path: String) {
        guard (state?.protocolVersion ?? 0) >= 16 else {
            onNotice?("본체 앱을 새 버전으로 갱신해야 미리 받아 둘 수 있습니다")
            return
        }
        send(.predownloadFolder(sourceID: sourceID, path: path))
    }

    /// 파일 목록에서 고른 폴더와 곡을 한꺼번에 미리 받아 둔다. 프로토콜 24 미만 본체는 곡만, 또는 폴더 하나만 된다.
    func predownloadSelection(sourceID: String, folders: [String], tracks: [FWRemoteQueueTrack]) {
        if (state?.protocolVersion ?? 0) >= 24 {
            send(.predownloadSelection(sourceID: sourceID, folders: folders, tracks: tracks.map(\.path)))
        } else if folders.isEmpty {
            predownload(tracks: tracks)
        } else if folders.count == 1 && tracks.isEmpty {
            predownload(sourceID: sourceID, path: folders[0])
        } else {
            onNotice?("본체 앱을 새 버전으로 갱신해야 폴더와 곡을 함께 골라 받을 수 있습니다")
        }
    }

    /// 이 곡들(플레이리스트 등)을 본체에 미리 받아 둔다. 프로토콜 17 이상 본체만 된다.
    func predownload(tracks: [FWRemoteQueueTrack]) {
        guard (state?.protocolVersion ?? 0) >= 17 else {
            onNotice?("본체 앱을 새 버전으로 갱신해야 미리 받아 둘 수 있습니다")
            return
        }
        send(.predownloadTracks(tracks: tracks))
    }

    func playFolder(sourceID: String, path: String, recursive: Bool = true, placement: String? = nil) {
        send(.playFolder(sourceID: sourceID, path: path, recursive: recursive, placement: placement))
    }
    /// 대기열 명령은 번호와 함께 그 곡의 id 를 보낸다. 그 사이 대기열이 바뀌었어도 본체가 같은 곡을 찾아 처리한다.
    private func queueID(_ index: Int) -> String? {
        guard let q = state?.queue, q.indices.contains(index) else { return nil }
        return q[index].id
    }
    /// `ids`: 화면에 보이던 그 곡들의 id(없으면 지금 상태에서 찾는다)
    func removeFromQueue(at indices: [Int], ids: [String]? = nil) {
        let found = ids ?? indices.compactMap { queueID($0) }
        send(.removeFromQueue(at: indices, ids: found.count == indices.count ? found : nil))
    }
    func moveQueue(from index: Int, id: String, to destination: Int) {
        // 맨 끝으로 옮길 때만 `before` 가 없다. 목록을 다 받지 못해 번호를 확인할 수 없으면 보내지 않는다.
        let count = state?.queue.count ?? 0
        guard !isQueueIncomplete, (0...count).contains(destination) else { return }
        send(.moveQueue(from: [index], to: destination, ids: [id], before: queueID(destination)))
    }
    func clearQueue() { send(.clearQueue) }
    func playIndex(_ index: Int, id: String? = nil) { send(.playIndex(index: index, id: id ?? queueID(index))) }

    // MARK: - FWPlayer 플레이리스트

    /// 곡을 FWPlayer 의 플레이리스트에 추가한다. 목록을 다시 받아 화면을 맞춘다.
    func addToPlaylist(_ playlistID: String, tracks: [FWRemoteQueueTrack]) {
        send(.addToPlaylist(playlistID: playlistID, tracks: tracks))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.requestLibrary() }
    }

    /// 새 플레이리스트를 만들고 곡을 넣는다.
    func createPlaylist(name: String, tracks: [FWRemoteQueueTrack]) {
        send(.createPlaylist(name: name, tracks: tracks))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.requestLibrary() }
    }

    // MARK: - 즐겨찾기(FWPlayer 의 Favorites 플레이리스트)

    /// 곡이 FWPlayer 의 즐겨찾기(Favorites 플레이리스트)에 있는지. 방금 바꾼 값이 있으면 그것을 따른다.
    func isFavorite(_ track: FWRemoteQueueTrack) -> Bool {
        if let value = favoriteOverrides[Self.key(track.sourceID, track.path)] { return value }
        guard let favorites = library?.playlists.first(where: { $0.id == fwFavoritesPlaylistID }) else { return false }
        return favorites.tracks.contains { $0.sourceID == track.sourceID && $0.path == track.path }
    }

    /// 즐겨찾기 켜고 끄기(FWPlayer 는 Apple Music 과 달리 해제도 된다). 화면은 먼저 바꾸고 목록을 다시 받아 확정한다.
    func toggleFavorite(_ track: FWRemoteQueueTrack) {
        favoriteOverrides[Self.key(track.sourceID, track.path)] = !isFavorite(track)
        send(.toggleFavorite(track: track))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.requestLibrary() }
    }

    func listing(sourceID: String, path: String) -> FWRemoteListing? {
        listings[Self.key(sourceID, path)]
    }

    /// 이번 연결에서 받은 목록이 있는가(없으면 화면이 새로 요청한다)
    func hasFreshListing(sourceID: String, path: String) -> Bool {
        freshListings.contains(Self.key(sourceID, path))
    }

    static func key(_ sourceID: String, _ path: String) -> String { sourceID + "\n" + path }

    /// 플레이어가 알려 준 프로토콜 버전이 이 앱과 다르면 안내문
    var protocolNote: String? {
        guard let v = state?.protocolVersion, v != fwRemoteProtocolVersion else { return nil }
        let missing = missingFeatures
        return v < fwRemoteProtocolVersion
            ? "AllPlayer 가 예전 버전입니다(프로토콜 \(v), 이 앱은 \(fwRemoteProtocolVersion)). 본체 앱을 갱신해야 쓸 수 있는 기능: "
                + (missing.isEmpty ? "없음" : missing.joined(separator: ", ")) + "."
            : "AllPlayer 가 이 앱보다 새 버전입니다(프로토콜 \(v), 이 앱은 \(fwRemoteProtocolVersion)). AllPlayer 를 갱신해야 할 수 있습니다."
    }

    /// 본체(AllPlayer)의 프로토콜이 낮아 쓸 수 없는 기능들(본체 앱을 갱신해야 한다)
    var missingFeatures: [String] {
        guard let v = state?.protocolVersion else { return [] }
        var m: [String] = []
        if v < 15 { m.append("본체 폴더 목록 받아 두기") }
        if v < 16 { m.append("폴더 미리 받아 두기") }
        if v < 17 { m.append("플레이리스트 미리 받아 두기") }
        if v < 18 { m.append("받아 둔 곡 목록·삭제") }
        if v < 19 { m.append("미리 받기 진행 줄·취소") }
        if v < 20 { m.append("예상 용량·이어받기·늘 받아 두기") }
        if v < 21 { m.append("실패한 곡 다시 받기·상태 화면의 본체 정보") }
        if v < 22 { m.append("진단 로그 공유·앨범별 받은 곡 수(N곡 중 M곡)") }
        if v < 23 { m.append("폴더 늘 받아 두기·새 곡 확인") }
        if v < 24 { m.append("파일 목록에서 골라 한꺼번에 미리 받기(폴더 포함)") }
        if v < 25 { m.append("재생 대기열 곡의 준비 비율 표시") }
        if v < 26 { m.append("파일 우선 재생(같은 곡 파일 찾기)") }
        if v < 27 { m.append("대기열 전체 셔플") }
        return m
    }

    /// 지금 재생 중인 곡
    var currentTrack: FWRemoteTrack? {
        guard let state, let i = state.currentIndex, state.queue.indices.contains(i) else { return nil }
        return state.queue[i]
    }
}

/// FWPlayer 별로 맞았던 PIN 을 키체인에 저장한다(한 번만 입력하면 되도록).
enum FWPINStore {
    private static let service = "com.mrnoh99.phonetopad.fwplayer.pin"

    private static func query(for id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id]
    }

    static func pin(for id: String) -> String? {
        var q = query(for: id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ pin: String, for id: String) {
        guard let data = pin.data(using: .utf8) else { return }
        let update = [kSecValueData as String: data] as CFDictionary
        if SecItemUpdate(query(for: id) as CFDictionary, update) == errSecItemNotFound {
            var add = query(for: id)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func remove(for id: String) {
        SecItemDelete(query(for: id) as CFDictionary)
    }
}


struct FWCoverFound: Identifiable, Hashable {
    var folder: String
    var name: String
    var preview: Data
    var id: String { folder }
}

struct FWCoverScanState {
    var sourceID: String
    var phase = "scanning"
    var checked = 0
    var total = 0
    var written = 0
    var failed = 0
    var message: String?
    var candidates: [FWCoverFound] = []
}

/// 재생 대기열 곡 id → 준비 비율(100 받아 둠, 0~99 받는 중, -1 아직 안 받음). 본체 프로토콜 25 이상
final class FWQueueReadiness: ObservableObject {
    @Published private(set) var percents: [String: Int] = [:]

    func update(_ new: [String: Int]) {
        if new != percents { percents = new }
    }
}
