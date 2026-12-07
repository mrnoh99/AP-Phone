import SwiftUI

// AppModel 의 리모컨 쪽 보조 기능을 분리한 확장:
// 연결 확인 · 낙관적 갱신 · 대기열/플레이리스트 추가 명령 · ack 처리 · 토스트 · 내 순서
extension AppModel {

    // MARK: - 리모컨 낙관적 갱신 (응답을 기다리지 않고 화면부터 바꾼다)

    /// 연결이 없으면 화면을 바꾸지 않고 토스트로 알린 뒤 false.
    func requireConnection() -> Bool {
        // 외장하드(파일) 재생 중이면 Apple Music 연결이 아니라 파일 재생 연결을 본다
        if activeEngine == .files {
            if fw.isConnected { return true }
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않아 명령을 보내지 못했습니다")
            return false
        }
        guard !multipeer.isConnected else { return true }
        showToast("⚠️ 이 폰와 연결되어 있지 않아 명령을 보내지 못했습니다")
        return false
    }

    /// Now Playing 화면에서 지금 곡의 앨범으로 이동한다(Now Playing 은 닫고 보관함 탭으로).
    /// 새 앨범 상세 화면이 아니라, "전체 앨범 보기"가 있는 '현재 앨범' 화면(앨범아트 + 목차)으로 간다.
    /// 라이브러리 곡이든 스트리밍 곡이든 같은 화면이고, 곡이 바뀌면 그 앨범으로 자동 갱신된다.
    func openCurrentAlbum() {
        guard nowPlaying != nil else { return }
        pendingCurrentAlbumNav = true
        showNowPlaying = false
        remoteTab = .library
    }

    /// 파일 재생 중인 곡이 들어 있는 폴더로 이동 (앨범 대신). 소스·경로를 모르면 아무것도 하지 않는다.
    func openCurrentFolder() {
        guard let t = fw.currentTrack, let sid = t.sourceID, let p = t.path else { return }
        showFileLocation(sourceID: sid, path: p)
    }

    /// 파일 곡의 위치(그 곡이 들어 있는 폴더)를 보관함의 외장하드(파일) 화면에서 연다.
    func showFileLocation(sourceID: String, path: String) {
        let parent = (path as NSString).deletingLastPathComponent
        let title = parent.isEmpty
            ? (fw.library?.sources.first { $0.id == sourceID }?.displayName ?? "폴더")
            : (parent as NSString).lastPathComponent
        pendingFolderNav = .folder(sourceID: sourceID, path: parent, title: title)
        locatedFile = FileLocation(sourceID: sourceID, path: path)
        showNowPlaying = false          // 재생 화면(그 위의 대기열 시트 포함)을 닫는다
        remoteTab = .library
    }

    /// 곡 목록의 '현재 곡' 표시에 쓰는 값
    var currentTrackKey: CurrentTrackKey {
        CurrentTrackKey(itemID: nowPlaying?.itemID, storeID: nowPlaying?.storeID, title: nowPlaying?.title)
    }

    // MARK: - 즐겨찾기(별표)

    /// 곡이 즐겨찾기(좋아하는 음악)인지. 이 앱이 방금 바꾼 값이 있으면 그것을, 없으면 플레이어가 알려 준 목록을 따른다.
    func isFavorite(_ storeID: String?, itemID: String? = nil) -> Bool {
        FavoriteLogic.isFavorite(storeID: storeID, itemID: itemID, serverSet: favoriteSet,
                                 serverItemSet: favoriteItemSet, overrides: favorites)
    }

    /// 곡 행용: 곡 ID(storeID)로도, 보관함 곡 번호로도 대조한다(카탈로그 곡 "store:ID" 는 번호가 없다)
    func isFavorite(item: LibraryItem) -> Bool {
        isFavorite(item.favoriteStoreID, itemID: item.id.hasPrefix(QueueLogic.storePrefix) ? nil : item.id)
    }

    /// 별표 상태를 아직 알 수 없는가('좋아하는 음악' 목록을 받기 전이고 덮어쓴 값도 없음)
    func favoriteStateUnknown(_ storeID: String) -> Bool {
        !favoriteSetLoaded && favorites[storeID] == nil
    }

    /// '좋아하는 음악' 목록(즐겨찾기한 곡 ID 전체)을 플레이어에게서 받아 온다. 곡 목록의 별표 표시 근거.
    /// 너무 자주 묻지 않도록 30초 안에 다시 부르면 무시한다(force 는 예외).
    func requestFavoriteSet(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastFavoriteSetRequest) > 30 else { return }
        lastFavoriteSetRequest = Date()
        if multipeer.isConnected {
            multipeer.send(Packet(command: CommandMessage(command: .requestFavoriteSet)))
        }
    }

    /// 받은 목록을 반영하고, 이미 동기화됐거나 오래된 덮어쓰기는 정리한다.
    func applyFavoriteSet(_ set: Set<String>, items: Set<String> = [], name: String?) {
        // 이전에 받은 목록과 달라졌는지 로그로 남겨, 추가/해제가 '좋아하는 음악'에 반영됐는지 알 수 있게 한다
        let delta = favoriteSetLoaded ? " (+\(set.subtracting(favoriteSet).count) −\(favoriteSet.subtracting(set).count))" : ""
        favoriteSetLoaded = name != nil
        favoriteSet = set
        favoriteItemSet = items
        favorites = FavoriteLogic.prunedOverrides(favorites, times: favoriteOverrideTimes, serverSet: set, now: Date())
        AppLog.shared.add("즐겨찾기", name.map { "'\($0)' \(set.count)곡 받음\(delta)" } ?? "'좋아하는 음악' 목록을 찾지 못함")
    }

    /// 호출하던 곳과의 호환: 곡 하나의 상태 대신 목록 전체를 받아 온다.
    func requestFavorite(storeID: String, force: Bool = false) {
        requestFavoriteSet(force: force)
    }

    /// 별표 토글: 화면은 먼저 바꾸고, 플레이어가 돌려주는 확인과 '좋아하는 음악' 목록으로 확정한다.
    func toggleFavorite(storeID: String, title: String?) {
        guard requireConnection() else { return }
        if isFavorite(storeID, itemID: nowPlaying?.itemID) { explainNoUnfavorite(); return }
        let wanted = true
        favorites[storeID] = wanted
        favoriteOverrideTimes[storeID] = Date()
        Haptics.light()
        sendFavorite(storeID: storeID, loved: wanted, title: title)
    }

    /// Apple Music API 는 즐겨찾기 해제를 지원하지 않는다(평점 삭제는 별과 연결되지 않고, 즐겨찾기 삭제는 실패한다).
    /// 해제한 척 화면만 바꾸면 실제 상태와 어긋나므로, 해제는 하지 않고 안내만 한다.
    func explainNoUnfavorite() {
        Haptics.light()
        showToast("즐겨찾기 해제는 이 폰의 Music 앱에서 해 주세요")
    }

    /// 곡 행 별 버튼: 목록·보관함 곡 번호까지 반영한 현재 상태를 뒤집는다.
    func toggleFavorite(item: LibraryItem, storeID: String) {
        guard requireConnection() else { return }
        if isFavorite(item: item) { explainNoUnfavorite(); return }
        let wanted = true
        favorites[storeID] = wanted
        favoriteOverrideTimes[storeID] = Date()
        Haptics.light()
        sendFavorite(storeID: storeID, loved: wanted, title: item.title)
    }

    /// 곡 메뉴의 "즐겨찾기에 추가" / "즐겨찾기 해제"
    func setFavorite(storeID: String, loved: Bool, title: String?) {
        guard requireConnection() else { return }
        favorites[storeID] = loved
        favoriteOverrideTimes[storeID] = Date()
        Haptics.light()
        sendFavorite(storeID: storeID, loved: loved, title: title)
    }

    private func sendFavorite(storeID: String, loved: Bool, title: String?) {
        AppLog.shared.add("즐겨찾기", "요청: \(loved ? "추가" : "해제") — \(title ?? storeID)")
        multipeer.send(Packet(command: CommandMessage(command: .setFavorite,
                                                      favorite: FavoriteRequest(storeID: storeID, loved: loved, title: title))))
    }

    /// 이 앱이 관리하는 대기열에서 현재 곡 다음 항목
    var nextQueueEntry: QueueEntry? {
        QueueLogic.next(appQueue, cur: queueCurrent)
    }

    /// 대기열 규칙(QueueLogic)에 넘기는 지금 곡
    var queueCurrent: QueueLogic.Current {
        QueueLogic.Current(itemID: nowPlaying?.itemID, storeID: nowPlaying?.storeID)
    }

    /// 재생/일시정지: 화면·진행바를 즉시 바꾸고 명령 전송. 플레이어의 실제 상태가 곧 와서 확정한다.
    func sendPlayPause() {
        guard requireConnection() else { return }
        if var np = nowPlaying {
            let elapsed = currentElapsed()
            np.isPlaying.toggle()
            nowPlaying = np
            optimisticPlaying = np.isPlaying
            optimisticPlayUntil = Date().addingTimeInterval(0.8)
            if var p = playback {
                p.elapsed = elapsed
                p.isPlaying = np.isPlaying
                playback = p
                playbackReceivedAt = Date()
            }
        }
        sendCommand(.playPause)
        scheduleResyncIfSilent()
    }

    /// 셔플 토글 (끔 ↔ 켬)
    func toggleRemoteShuffle() {
        guard requireConnection() else { return }
        if var np = nowPlaying {
            np.shuffleMode = (np.shuffleMode ?? 0) == 0 ? 1 : 0
            nowPlaying = np
        }
        sendCommand(.toggleShuffle)
        scheduleResyncIfSilent()
    }

    /// 반복 토글 (없음 → 전체 → 한 곡 → 없음). 코드: 0 없음, 1 한 곡, 2 전체
    func toggleRemoteRepeat() {
        guard requireConnection() else { return }
        if var np = nowPlaying {
            switch np.repeatMode ?? 0 {
            case 0: np.repeatMode = 2
            case 2: np.repeatMode = 1
            default: np.repeatMode = 0
            }
            nowPlaying = np
        }
        sendCommand(.toggleRepeat)
        scheduleResyncIfSilent()
    }

    /// 낙관적 갱신 뒤 플레이어 응답이 한동안 없으면(명령 유실 등) 실제 상태를 다시 받아 온다.
    func scheduleResyncIfSilent() {
        let sentAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.multipeer.isConnected, self.lastNowPlayingAt < sentAt else { return }
            self.sendCommand(.syncNowPlaying)
        }
    }

    /// 리모컨: 곡 하나를 이 폰 재생 큐에 추가(다음 곡 / 맨 뒤). 결과 토스트는 플레이어의 ack 로 띄운다.
    func enqueue(itemID: String, title: String?, artist: String? = nil, storeID: String? = nil, next: Bool) {
        // 이 폰 AllPlayer 와 연결돼 있으면 끼워 넣는 위치(엔진 대기열 / 예약 목록)를 이 폰가 정한다
        if fw.isConnected {
            let entry = QueueEntry(id: itemID, title: title ?? "", artist: artist, storeID: storeID)
            addPending([PendingItem(entry: entry)], next: next, label: title ?? "")
            return
        }
        let req = EnqueueRequest(itemID: itemID, title: title, artist: artist, storeID: storeID)
        multipeer.send(Packet(command: CommandMessage(command: next ? .enqueueNext : .enqueueLater,
                                                      enqueue: req)))
    }

    /// 리모컨: 곡을 플레이리스트에 추가. 결과 토스트는 ack 로.
    func addToPlaylist(itemID: String, playlistID: String, songTitle: String?, playlistTitle: String?, storeID: String? = nil) {
        lastAddedPlaylistID = playlistID
        let req = AddToPlaylistRequest(itemID: itemID, playlistID: playlistID,
                                       songTitle: songTitle, playlistTitle: playlistTitle, storeID: storeID)
        multipeer.send(Packet(command: CommandMessage(command: .addToPlaylist, addToPlaylist: req)))
    }

    /// 당겨서 새로고침: 목록을 다시 받고 응답이 올 때까지(최대 10초) 기다려 새로고침 표시가 알맞게 끝나게 한다.
    @MainActor func refreshLibrary(_ request: LibraryRequest) async {
        requestLibrary(request, force: true)
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if !libraryLoading.contains(request) { break }
        }
    }

    /// 플레이리스트에 곡을 추가했으면 받아 둔 그 플레이리스트의 곡 목록과 전체 목록(곡 수)이 낡은 것이므로 다시 받는다.
    /// 목록을 비우지 않고 갱신만 요청해서(받아 둔 것을 유지) 화면이 깜빡이지 않는다.
    func refreshAfterPlaylistChange() {
        guard let pid = lastAddedPlaylistID else { return }
        let detail = LibraryRequest(category: .playlists, collectionID: pid)
        if libraryLists[detail] != nil { requestLibrary(detail, force: true) }
        requestLibrary(.playlistTree, force: true)
    }

    /// 플레이어의 명령 처리 결과 → 토스트(실패는 사유와 함께)
    func handleAck(_ ack: AckMessage) {
        let name = ack.title ?? ""
        guard ack.ok else {
            AppLog.shared.add("ack", "\(ack.command.rawValue) 실패: \(ack.message ?? "사유 없음")")
            showToast("⚠️ 실패" + (ack.message.map { ": \($0)" } ?? ""))
            return
        }
        switch ack.command {
        case .enqueueNext:   showToast("다음에 재생: \(name)"); Haptics.success()
        case .enqueueLater:  showToast("맨 뒤에 추가: \(name)"); Haptics.success()
        case .setFavorite:
            AppLog.shared.add("즐겨찾기", "이 폰 확인: \(name)" + (ack.message.map { " — \($0)" } ?? ""))
            showToast("⭐ " + name)
            Haptics.success()
            // '좋아하는 음악' 목록이 동기화되는 데 시간이 걸릴 수 있어 몇 초 간격으로 다시 확인한다
            for delay in [4.0, 20.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.requestFavoriteSet(force: true) }
            }
        case .addToPlaylist:
            showToast("플레이리스트에 추가: \(name)")
            Haptics.success()
            refreshAfterPlaylistChange()
        case .saveQueue:
            showToast("플레이리스트로 저장: \(name)" + (ack.message.map { " — \($0)" } ?? ""))
            Haptics.success()
            requestLibrary(.playlistTree, force: true)
        default: break
        }
    }

    /// 대기열 편집(순서 변경·삭제). `ids` = 지금 곡부터 남은 항목의 새 순서. 화면은 먼저 바꾸고 바로 플레이어에 보낸다.
    /// 플레이어는 재생 중에는 손대지 않고, 곡이 넘어가는 순간에 새 순서를 적용한다.
    func editQueue(_ ids: [String]) {
        guard requireConnection() else { return }
        if let updated = QueueLogic.applying(order: ids, to: appQueue, cur: queueCurrent) { appQueue = updated }
        Haptics.light()
        AppLog.shared.add("대기열", "편집 요청 — 남은 \(ids.count)곡")
        multipeer.send(Packet(command: CommandMessage(command: .setQueueOrder, queueIDs: ids)))
    }

    /// 지금 대기열(과 재생한 곡)을 새 플레이리스트로 저장한다. 결과 토스트는 플레이어의 ack 로.
    func saveQueueAsPlaylist(name: String, includeHistory: Bool) {
        guard requireConnection() else { return }
        let req = SaveQueueRequest(name: name, includeHistory: includeHistory)
        Haptics.light()
        multipeer.send(Packet(command: CommandMessage(command: .saveQueue, saveQueue: req)))
    }

    /// 모두 지우기: 재생한 곡 목록과 대기열을 모두 지운다(재생 중인 곡만 남김). 화면은 먼저 바꾸고 플레이어에 알린다.
    func clearQueue() {
        guard requireConnection() else { return }
        appQueueHistory = []
        if let cur = QueueLogic.upcoming(appQueue, cur: queueCurrent).first,
           let updated = QueueLogic.applying(order: [cur.id], to: appQueue, cur: queueCurrent) {
            appQueue = updated
        }
        Haptics.light()
        AppLog.shared.add("대기열", "모두 지우기 요청")
        multipeer.send(Packet(command: CommandMessage(command: .clearQueue)))
    }

    // MARK: - 내 순서 (플레이리스트/앨범 곡 순서)

    func orderKey(_ category: LibraryCategory, _ id: String) -> String { "\(category.rawValue):\(id)" }

    /// 저장된 내 순서를 적용한 목록(새로 생긴 곡은 뒤에, 사라진 곡은 무시)
    func ordered(_ items: [LibraryItem], key: String) -> [LibraryItem] {
        CustomOrder.apply(items, order: customOrders[key], id: { $0.id })
    }

    func setOrder(_ ids: [String], key: String) {
        customOrders[key] = ids
        persistOrders()
    }

    func resetOrder(key: String) {
        customOrders[key] = nil
        persistOrders()
    }

    func persistOrders() {
        if let d = try? JSONEncoder().encode(customOrders) { UserDefaults.standard.set(d, forKey: "customOrders") }
    }

    /// 짧은 확인 토스트 표시
    func showToast(_ text: String) {
        enqueueToast = text
        let token = UUID(); enqueueToastToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.enqueueToastToken == token else { return }
            self.enqueueToast = nil
        }
    }
}
