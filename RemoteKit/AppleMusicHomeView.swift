import SwiftUI
import MusicKit
import Combine

/// 홈/새로운 음악/검색 공용 브라우즈 모드
enum AppleMusicBrowseMode {
    case home, new, search
    var title: String {
        switch self {
        case .home: return "홈"
        case .new: return "새로운 음악"
        case .search: return "검색"
        }
    }
}

/// Apple Music 홈 / 새로운 음악 / 검색 탭 (MusicKit). 항목 탭 → 이 폰에서 store ID 로 재생.
struct AppleMusicHomeView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    var mode: AppleMusicBrowseMode = .home

    @State private var auth = MusicAuthorization.currentStatus
    @State private var searchText = ""
    @State private var showPINEdit = false
    @State private var pinEdit = ""
    @State private var showDiag = false
    @State private var showHostSwitch = false
    @State private var showSettings = false
    /// 이 기기에 붙은 다른 리모트 이름(바뀔 때 알림을 받아 메뉴를 새로 만든다)
    @State private var remotes: [String] = []
    @State private var homeSections: [HomeSection] = []
    @State private var searchSections: [HomeSection] = []
    @State private var loading = false
    @State private var errorText: String?
    /// 마지막으로 불러온 시각 — 홈 탭을 다시 열 때 오래됐으면 새로 불러온다
    @State private var lastLoadedAt: Date?
    @State private var searchTask: Task<Void, Never>?
    @State private var selectedPlaylist: Playlist?
    /// 검색 탭의 범위: Apple Music 카탈로그 / 이 폰 외장하드(파일)
    @State private var scope: SearchScope = .appleMusic

    private enum SearchScope: String, CaseIterable, Identifiable {
        case appleMusic = "Apple Music"
        case files = "외장하드"
        var id: String { rawValue }
    }

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    private var sections: [HomeSection] {
        if mode == .search {
            // 검색어 없으면 둘러보기(차트) 표시, 있으면 검색 결과
            return searchText.trimmingCharacters(in: .whitespaces).isEmpty ? homeSections : searchSections
        }
        return homeSections
    }

    var body: some View {
        NavigationStack {
            Group {
                if mode == .search, scope == .files {
                    FilesSearchView(app: app, fw: app.fw, query: searchText)
                } else if auth != .authorized {
                    authPrompt
                } else if loading && sections.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Apple Music 를 불러오는 중…").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorText, sections.isEmpty {
                    placeholder(icon: "exclamationmark.triangle", text: errorText)
                } else if sections.isEmpty {
                    placeholder(icon: "magnifyingglass",
                                text: mode == .search
                                    ? (searchText.isEmpty ? "검색어를 입력하세요." : "검색 결과가 없습니다.")
                                    : "표시할 항목이 없습니다.")
                } else if mode != .search {
                    carouselView
                } else {
                    List {
                        if !net.isConnected {
                            Text("플레이어가 연결되면 탭해서 재생할 수 있습니다.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(sections) { section in
                            Section(section.title) {
                                ForEach(section.rows) { row in
                                    if let item = row.songItem {
                                        CatalogSongRow(app: app, item: item, artworkURL: row.artworkURL,
                                                       enabled: true, onPlay: row.play, onPlayFromHere: nil)
                                    } else {
                                        Button { Haptics.light(); row.play() } label: { HomeRowView(row: row) }
                                            .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .bottomClearance()   // 미니플레이어에 마지막 항목이 가려지지 않게 하단 여유
                    .refreshable { await loadHome() }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if mode == .search {
                    Picker("범위", selection: $scope) {
                        ForEach(SearchScope.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16).padding(.vertical, 6)
                }
            }
            // 검색 결과에서 연 폴더 안의 하위 폴더(값으로 이동하는 링크)가 열리도록, 이 스택에도 목적지를 둔다
            .navigationDestination(for: FilesRoute.self) { route in
                FilesRouteView(app: app, fw: app.fw, route: route)
            }
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showDiag) { DiagnosticsView(app: app, net: net) }
            .sheet(isPresented: $showHostSwitch) { HostSwitchSheet(fw: app.fw) }
            .alert("본체 PIN 다시 입력", isPresented: $showPINEdit) {
                TextField("4자리 PIN", text: $pinEdit).keyboardType(.numberPad)
                Button("연결") {
                    let pin = pinEdit.trimmingCharacters(in: .whitespaces)
                    guard !pin.isEmpty else { return }
                    // 파일(AllPlayer) 연결과 Apple Music 연결 코드를 같은 PIN 으로 바꾼다
                    app.fw.applyManualPIN(pin)
                    app.pairingCode = pin
                    app.multipeer.start(role: .remote, code: pin)
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("본체 기기의 설정 ▸ 역할에 표시된 PIN 을 입력하세요. 지금 저장된 PIN 이 본체와 다를 때 바꿉니다.")
            }
            .sheet(isPresented: $showSettings) { RemoteKitHooks.manageSources?() }
            .toolbar {
                if mode != .search {
                    // 제목 옆에 이 기기의 역할(단독/본체/리모트)을 보인다
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 8) {
                            Text(mode.title).font(.headline)
                            RoleChip()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        // 1) 자신 이외에 연결된 기기 이름  2) 자신의 이름(설정에서 입력한 이름)
                        if LocalLoopback.isOn {
                            Text(remotes.isEmpty ? "연결된 기기: 없음" : "연결된 기기: \(remotes.joined(separator: ", "))")
                        } else if net.isConnected, !net.connectedPeerNames.isEmpty {
                            Text("연결된 기기: \(net.connectedPeerNames.joined(separator: ", "))")
                        } else {
                            Text(net.statusDetail)
                        }
                        Text("이 기기: \(DeviceName.current)")
                        Divider()
                        if RemoteKitHooks.manageSources != nil {
                            Button { showSettings = true } label: { Label("설정", systemImage: "gearshape") }
                        }
                        Button { showDiag = true } label: { Label("연결 진단", systemImage: "stethoscope") }
                        Button { net.rescan() } label: { Label("다시 연결", systemImage: "arrow.clockwise") }
                        if !LocalLoopback.isOn {
                            Button { showHostSwitch = true } label: { Label("본체 바꾸기", systemImage: "externaldrive.connected.to.line.below") }
                            Button { pinEdit = ""; showPINEdit = true } label: { Label("본체 PIN 다시 입력", systemImage: "key") }
                        }
                    } label: {
                        Image(systemName: net.isConnected ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                            .foregroundStyle(net.isConnected ? .green : .secondary)
                    }
                }
            }
            .searchableIf(mode == .search, text: $searchText)
            .sheet(item: $selectedPlaylist) { pl in
                PlaylistTracksSheet(playlist: pl, app: app, net: net)
            }
        }
        .task { if auth == .authorized, homeSections.isEmpty { await loadHome() } }
        .onReceive(RemoteKitHooks.connectedRemotes ?? Empty().eraseToAnyPublisher()) { remotes = $0 }
        // 다른 탭에서 곡을 재생하고 홈으로 돌아오면 '최근 재생'이 갱신되도록 (이미 표시 중인 내용은 지우지 않고 갱신)
        .onAppear { reloadIfStale() }
        // 앱을 오래 켜 둔 채 돌아왔을 때도 오래된 내용이면 새로 불러온다
        .onChange(of: scenePhase) { _, phase in if phase == .active { reloadIfStale() } }
        .onChange(of: searchText) { _, q in scheduleSearch(q) }
    }

    /// 홈은 15초(최근 재생 반영), 새로운 음악·검색 둘러보기는 30분이 지나면 다시 열 때 새로 불러온다.
    private func reloadIfStale() {
        guard mode != .search || searchText.isEmpty, auth == .authorized, let t = lastLoadedAt, !loading else { return }
        let limit: TimeInterval = mode == .home ? 15 : 1800
        guard Date().timeIntervalSince(t) > limit else { return }
        Task { await loadHome() }
    }

    // MARK: - Apple Music 형태의 카드 줄 (홈 · 새로운 음악)

    private var carouselView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                HStack(spacing: 8) {
                    if !net.isConnected {
                        Label("플레이어 연결 후 탭해서 재생", systemImage: "antenna.radiowaves.left.and.right.slash")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    Spacer(minLength: 0)
                    if let t = lastLoadedAt {
                        Text("갱신 " + t.formatted(.relative(presentation: .named)))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                    HomeCarousel(section: section, featured: index == 0)
                }
            }
            .padding(.vertical, 12)
        }
        .bottomClearance()   // 미니플레이어에 마지막 항목이 가려지지 않게 하단 여유
        .refreshable { await loadHome() }
    }

    // MARK: - 권한

    private var authPrompt: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.house.fill").font(.system(size: 44, weight: .thin)).foregroundStyle(.pink)
            Text("Apple Music 홈·검색을 쓰려면\nApple Music 접근을 허용하세요.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Apple Music 허용") {
                Task {
                    auth = await MusicAuthorization.request()
                    if auth == .authorized { await loadHome() }
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.pink)   // 앨범아트 포인트 컬러가 흰색이면 글자가 안 보이는 문제 방지
            if auth == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                Button("설정 열기") { openURL(url) }.font(.footnote)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    // MARK: - 데이터 로드

    @State private var lastHomeError: String?

    private func loadHome() async {
        loading = true; errorText = nil; lastHomeError = nil
        defer { loading = false; lastLoadedAt = Date() }
        do {
            // 홈 = 최근 재생 + 개인 맞춤 추천, 새로운 음악/검색 둘러보기 = 차트. (홈이 비었다고 차트로 대체하지 않는다 — 두 화면이 같아 보이던 원인)
            homeSections = mode == .home ? await loadForYou() : try await loadCharts()
            if homeSections.isEmpty && mode == .home {
                errorText = "표시할 맞춤 추천이 없습니다. Apple Music 구독과 재생 기록이 있어야 나타납니다. 둘러보기는 '새로운 음악' 탭에서 볼 수 있습니다."
                if let e = lastHomeError {
                    // 카탈로그 요청 자체가 실패했다면 구독 문제가 아니라 MusicKit 설정(개발자 토큰) 문제일 수 있다
                    errorText! += "\n\n[오류] " + String(e.prefix(180))
                }
            }
        } catch {
            errorText = "Apple Music 를 불러오지 못했습니다. (구독·네트워크 확인)"
        }
    }

    /// For You — 개인화 추천 섹션 (사용자 계정 기반)
    /// 홈: 최근 재생 + 개인 맞춤 추천. 한쪽이 실패해도 다른 쪽은 보여준다.
    private func loadForYou() async -> [HomeSection] {
        // 재즈·클래식 인기 플레이리스트를 맨 앞에 둔다
        var result: [HomeSection] = await loadGenreCharts(playlists: true)
        do {
            let recent = try await loadRecentlyPlayed()
            if !recent.isEmpty { result.append(HomeSection(title: "최근 재생", rows: recent)) }
        } catch {
            AppLog.shared.add("홈", "최근 재생 조회 실패: \(error)")
            lastHomeError = String(describing: error)
        }
        var req = MusicPersonalRecommendationsRequest()
        req.limit = 12
        do {
            let resp = try await req.response()
            for rec in resp.recommendations {
                var rows: [HomeRow] = []
                rows += rec.playlists.map(playlistRow)
                rows += rec.albums.map(albumRow)
                if !rows.isEmpty { result.append(HomeSection(title: rec.title ?? "추천", rows: rows)) }
            }
        } catch {
            AppLog.shared.add("홈", "맞춤 추천 조회 실패: \(error)")
            lastHomeError = String(describing: error)
        }
        return result
    }

    /// 최근 재생한 앨범·플레이리스트
    private func loadRecentlyPlayed() async throws -> [HomeRow] {
        let resp = try await MusicRecentlyPlayedContainerRequest().response()
        let entries: [(row: HomeRow, played: Date?)] = resp.items.compactMap { item in
            switch item {
            case .album(let a): return (albumRow(a), a.lastPlayedDate)
            case .playlist(let p): return (playlistRow(p), p.lastPlayedDate)
            default: return nil
            }
        }
        // 모든 항목의 재생 날짜를 알면 최근에 재생한 것이 맨 위로 오게 정렬한다.
        // 하나라도 모르면(날짜가 없는 항목) 섞이지 않도록 Apple 이 준 순서(최근순)를 그대로 쓴다.
        if entries.allSatisfy({ $0.played != nil }) {
            return entries.sorted { ($0.played ?? .distantPast) > ($1.played ?? .distantPast) }.map { $0.row }
        }
        return entries.map { $0.row }
    }

    /// 인기 차트 (앨범/플레이리스트/노래)
    /// 재즈·클래식 인기 차트 — 맨 앞에 보여 준다. '새로운 음악'은 앨범, '홈'은 플레이리스트로 달리해 두 화면이 같아 보이지 않게 한다.
    /// 장르 이름은 저장소 언어를 따르므로(재즈/Jazz, 클래식/Classical) 둘 다 찾는다. 못 찾거나 조회가 실패하면 그 줄만 건너뛴다.
    private func loadGenreCharts(playlists: Bool) async -> [HomeSection] {
        let genres: [Genre]
        do {
            genres = Array(try await MusicCatalogResourceRequest<Genre>().response().items)
        } catch {
            AppLog.shared.add("홈", "장르 조회 실패: \(error)")
            lastHomeError = String(describing: error)
            return []
        }
        let wanted: [(keys: [String], album: String, playlist: String)] = [
            (["재즈", "jazz"], "재즈 인기 앨범", "재즈 인기 플레이리스트"),
            (["클래식", "classical"], "클래식 인기 앨범", "클래식 인기 플레이리스트"),
        ]
        var out: [HomeSection] = []
        for w in wanted {
            let match = genres.first { w.keys.contains($0.name.lowercased()) }
                ?? genres.first { g in w.keys.contains { g.name.lowercased().contains($0) } }
            guard let genre = match else { continue }
            var req = MusicCatalogChartsRequest(genre: genre, kinds: [.mostPlayed],
                                                types: playlists ? [Playlist.self] : [Album.self])
            req.limit = 16
            guard let resp = try? await req.response() else { continue }
            if playlists {
                if let chart = resp.playlistCharts.first, !chart.items.isEmpty {
                    out.append(HomeSection(title: w.playlist, rows: chart.items.map(playlistRow)))
                }
            } else if let chart = resp.albumCharts.first, !chart.items.isEmpty {
                out.append(HomeSection(title: w.album, rows: chart.items.map(albumRow)))
            }
        }
        return out
    }

    private func loadCharts() async throws -> [HomeSection] {
        // 재즈·클래식 인기 앨범을 맨 앞에, 그 뒤에 가장 많이 재생 + 오늘의 전 세계 톱 + 내 지역(도시) 톱 — 종류가 다양해 홈과 달라지고 매일 바뀐다
        let genreSections = await loadGenreCharts(playlists: false)
        var req = MusicCatalogChartsRequest(kinds: [.mostPlayed, .dailyGlobalTop, .cityTop],
                                            types: [Album.self, Playlist.self, Song.self])
        req.limit = 16
        let resp = try await req.response()
        var result: [HomeSection] = []
        for chart in resp.albumCharts {
            result.append(HomeSection(title: chart.title, rows: chart.items.map(albumRow)))
        }
        for chart in resp.playlistCharts {
            result.append(HomeSection(title: chart.title, rows: chart.items.map(playlistRow)))
        }
        for chart in resp.songCharts {
            result.append(HomeSection(title: chart.title, rows: chart.items.map(songRow)))
        }
        return genreSections + result
    }

    private func scheduleSearch(_ query: String) {
        searchTask?.cancel()
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { searchSections = []; return }
        guard auth == .authorized else { return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            await runSearch(term)
        }
    }

    private func runSearch(_ term: String) async {
        do {
            var req = MusicCatalogSearchRequest(term: term, types: [Song.self, Album.self, Playlist.self])
            req.limit = 20
            let resp = try await req.response()
            var result: [HomeSection] = []
            if !resp.albums.isEmpty { result.append(HomeSection(title: "앨범", rows: resp.albums.map(albumRow))) }
            if !resp.songs.isEmpty { result.append(HomeSection(title: "노래", rows: resp.songs.map(songRow))) }
            if !resp.playlists.isEmpty { result.append(HomeSection(title: "플레이리스트", rows: resp.playlists.map(playlistRow))) }
            if !Task.isCancelled { searchSections = result }
        } catch {
            if !Task.isCancelled { searchSections = [] }
        }
    }

    // MARK: - 행 생성

    private func albumRow(_ a: Album) -> HomeRow {
        HomeRow(id: "al-\(a.id.rawValue)", title: a.title, subtitle: a.artistName,
                artworkURL: a.artwork?.url(width: 300, height: 300), artwork: a.artwork) { playAlbum(a) }
    }

    private func songRow(_ s: Song) -> HomeRow {
        HomeRow(id: "so-\(s.id.rawValue)", title: s.title, subtitle: s.artistName,
                artworkURL: s.artwork?.url(width: 300, height: 300), artwork: s.artwork,
                songItem: LibraryItem(id: "store:\(s.id.rawValue)", title: s.title,
                                      subtitle: [s.artistName, s.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                                      duration: s.duration)) { playSong(s) }
    }

    private func playlistRow(_ p: Playlist) -> HomeRow {
        HomeRow(id: "pl-\(p.id.rawValue)", title: p.name, subtitle: p.curatorName ?? "플레이리스트",
                artworkURL: p.artwork?.url(width: 300, height: 300), artwork: p.artwork) {
            selectedPlaylist = p   // 수록곡을 펼쳐 그중 한 곡을 골라 재생
        }
    }

    // MARK: - 재생(이 폰로 전송)

    /// 앨범 카드를 탭해 재생: 재생 중인 곡이 있으면 앨범의 곡들을 대기열 맨 앞에 넣고, 남은 대기열은 그 뒤에 이어진다
    /// (대기열을 지우지 않는다). 아무것도 재생 중이 아니거나 곡 목록을 못 받으면 앨범을 통째로 재생한다.
    private func playAlbum(_ a: Album) {
        guard app.hasPlayingQueue else { playAlbumReplacingQueue(a); return }
        Task {
            guard let detailed = try? await a.with([.tracks]) else {
                await MainActor.run { playAlbumReplacingQueue(a) }
                return
            }
            let entries = (detailed.tracks ?? []).compactMap { t -> QueueEntry? in
                guard case .song(let s) = t, let cid = catalogID(of: s) else { return nil }
                return QueueEntry(id: "store:\(cid)", title: s.title, artist: s.artistName, storeID: cid)
            }
            await MainActor.run {
                if entries.isEmpty {
                    playAlbumReplacingQueue(a)
                } else {
                    app.playEntriesNow(entries)
                }
            }
        }
    }

    /// 앨범을 통째로 재생한다(대기열이 새로 만들어진다). 재생 중인 곡이 없을 때 쓴다.
    private func playAlbumReplacingQueue(_ a: Album) {
        if let cid = catalogID(of: a) {
            let request = PlayLibraryRequest(category: .albums, collectionID: "store:\(cid)")
            // 음질 우선이면 수록곡을 먼저 받아 같은 곡 파일을 찾는다(못 받으면 원래 방식)
            guard app.qualityFirstReady else { app.playLibrary(request); return }
            Task {
                let entries = await albumEntries(a)
                await MainActor.run { app.playCollection(entries) { app.playLibrary(request) } }
            }
            return
        }
        // 보관함 앨범(카탈로그 ID 를 모를 때): 수록곡의 카탈로그 ID 로 큐를 만들어 재생한다
        Task {
            guard let detailed = try? await a.with([.tracks]) else { return }
            let entries = (detailed.tracks ?? []).compactMap { t -> QueueEntry? in
                guard case .song(let s) = t, let cid = catalogID(of: s) else { return nil }
                return QueueEntry(id: "store:\(cid)", title: s.title, artist: s.artistName)
            }
            await MainActor.run { if !entries.isEmpty { app.playEntries(entries) } }
        }
    }

    /// 노래 카드를 탭해 재생: 재생 중인 곡이 있으면 그 곡을 대기열 맨 앞에 넣고 기존 대기열은 그 뒤로 민다.
    /// 아무것도 재생 중이 아니면 예전처럼 그 곡이 든 앨범을 그 곡부터 재생한다.
    private func playSong(_ s: Song) {
        if app.hasPlayingQueue {
            let entry = QueueEntry(id: "store:\(s.id.rawValue)", title: s.title, artist: s.artistName, storeID: s.id.rawValue)
            app.playEntriesNow([entry])
            return
        }
        Task {
            guard let album = (try? await s.with([.albums]))?.albums?.first else { return }
            let entries = app.qualityFirstReady ? await albumEntries(album) : []
            let itemID = "store:\(s.id.rawValue)"
            await MainActor.run {
                app.playCollection(entries, from: itemID) {
                    app.playLibrary(PlayLibraryRequest(category: .albums,
                                                       collectionID: "store:\(album.id.rawValue)",
                                                       itemID: itemID))
                }
            }
        }
    }

    /// 앨범 수록곡(카탈로그 ID 가 있는 곡만). 못 받으면 빈 배열.
    private func albumEntries(_ a: Album) async -> [QueueEntry] {
        guard let detailed = try? await a.with([.tracks]) else { return [] }
        return (detailed.tracks ?? []).compactMap { t -> QueueEntry? in
            guard case .song(let s) = t, let cid = catalogID(of: s) else { return nil }
            return QueueEntry(id: "store:\(cid)", title: s.title, artist: s.artistName, storeID: cid)
        }
    }

    private func placeholder(icon: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 36, weight: .thin)).foregroundStyle(.secondary)
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

// MARK: - 보관함 항목의 카탈로그 ID

/// MusicKit 보관함 항목의 id 는 "i.…"(곡) / "l.…"(앨범) / "p.…"(플레이리스트) 형태라 카탈로그 곡 ID 로 쓸 수 없다.
/// 이런 항목은 재생 정보(playParameters)에 카탈로그 ID(catalogId)가 들어 있어 그것을 꺼낸다. 없으면 nil(스트리밍으로 재생할 수 없음).
private func isLibraryMusicID(_ id: String) -> Bool {
    id.hasPrefix("i.") || id.hasPrefix("l.") || id.hasPrefix("p.")
}

private func catalogID<T: PlayableMusicItem>(of item: T) -> String? {
    if let params = item.playParameters,
       let data = try? JSONEncoder().encode(params),
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        if let c = obj["catalogId"] as? String, !c.isEmpty { return c }
        if (obj["isLibrary"] as? Bool) == true { return nil }
    }
    let raw = item.id.rawValue
    return isLibraryMusicID(raw) ? nil : raw
}

// MARK: - 모델 / 행 뷰

private struct HomeSection: Identifiable {
    let id = UUID()
    let title: String
    let rows: [HomeRow]
}

private struct HomeRow: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let artworkURL: URL?
    /// 보관함 항목의 앨범아트는 인터넷 주소가 아니라 MusicKit 전용 주소라서, 그림 자체(Artwork)도 함께 들고 있다가 ArtworkImage 로 그린다
    var artwork: Artwork? = nil
    /// 노래 행이면 보관함 목록과 같은 행(☆ · 곡 · 길이 · ⋯)으로 보이기 위한 곡 정보
    var songItem: LibraryItem? = nil
    let play: () -> Void
}

/// 섹션 제목 + 가로로 넘기는 앨범아트 카드 줄 (Apple Music 홈 모양). 첫 섹션은 큰 카드.
private struct HomeCarousel: View {
    let section: HomeSection
    let featured: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(section.title)
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(section.rows) { row in
                        Button { Haptics.light(); row.play() } label: { HomeCard(row: row, size: featured ? 250 : 150) }
                            .buttonStyle(PressScaleStyle())
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 16)
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

/// 카드 한 장: 정사각 앨범아트 + 제목 + 부제
private struct HomeCard: View {
    let row: HomeRow
    let size: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HomeArtwork(url: row.artworkURL, artwork: row.artwork, size: size, iconSize: 28)
                .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
            Text(row.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            if !row.subtitle.isEmpty {
                Text(row.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: size, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// 앨범아트: 인터넷(https) 주소면 그대로 불러오고, 보관함 항목처럼 MusicKit 전용 주소면 MusicKit 의 ArtworkImage 로 그린다.
/// 둘 다 없으면 음표 아이콘.
private struct HomeArtwork: View {
    let url: URL?
    let artwork: Artwork?
    let size: CGFloat
    let iconSize: CGFloat

    private var webURL: URL? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http") else { return nil }
        return url
    }

    var body: some View {
        if let webURL {
            AsyncImage(url: webURL) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFill()
                } else {
                    placeholder
                }
            }
        } else if let artwork {
            ArtworkImage(artwork, width: size)
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        Color.white.opacity(0.06)
            .overlay(Image(systemName: "music.note").font(.system(size: iconSize, weight: .thin)).foregroundStyle(.secondary))
    }
}

private struct HomeRowView: View {
    let row: HomeRow

    var body: some View {
        HStack(spacing: 12) {
            HomeArtwork(url: row.artworkURL, artwork: row.artwork, size: 48, iconSize: 16)
                .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).font(.callout).foregroundStyle(.white).lineLimit(1)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "play.circle").font(.system(size: 18)).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

/// 홈에서 여는 목록의 곡 행 — 보관함 목록과 같은 모양: ☆(즐겨찾기) · 앨범아트 · 제목/부제 · 길이 · ⋯ 메뉴
private struct CatalogSongRow: View {
    @ObservedObject var app: AppModel
    let item: LibraryItem
    let artworkURL: URL?
    let enabled: Bool
    let onPlay: () -> Void
    let onPlayFromHere: (() -> Void)?
    var fromHere: (() -> [QueueEntry])? = nil

    /// 보관함 곡의 앨범아트 주소는 인터넷 주소가 아니라 화면에 못 쓴다 — http(s) 인 것만 쓰고, 아니면 카탈로그 곡 ID 로 받아 온다
    private var webArtworkURL: URL? {
        guard let url = artworkURL, let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http") else { return nil }
        return url
    }

    var body: some View {
        HStack(spacing: 0) {
            FavoriteStar(app: app, item: item, on: app.isFavorite(item: item))
            Button { Haptics.light(); app.playNow(item, fromHere: onPlay) } label: {
                LibraryRow(title: item.title, subtitle: item.subtitle, duration: item.duration,
                           leading: webArtworkURL.map { .remote($0) }
                               ?? .catalog(storeID: item.favoriteStoreID ?? "", store: app.catalogArt))
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            TrackMenu(app: app, item: item, onPlayFromHere: onPlayFromHere, fromHere: fromHere)
        }
    }
}

/// 플레이리스트 수록곡을 펼쳐 보여주고, 한 곡을 고르면 이 폰에서 재생한다(곡의 앨범을 store 큐로).
private struct PlaylistTracksSheet: View {
    let playlist: Playlist
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService

    @Environment(\.dismiss) private var dismiss
    @State private var tracks: [Track] = []
    @State private var loading = true

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("수록곡을 불러오는 중…").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tracks.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "music.note.list").font(.system(size: 36, weight: .thin)).foregroundStyle(.secondary)
                        Text("수록곡을 찾지 못했습니다.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if !net.isConnected {
                            Text("플레이어가 연결되면 탭해서 재생할 수 있습니다.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(Array(tracks.enumerated()), id: \.offset) { idx, track in
                            if case .song(let song) = track, let cid = catalogID(of: song) {
                                // 보관함 목록과 같은 행: ☆ · 앨범아트 · 제목/아티스트 · 길이 · ⋯ (곡 ID 는 카탈로그 ID)
                                let item = LibraryItem(id: "store:\(cid)", title: song.title,
                                                       subtitle: [song.artistName, song.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                                                       duration: song.duration)
                                CatalogSongRow(app: app, item: item, artworkURL: song.artwork?.url(width: 100, height: 100),
                                               enabled: net.isConnected,
                                               onPlay: { play(track) }, onPlayFromHere: { play(track) },
                                               fromHere: {
                                                   tracks.dropFirst(idx).compactMap { t -> QueueEntry? in
                                                       guard case .song(let sg) = t, let id = catalogID(of: sg) else { return nil }
                                                       return app.queueEntry(LibraryItem(id: "store:\(id)", title: sg.title, subtitle: sg.artistName ?? ""))
                                                   }
                                               })
                            } else {
                                Button { } label: { row(track, index: idx) }
                                    .buttonStyle(.plain)
                                    .disabled(true)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private func load() async {
        do {
            let detailed = try await playlist.with([.tracks])
            tracks = Array(detailed.tracks ?? [])
        } catch {
            tracks = []
        }
        loading = false
    }

    private func isSong(_ track: Track) -> Bool {
        if case .song = track { return true }
        return false
    }

    private func row(_ track: Track, index: Int) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: track.artwork?.url(width: 100, height: 100)) { phase in
                if let img = phase.image { img.resizable().scaledToFill() }
                else { Color.white.opacity(0.06).overlay(Image(systemName: "music.note").font(.system(size: 14)).foregroundStyle(.secondary)) }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.callout).foregroundStyle(.white).lineLimit(1)
                Text(track.artistName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if isSong(track) {
                Image(systemName: "play.circle").font(.system(size: 17)).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    private func play(_ track: Track) {
        guard case .song(let song) = track else { return }
        // 고른 곡부터 플레이리스트 끝까지를 큐로(최대 300곡). 곡 ID 는 카탈로그 ID 를 쓴다(보관함 항목은 playParameters 에서 꺼낸다).
        // 대기열 화면에 이름이 보이도록 제목·아티스트를 함께 보낸다.
        let start = tracks.firstIndex { t in
            if case .song(let s) = t { return s.id == song.id }
            return false
        } ?? 0
        let entries = tracks[start...].compactMap { t -> QueueEntry? in
            guard case .song(let s) = t, let cid = catalogID(of: s) else { return nil }
            return QueueEntry(id: "store:\(cid)", title: s.title, artist: s.artistName)
        }
        guard !entries.isEmpty else { return }
        let list = Array(entries.prefix(300))
        if app.hasPlayingQueue { app.playEntriesNow(list) } else { app.playEntries(list) }
    }
}

extension View {
    /// active 일 때만 검색 바를 붙인다.
    @ViewBuilder func searchableIf(_ active: Bool, text: Binding<String>) -> some View {
        if active {
            self.searchable(text: text, placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "Apple Music 검색")
        } else {
            self
        }
    }
}
