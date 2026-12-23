import Foundation
import Network

/// 같은 LAN 에서 아이폰 ↔ 이 폰를 직접 잇는 TCP 전송 (Network.framework).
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
    var onData: ((Data) -> Void)?
    /// 진단용 상태 문구 변화 ("광고 중", "PIN 불일치 가능" 등)
    var onStatus: ((String) -> Void)?

    private(set) var isReady = false
    private(set) var peerName: String?

    private var role: DeviceRole = .unset
    private var deviceName = ""
    private var lastCode = ""
    private var codec = LANFrameCodec(code: "")

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connection: NWConnection?
    /// 본체에서 마지막으로 무엇이든 받은 때
    private var lastReceivedAt = Date()
    /// 큰 데이터(보관함 목록 등)를 받는 중. 느린 와이파이에서는 다 받을 때까지 오래 걸릴 수 있어 끊긴 것으로 보지 않는다
    /// 받는 중인 데이터의 크기(머리글만 오고 본문이 덜 왔을 때). 막힌 까닭을 가리는 데 쓴다
    private var receivingBytes = 0
    /// 붙지 못한 광고와 그 시각(이미 사라진 옛 광고일 수 있다)
    private var failedAt: [NWEndpoint: Date] = [:]
    private var reconnectScheduled = false
    private var watchdog: Timer?
    /// 붙을 본체의 번호(HostMatch). `confirmed` 면 그 본체에만 붙는다
    var wantedHostID: String?
    var hostConfirmed = false
    /// 지금 붙어 있거나 붙는 중인 본체의 번호. 연결이 없으면 바깥이 nil, 번호를 모르면 안쪽이 nil
    var attachedHostID: String?? { connection.map { Self.hostID(of: $0.endpoint) } }
    private static func hostID(of endpoint: NWEndpoint) -> String? {
        guard case .service(let name, _, _, _) = endpoint else { return nil }
        return HostMatch.id(ofService: name)
    }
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
        isReady = false
        peerName = nil
        reconnectScheduled = false
        role = .unset
        if wasReady { onClosed?() }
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

    private func startListening() {
        let gen = generation
        do {
            let l = try NWListener(using: Self.makeParameters())
            // Bonjour 이름은 63바이트 제한 — 기기 이름(한글 등)을 쓰지 않고 ASCII 로만 만든다.
            l.service = NWListener.Service(name: "PhoneToPad-\(UUID().uuidString.prefix(8))",
                                           type: Self.serviceType,
                                           txtRecord: NWTXTRecord(["t": codec.token]))
            l.newConnectionHandler = { [weak self] conn in
                guard let self, gen == self.generation else { conn.cancel(); return }
                self.accept(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self, gen == self.generation else { return }
                switch state {
                case .ready:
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
        // 리모컨이 다시 붙으면 이전 연결은 버린다
        if let old = connection { drop(old, notify: true) }
        adopt(conn)
        conn.start(queue: .main)
        armHelloTimeout(conn)
        setStatus("리모컨이 접속 — 인증 중")
    }

    // MARK: - 리모컨: 탐색 + 접속

    /// AP-Phone: 같은 앱 안의 플레이어(LAN 리스너)에 127.0.0.1 로 바로 접속한다(Bonjour 탐색 없음).
    private func tryConnectLocal() {
        guard role == .remote, connection == nil else { return }
        let gen = generation
        guard let port = LocalLoopback.lanPort else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, gen == self.generation else { return }
                self.tryConnectLocal()
            }
            return
        }
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: Self.makeParameters())
        adopt(conn)
        conn.start(queue: .main)
        armHelloTimeout(conn)
        setStatus("이 기기의 플레이어에 접속 중")
    }

    private func startBrowsing() {
        if LocalLoopback.isOn { tryConnectLocal(); return }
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
        if LocalLoopback.isOn { tryConnectLocal(); return }
        browser?.cancel()
        browser = nil
        startBrowsing()
    }

    /// 접속 전까지 8초마다 탐색기를 새로 시작해, 죽은 탐색기가 오류를 보고할 때까지 기다리지 않게 한다.
    private func startWatchdog() {
        watchdog?.invalidate()
        let gen = generation
        var tick = 0
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, gen == self.generation, self.role == .remote else { return }
            tick += 1
            // "연결됨"인데 본체에서 아무것도 안 오면(핑 응답이 2초마다 와야 한다) 막힌 연결이다.
            // 막힌 연결은 10초 넘게 풀리지 않지만 새 연결은 바로 되므로, 오래 기다리지 않고 다시 붙는다.
            if self.isReady {
                self.reconnectIfSilent(for: LocalLoopback.isOn ? 12 : 6)
                return
            }
            guard self.connection == nil, tick % 4 == 0 else { return }
            self.restartBrowser()
        }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t
    }

    /// 본체에서 이만큼 아무것도 오지 않았으면 끊고 새로 붙는다.
    func reconnectIfSilent(for limit: TimeInterval) {
        guard role == .remote, isReady, let conn = connection else { return }
        let silent = Date().timeIntervalSince(lastReceivedAt)
        guard silent > limit else { return }
        setStatus("본체에서 \(Int(silent))초 동안 아무것도 오지 않아 다시 연결" + (receivingBytes > 0 ? " (\(receivingBytes)바이트를 받던 중)" : ""))
        drop(conn, notify: true)
        if !LocalLoopback.isOn { restartBrowser() }
    }

    private func tryConnectFromResults() {
        if LocalLoopback.isOn { tryConnectLocal(); return }
        guard role == .remote, connection == nil, let browser else { return }
        let found = browser.browseResults.compactMap { r -> NWEndpoint? in
            guard case .bonjour(let txt) = r.metadata, txt.dictionary["t"] == codec.token else { return nil }
            return r.endpoint
        }
        let mine = HostMatch.candidates(found, wanted: wantedHostID, confirmed: hostConfirmed) { Self.hostID(of: $0) }
        if mine.isEmpty, !found.isEmpty { setStatus("PIN 이 같은 다른 본체만 보임 — 쓰는 본체를 기다리는 중") }
        guard let target = LANCandidateOrder.next(mine, failedAt: failedAt) else { return }
        let conn = NWConnection(to: target, using: Self.makeParameters())
        adopt(conn)
        conn.start(queue: .main)
        armHelloTimeout(conn)
        setStatus("플레이어 발견 — 접속 중" + (found.count > 1 ? " (광고 \(found.count)개)" : ""))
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
        connection = conn
        receivingBytes = 0
        lastReceivedAt = Date()
        let gen = generation
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, gen == self.generation, conn === self.connection else { return }
            switch state {
            case .ready:
                if self.role == .remote { self.sendFrame(tag: LANFrameCodec.tagHello, payload: Data((self.deviceName + LANFrameCodec.packedMark).utf8), on: conn) }
                self.receiveFrame(on: conn)
            case .failed(let e):
                self.setStatus("연결 실패: " + Self.describe(e))
                self.drop(conn, notify: true)
            case .cancelled:
                self.drop(conn, notify: true)
            case .waiting(let e):
                // 거절당했거나 길이 없다(대개 이미 사라진 광고). 8초를 다 기다리지 않고 다음 후보로 넘어간다
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak conn] in
                    guard let self, let conn, gen == self.generation, conn === self.connection, !self.isReady,
                          case .waiting = conn.state else { return }
                    self.setStatus("붙을 수 없는 광고 — 다른 광고를 시도 (\(Self.describe(e)))")
                    self.drop(conn, notify: true)
                }
            default:
                break
            }
        }
    }

    /// 8초 안에 인증(hello 교환)이 끝나지 않으면 끊는다(PIN 불일치·무응답). 상대 기기가 잠깐 바쁜 경우도 있어 5초는 짧았다.
    private func armHelloTimeout(_ conn: NWConnection) {
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self, weak conn] in
            guard let self, let conn, gen == self.generation, conn === self.connection, !self.isReady else { return }
            if case .ready = conn.state { return }   // 접속은 됐다 — 인사를 기다린다
            self.setStatus("본체에 접속되지 않음 — 다시 시도")
            self.drop(conn, notify: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak conn] in
            guard let self, let conn, gen == self.generation,
                  conn === self.connection, !self.isReady else { return }
            self.setStatus("인증 응답 없음 — PIN 불일치이거나 상대 기기가 바쁜 중일 수 있습니다(자동 재시도)")
            self.drop(conn, notify: true)
        }
    }

    private func drop(_ conn: NWConnection, notify: Bool) {
        conn.stateUpdateHandler = nil
        conn.cancel()
        guard conn === connection else { return }
        connection = nil
        let wasReady = isReady
        if wasReady { failedAt[conn.endpoint] = nil } else { failedAt[conn.endpoint] = Date() }
        isReady = false
        peerName = nil
        if wasReady && notify { onClosed?() }
        scheduleReconnect()
    }

    // MARK: - 송수신

    /// LAN 연결이 준비돼 있으면 보내고 true, 아니면 false(호출자가 Multipeer 로 폴백).
    func send(_ data: Data) -> Bool {
        guard isReady, let conn = connection else { return false }
        sendFrame(tag: LANFrameCodec.tagData, payload: data, on: conn)
        return true
    }

    private func sendFrame(tag: UInt8, payload: Data, on conn: NWConnection) {
        guard let frame = codec.encode(tag: tag, payload: payload) else { return }
        conn.send(content: frame, completion: .contentProcessed { [weak self, weak conn] error in
            if let error, let self, let conn, self.connection === conn {
                AppLog.shared.add("LAN", "보내기 실패로 연결을 닫음 — \(error.localizedDescription)")
                self.drop(conn, notify: true)
            }
        })
    }

    private func receiveFrame(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self, weak conn] head, _, _, error in
            guard let self, let conn, conn === self.connection else { return }
            guard error == nil, let head, let len = LANFrameCodec.length(fromHeader: head) else {
                AppLog.shared.add("LAN", "상대 쪽에서 연결이 닫힘 — \(error?.localizedDescription ?? "정상 종료")")
                self.drop(conn, notify: true); return
            }
            self.lastReceivedAt = Date()
            self.receivingBytes = len
            self.receiveBody(on: conn, length: len, got: Data())
        }
    }

    /// 본문을 오는 대로 조금씩 받는다. 느려도 오고 있으면 살아 있는 연결이므로, 다 올 때까지 조용한 것으로 잘못 보고 끊지 않게 한다.
    private func receiveBody(on conn: NWConnection, length len: Int, got: Data) {
        let left = len - got.count
        conn.receive(minimumIncompleteLength: min(left, 4096), maximumLength: left) { [weak self, weak conn] part, _, done, error in
            guard let self, let conn, conn === self.connection else { return }
            var body = got
            if let part, !part.isEmpty { body.append(part); self.lastReceivedAt = Date() }
            if body.count < len {
                guard error == nil, !done, part?.isEmpty == false else {
                    AppLog.shared.add("LAN", "\(len)바이트 가운데 \(body.count)바이트를 받고 연결이 닫힘 — \(error?.localizedDescription ?? "정상 종료")")
                    self.drop(conn, notify: true); return
                }
                self.receiveBody(on: conn, length: len, got: body)
                return
            }
            guard self.handleFrame(body, on: conn) else { self.drop(conn, notify: true); return }
            self.receiveFrame(on: conn)
        }
    }

    /// false 면 연결을 끊는다(복호화 실패 = PIN 불일치/변조, 프로토콜 위반).
    private func handleFrame(_ body: Data, on conn: NWConnection) -> Bool {
        guard let (tag, payload) = codec.decode(body: body) else {
            setStatus("복호화 실패 — PIN 불일치 또는 손상된 데이터")
            return false
        }
        lastReceivedAt = Date()
        receivingBytes = 0
        switch tag {
        case LANFrameCodec.tagHello:
            guard !isReady else { return true }
            let name = String(decoding: payload, as: UTF8.self)
            isReady = true
            peerName = name.isEmpty ? "상대 기기" : name
            if role == .player { sendFrame(tag: LANFrameCodec.tagHello, payload: Data(deviceName.utf8), on: conn) }
            setStatus("연결됨 — \(peerName ?? "상대 기기")")
            onReady?(peerName ?? "상대 기기")
            return true
        case LANFrameCodec.tagData:
            guard isReady else { return false }
            onData?(payload)
            return true
        case LANFrameCodec.tagPacked:
            guard isReady, let data = LANFrameCodec.unpacked(payload) else { return false }
            onData?(data)
            return true
        default:
            return false
        }
    }
}
