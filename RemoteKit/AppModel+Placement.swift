import SwiftUI

/// 곡·목록을 대기열에 넣는 방법. 한 곡이든 앨범·플레이리스트·폴더 전체든 모두 같은 방식으로 동작한다.
/// - now: 바로 재생하고, 남은 곡은 그 뒤에 잇는다(듣던 곡은 '재생한 곡'으로 가고 다시 나오지 않는다)
/// - next: 지금 곡 바로 다음
/// - later: 맨 뒤
/// 대기열은 '모두 지우기'/선택 삭제로만 지운다.
enum QueuePlacement: String {
    case now, next, later
    var toastPrefix: String {
        switch self { case .now: return "지금 재생: "; case .next: return "다음에 재생: "; case .later: return "대기열에 추가: " }
    }
}

extension AppModel {
    /// 지금 재생 중인 엔진에 이어서 넣을 대기열(듣던 곡)이 있는가 — 있으면 '지금 재생'이 대기열을 지우지 않고 앞에 끼워 넣는다.
    var hasPlayingQueue: Bool {
        switch activeEngine {
        case .files:
            guard let st = fw.state, let cur = st.currentIndex else { return false }
            return st.queue.indices.contains(cur)
        case .appleMusic:
            return hasCurrentTrack
        }
    }

    // MARK: 파일

    func placeFiles(_ tracks: [FWRemoteQueueTrack], _ placement: QueuePlacement, label: String) {
        guard !tracks.isEmpty else { return }
        switch placement {
        case .now: playFilesNow(tracks)
        case .next: queueFiles(tracks, next: true, label: label)
        case .later: queueFiles(tracks, next: false, label: label)
        }
    }

    /// 목록에서 고른 곡부터 재생(탭 / '여기부터 재생'). 듣던 대기열이 있으면 지우지 않고 앞에 끼워 넣는다.
    func playFilesFrom(_ tracks: [FWRemoteQueueTrack], startAt: Int, playlistID: String? = nil) {
        guard tracks.indices.contains(startAt) else { return }
        if hasPlayingQueue {
            playFilesNow(Array(tracks[startAt...]))
        } else {
            playFiles(tracks, startAt: startAt, playlistID: playlistID)
        }
    }

    /// 폴더 전체(하위 폴더 포함)를 넣는다. 폴더 안 곡 목록은 이 폰가 펼치고, 어디에 어떻게 넣을지도 이 폰가 정한다.
    func placeFolder(sourceID: String, path: String, directTracks: [FWRemoteQueueTrack],
                     _ placement: QueuePlacement, label: String) {
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다. 앱을 다시 실행해 주세요")
            return
        }
        Haptics.light()
        if placement == .now { prepareFilesEngine() }
        fw.playFolder(sourceID: sourceID, path: path, placement: placement.rawValue)
        if placement == .now { withAnimation { showNowPlaying = true } }
        showToast(placement.toastPrefix + label)
    }

    // MARK: Apple Music

    func placeEntries(_ entries: [QueueEntry], _ placement: QueuePlacement, label: String) {
        guard !entries.isEmpty else { return }
        switch placement {
        case .now: playEntriesNow(entries)
        case .next: enqueueEntries(entries, next: true, label: label)
        case .later: enqueueEntries(entries, next: false, label: label)
        }
    }

    /// 곡들을 지금 재생: 듣던 대기열이 있으면 지우지 않고 맨 앞에 끼워 넣는다(남은 곡은 그 뒤로, 다른 엔진이어도 같다).
    /// `shuffle`: true 섞어서 / false 순서대로 / nil 지금 셔플 상태대로
    func playEntriesNow(_ entries: [QueueEntry], qualityFirst: Bool = true, shuffle: Bool? = nil) {
        guard !entries.isEmpty else { return }
        if qualityFirst, qualityFirstOn, fw.isConnected {
            Task { @MainActor in
                if await playQualityFirst(entries, shuffle: shuffle) { return }
                playEntriesNow(entries, qualityFirst: false, shuffle: shuffle)
            }
            return
        }
        if fw.isConnected {
            Haptics.light()
            prepareAppleMusicEngine()
            fw.chainPlayNow(entries.map { PendingItem(entry: $0).wire }, shuffle: shuffle)
            markAwaitingPlayback()
            withAnimation { showNowPlaying = true }
            return
        }
        // 이 폰 AllPlayer 와 연결이 없을 때(Apple Music 만 쓰는 경우)
        if hasCurrentTrack {
            let entries = shuffle == true ? entries.shuffled() : entries
            playLibrary(PlayLibraryRequest(category: .songLibrary, queue: entries, keepQueue: true))
        } else {
            playEntries(entries)
        }
    }

    /// 곡 여러 개를 다음에 재생 / 맨 뒤에 추가.
    func enqueueEntries(_ entries: [QueueEntry], next: Bool, label: String) {
        guard !entries.isEmpty else { return }
        if fw.isConnected {
            addPending(entries.map { PendingItem(entry: $0) }, next: next, label: label)
            return
        }
        guard requireConnection() else { return }
        for e in (next ? entries.reversed() : entries) {
            let req = EnqueueRequest(itemID: e.id, title: e.title, artist: e.artist, storeID: e.storeID)
            multipeer.send(Packet(command: CommandMessage(command: next ? .enqueueNext : .enqueueLater, enqueue: req)))
        }
        showToast((next ? "다음에 재생: " : "대기열에 추가: ") + label)
        Haptics.success()
    }
}

// MARK: 재생한 곡 목록(두 엔진 합쳐 보기)

extension AppModel {
    /// 파일 엔진에서 이미 재생한 곡들(오래된 것부터). Apple Music 대기열 화면의 '재생한 곡'에 함께 보여 준다.
    /// 지금 곡은 아직 듣는 중이거나 예약 목록에 다시 들어 있으면 뺀다.
    /// 재생한 파일 곡의 끝 번호(이 번호 앞까지가 재생한 곡). 파일 대기열에 현재 곡이 없으면 nil.
    var playedFileEnd: Int? {
        guard let st = fw.state, let cur = st.currentIndex, st.queue.indices.contains(cur) else { return nil }
        var end = cur
        if activeEngine == .appleMusic {
            // 파일이 끝까지 재생돼 Apple Music 으로 넘어온 경우 그 곡도 재생한 곡이다(예약 목록에 다시 있으면 제외)
            let path = st.queue[cur].path
            if !pendingChain.contains(where: { $0.file?.path == path }) { end = cur + 1 }
        }
        return end
    }

    var playedFileTracks: [FWRemoteTrack] {
        guard let st = fw.state, let end = playedFileEnd else { return [] }
        return Array(st.queue[..<min(end, st.queue.count)])
    }
}

// MARK: 재생한 곡을 시각 순으로 합쳐 보기

extension AppModel {
    /// "재생한 곡" 한 줄: 파일 곡 또는 Apple Music 곡(기록 안의 번호 포함)
    enum PlayedRow: Identifiable {
        case file(FWRemoteTrack, id: String)
        case apple(QueueEntry, index: Int, id: String)
        var id: String {
            switch self {
            case .file(_, let id): return id
            case .apple(_, _, let id): return id
            }
        }
    }

    private func playedKey(file t: FWRemoteTrack) -> String { "f|\(t.sourceID ?? "")|\(t.path ?? t.id)" }
    private func playedKey(apple e: QueueEntry) -> String { "a|\(e.id)" }

    /// 재생한 곡이 새로 생기면 그 시각을 기록하고, 더는 "재생한 곡"이 아닌 곡(다시 재생 중 등)은 잊는다.
    func stampPlayed() {
        let keys = Set(playedFileTracks.map { playedKey(file: $0) } + appQueueHistory.map { playedKey(apple: $0) })
        var stamps = playedStamps.filter { keys.contains($0.key) }
        let now = Date()
        for k in keys where stamps[k] == nil { stamps[k] = now }
        if stamps != playedStamps { playedStamps = stamps }
    }

    /// 파일·Apple Music 에서 재생한 곡을 재생한 시각 순서(오래된 것부터)로 합친 목록
    func mergedPlayed() -> [PlayedRow] {
        let files = playedFileTracks
        let apple = appQueueHistory
        let now = Date()
        let rows = PlayedHistory.merge(
            fileStamps: files.map { playedStamps[playedKey(file: $0)] ?? now },
            appStamps: apple.map { playedStamps[playedKey(apple: $0)] ?? now })
        return rows.map { r in
            r.isFile ? .file(files[r.index], id: "pf-\(r.index)") : .apple(apple[r.index], index: r.index, id: "pa-\(r.index)")
        }
    }
}
