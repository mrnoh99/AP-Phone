import Foundation
import Network

/// 같은 LAN 에서 아이폰 ↔ 아이패드를 직접 잇는 TCP 전송 (Network.framework).
///
/// Multipeer 보다 지연이 낮고 안정적이라 가능할 때 우선 사용하고, 안 되면 Multipeer 가 그대로 폴백한다.
/// - 탐색: Bonjour(`_phonetopad._tcp`). 플레이어가 광고하고 리모컨이 찾는다. TXT 의 PIN 해시로 같은 PIN 끼리만 연결.
/// - 보안/프레임: `LANFrameCodec` (PIN 파생키 AES-GCM). 복호화에 실패하면(=PIN 불일치) 즉시 끊는다.
/// - 모든 콜백은 메인 큐에서 호출된다.
final class LANTransport {
    static let serviceType = "_phonetopad._tcp"

    /// 상대와 인증까지 끝나 데이터를 주고받을 수 있게 됨
    var onReady: ((String) -> Void)?
    /// 연결이 끊김
    var onClosed: (() -> Void)?
    /// 두 번째 값: 이 앱 안의 화면(loopback)에서 온 것인지
    var onData: ((Data, Bool) -> Void)?
    /// 보낼 상대: 모두 / 이 앱 안의 화면만 / 다른 기기만
    enum Audience { case everyone, thisDevice, otherDevices }
    /// 진단용 상태 문구 변화 ("광고 중", "PIN 불일치 가능" 등)
    var onStatus: ((String) -> Void)?

    private(set) var isReady = false
    private(set) var peerName: String?
    /// 본체: 연결된 리모트들의 이름(이 앱 안의 화면(loopback)은 뺀다)
    private var connNames: [ObjectIdentifier: String] = [:]
    var remoteNames: [String] { conns.compactMap { connNames[ObjectIdentifier($0)] } }
    var onPeersChanged: (() -> Void)?
    /// 본체: 압축한 데이터를 풀 수 있는 다른 기기들
    private var packingConns: Set<ObjectIdentifier> = []
    /// 본체: 연결별로 마지막으로 무엇이든 받은 때(리모컨은 2초마다 핑을 보낸다)
    private var lastReceived: [ObjectIdentifier: Date] = [:]
    /// 본체: 최근 6초 안에 무언가를 보내온, 확실히 살아 있는 리모트들의 이름
    var liveRemoteNames: [String] {
        conns.compactMap { c in
            let id = ObjectIdentifier(c)
            guard readyConns.contains(id), let at = lastReceived[id], Date().timeIntervalSince(at) < 6 else { return nil }
            return connNames[id]
        }
    }

    private var role: DeviceRole = .unset
    private var deviceName = ""
    private var lastCode = ""
    private var codec = LANFrameCodec(code: "")

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connection: NWConnection?
    /// 플레이어(본체): 리모컨 여러 대(이 앱 안의 화면 + 다른 기기)가 동시에 붙는다. 리모트 역할은 `connection` 하나만 쓴다.
    private var conns: [NWConnection] = []
    private var readyConns = Set<ObjectIdentifier>()
    private static let maxPeers = 4

    private func isCurrent(_ c: NWConnection) -> Bool {
        role == .player ? conns.contains { $0 === c } : c === connection
    }
    private func connReady(_ c: NWConnection) -> Bool {
        role == .player ? readyConns.contains(ObjectIdentifier(c)) : isReady
    }
    private var reconnectScheduled = false
    private var watchdog: Timer?
    private var generation = 0     // start/stop 마다 올려, 이전 세대의 늦은 콜백을 무시한다

    private func setStatus(_ text: String) {
        onStatus?(text)
        AppLog.shared.add("LAN", text)
    }

    // MARK: - 시작/정지

    func start(role: DeviceRole, code: String, deviceName: String) {
        stop()
        guard role != .unset else { return }
        self.role = role
        self.deviceName = deviceName
        lastCode = code
        codec = LANFrameCodec(code: code)
        generation += 1
        switch role {
        case .player: startListening()
        case .remote: startBrowsing(); startWatchdog()
        case .unset:  break
        }
    }

    func stop() {
        generation += 1
        watchdog?.invalidate(); watchdog = nil
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        let wasReady = isReady
        connection?.cancel(); connection = nil
        for c in conns { c.stateUpdateHandler = nil; c.cancel() }
        conns.removeAll(); readyConns.removeAll(); connNames.removeAll(); lastReceived.removeAll(); packingConns.removeAll()
        isReady = false
        peerName = nil
        reconnectScheduled = false
        role = .unset
        if wasReady { onClosed?() }
    }

    /// 플레이어: 이미 맺은 리모컨 연결은 그대로 두고 광고(listener)만 새로 올린다.
    /// 백그라운드에서 돌아올 때 살아 있는 연결까지 끊으면 리모컨이 다시 붙을 때까지 몇 초~수십 초 끊겨 보인다.
    func refreshListenerOnly() {
        guard role == .player else { return }
        listener?.cancel(); listener = nil
        startListening()
    }

    /// 다시 검색: 연결과 탐색을 새로 시작
    func restart() {
        guard role != .unset else { return }
        start(role: role, code: lastCode, deviceName: deviceName)
    }

    /// 포그라운드 복귀 등: 끊겨 있으면 다시 시도
    func wakeUp() {
        guard role != .unset, !isReady else { return }
        switch role {
        case .player: if listener == nil { startListening() }
        case .remote:
            if connection == nil { restartBrowser() }
        case .unset: break
        }
    }

    private static func makeParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true                 // 작은 패킷(재생/볼륨)을 모아 보내지 않고 즉시 전송
        tcp.enableKeepalive = true         // 끊김을 빨리 감지
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.maximumSegmentSize = 1200      // 꽉 찬 크기의 꾸러미가 도중에 사라지는 공유기·경로가 있어 조금 작게 보낸다
        tcp.connectionDropTime = 10        // 보낸 데이터가 10초 동안 확인되지 않으면 죽은 연결로 보고 끊는다(keepalive 는 전송 중에는 동작하지 않는다)
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = false        // 같은 공유기(Wi-Fi/유선) 경로만. AWDL 을 쓰지 않아 지연 변동이 작다.
        return p
    }

    /// Bonjour/로컬 네트워크 권한 거부는 DNS 오류 -65570(PolicyDenied) 로 나타난다.
    private static func describe(_ error: NWError) -> String {
        if case .dns(let code) = error, code == -65570 {
            return "로컬 네트워크 권한이 거부됨 — 설정 › 개인정보 보호 › 로컬 네트워크에서 PhoneToPad 를 켜세요"
        }
        return error.localizedDescription
    }

    // MARK: - 플레이어: 광고 + 수락

    /// 광고 이름은 기기마다 하나로 고정한다. 매번 새 이름을 쓰면 사라진 옛 광고가 한동안 남아, 리모트가 그쪽에 붙으려다 시간을 버린다.
    private static var serviceName: String { "PhoneToPad-\(hostID)" }

    /// 이 본체의 고정 번호. 광고 이름, Multipeer 정보, 파일 연결의 첫 인사에 같은 값을 실어
    /// 리모트가 PIN 이 같은 다른 본체와 헷갈리지 않게 한다.
    static let hostID: String = {
        let key = "apphone.lan.serviceID"
        let id = UserDefaults.standard.string(forKey: key) ?? String(UUID().uuidString.prefix(8))
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    private func startListening() {
        let gen = generation
        do {
            let l = try NWListener(using: Self.makeParameters())
            // Bonjour 이름은 63바이트 제한 — 기기 이름(한글 등)을 쓰지 않고 ASCII 로만 만든다.
            // AP-Phone: 같은 앱 안의 리모컨 화면만 127.0.0.1 로 붙으므로 Bonjour 로 알리지 않는다(다른 기기가 접속하지 못하게)
            if UserDefaults.standard.bool(forKey: "apphone.advertise") {
                l.service = NWListener.Service(name: Self.serviceName,
                                               type: Self.serviceType,
                                               txtRecord: NWTXTRecord(["t": codec.token]))
            }
            l.newConnectionHandler = { [weak self] conn in
                guard let self, gen == self.generation else { conn.cancel(); return }
                self.accept(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self, gen == self.generation else { return }
                switch state {
                case .ready:
                    if let port = self.listener?.port { UserDefaults.standard.set(Int(port.rawValue), forKey: "apphone.local.lanPort") }
                    self.setStatus("광고 중 — 리모컨을 기다리는 중")
                case .waiting(let e):
                    self.setStatus("대기: " + Self.describe(e))
                case .failed(let e):
                    self.setStatus("광고 실패: " + Self.describe(e) + " (2초 뒤 재시도)")
                    self.listener?.cancel(); self.listener = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, gen == self.generation, self.listener == nil else { return }
                        self.startListening()
                    }
                default: break
                }
            }
            listener = l
            l.start(queue: .main)
        } catch {
            setStatus("광고 시작 실패: \(error.localizedDescription)")
        }
    }

    private func accept(_ conn: NWConnection) {
        if LoopbackGuard.shouldRefuse(conn) {
            setStatus("단독 모드 — 이 기기 밖에서 온 접속을 거절")
            conn.cancel()
            return
        }
        // 여러 리모컨이 함께 붙을 수 있다. 너무 많으면 인증 안 된 것부터, 없으면 가장 오래된 것을 버린다.
        if conns.count >= Self.maxPeers {
            let victim = conns.first { !readyConns.contains(ObjectIdentifier($0)) } ?? conns[0]
            drop(victim, notify: true)
        }
        adopt(conn)
        conn.start(queue: .main)
        armHelloTimeout(conn)
        setStatus("리모컨이 접속 — 인증 중")
    }

    // MARK: - 리모컨: 탐색 + 접속

    private func startBrowsing() {
        let gen = generation
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
                          using: Self.makeParameters())
        b.browseResultsChangedHandler = { [weak self, weak b] _, _ in
            guard let self, let b, gen == self.generation, self.browser === b else { return }
            self.tryConnectFromResults()
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            // 교체된 이전 탐색기의 늦은 콜백이 새 탐색기를 지우지 않도록 자기 자신일 때만 처리
            guard let self, let b, gen == self.generation, self.browser === b else { return }
            switch state {
            case .ready:
                self.setStatus("탐색 중 — 같은 PIN 의 플레이어를 찾는 중")
            case .waiting(let e):
                self.setStatus("대기: " + Self.describe(e))
            case .failed(let e):
                self.setStatus("탐색 실패: " + Self.describe(e) + " (2초 뒤 재시도)")
                self.browser?.cancel(); self.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, gen == self.generation, self.browser == nil else { return }
                    self.startBrowsing()
                }
            default: break
            }
        }
        browser = b
        b.start(queue: .main)
    }

    /// 탐색기를 새로 만든다. 앱이 백그라운드에 갔다 오거나 네트워크가 바뀌면 mDNSResponder 연결이
    /// 끊겨(-65569 DefunctConnection) 탐색기가 아무것도 못 찾는 채로 남을 수 있어서다.
    private func restartBrowser() {
        guard role == .remote else { return }
        browser?.cancel()
        browser = nil
        startBrowsing()
    }

    /// 접속 전까지 8초마다 탐색기를 새로 시작해, 죽은 탐색기가 오류를 보고할 때까지 기다리지 않게 한다.
    private func startWatchdog() {
        watchdog?.invalidate()
        let gen = generation
        let t = Timer(timeInterval: 8, repeats: true) { [weak self] _ in
            guard let self, gen == self.generation, self.role == .remote,
                  !self.isReady, self.connection == nil else { return }
            self.restartBrowser()
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    private func tryConnectFromResults() {
        guard role == .remote, connection == nil, let browser else { return }
        for r in browser.browseResults {
            guard case .bonjour(let txt) = r.metadata, txt.dictionary["t"] == codec.token else { continue }
            let conn = NWConnection(to: r.endpoint, using: Self.makeParameters())
            adopt(conn)
            conn.start(queue: .main)
            armHelloTimeout(conn)
            setStatus("플레이어 발견 — 접속 중")
            return
        }
    }

    private func scheduleReconnect() {
        guard role == .remote, !reconnectScheduled else { return }
        reconnectScheduled = true
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, gen == self.generation else { return }
            self.reconnectScheduled = false
            self.tryConnectFromResults()
        }
    }

    // MARK: - 연결 공통

    private func adopt(_ conn: NWConnection) {
        if role == .player { conns.append(conn) } else { connection = conn }
        let gen = generation
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, gen == self.generation, self.isCurrent(conn) else { return }
            switch state {
            case .ready:
                if self.role == .remote { self.sendFrame(tag: LANFrameCodec.tagHello, payload: Data(self.deviceName.utf8), on: conn) }
                self.receiveFrame(on: conn)
            case .failed(let e):
                self.setStatus("연결 실패: " + Self.describe(e))
                self.drop(conn, notify: true)
            case .cancelled:
                self.drop(conn, notify: true)
            default:
                break
            }
        }
    }

    /// 8초 안에 인증(hello 교환)이 끝나지 않으면 끊는다(PIN 불일치·무응답). 상대 기기가 잠깐 바쁜 경우도 있어 5초는 짧았다.
    private func armHelloTimeout(_ conn: NWConnection) {
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak conn] in
            guard let self, let conn, gen == self.generation,
                  self.isCurrent(conn), !self.connReady(conn) else { return }
            self.setStatus("인증 응답 없음 — PIN 불일치이거나 상대 기기가 바쁜 중일 수 있습니다(자동 재시도)")
            self.drop(conn, notify: true)
        }
    }

    private func drop(_ conn: NWConnection, notify: Bool) {
        conn.stateUpdateHandler = nil
        conn.cancel()
        if role == .player {
            guard conns.contains(where: { $0 === conn }) else { return }
            conns.removeAll { $0 === conn }
            connNames.removeValue(forKey: ObjectIdentifier(conn))
            lastReceived.removeValue(forKey: ObjectIdentifier(conn))
            packingConns.remove(ObjectIdentifier(conn))
            onPeersChanged?()
            let wasReady = readyConns.remove(ObjectIdentifier(conn)) != nil
            isReady = !readyConns.isEmpty
            if isReady { return }            // 다른 리모컨은 계속 연결돼 있다
            peerName = nil
            if wasReady && notify { onClosed?() }
            return
        }
        guard conn === connection else { return }
        connection = nil
        let wasReady = isReady
        isReady = false
        peerName = nil
        if wasReady && notify { onClosed?() }
        scheduleReconnect()
    }

    // MARK: - 송수신

    /// LAN 연결이 준비돼 있으면 보내고 true, 아니면 false(호출자가 Multipeer 로 폴백).
    func send(_ data: Data, to audience: Audience = .everyone) -> Bool {
        if role == .player {
            let targets = conns.filter { c in
                guard readyConns.contains(ObjectIdentifier(c)) else { return false }
                switch audience {
                case .everyone: return true
                case .thisDevice: return LoopbackGuard.isLoopback(c.endpoint)
                case .otherDevices: return !LoopbackGuard.isLoopback(c.endpoint)
                }
            }
            let packed = targets.contains { packingConns.contains(ObjectIdentifier($0)) } ? LANFrameCodec.packed(data) : nil
            for c in targets {
                if let packed, packingConns.contains(ObjectIdentifier(c)) {
                    sendFrame(tag: LANFrameCodec.tagPacked, payload: packed, on: c)
                } else {
                    sendFrame(tag: LANFrameCodec.tagData, payload: data, on: c)
                }
            }
            return !targets.isEmpty
        }
        guard isReady, let conn = connection else { return false }
        sendFrame(tag: LANFrameCodec.tagData, payload: data, on: conn)
        return true
    }

    private func sendFrame(tag: UInt8, payload: Data, on conn: NWConnection) {
        guard let frame = codec.encode(tag: tag, payload: payload) else { return }
        conn.send(content: frame, completion: .contentProcessed { [weak self, weak conn] error in
            if let error, let self, let conn, self.isCurrent(conn) {
                AppLog.shared.add("LAN", "보내기 실패로 연결을 닫음 — \(error.localizedDescription)")
                self.drop(conn, notify: true)
            }
        })
    }

    private func receiveFrame(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self, weak conn] head, _, _, error in
            guard let self, let conn, self.isCurrent(conn) else { return }
            guard error == nil, let head, let len = LANFrameCodec.length(fromHeader: head) else {
                AppLog.shared.add("LAN", "상대 쪽에서 연결이 닫힘 — \(error?.localizedDescription ?? "정상 종료")")
                self.drop(conn, notify: true); return
            }
            conn.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self, weak conn] body, _, _, error in
                guard let self, let conn, self.isCurrent(conn) else { return }
                guard error == nil, let body, body.count == len, self.handleFrame(body, on: conn) else {
                    self.drop(conn, notify: true); return
                }
                self.receiveFrame(on: conn)
            }
        }
    }

    /// false 면 연결을 끊는다(복호화 실패 = PIN 불일치/변조, 프로토콜 위반).
    private func handleFrame(_ body: Data, on conn: NWConnection) -> Bool {
        guard let (tag, payload) = codec.decode(body: body) else {
            setStatus("복호화 실패 — PIN 불일치 또는 손상된 데이터")
            return false
        }
        if role == .player { lastReceived[ObjectIdentifier(conn)] = Date() }
        switch tag {
        case LANFrameCodec.tagHello:
            guard !connReady(conn) else { return true }
            let (name, packs) = LANFrameCodec.parseHello(String(decoding: payload, as: UTF8.self))
            if role == .player, packs, !LoopbackGuard.isLoopback(conn.endpoint) { packingConns.insert(ObjectIdentifier(conn)) }
            if role == .player {
                readyConns.insert(ObjectIdentifier(conn))
                if !LoopbackGuard.isLoopback(conn.endpoint) { connNames[ObjectIdentifier(conn)] = name.isEmpty ? "상대 기기" : name }
                onPeersChanged?()
            }
            isReady = true
            peerName = name.isEmpty ? "상대 기기" : name
            if role == .player { sendFrame(tag: LANFrameCodec.tagHello, payload: Data(deviceName.utf8), on: conn) }
            setStatus("연결됨 — \(peerName ?? "상대 기기")")
            onReady?(peerName ?? "상대 기기")
            return true
        case LANFrameCodec.tagData:
            guard connReady(conn) else { return false }
            onData?(payload, LoopbackGuard.isLoopback(conn.endpoint))
            return true
        default:
            return false
        }
    }
}
