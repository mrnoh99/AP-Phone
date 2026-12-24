import Foundation
import MediaPlayer
#if targetEnvironment(macCatalyst)
import OSAKit
import UIKit
#endif

/// macOS Tahoe(15.4+) 에서 앱 프로세스 내부 MediaRemote 는 차단된다.
/// Mac Catalyst 빌드에서는 osascript / NSAppleScript 로 Now Playing 정보를 읽는다.
final class MacNowPlayingFetcher {

    static let shared = MacNowPlayingFetcher()

    var onUpdated: (() -> Void)?

    private let queue = DispatchQueue(label: "com.mrnoh99.phonetopad.mac-nowplaying", qos: .utility)
    private var cachedInfo: [String: Any]?
    private var isFetching = false
    private var lastFetch = Date.distantPast
    private let minInterval: TimeInterval = 0.9
    /// 곡마다 한 번만 앨범아트를 꺼낸다(이 큐에서만 읽고 쓴다)
    private var artworkMemo = MacArtworkMemo()

    private init() {}

    func currentInfo() -> [String: Any]? {
        cachedInfo
    }

    /// Music 앱의 실제 재생 위치(초)·길이(초). 진행 막대용. 최근(3초 이내)에 읽은 값만 돌려준다.
    struct MusicPosition { var elapsed: Double; var duration: Double; var isPlaying: Bool }
    private var cachedPosition: (MusicPosition, Date)?
    private var isFetchingPosition = false
    /// 재생 중일 때 마지막으로 읽은 위치. 곡이 끝나 멈춘 것인지, 도중에 멈춘 것인지 가린다.
    private(set) var lastPlayingPosition: MusicPosition?
    /// Music 이 '정지'라고 연달아 답한 횟수(읽지 못한 것은 세지 않는다)
    private var stoppedReads = 0
    /// 곡 정보를 마지막으로 새로 읽은 시각
    private var infoReadAt = Date.distantPast

    /// 끝 근처에서 멈췄는가. 위치를 읽은 적이 없으면 알 수 없으므로 끝난 것으로 본다.
    static func stoppedNearEnd(_ last: MusicPosition?) -> Bool {
        guard let last, last.duration > 0 else { return true }
        return last.duration - last.elapsed < 10
    }

    /// Music 이 완전히 멈추면 곡 정보를 더 읽을 수 없어 마지막 '재생 중' 정보가 그대로 남았다:
    /// 앱은 계속 재생 중인 줄 알고 예약된 구간으로 넘어가지 않았다. 멈춤으로 바꿔 알린다.
    private func noteStopped() {
        stoppedReads += 1
        // 다른 앱(Classical 등)의 곡 정보가 계속 들어오고 있으면 그쪽을 믿는다
        guard stoppedReads >= 2, Date().timeIntervalSince(infoReadAt) > 1.5,
              var info = cachedInfo, Self.hasTrackMetadata(info),
              (info[SystemMediaRemote.InfoKey.playbackRate] as? NSNumber)?.doubleValue != 0 else { return }
        info[SystemMediaRemote.InfoKey.playbackRate] = 0.0
        cachedInfo = info
        AppLog.shared.add("Mac", "Music 이 정지함 — 멈춘 것으로 표시")
        onUpdated?()
    }

    func currentPosition() -> MusicPosition? {
        guard let (pos, at) = cachedPosition, Date().timeIntervalSince(at) < 3 else { return nil }
        var p = pos
        if p.isPlaying { p.elapsed = min(p.duration, p.elapsed + Date().timeIntervalSince(at)) }
        return p
    }

    func refreshPosition() {
        #if targetEnvironment(macCatalyst)
        queue.async { [weak self] in
            guard let self, !self.isFetchingPosition else { return }
            self.isFetchingPosition = true
            defer { self.isFetchingPosition = false }
            let script = """
            tell application "Music"
                if player state is not stopped then
                    return ((player position) as text) & tab & ((duration of current track) as text) & tab & ((player state is playing) as text)
                end if
            end tell
            return ""
            """
            guard let out = Self.runAppleScript(script)?.stringValue else {
                DispatchQueue.main.async { self.cachedPosition = nil; self.stoppedReads = 0 }
                return
            }
            guard !out.isEmpty else {
                DispatchQueue.main.async { self.cachedPosition = nil; self.noteStopped() }
                return
            }
            let parts = out.split(separator: "\t").map(String.init)
            // 지역 설정에 따라 소수점이 쉼표로 올 수 있다.
            func num(_ t: String) -> Double? { Double(t.replacingOccurrences(of: ",", with: ".")) }
            guard parts.count >= 3, let e = num(parts[0]), let d = num(parts[1]), d > 0 else { return }
            let pos = MusicPosition(elapsed: e, duration: d, isPlaying: parts[2].lowercased() == "true")
            DispatchQueue.main.async {
                self.cachedPosition = (pos, Date())
                self.stoppedReads = 0
                if pos.isPlaying { self.lastPlayingPosition = pos }
            }
        }
        #endif
    }

    func refresh(completion: (() -> Void)? = nil) {
        guard Platform.isMacLike else {
            completion?()
            return
        }
        #if targetEnvironment(macCatalyst)
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            let now = Date()
            let canFetchMetadata = now.timeIntervalSince(self.lastFetch) >= self.minInterval && !self.isFetching

            if canFetchMetadata {
                self.isFetching = true
                self.lastFetch = now
                defer { self.isFetching = false }

                guard var info = Self.fetchViaOsascript() ?? Self.fetchViaMusicAppleScript() else {
                    DispatchQueue.main.async { completion?() }
                    return
                }
                self.attachArtworkIfMissing(&info)
                DispatchQueue.main.async {
                    if Self.hasTrackMetadata(info) {
                        self.infoReadAt = Date()
                        self.cachedInfo = info
                        self.onUpdated?()
                    }
                    completion?()
                }
                return
            }

            if var cached = self.cachedInfo, Self.hasTrackMetadata(cached), !Self.hasArtwork(in: cached) {
                self.attachArtworkIfMissing(&cached)
                DispatchQueue.main.async {
                    if Self.hasArtwork(in: cached) {
                        self.cachedInfo = cached
                        self.onUpdated?()
                    }
                    completion?()
                }
                return
            }

            DispatchQueue.main.async { completion?() }
        }
        #else
        completion?()
        #endif
    }

    private static func hasTrackMetadata(_ info: [String: Any]) -> Bool {
        let keys = [
            SystemMediaRemote.InfoKey.title,
            MPMediaItemPropertyTitle,
            "title"
        ]
        return keys.contains { key in
            guard let value = info[key] as? String else { return false }
            return !value.isEmpty
        }
    }

    private static func hasArtwork(in info: [String: Any]) -> Bool {
        let data = (info[SystemMediaRemote.InfoKey.artworkData] as? Data)
            ?? (info[SystemMediaRemote.InfoKey.artworkData] as? NSData as Data?)
        return data?.isEmpty == false
    }

    #if targetEnvironment(macCatalyst)
    private static let jxaScript = """
    function run() {
        var bundle = $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/');
        if (!bundle) { return JSON.stringify({}); }
        bundle.load;
        var MRNowPlayingRequest = $.NSClassFromString('MRNowPlayingRequest');
        if (!MRNowPlayingRequest) { return JSON.stringify({}); }
        var item = MRNowPlayingRequest.localNowPlayingItem;
        if (!item) { return JSON.stringify({}); }
        var infoDict = item.nowPlayingInfo;
        if (!infoDict) { return JSON.stringify({}); }
        function str(k) {
            var v = infoDict.objectForKey(k);
            return v ? String(v.js) : '';
        }
        function num(k) {
            var v = infoDict.objectForKey(k);
            return v ? Number(v.js) : 0;
        }
        return JSON.stringify({
            kMRMediaRemoteNowPlayingInfoTitle: str('kMRMediaRemoteNowPlayingInfoTitle'),
            kMRMediaRemoteNowPlayingInfoArtist: str('kMRMediaRemoteNowPlayingInfoArtist'),
            kMRMediaRemoteNowPlayingInfoAlbum: str('kMRMediaRemoteNowPlayingInfoAlbum'),
            kMRMediaRemoteNowPlayingInfoPlaybackRate: num('kMRMediaRemoteNowPlayingInfoPlaybackRate')
        });
    }
    """

    /// JXA + MRNowPlayingRequest — Tahoe 26.x 에서 osascript 프로세스 권한으로 동작
    private static func fetchViaOsascript() -> [String: Any]? {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("phonetopad-np-\(UUID().uuidString).js")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try jxaScript.write(to: tempURL, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }

        guard let output = runOsascript(arguments: ["-l", "JavaScript", tempURL.path]),
              let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              hasTrackMetadata(json)
        else { return nil }
        return json
    }

    /// Music 앱 Apple Events — 프로세스 내 NSAppleScript (Process/popen 불필요)
    private static func fetchViaMusicAppleScript() -> [String: Any]? {
        let script = """
        tell application "Music"
            if player state is not stopped then
                set t to current track
                set trackName to name of t
                set trackArtist to artist of t
                set trackAlbum to album of t
                set playingNow to (player state is playing)
                return trackName & tab & trackArtist & tab & trackAlbum & tab & playingNow
            end if
        end tell
        return ""
        """
        guard let descriptor = runAppleScript(script),
              let output = descriptor.stringValue,
              !output.isEmpty
        else { return nil }

        return parseMusicScriptOutput(output)
    }

    /// 프로세스 내 AppleScript 실행. 권한은 이 앱에 귀속되어 자동화 팝업/설정에 PhoneToPad 로 나타난다.
    /// -1743(자동화 거부)이면 진단 화면에서 안내할 수 있도록 기록한다.
    private static func runAppleScript(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            let code = (error["NSAppleScriptErrorNumber"] as? NSNumber)?.intValue ?? 0
            let message = (error["NSAppleScriptErrorMessage"] as? String) ?? "알 수 없는 오류"
            MacAutomationStatus.denied = (code == -1743)
            // -600: Music 앱이 꺼져 있음 — 1초마다 반복되므로 로그에 남기지 않는다(진단 화면이 묻힘)
            if code != -600 { AppLog.shared.add("Mac", "AppleScript 오류 \(code): \(message)") }
            return nil
        }
        MacAutomationStatus.denied = false
        return result
    }

    /// JXA/MRNowPlayingRequest 는 Tahoe 에서 앨범아트 바이너리를 못 넘긴다.
    /// 메타데이터와 동일하게 osascript 서브프로세스로 Music 에서 파일 저장 후 읽는다.
    /// 곡 정보에 앨범아트가 없으면 붙인다. 곡 정보는 1초마다 읽지만 앨범아트는 곡이 바뀔 때만 Music 앱에서 꺼낸다
    /// (전에는 매번 꺼내 파일로 쓰고 다시 압축했다 — 한 번에 0.2초쯤, Music 앱의 CPU 도 함께 썼다).
    private func attachArtworkIfMissing(_ info: inout [String: Any]) {
        if Self.hasArtwork(in: info) { return }
        guard let key = MacArtworkMemo.key(for: info) else { return }
        let now = Date()
        switch artworkMemo.decide(key: key, now: now) {
        case .use(let jpeg):
            info[SystemMediaRemote.InfoKey.artworkData] = jpeg
        case .skip:
            return
        case .fetch:
            let started = Date()
            let jpeg = Self.fetchMusicArtworkJPEG()
            artworkMemo.store(key: key, data: jpeg, now: now)
            DiagnosticsLog.log("art", "Music 앨범아트 읽음 \(jpeg.map { "\($0.count / 1024)KB" } ?? "없음") \(String(format: "%.2f", Date().timeIntervalSince(started)))초")
            if let jpeg { info[SystemMediaRemote.InfoKey.artworkData] = jpeg }
        }
    }

    private static func fetchMusicArtworkJPEG() -> Data? {
        let token = UUID().uuidString
        let script = """
        set outPath to (POSIX path of (path to temporary items folder)) & "phonetopad-art-\(token).img"
        tell application "Music"
            if player state is not stopped then
                if (count of artworks of current track) > 0 then
                    set artData to raw data of artwork 1 of current track
                    set outFile to open for access POSIX file outPath with write permission
                    set eof outFile to 0
                    write artData to outFile
                    close access outFile
                    return outPath
                end if
            end if
        end tell
        return ""
        """
        // osascript 서브프로세스 대신 앱 프로세스 안에서 실행해 자동화 권한이 PhoneToPad 에 귀속되게 한다.
        guard let path = runAppleScript(script)?.stringValue,
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path),
              let raw = try? Data(contentsOf: URL(fileURLWithPath: path))
        else { return nil }
        defer { try? FileManager.default.removeItem(atPath: path) }

        if let jpeg = UIImage(data: raw)?.jpegData(compressionQuality: 0.62), !jpeg.isEmpty {
            return jpeg
        }
        return raw.isEmpty ? nil : raw
    }

    private static func parseMusicScriptOutput(_ output: String) -> [String: Any]? {
        let parts = output.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4, !parts[0].isEmpty else { return nil }

        let isPlaying = parts[3].lowercased() == "true"
        return [
            SystemMediaRemote.InfoKey.title: parts[0],
            SystemMediaRemote.InfoKey.artist: parts[1],
            SystemMediaRemote.InfoKey.album: parts[2],
            SystemMediaRemote.InfoKey.playbackRate: isPlaying ? 1.0 : 0.0
        ]
    }

    /// Swift Process/popen 대신 C 브릿지 — Mac Catalyst 에서 컴파일 가능
    private static func runOsascript(arguments: [String]) -> String? {
        let argv = ["/usr/bin/osascript"] + arguments
        var cStrings: [UnsafeMutablePointer<CChar>] = []
        for arg in argv {
            guard let cString = strdup(arg) else { return nil }
            cStrings.append(cString)
        }
        defer { cStrings.forEach { free($0) } }

        return cStrings.withUnsafeBufferPointer { buffer -> String? in
            guard let base = buffer.baseAddress else { return nil }
            guard let raw = AllPlayerRunOsascript(base, Int32(cStrings.count)) else { return nil }
            defer { free(raw) }
            return String(cString: raw)
        }
    }
    #endif
}


/// Mac 에서 Music 앱의 앨범아트를 곡마다 한 번만 꺼내기 위한 기억.
/// 같은 곡이면 꺼내 둔 것을 쓰고, 못 꺼냈으면(아직 받는 중인 스트리밍 곡 등) 5초 간격으로 세 번까지만 다시 해 본다.
struct MacArtworkMemo {
    enum Decision: Equatable { case use(Data), fetch, skip }

    static let retryInterval: TimeInterval = 5
    static let maxTries = 3

    private(set) var key: String?
    private(set) var data: Data?
    private var tries = 0
    private var lastTry = Date.distantPast

    /// 곡을 가리는 열쇠(제목·아티스트·앨범). 제목이 없으면 nil
    static func key(for info: [String: Any]) -> String? {
        func text(_ k: String) -> String { (info[k] as? String) ?? "" }
        let title = text(SystemMediaRemote.InfoKey.title)
        guard !title.isEmpty else { return nil }
        return [title, text(SystemMediaRemote.InfoKey.artist), text(SystemMediaRemote.InfoKey.album)].joined(separator: "\u{1F}")
    }

    func decide(key: String, now: Date) -> Decision {
        guard key == self.key else { return .fetch }
        if let data { return .use(data) }
        return tries < Self.maxTries && now.timeIntervalSince(lastTry) >= Self.retryInterval ? .fetch : .skip
    }

    mutating func store(key: String, data: Data?, now: Date) {
        if key != self.key { self.key = key; tries = 0 }
        self.data = data.flatMap { $0.isEmpty ? nil : $0 }
        tries += 1
        lastTry = now
    }
}
