import SwiftUI

// 외장하드(파일) 재생 연동 — 이 앱의 플레이어 를 PhoneToPad 의 같은 화면에서 쓰게 하는 부분.
// 원칙: PhoneToPad 의 화면·동작이 기준이다. FWPlayer 의 상태를 PhoneToPad 가 이미 쓰는 구조(NowPlayingMessage, PlaybackPosition)로
// 바꿔 넣으므로 미니 플레이어·재생 화면·버튼은 새로 만들지 않고 그대로 쓰며, 버튼 명령만 지금 재생 중인 엔진으로 보낸다.
extension AppModel {

    // MARK: - 상태 → 화면

    /// FWPlayer 상태가 바뀌었을 때. 파일 쪽이 실제로 재생 중이면(이 폰에서 직접 시작한 경우 포함) 화면을 파일로 전환한다.
    func fwStateChanged() {
        guard let st = fw.state else { return }
        if st.isPlaying, activeEngine != .files, Date() >= engineGuardUntil {
            activeEngine = .files
            AppLog.shared.add("엔진", "파일 재생 감지 — 화면을 외장하드(AllPlayer)로 전환")
        }
        applyFilesNowPlayingIfActive()
    }

    /// 파일 재생 중일 때 FWPlayer 의 곡·위치를 지금 곡 정보로 넣는다.
    func applyFilesNowPlayingIfActive() {
        guard activeEngine == .files, let st = fw.state,
              let index = st.currentIndex, st.queue.indices.contains(index) else { return }
        let track = st.queue[index]
        guard var np = FWMapping.nowPlaying(from: st, artwork: fw.artworkByTrack[track.id] ?? fw.placeholderArtwork(for: track, in: st.queue),
                                            catalog: fw.catalogByTrack[track.id]) else { return }
        if Date() < optimisticPlayUntil { np.isPlaying = optimisticPlaying }
        lastNowPlayingAt = Date()
        if np != nowPlaying {
            nowPlaying = np
            updateAccent(from: np.artworkJPEG)
            updateLyrics(for: np)
        }
        var latest = st
        latest.currentTime = fw.currentTime
        if var pos = FWMapping.position(from: latest) {
            if Date() < optimisticPlayUntil { pos.isPlaying = optimisticPlaying }
            applyPlayback(pos)
        }
        if awaitingPlayback { awaitingPlayback = false }
    }

    /// 지금 조종 중인 엔진과 연결돼 있는지(버튼 활성 여부). 파일 재생 중이면 FWPlayer, 아니면 이 폰 PhoneToPad.
    func engineConnected(_ net: MultipeerService) -> Bool {
        activeEngine == .files ? fw.isConnected : net.isConnected
    }

    // MARK: - 버튼 명령 → 파일 엔진

    /// 파일 재생 중에 재생 관련 명령을 FWPlayer 로 보낸다. 처리했으면 true(이 폰 PhoneToPad 로는 보내지 않는다).
    func routeToFiles(_ c: RemoteCommand) -> Bool {
        switch c {
        case .play, .pause, .playPause, .next, .prev, .toggleShuffle, .toggleRepeat, .volumeUp, .volumeDown:
            guard requireConnection() else { return true }
            Haptics.light()
            switch c {
            case .play: fw.play()
            case .pause: fw.pause()
            case .playPause: fw.togglePlayPause()
            case .next: fw.next()
            case .prev: fw.previous()
            case .toggleShuffle: fw.toggleShuffle()
            case .toggleRepeat: fw.cycleRepeat()
            case .volumeUp: fw.setVolume((fw.state?.volume ?? 1) + 0.0625)
            case .volumeDown: fw.setVolume((fw.state?.volume ?? 1) - 0.0625)
            default: break
            }
            return true
        case .syncNowPlaying:
            if fw.isConnected { fw.requestState() }
            return true
        case .requestQueue:
            return true   // 파일 대기열은 FWPlayer 상태에 이미 들어 있다
        default:
            return false
        }
    }

    // MARK: - 엔진 전환(리모컨이 두 앱 사이를 조율)

    /// 외장하드 재생을 시작하기 전: Apple Music 이 재생 중이면 멈추고 화면을 파일로 바꾼다.
    /// 두 앱은 같은 USB DAC 로 동시에 소리를 낼 수 없다.
    /// 엔진이 Apple Music 에서 파일로 막 바뀌었으면 true — 이 폰 PhoneToPad 가 무음 오디오를 끌 시간을 주려고 호출한 쪽이 잠시 기다린다.
    @discardableResult
    func prepareFilesEngine() -> Bool {
        let switched = activeEngine != .files
        engineGuardUntil = Date().addingTimeInterval(3)
        if activeEngine == .appleMusic, nowPlaying?.isPlaying == true, multipeer.isConnected {
            multipeer.send(Packet(command: CommandMessage(command: .pause)))
            AppLog.shared.add("엔진", "Apple Music 일시정지 후 외장하드 재생")
        }
        activeEngine = .files
        return switched
    }

    /// Apple Music 재생을 시작하기 전: 파일 재생 중이면 FWPlayer 를 멈추고 화면을 Apple Music 으로 되돌린다.
    func prepareAppleMusicEngine() {
        guard activeEngine == .files else { return }
        engineGuardUntil = Date().addingTimeInterval(3)
        if fw.isConnected, fw.isPlaying {
            fw.pause()
            AppLog.shared.add("엔진", "외장하드 일시정지 후 Apple Music 재생")
        }
        activeEngine = .appleMusic
    }

    // MARK: - 파일 재생 · 대기열

    /// 곡들로 파일 대기열을 만들고 startAt 번째부터 재생한다.
    func playFiles(_ tracks: [FWRemoteQueueTrack], startAt: Int, playlistID: String? = nil) {
        guard !tracks.isEmpty else { return }
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다. 앱을 다시 실행해 주세요")
            return
        }
        Haptics.light()
        let wait = prepareFilesEngine() ? 0.7 : 0   // 엔진이 막 바뀌었으면 이 폰가 무음 오디오를 끌 때까지 잠깐 기다린다
        let start = min(max(0, startAt), tracks.count - 1)
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.fw.setQueue(tracks, startAt: start, playlistID: playlistID) }
        } else {
            fw.setQueue(tracks, startAt: start, playlistID: playlistID)
        }
        withAnimation { showNowPlaying = true }   // 곡을 고르면 Now Playing 을 연다(다른 목록과 같은 동작)
    }

    /// 파일 곡을 '지금 재생': 재생 중인 대기열을 지우지 않고 새 곡을 맨 앞(지금 곡 자리)에 넣는다.
    /// 남은 곡은 그 뒤에 이어지고 듣던 곡은 다시 나오지 않는다(Apple Music 이 재생 중이어도 같다). 순서 처리는 이 폰가 한다.
    /// `shuffle`: true 섞어서 / false 순서대로 / nil 지금 셔플 상태대로
    func playFilesNow(_ tracks: [FWRemoteQueueTrack], shuffle: Bool? = nil) {
        guard !tracks.isEmpty else { return }
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다. 앱을 다시 실행해 주세요")
            return
        }
        let hadQueue = hasPlayingQueue
        Haptics.light()
        prepareFilesEngine()
        fw.chainPlayNow(tracks.map { FWRemoteChainItem(file: $0) }, shuffle: shuffle)
        withAnimation { showNowPlaying = true }
        if hadQueue { showToast("지금 재생: 남은 대기열은 이 뒤에 이어집니다") }
    }

    func playFolderFiles(sourceID: String, path: String) {
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다. 앱을 다시 실행해 주세요")
            return
        }
        Haptics.light()
        let wait = prepareFilesEngine() ? 0.7 : 0
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.fw.playFolder(sourceID: sourceID, path: path) }
        } else {
            fw.playFolder(sourceID: sourceID, path: path)
        }
        withAnimation { showNowPlaying = true }
    }

    /// 다음에 재생 / 대기열에 추가(파일). 끼워 넣는 위치(엔진 대기열 / 예약 목록)는 이 폰가 정한다.
    func queueFiles(_ tracks: [FWRemoteQueueTrack], next: Bool, label: String) {
        addPending(tracks.map { PendingItem(file: $0) }, next: next, label: label)
    }

    /// 파일 곡을 FWPlayer 플레이리스트에 추가
    func addFilesToPlaylist(_ playlist: FWRemotePlaylist, tracks: [FWRemoteQueueTrack]) {
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다")
            return
        }
        fw.addToPlaylist(playlist.id, tracks: tracks)
        showToast("플레이리스트에 추가: \(playlist.name)")
        Haptics.success()
    }

    /// 새 FWPlayer 플레이리스트를 만들어 곡을 넣는다
    func createFilesPlaylist(name: String, tracks: [FWRemoteQueueTrack]) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다")
            return
        }
        fw.createPlaylist(name: name, tracks: tracks)
        showToast("새 플레이리스트: \(name)")
        Haptics.success()
    }
}
