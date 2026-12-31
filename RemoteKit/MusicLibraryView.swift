import SwiftUI
import UIKit
import SACD30nKit

/// 리모컨 최상위: Apple Music 과 동일한 하단 탭 [홈 · 새로운 음악 · 보관함 · 검색 · 리모콘].
/// 재생 화면은 Apple Music 처럼 미니플레이어를 탭해 전체화면으로 펼친다.
struct RemoteRootView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    /// iPad(넓은 화면)이면 재생 화면을 시트가 아닌 전체 화면으로 펼친다 — 시트는 작게 떠서 2단 레이아웃이 안 나온다
    @Environment(\.horizontalSizeClass) private var sizeClass

    private func nowPlayingBinding(regular: Bool) -> Binding<Bool> {
        Binding(get: { app.showNowPlaying && (sizeClass == .regular) == regular },
                set: { if !$0 { app.showNowPlaying = false } })
    }

    private var hasTrack: Bool {
        guard let np = app.nowPlaying else { return false }
        return !np.title.isEmpty && np.title != "재생 중인 곡 없음"
    }

    private var queuePanelVisible: Bool { sizeClass == .regular && app.showQueuePanel }

    var body: some View {
        HStack(spacing: 0) {
            mainContent
            if queuePanelVisible {
                Divider()
                Group {
                    if app.activeEngine == .files {
                        FilesQueueView(app: app, fw: app.fw, onClose: { app.showQueuePanel = false })
                    } else {
                        QueueView(app: app, title: "재생 대기열", items: [], onPlay: { _, _ in }, onClose: { app.showQueuePanel = false })
                    }
                }
                .frame(width: 360)
                .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: queuePanelVisible)
    }

    private var mainContent: some View {
        tabs
            .modifier(HostBanner(fw: app.fw))
            .onChange(of: app.remoteTab) { _, _ in Haptics.selection() }   // 하단 탭 전환
            .sheet(isPresented: nowPlayingBinding(regular: false)) {
                RemoteControlView(app: app, net: net)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.hidden)
            }
            .fullScreenCover(isPresented: nowPlayingBinding(regular: true)) {
                RemoteControlView(app: app, net: net)
            }
            .overlay(alignment: .bottom) {
                if let toast = app.enqueueToast {
                    Text(toast)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 130)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: app.enqueueToast)
    }

    /// 탭 화면들. iOS 26 이상이면 Apple Music 처럼 스크롤을 내릴 때 탭 바가 줄어들고,
    /// 미니플레이어는 탭 바 위(펼침)·탭 바 옆(줄어듦)에 붙는 하단 액세서리가 된다.
    @ViewBuilder private var tabs: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            tabView
                .tabBarMinimizeBehavior(.onScrollDown)
                .modifier(BottomAccessoryModifier(app: app, net: net, enabled: hasTrack))
        } else {
            tabView
        }
        #else
        tabView
        #endif
    }

    private var tabView: some View {
        tabViewContent
            .modifier(AdaptiveTabStyle())
    }

    private var tabViewContent: some View {
        TabView(selection: $app.remoteTab) {
            AppleMusicHomeView(app: app, net: net, mode: .home)
                .miniPlayerInset(app: app, net: net)
                .tag(RemoteTab.home)
                .tabItem { Label("홈", systemImage: "house.fill") }

            AppleMusicHomeView(app: app, net: net, mode: .new)
                .miniPlayerInset(app: app, net: net)
                .tag(RemoteTab.new)
                .tabItem { Label("새로운 음악", systemImage: "square.grid.2x2.fill") }

            MusicLibraryView(app: app, net: net)
                .miniPlayerInset(app: app, net: net)
                .tag(RemoteTab.library)
                .tabItem { Label("보관함", systemImage: "square.stack.fill") }

            AppleMusicHomeView(app: app, net: net, mode: .search)
                .miniPlayerInset(app: app, net: net)
                .tag(RemoteTab.search)
                .tabItem { Label("검색", systemImage: "magnifyingglass") }

            // Marantz SACD 30n 리모컨 (github.com/mrnoh99/SACD30N, SACD30nKit)
            SACD30nRemoteView(wideInsets: EdgeInsets(top: 56, leading: 0, bottom: 64, trailing: 0))
                .miniPlayerInset(app: app, net: net)
                .tag(RemoteTab.sacd)
                .tabItem { Label("리모콘", systemImage: "av.remote") }
        }
    }
}

/// iPad(iPadOS 18+)에서는 탭이 위쪽 바 ↔ 왼쪽 사이드바로 바뀔 수 있게 한다(iPhone 은 그대로 하단 탭).
private struct AdaptiveTabStyle: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.0)
        if #available(iOS 18.0, *) {
            content.tabViewStyle(.sidebarAdaptable)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    /// 미니플레이어를 각 탭 콘텐츠의 하단 safeAreaInset 으로 붙인다.
    /// TabView 전체에 붙이면 하단 탭 바 위에 겹쳐 그려져 탭 버튼을 가리므로, 탭 안쪽에 붙여
    /// 탭 바 바로 위에 놓이게 하고 리스트도 그만큼 공간을 비운다.
    @ViewBuilder
    func miniPlayerInset(app: AppModel, net: MultipeerService) -> some View {
        if usesBottomAccessory {
            self   // iOS 26: 탭 바의 하단 액세서리가 미니플레이어를 맡는다
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) {
                MiniPlayerBar(app: app, net: net)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
            }
        }
    }
}

/// iOS 26 이상(그리고 그 SDK 로 빌드)일 때만 true
var usesBottomAccessory: Bool {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) { return true }
    #endif
    return false
}

#if compiler(>=6.2)
@available(iOS 26.0, *)
private struct BottomAccessoryModifier: ViewModifier {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let enabled: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: enabled) { AccessoryMiniPlayer(app: app, net: net) }
        } else {
            content.tabViewBottomAccessory { AccessoryMiniPlayer(app: app, net: net) }
        }
    }
}

/// 탭 바가 줄어들면(.inline) 앨범아트·제목·재생 버튼만 남긴다.
@available(iOS 26.0, *)
private struct AccessoryMiniPlayer: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        MiniPlayerBar(app: app, net: net, accessory: true, compact: placement == .inline)
    }
}
#endif

/// Apple Music 스타일 미니플레이어 — 앨범아트 + 제목 + 재생/다음. 탭하면 전체 재생 화면.
struct MiniPlayerBar: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    /// true 이면 탭 바 하단 액세서리 안에서 그려진다(배경·테두리는 시스템 글라스가 맡음)
    var accessory = false
    /// 탭 바가 줄어든 상태 — 다음 곡 버튼을 숨긴다
    var compact = false
    @State private var art: UIImage?
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var hasTrack: Bool {
        guard let np = app.nowPlaying else { return false }
        return !np.title.isEmpty && np.title != "재생 중인 곡 없음"
    }
    private var isPlaying: Bool { app.nowPlaying?.isPlaying ?? false }

    var body: some View {
        if hasTrack, let np = app.nowPlaying {
            HStack(spacing: 10) {
                Group {
                    if let art { Image(uiImage: art).resizable().scaledToFill() }
                    else { Color.white.opacity(0.08).overlay(Image(systemName: "music.note").font(.system(size: 14)).foregroundStyle(.secondary)) }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                Text(np.title).font(.callout).foregroundStyle(.white).lineLimit(1)
                Spacer(minLength: 0)

                Button { app.sendPlayPause() } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.title3)
                }
                .accessibilityLabel(isPlaying ? "일시정지" : "재생")
                .buttonStyle(.plain).foregroundStyle(.white)
                if sizeClass == .regular {
                    Button { app.showQueuePanel.toggle() } label: {
                        Image(systemName: "list.bullet").font(.title3)
                            .foregroundStyle(app.showQueuePanel ? app.themeAccent : .white)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 6)
                    .accessibilityLabel("재생 대기열 패널")
                }
                if !compact {
                    Button { app.sendCommand(.next) } label: {
                        Image(systemName: "forward.fill").font(.title3)
                    }
                    .accessibilityLabel("다음 곡")
                    .buttonStyle(.plain).foregroundStyle(.white)
                    .padding(.leading, 6)
                }
            }
            .padding(.horizontal, accessory ? 6 : 10)
            .padding(.vertical, accessory ? 0 : 8)
            .background {
                if !accessory { RoundedRectangle(cornerRadius: 12).fill(.ultraThinMaterial) }
            }
            .overlay {
                if !accessory { RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08), lineWidth: 1) }
            }
            // 곡 진행 막대: 미니 플레이어 맨 아래의 가는 선(1초마다 갱신, 화면에 보일 때만 그려진다)
            .overlay(alignment: .bottom) {
                if let p = app.playback, p.duration > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        GeometryReader { geo in
                            let elapsed = p.elapsed + (p.isPlaying ? ctx.date.timeIntervalSince(app.playbackReceivedAt) : 0)
                            let frac = min(max(elapsed / p.duration, 0), 1)
                            Capsule().fill(Color.white.opacity(0.18))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(app.themeAccent).frame(width: geo.size.width * frac)
                                }
                        }
                        .frame(height: 2)
                    }
                    .padding(.horizontal, accessory ? 10 : 14)
                    .padding(.bottom, accessory ? 1 : 2)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            // 연결이 끊기면 흐리게 + 아이콘 — 마지막 곡 정보가 지금 상태처럼 보이지 않게
            .opacity(app.engineConnected(net) ? 1 : 0.5)
            .overlay(alignment: .topTrailing) {
                if !app.engineConnected(net) {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(6)
                }
            }
            .onTapGesture { Haptics.light(); app.showNowPlaying = true }
            .task(id: np.artworkJPEG) {
                let d = np.artworkJPEG
                art = await Task.detached(priority: .userInitiated) { d.flatMap { UIImage(data: $0) } }.value
            }
        }
    }
}

/// 라이브러리 탭: 플레이어의 음악 목록을 받아와 보여주고, 탭하면 이 폰에서 재생한다.
/// - 플레이리스트: Apple Music 의 폴더(트리) 구조 그대로
/// - 앨범: 지금 재생 중인 곡이 속한 앨범의 수록곡(목차)
struct MusicLibraryView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    @State private var path = NavigationPath()
    /// 앨범으로 점프하기 직전의 화면 깊이(앨범 화면이 쌓이지 않게 되돌릴 기준)
    @State private var firstAlbumDepth: Int?

    var body: some View {
        NavigationStack(path: $path) {
            LibraryHome(app: app, net: net, thumbs: app.thumbs)
                .navigationTitle("보관함")
                .navigationBarTitleDisplayMode(.large)
                .toolbar { ToolbarItem(placement: .topBarLeading) { RoleChip() } }   // 이 기기의 역할
                // 분류(플레이리스트·아티스트·앨범·곡) → 목록 화면
                .navigationDestination(for: LibraryCategory.self) { category in
                    LibraryCategoryScreen(app: app, net: net, category: category, path: $path)
                }
                .navigationDestination(for: FilesRoute.self) { route in
                    FilesRouteView(app: app, fw: app.fw, route: route)
                }
                .navigationDestination(for: CurrentAlbumRef.self) { _ in
                    CurrentAlbumView(app: app, net: net, thumbs: app.thumbs, searchText: "")
                        .navigationTitle("현재 앨범")
                        .navigationBarTitleDisplayMode(.inline)
                }
                .navigationDestination(for: PlaylistFolderRef.self) { ref in
                    PlaylistFolderScreen(app: app, net: net, ref: ref)
                }
                .navigationDestination(for: LibraryCollectionRef.self) { ref in
                    if ref.category == .albums {
                        // 앨범 이동은 어디서든(Now Playing · 곡 메뉴 · 앨범 목록 · 최근 추가) '전체 앨범 보기'가 있는 같은 화면으로
                        CurrentAlbumView(app: app, net: net, thumbs: app.thumbs, searchText: "",
                                         target: AlbumTarget(id: ref.id, title: ref.title, artist: ref.subtitle))
                            .navigationBarTitleDisplayMode(.inline)
                    } else {
                        LibraryCollectionView(app: app, net: net, ref: ref)
                    }
                }
        }
        // 목록 행 → 상세로 이동할 때의 햅틱: 행에 제스처를 붙이면 NavigationLink 선택을 가로막으므로,
        // 화면이 실제로 열려 경로가 늘어났을 때 울린다.
        .onChange(of: path.count) { old, new in
            if new > old { Haptics.light() }
            if let depth = firstAlbumDepth, new <= depth { firstAlbumDepth = nil }   // 앨범에서 완전히 나왔다
        }
        // 곡 메뉴 / Now Playing 의 "앨범으로 이동" → 앨범 화면으로 이동.
        // 보관함 탭이 아직 만들어지기 전(다른 탭에서 시작)일 수도 있어 나타날 때도 처리한다.
        .onChange(of: app.pendingAlbumNav) { _, _ in consumePendingNav() }
        .onChange(of: app.pendingCurrentAlbumNav) { _, _ in consumePendingNav() }
        .onChange(of: app.pendingFolderNav) { _, _ in consumePendingNav() }
        .onAppear {
            consumePendingNav()
            app.requestFavoriteSet()   // 곡 행의 별표 표시용 '좋아하는 음악' 목록
        }
    }

    /// 앨범으로 이동은 '점프'다: 이미 열려 있는 화면 위에 계속 쌓지 않고, 기존 경로를 비운 뒤 앨범 화면 하나만 연다.
    /// (Now Playing → 앨범 → 다시 Now Playing → 앨범 … 을 반복해도 '현재 앨범' 창이 여러 개 생기지 않는다)
    private func consumePendingNav() {
        guard app.pendingAlbumNav != nil || app.pendingCurrentAlbumNav || app.pendingFolderNav != nil else { return }
        // 이미 앨범 화면 위에 있으면 그 앨범 화면들만 걷어 내고(첫 앨범 이동 전의 화면까지 되돌린 뒤) 새 앨범 하나만 연다.
        // 그래서 뒤로 가기를 누르면 앨범으로 점프하기 전에 보던 화면으로 돌아간다.
        if let depth = firstAlbumDepth, path.count > depth {
            path.removeLast(path.count - depth)
        } else {
            firstAlbumDepth = path.count
        }
        if let folder = app.pendingFolderNav {
            path.append(folder)
            app.pendingFolderNav = nil
        } else if let ref = app.pendingAlbumNav {
            path.append(ref)
            app.pendingAlbumNav = nil
        } else {
            path.append(CurrentAlbumRef())
            app.pendingCurrentAlbumNav = false
        }
    }
}

/// 보관함 분류 화면(플레이리스트 · 아티스트 · 앨범 · 곡): 목록 + 검색 + 정렬 + 새로고침.
struct LibraryCategoryScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let category: LibraryCategory
    @Binding var path: NavigationPath

    @State private var searchText = ""
    /// 이 분류에서 고른 정렬(기억해서 다시 열 때 복원)
    @State private var sort: LibrarySort
    /// '현재 재생 중인 플레이리스트' 응답을 기다리는 중
    @State private var waitingCurrentPlaylist = false
    @State private var currentPlaylistError: String?

    private let currentPlaylistRequest = LibraryRequest(category: .playlists, current: true)

    init(app: AppModel, net: MultipeerService, category: LibraryCategory, path: Binding<NavigationPath>) {
        self.app = app
        self.net = net
        self.category = category
        self._path = path
        let raw = UserDefaults.standard.string(forKey: "librarySort.\(category.rawValue)") ?? ""
        self._sort = State(initialValue: LibrarySort(rawValue: raw) ?? .title)
    }

    var body: some View {
        VStack(spacing: 0) {
            if category == .playlists {
                currentPlaylistButton
            }
            switch category {
            case .playlists:
                PlaylistTreeList(app: app, net: net, parentID: nil, searchText: searchText)
            case .albumLibrary:
                AlbumLibraryList(app: app, net: net, searchText: searchText, sort: sort)
            case .artistLibrary:
                ArtistLibraryList(app: app, net: net, searchText: searchText, sort: sort)
            case .songLibrary:
                SongLibraryList(app: app, net: net, searchText: searchText, sort: sort)
            case .downloadedLibrary:
                SongLibraryList(app: app, net: net, searchText: searchText, sort: sort, category: .downloadedLibrary)
            case .genreLibrary:
                NameLibraryList(app: app, net: net, searchText: searchText, category: .genreLibrary,
                                icon: "guitars", emptyText: "표시할 장르가 없습니다.")
            case .composerLibrary:
                NameLibraryList(app: app, net: net, searchText: searchText, category: .composerLibrary,
                                icon: "music.quarternote.3", emptyText: "표시할 작곡가가 없습니다.")
            case .albums:
                CurrentAlbumView(app: app, net: net, thumbs: app.thumbs, searchText: searchText)
            }
        }
        .navigationTitle(category.label)
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $searchText, prompt: searchPrompt)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 14) {
                    let options = LibrarySort.options(for: category)
                    if !options.isEmpty {
                        // 정렬: 제목(이름) / 아티스트 / 최근 추가 — 분류별로 기억한다
                        Menu {
                            Picker("정렬", selection: Binding(get: { sort }, set: { setSort($0) })) {
                                ForEach(options) { Text($0.label(for: category)).tag($0) }
                            }
                        } label: { Image(systemName: "arrow.up.arrow.down") }
                            .accessibilityLabel("정렬")
                    }
                    Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("새로고침")
                        .disabled(!net.isConnected)
                }
            }
        }
        // '현재 재생 중인 플레이리스트' 응답이 오면 그 플레이리스트 화면으로 이동
        .onChange(of: app.libraryLists[currentPlaylistRequest]) { _, list in
            guard waitingCurrentPlaylist, let list else { return }
            waitingCurrentPlaylist = false
            if let cid = list.collectionID, list.error == nil {
                openPlaylist(LibraryCollectionRef(category: .playlists, id: cid,
                                                  title: list.collectionTitle ?? "플레이리스트",
                                                  subtitle: list.collectionSubtitle))
            } else if let last = app.lastOpenedPlaylist {
                // 지금 재생 중인 플레이리스트가 없으면(예: 앨범으로 넘어가 듣는 중) 가장 최근에 연 플레이리스트로
                openPlaylist(last)
            } else {
                currentPlaylistError = list.error ?? "재생 중인 플레이리스트를 찾지 못했습니다."
            }
        }
        // 응답 없이 요청이 끝나면(타임아웃) 대기 표시 해제
        .onChange(of: app.libraryLoading.contains(currentPlaylistRequest)) { _, loading in
            if !loading, app.libraryLists[currentPlaylistRequest] == nil { waitingCurrentPlaylist = false }
        }
        .alert("현재 플레이리스트", isPresented: Binding(
            get: { currentPlaylistError != nil },
            set: { if !$0 { currentPlaylistError = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(currentPlaylistError ?? "")
        }
    }

    private func setSort(_ new: LibrarySort) {
        Haptics.selection()
        sort = new
        UserDefaults.standard.set(new.rawValue, forKey: "librarySort.\(category.rawValue)")
    }

    private var searchPrompt: String {
        switch category {
        case .playlists: return "플레이리스트 검색"
        case .albumLibrary: return "앨범 검색"
        case .artistLibrary: return "아티스트 검색"
        case .genreLibrary: return "장르 검색"
        case .composerLibrary: return "작곡가 검색"
        case .songLibrary, .downloadedLibrary, .albums: return "곡 검색"
        }
    }

    /// 지금 재생 중인 플레이리스트를 다시 여는 버튼
    private var currentPlaylistButton: some View {
        Button {
            waitingCurrentPlaylist = true
            app.requestCurrent(.playlists)
        } label: {
            HStack(spacing: 8) {
                if waitingCurrentPlaylist {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "waveform")
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("현재 재생 중인 플레이리스트")
                        .font(.callout.weight(.semibold))
                    if let last = app.lastOpenedPlaylist {
                        Text("없으면 최근: \(last.title)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
            }
            .foregroundStyle(app.accent)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!net.isConnected || waitingCurrentPlaylist)
        .opacity(net.isConnected ? 1 : 0.4)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    /// 분류 화면 위에 쌓아 연다(뒤로 가면 분류 화면으로 돌아온다)
    private func openPlaylist(_ ref: LibraryCollectionRef) {
        path.append(ref)
    }

    private func refresh() {
        switch category {
        case .playlists:
            app.requestLibrary(.playlistTree, force: true)
        case .albums:
            app.requestCurrent(.albums)
        default:
            app.requestLibrary(.browse(category, sort: sort), force: true)
        }
    }
}

/// '현재 재생 중인 앨범' 화면으로 이동하기 위한 값
struct CurrentAlbumRef: Hashable {}

/// 앨범 화면(전체 앨범 보기 포함)이 보여줄 앨범을 직접 지정할 때의 값. nil 이면 지금 재생 중인 곡의 앨범.
struct AlbumTarget: Equatable {
    var id: String          // 이 폰 보관함의 앨범 persistentID
    var title: String
    var artist: String?
}

extension LibraryRequest {
    /// 전체 플레이리스트(폴더 포함) 목록 요청
    static let playlistTree = LibraryRequest(category: .playlists)
}

// MARK: - 플레이리스트 트리

/// 플레이리스트 폴더로 들어가기 위한 값
struct PlaylistFolderRef: Hashable {
    var id: String
    var title: String
}

/// 플레이리스트 상세(수록곡)로 이동하기 위한 값
struct LibraryCollectionRef: Hashable, Codable {
    var category: LibraryCategory
    var id: String
    var title: String
    var subtitle: String?
}

/// 폴더 안 화면 (자체 검색 포함)
private struct PlaylistFolderScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let ref: PlaylistFolderRef
    @State private var searchText = ""

    var body: some View {
        PlaylistTreeList(app: app, net: net, parentID: ref.id, searchText: searchText)
            .navigationTitle(ref.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "플레이리스트 검색")
    }
}

/// 한 단계(parentID 바로 아래)의 폴더·플레이리스트 목록. 검색 중이면 하위 전체에서 플레이리스트를 찾는다.
private struct PlaylistTreeList: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let parentID: String?
    let searchText: String
    /// 외장하드(파일) 플레이리스트도 같은 목록에 합쳐 보이기 위해 연결 상태를 지켜본다
    @ObservedObject private var fw: FWPlayerClient

    init(app: AppModel, net: MultipeerService, parentID: String?, searchText: String) {
        self.app = app
        self.net = net
        self.parentID = parentID
        self.searchText = searchText
        self._fw = ObservedObject(wrappedValue: app.fw)
    }

    /// 최상위 목록에 합쳐 보일 외장하드 플레이리스트(검색어가 있으면 이름으로 거른다)
    private var filePlaylists: [FWRemotePlaylist] {
        guard parentID == nil, let all = fw.library?.playlists else { return [] }
        let q = searchText.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        LibraryLoadState(app: app, net: net, request: .playlistTree) { list in
            let visible = rows(in: list.items)
            if visible.isEmpty && filePlaylists.isEmpty {
                LibraryPlaceholder(icon: "music.note.list",
                                   text: searchText.isEmpty ? "표시할 플레이리스트가 없습니다." : "검색 결과가 없습니다.")
            } else {
                List {
                  ForEach(visible) { item in
                    if item.isFolder == true {
                        NavigationLink(value: PlaylistFolderRef(id: item.id, title: item.title)) {
                            LibraryRow(title: item.title,
                                       subtitle: "\(childCount(of: item.id, in: list.items))개 항목",
                                       leading: .thumb(id: item.id, store: app.thumbs, placeholder: "folder"))
                        }
                    } else {
                        NavigationLink(value: LibraryCollectionRef(category: .playlists, id: item.id,
                                                                   title: item.title, subtitle: item.subtitle)) {
                            LibraryRow(title: item.title, subtitle: item.subtitle,
                                       leading: .thumb(id: item.id, store: app.thumbs, placeholder: "music.note.list"))
                        }
                    }
                  }
                  if !filePlaylists.isEmpty {
                      Section("외장하드 플레이리스트") {
                          ForEach(filePlaylists) { p in
                              NavigationLink(value: FilesRoute.playlist(id: p.id, title: p.name)) {
                                  LibraryRow(title: p.name, subtitle: "\(p.tracks.count)곡", leading: .icon("music.note.list"))
                              }
                          }
                      }
                  }
                }
                .listStyle(.plain)
                .bottomClearance()   // 미니플레이어에 마지막 항목이 가려지지 않게 하단 여유
                .refreshable {
                    await app.refreshLibrary(.playlistTree)
                    if fw.isConnected { fw.requestLibrary() }
                }
                .onAppear { if fw.isConnected, fw.library == nil { fw.requestLibrary() } }
            }
        }
    }

    /// 상위 폴더가 목록에 없으면 최상위로 취급한다.
    private func parent(of item: LibraryItem, ids: Set<String>) -> String? {
        guard let p = item.parentID, ids.contains(p) else { return nil }
        return p
    }

    private func rows(in items: [LibraryItem]) -> [LibraryItem] {
        let ids = Set(items.map(\.id))
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            // 이 폴더의 모든 하위(자손)에서 이름으로 검색
            let scope = descendants(of: parentID, in: items, ids: ids)
            return scope.filter { $0.isFolder != true && $0.title.localizedCaseInsensitiveContains(q) }
        }
        let children = items.filter { parent(of: $0, ids: ids) == parentID }
        // Apple Music 처럼 폴더를 위에, 나머지는 원래 순서
        return children.filter { $0.isFolder == true } + children.filter { $0.isFolder != true }
    }

    private func descendants(of root: String?, in items: [LibraryItem], ids: Set<String>) -> [LibraryItem] {
        guard let root else { return items }
        var result: [LibraryItem] = []
        var frontier: Set<String> = [root]
        var visited: Set<String> = [root]
        while !frontier.isEmpty {
            let level = items.filter { item in
                guard let p = parent(of: item, ids: ids) else { return false }
                return frontier.contains(p) && !visited.contains(item.id)
            }
            result += level
            frontier = Set(level.map(\.id))
            visited.formUnion(frontier)
        }
        return result
    }

    private func childCount(of id: String, in items: [LibraryItem]) -> Int {
        items.filter { $0.parentID == id }.count
    }
}

/// 플레이리스트 상세: 수록곡 목록 + 재생/셔플 버튼.
struct LibraryCollectionView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let ref: LibraryCollectionRef

    @State private var searchText = ""
    @State private var showQueue = false
    @State private var showFileFirst = false
    /// 이 목록은 음질 우선이어도 파일로 바꾸지 않는다(목록마다 기억)
    @State private var originalOnly: Bool
    @State private var editMode: EditMode = .inactive
    /// 이 목록에서 고른 정렬 (nil = 원래 순서). 목록마다 기억한다.
    @State private var sort: LibrarySort?

    init(app: AppModel, net: MultipeerService, ref: LibraryCollectionRef) {
        self.app = app
        self.net = net
        self.ref = ref
        let raw = UserDefaults.standard.string(forKey: "collectionSort.\(ref.category.rawValue):\(ref.id)") ?? ""
        self._sort = State(initialValue: LibrarySort(rawValue: raw))
        self._originalOnly = State(initialValue: FileFirstChoices.isListPinned("\(ref.category.rawValue):\(ref.id)"))
    }

    private var request: LibraryRequest { LibraryRequest(category: ref.category, collectionID: ref.id, sort: sort) }

    private func setSort(_ new: LibrarySort?) {
        Haptics.selection()
        sort = new
        UserDefaults.standard.set(new?.rawValue, forKey: "collectionSort.\(ref.category.rawValue):\(ref.id)")
        if new != nil { app.resetOrder(key: orderKey) }   // 정렬을 고르면 '내 순서'는 해제(정렬이 우선)
    }
    private var hasItems: Bool { !(app.libraryLists[request]?.items.isEmpty ?? true) }
    private var orderKey: String { app.orderKey(ref.category, ref.id) }
    /// 스트리밍(카탈로그) 컬렉션은 순서를 저장하지 않는다(라이브러리 곡만).
    private var canReorder: Bool { !ref.id.hasPrefix(QueueLogic.storePrefix) }
    private var hasCustomOrder: Bool { app.customOrders[orderKey] != nil }
    private var playOrder: [String]? { app.customOrders[orderKey] }

    /// loadedEntries() 가 nil 이 아닌지(곡 목록을 만들지 않고 본다 — 화면은 1초마다 다시 그려진다)
    private var entriesReady: Bool {
        guard let list = app.libraryLists[request], !list.items.isEmpty, list.items.count >= list.totalCount else { return false }
        return !list.items.contains(where: { $0.isFolder == true })
    }

    /// 화면에 보이는 순서 그대로의 곡들(전부 받아졌을 때만). 폴더·일부만 받은 목록이면 nil.
    private func loadedEntries() -> [QueueEntry]? {
        guard let list = app.libraryLists[request], !list.items.isEmpty, list.items.count >= list.totalCount else { return nil }
        let items = app.ordered(list.items, key: orderKey)
        guard !items.contains(where: { $0.isFolder == true }) else { return nil }
        return items.map { app.queueEntry($0) }
    }

    private func play(itemID: String? = nil, shuffle: Bool? = nil) {
        // 음질 우선 자동 모드: 같은 곡 파일이 있으면 파일로 섞어 재생(없거나 실패하면 아래 원래 방식)
        guard !originalOnly else { playOriginal(itemID: itemID, shuffle: shuffle); return }
        app.playCollection(loadedEntries() ?? [], from: itemID, shuffle: shuffle) {
            playOriginal(itemID: itemID, shuffle: shuffle)
        }
    }

    /// "전체 지금 재생": 원곡 고정 목록이면 파일을 찾지 않는다
    private func playAllNow() {
        app.playEntriesNow(loadedEntries() ?? [], qualityFirst: !originalOnly)
    }

    private func playOriginal(itemID: String? = nil, shuffle: Bool? = nil) {
        // 듣던 대기열이 있으면 지우지 않고 이 목록을 맨 앞에 끼워 넣는다(남은 곡은 뒤로)
        if app.hasPlayingQueue, var entries = loadedEntries() {
            if let itemID, let start = entries.firstIndex(where: { $0.id == itemID }) {
                entries = Array(entries[start...])
            }
            app.playEntriesNow(entries, qualityFirst: false, shuffle: shuffle)
            return
        }
        app.playLibrary(PlayLibraryRequest(category: ref.category, collectionID: ref.id,
                                           itemID: itemID, shuffle: shuffle, orderedIDs: playOrder, sort: sort))
    }

    var body: some View {
        VStack(spacing: 0) {
            CollectionHeader(app: app, title: ref.title, subtitle: ref.subtitle,
                             enabled: net.isConnected && hasItems, onTapArt: nil) { shuffle in
                play(shuffle: shuffle)
            }
            if hasCustomOrder {
                Label("내 순서 적용 중 — 이 앱에서만 유효 (Music 앱의 순서는 그대로)", systemImage: "arrow.up.arrow.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
            }
            LibraryLoadState(app: app, net: net, request: request) { list in
                let displayed = app.ordered(list.items, key: orderKey)
                TrackList(app: app, accent: app.accent, currentTrack: app.currentTrackKey, favoritesRevision: app.favoritesRevision,
                          items: displayed, searchText: searchText, showNumbers: false,
                          totalCount: list.totalCount,
                          onRefresh: { await app.refreshLibrary(request) },
                          onMove: (canReorder && searchText.isEmpty) ? { from, to in
                              var ids = displayed.map(\.id)
                              ids.move(fromOffsets: from, toOffset: to)
                              app.setOrder(ids, key: orderKey)
                          } : nil) { item in
                    play(itemID: item.id)
                }
                .equatable()
            }
        }
        .environment(\.editMode, $editMode)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // 위쪽 줄은 모든 화면이 같은 모양: ‹(뒤로) · 제목 · [대기열] ⋯ — ⋯ 는 늘 오른쪽 끝, 나머지 동작은 ⋯ 안에
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 14) {
                    Button { showQueue = true } label: { Image(systemName: "list.bullet") }
                        .accessibilityLabel("재생 대기열")
                        .disabled(!net.isConnected || !hasItems)
                    Menu {
                        let canPlace = net.isConnected && entriesReady
                        Button { playAllNow() } label: {
                            Label("전체 지금 재생", systemImage: "play.fill")
                        }.disabled(!canPlace)
                        Button { app.placeEntries(loadedEntries() ?? [], .next, label: ref.title) } label: {
                            Label("전체 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }.disabled(!canPlace)
                        Button { app.placeEntries(loadedEntries() ?? [], .later, label: ref.title) } label: {
                            Label("전체 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
                        }.disabled(!canPlace)
                        if app.qualityFirstOn {
                            Toggle(isOn: Binding(get: { originalOnly }, set: { on in
                                originalOnly = on
                                FileFirstChoices.setListPinned(on, id: orderKey)
                            })) {
                                Label("이 목록은 Apple Music 원곡으로", systemImage: "applelogo")
                            }
                        }
                        if app.fw.isConnected {
                            Button { showFileFirst = true } label: {
                                Label("파일 우선으로 재생…", systemImage: "externaldrive.badge.checkmark")
                            }.disabled(!canPlace)
                        }
                        if canReorder && hasItems {
                            Divider()
                            // 정렬: 원래(재생목록) 순서 / 제목 / 아티스트 / 최근 추가 / 역순
                            Picker("정렬", selection: Binding(get: { sort }, set: { setSort($0) })) {
                                Text("원래 순서").tag(LibrarySort?.none)
                                ForEach(LibrarySort.detailOptions) { Text($0.label(for: ref.category)).tag(Optional($0)) }
                            }
                            Button {
                                withAnimation { editMode = editMode == .active ? .inactive : .active }
                            } label: {
                                Label(editMode == .active ? "순서 편집 완료" : "순서 편집",
                                      systemImage: "arrow.up.arrow.down")
                            }
                            if hasCustomOrder {
                                Button(role: .destructive) { app.resetOrder(key: orderKey) } label: {
                                    Label("원래 순서로", systemImage: "arrow.counterclockwise")
                                }
                            }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("더 보기")
                }
            }
        }
        .sheet(isPresented: $showFileFirst) {
            FileFirstSheet(app: app, fw: app.fw, title: ref.title, entries: loadedEntries() ?? [])
        }
        .sheet(isPresented: $showQueue) {
            QueueView(app: app, title: ref.title,
                      items: app.ordered(app.libraryLists[request]?.items ?? [], key: orderKey)) { item, shuffle in
                play(itemID: item?.id, shuffle: shuffle)
            }
        }
        .onAppear {
            if ref.category == .playlists { app.lastOpenedPlaylist = ref }
        }
        .searchable(text: $searchText, prompt: "곡 검색")
    }
}

// MARK: - 현재 앨범

/// 지금 재생 중인 곡의 앨범 목차. 플레이어가 라이브러리 → 카탈로그 순으로 찾아서 보내준다.
/// 곡이 다른 앨범으로 바뀌면 자동으로 다시 받아온다.
private struct CurrentAlbumView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    /// 앨범 머리의 큰 앨범아트가 도착하면 이 화면만 갱신하기 위해 관찰한다
    @ObservedObject var thumbs: ThumbStore
    let searchText: String
    /// nil 이면 지금 재생 중인 곡의 앨범(곡이 바뀌면 자동 갱신), 지정하면 그 앨범
    var target: AlbumTarget? = nil
    @State private var showArt = false
    @State private var showFull = false
    @State private var loadingFull = false
    @State private var fullAlbum: CatalogArtworkFetcher.AlbumResult?
    /// 사용자가 직접 '라이브러리 목록 보기'로 돌아갔다면 자동으로 전체 앨범으로 바꾸지 않는다
    @State private var userChoseList = false
    /// 카탈로그 전체 수록곡을 이미 요청했는지(앨범마다 한 번)
    @State private var prefetched = false

    private var request: LibraryRequest {
        if let target { return LibraryRequest(category: .albums, collectionID: target.id) }
        return LibraryRequest(category: .albums, current: true)
    }

    /// 앨범 머리에 보일 앨범아트: 지정 앨범이면 큰 아트(없으면 목록 썸네일), 아니면 지금 곡의 아트
    private var headerArtJPEG: Data? {
        if let target { return thumbs.data(for: "L:" + target.id) ?? thumbs.data(for: target.id) }
        return app.nowPlaying?.artworkJPEG
    }

    /// 보관함에서 받은 이 앨범의 곡 수 (목록이 아직 없으면 nil)
    private var libraryItemCount: Int? { app.libraryLists[request]?.items.count }

    /// "보관함 4곡 / 전체 12곡"
    private var coverageText: String? {
        guard let lib = libraryItemCount, let full = fullAlbum else { return nil }
        return AlbumLogic.coverageText(libraryCount: lib, catalogCount: full.tracks.count)
    }

    /// 전체 앨범의 곡마다 보관함에 있는지 (둘 다 받았을 때만)
    private var inLibraryFlags: [Bool]? {
        guard let items = app.libraryLists[request]?.items, let full = fullAlbum, !full.tracks.isEmpty else { return nil }
        return AlbumLogic.inLibrary(catalogTitles: full.tracks.map { $0.title }, libraryTitles: items.map { $0.title })
    }

    private var hasTrack: Bool {
        if target != nil { return true }
        guard let np = app.nowPlaying else { return false }
        return !np.title.isEmpty && np.title != "재생 중인 곡 없음"
    }

    var body: some View {
        Group {
            if !net.isConnected && app.libraryLists[request] == nil {
                LibraryPlaceholder(icon: "iphone", text: "플레이어 연결을 기다리는 중")
            } else if !hasTrack {
                LibraryPlaceholder(icon: "square.stack", text: "재생 중인 곡이 없습니다.")
            } else {
                let list = app.libraryLists[request]
                let np = app.nowPlaying
                let collectionID = target?.id ?? list?.collectionID
                VStack(spacing: 0) {
                    CollectionHeader(app: app,
                                     title: target?.title ?? list?.collectionTitle ?? np?.album ?? "",
                                     subtitle: target?.artist ?? list?.collectionSubtitle ?? np?.albumArtist ?? np?.artist,
                                     enabled: net.isConnected && collectionID != nil && !(list?.items.isEmpty ?? true),
                                     showsArt: true,
                                     artJPEG: headerArtJPEG,
                                     onTapArt: { showArt = true }) { shuffle in
                        // 전체 앨범을 보고 있으면 보관함에 없는 곡까지 앨범 전곡을 대기열로 만든다
                        if showFull, let full = fullAlbum?.tracks, full.contains(where: { $0.storeID != nil }) {
                            let tracks = full.filter { $0.storeID != nil }
                            let artist = target?.artist ?? list?.collectionSubtitle ?? np?.albumArtist ?? np?.artist
                            app.playCollection(storeEntries(tracks, artist: artist), shuffle: shuffle) {
                                app.playLibrary(PlayLibraryRequest(category: .albums,
                                                                   shuffle: shuffle,
                                                                   storeIDs: tracks.compactMap { $0.storeID },
                                                                   storeTitles: tracks.map { $0.title },
                                                                   storeArtist: artist))
                            }
                            return
                        }
                        guard let collectionID else { return }
                        app.playCollection(app.loadedEntries(request), shuffle: shuffle) {
                            app.playLibrary(PlayLibraryRequest(category: .albums, collectionID: collectionID, shuffle: shuffle))
                        }
                    }
                    // 전체 앨범 보기 ↔ 라이브러리 목록 — 그 자리의 리스트를 교체
                    Button { toggleFullAlbum() } label: {
                        HStack(spacing: 8) {
                            if loadingFull {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: showFull ? "checklist" : "square.stack.3d.up.fill").font(.caption)
                            }
                            Text(showFull ? "라이브러리 목록 보기" : "전체 앨범 보기").font(.callout.weight(.semibold))
                            Spacer(minLength: 0)
                            if let coverageText {
                                Text(coverageText).font(.caption).foregroundStyle(.secondary)
                            }
                            Image(systemName: showFull ? "chevron.up" : "chevron.right").font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(app.accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)

                    if showFull {
                        FullAlbumInlineList(app: app, tracks: fullAlbum?.tracks, loading: loadingFull,
                                            currentTitle: np?.title ?? "", accent: app.accent,
                                            canPlay: net.isConnected && fullAlbum?.albumStoreID != nil,
                                            inLibrary: inLibraryFlags,
                                            artist: target?.artist ?? list?.collectionSubtitle ?? np?.albumArtist ?? np?.artist,
                                            onPlay: playFullAlbumTrack)
                    } else {
                        LibraryLoadState(app: app, net: net, request: request) { list in
                            TrackList(app: app, accent: app.accent, currentTrack: app.currentTrackKey, favoritesRevision: app.favoritesRevision,
                                      items: list.items, searchText: searchText, showNumbers: true,
                                      totalCount: list.totalCount,
                                      onRefresh: { await app.refreshLibrary(request) }) { item in
                                guard let cid = target?.id ?? list.collectionID else { return }
                                app.playCollection(app.loadedEntries(request), from: item.id) {
                                    app.playLibrary(PlayLibraryRequest(category: .albums, collectionID: cid, itemID: item.id))
                                }
                            }
                            .equatable()
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showArt) {
            let list = app.libraryLists[request]
            AlbumArtSheet(title: target?.title ?? list?.collectionTitle ?? app.nowPlaying?.album ?? "",
                          subtitle: target?.artist ?? list?.collectionSubtitle ?? app.nowPlaying?.albumArtist ?? app.nowPlaying?.artist,
                          artworkURL: list?.collectionArtworkURL.flatMap(URL.init(string:)),
                          fallbackJPEG: headerArtJPEG)
        }
        .onAppear {
            if let target { thumbs.request("L:" + target.id) }   // 지정 앨범: 큰 앨범아트 요청
            refreshIfAlbumChanged()
            prefetchFullAlbum()
        }
        // 보관함 곡 목록이 도착하면: 카탈로그와 견줘 곡이 부족하면 처음부터 전체 앨범으로 보여준다
        .onChange(of: libraryItemCount) { _, _ in
            prefetchFullAlbum()
            evaluateAutoFull()
        }
        // 아래 '현재 곡의 앨범 자동 갱신'은 지정 앨범 화면에는 해당하지 않는다
        .onChange(of: app.currentAlbumKey) { _, _ in
            guard target == nil else { return }
            fullAlbum = nil
            showFull = false
            userChoseList = false
            prefetched = false
            refreshIfAlbumChanged()
            prefetchFullAlbum()
        }
        .onChange(of: net.isConnected) { _, connected in
            guard target == nil else { return }
            if connected { app.fetchedAlbumKey = nil; refreshIfAlbumChanged() }
        }
    }

    /// 앨범이 바뀌었을 때만 새로 요청 (같은 앨범 안에서 곡이 바뀌면 강조 표시만 갱신)
    private func refreshIfAlbumChanged() {
        guard target == nil, net.isConnected, hasTrack, let key = app.currentAlbumKey,
              app.fetchedAlbumKey != key else { return }
        app.fetchedAlbumKey = key
        app.requestCurrent(.albums)
    }

    /// 카탈로그에서 전체 수록곡을 찾을 때 쓰는 값. 지정 앨범이면 그 앨범(제목·아티스트), 아니면 지금 재생 중인 곡의 앨범.
    private func albumLookup() -> (title: String, artist: String, album: String)? {
        let list = app.libraryLists[request]
        let np = app.nowPlaying
        let album = target?.title ?? list?.collectionTitle ?? np?.album ?? ""
        guard !album.isEmpty else { return nil }
        let artist = target?.artist ?? np?.albumArtist ?? np?.artist ?? ""
        // 곡 제목은 iTunes 폴백 검색에만 쓰인다: 지정 앨범이면 그 앨범의 첫 곡
        let title = target != nil ? (list?.items.first?.title ?? "") : (np?.title ?? "")
        return (title, artist, album)
    }

    /// 카탈로그의 전체 수록곡을 앨범마다 한 번 받아 둔다(조용히). 받으면 자동 전환 여부를 판단한다.
    private func prefetchFullAlbum() {
        guard fullAlbum == nil, !loadingFull, !prefetched, net.isConnected, let p = albumLookup() else { return }
        prefetched = true
        loadingFull = true
        CatalogArtworkFetcher.shared.albumTracks(title: p.title, artist: p.artist, album: p.album) { result in
            fullAlbum = result
            loadingFull = false
            evaluateAutoFull()
        }
    }

    /// 보관함에 이 앨범의 곡이 카탈로그보다 적으면(일부만 추가한 앨범) 처음부터 전체 앨범을 보여준다.
    /// 사용자가 직접 라이브러리 목록으로 돌아갔다면 존중한다.
    private func evaluateAutoFull() {
        guard !userChoseList, !showFull, let full = fullAlbum, let lib = libraryItemCount,
              AlbumLogic.shouldAutoShowFull(libraryCount: lib, catalogCount: full.tracks.count) else { return }
        withAnimation(.easeInOut(duration: 0.2)) { showFull = true }
    }

    /// 전체 앨범 ↔ 라이브러리 목록 전환. 아직 못 받았으면 받아 온다.
    private func toggleFullAlbum() {
        Haptics.light()
        if showFull {
            userChoseList = true
            withAnimation(.easeInOut(duration: 0.2)) { showFull = false }
            return
        }
        userChoseList = false
        withAnimation(.easeInOut(duration: 0.2)) { showFull = true }
        guard fullAlbum == nil, !loadingFull, let p = albumLookup() else { return }
        prefetched = true
        loadingFull = true
        CatalogArtworkFetcher.shared.albumTracks(title: p.title, artist: p.artist, album: p.album) { result in
            fullAlbum = result
            loadingFull = false
        }
    }

    /// 전체 앨범 리스트에서 곡 탭 → 앨범 전곡을 store 큐로 넣고 고른 곡부터 재생(앨범 화면 유지).
    private func playFullAlbumTrack(_ track: CatalogArtworkFetcher.AlbumTrack) {
        guard net.isConnected, let trackID = track.storeID else { return }
        let tracks = (fullAlbum?.tracks ?? []).filter { $0.storeID != nil }
        guard !tracks.isEmpty else { return }
        let list = app.libraryLists[request]
        let artist = target?.artist ?? list?.collectionSubtitle ?? app.nowPlaying?.albumArtist ?? app.nowPlaying?.artist
        app.playCollection(storeEntries(tracks, artist: artist), from: "store:\(trackID)") {
            app.playLibrary(PlayLibraryRequest(category: .albums,
                                               itemID: "store:\(trackID)",
                                               storeIDs: tracks.compactMap { $0.storeID },
                                               storeTitles: tracks.map { $0.title },
                                               storeArtist: artist))
        }
    }

    /// 전체 앨범(카탈로그) 수록곡 → 대기열 항목. 음질 우선에서 같은 곡 파일을 찾는 데 쓴다.
    private func storeEntries(_ tracks: [CatalogArtworkFetcher.AlbumTrack], artist: String?) -> [QueueEntry] {
        tracks.compactMap { t in
            t.storeID.map { QueueEntry(id: "store:" + $0, title: t.title, artist: artist, storeID: $0) }
        }
    }
}

/// 곡 목록. 현재 재생 중인 곡은 포인트 컬러 + 스피커 아이콘으로 표시한다.
struct TrackList: View {
    /// 관찰하지 않는다: 곡이 1만 개여도 초당 재생 위치 갱신으로 목록 전체가 다시 계산되지 않게(아래 Equatable).
    let app: AppModel
    let accent: Color
    let currentTrack: CurrentTrackKey
    /// 별표(즐겨찾기) 표시가 바뀔 때만 목록이 다시 그려지게 하는 번호 — app 을 관찰하지 않으므로 입력으로 받는다
    let favoritesRevision: Int
    let items: [LibraryItem]
    let searchText: String
    let showNumbers: Bool
    let totalCount: Int
    /// true 면 곡이 많을 때 오른쪽에 가나다/ABC 색인을 둔다(검색 중에는 숨김).
    var showIndex: Bool = false
    /// 지정하면 당겨서 새로고침이 된다(비교에서는 제외)
    var onRefresh: (() async -> Void)? = nil
    /// 지정하면 편집 모드에서 곡을 끌어 순서를 바꿀 수 있다(검색 중에는 nil).
    var onMove: ((IndexSet, Int) -> Void)? = nil
    let onSelect: (LibraryItem) -> Void
    /// 길게 누르기 메뉴의 "플레이리스트에 추가"로 고른 곡
    @State private var pickerSong: LibraryItem?

    private var filtered: [LibraryItem] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || ($0.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    /// 현재 곡: 라이브러리 ID → 카탈로그 ID → 제목 순으로 찾는다.
    private var currentID: String? {
        let np = currentTrack
        guard np.itemID != nil || np.storeID != nil || np.title != nil else { return nil }
        if let id = np.itemID, items.contains(where: { $0.id == id }) { return id }
        if let sid = np.storeID {
            let id = QueueLogic.storePrefix + sid
            if items.contains(where: { $0.id == id }) { return id }
        }
        return items.first { $0.title == np.title }?.id
    }

    private func leading(for item: LibraryItem, index: Int, current: Bool) -> LibraryRow.Leading {
        // 모든 곡 목록이 같은 모양: ☆ · 앨범아트 · 제목/부제 · 길이 · ⋯ (재생 중인 곡은 앨범아트 위에 스피커 배지)
        return .thumb(id: item.id, store: app.thumbs, placeholder: "music.note")   // 지연 로딩 썸네일
    }

    var body: some View {
        if items.isEmpty {
            LibraryPlaceholder(icon: "music.note", text: "표시할 곡이 없습니다.")
        } else {
            ScrollViewReader { proxy in
                let cid = currentID   // 행마다 O(n) 탐색을 하지 않도록 한 번만 계산
                let letters: [(letter: String, firstID: String)] =
                    (showIndex && searchText.isEmpty && items.count > 40)
                    ? IndexLogic.sections(titles: items.map { (id: $0.id, title: $0.title) }) : []
                List {
                    ForEach(Array(filtered.enumerated()), id: \.element.id) { index, item in
                        let current = item.id == cid
                        HStack(spacing: 0) {
                            FavoriteStar(app: app, item: item, on: app.isFavorite(item: item))   // 맨 앞: 즐겨찾기 켜짐/꺼짐 (눌러서 토글)
                            Button { Haptics.light(); app.playNow(item, fromHere: { onSelect(item) }) } label: {
                                LibraryRow(title: item.title, subtitle: item.subtitle, duration: item.duration,
                                           leading: leading(for: item, index: index, current: current),
                                           highlight: current ? accent : nil, playing: current)
                            }
                            .buttonStyle(.plain)
                            TrackMenu(app: app, item: item, onPlayFromHere: { onSelect(item) },
                                      fromHere: { filtered[index...].map { app.queueEntry($0) } },
                                      moveUp: onMove.map { m in { m(IndexSet(integer: index), index - 1) } },
                                      moveDown: onMove.map { m in { m(IndexSet(integer: index), index + 2) } },
                                      canMoveUp: index > 0, canMoveDown: index < filtered.count - 1)
                        }
                        .id(item.id)
                        // Apple Music 처럼: 오른쪽으로 밀면 다음에 재생, 왼쪽으로 밀면 맨 뒤에 재생
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                app.enqueue(itemID: item.id, title: item.title, artist: item.artistName, storeID: item.storeID, next: true)
                            } label: { Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
                                .tint(.blue)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button {
                                app.enqueue(itemID: item.id, title: item.title, artist: item.artistName, storeID: item.storeID, next: false)
                            } label: { Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
                                .tint(.orange)
                        }
                        // 길게 누르면 ⋯ 메뉴와 같은 항목
                        .contextMenu {
                            TrackActions(app: app, item: item, onAddToPlaylist: {
                                app.requestLibrary(.playlistTree)
                                pickerSong = item
                            }, onPlayFromHere: { onSelect(item) },
                               fromHere: { filtered[index...].map { app.queueEntry($0) } },
                               moveUp: onMove.map { m in { m(IndexSet(integer: index), index - 1) } },
                               moveDown: onMove.map { m in { m(IndexSet(integer: index), index + 2) } },
                               canMoveUp: index > 0, canMoveDown: index < filtered.count - 1)
                        }
                    }
                    .onMove(perform: onMove)
                    if totalCount > items.count {
                        Text("전체 \(totalCount)곡 중 \(items.count)곡만 표시합니다.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .listStyle(.plain)
                .bottomClearance()   // 미니플레이어에 마지막 항목이 가려지지 않게 하단 여유
                // 현재 곡이 보이도록 스크롤
                .onAppear {
                    if let id = cid { proxy.scrollTo(id, anchor: .center) }
                }
                .refreshableIf(onRefresh)
                .sheet(item: $pickerSong) { song in
                    PlaylistPickerSheet(app: app, song: song)
                }
                .overlay(alignment: .trailing) {
                    if !letters.isEmpty {
                        IndexBar(letters: letters.map { $0.letter }) { i in
                            proxy.scrollTo(letters[i].firstID, anchor: .top)
                        }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if let cid, items.count > 30 {
                        Button { withAnimation { proxy.scrollTo(cid, anchor: .center) } } label: {
                            Image(systemName: "scope")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 38, height: 38)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("현재 곡으로 이동")
                        .padding(.trailing, letters.isEmpty ? 14 : 30)
                        .padding(.bottom, 76)
                    }
                }
            }
        }
    }
}

/// 입력(목록·검색어·현재 곡·강조색)이 같으면 body 를 다시 계산하지 않는다. 호출부에서 `.equatable()` 로 쓴다.
extension TrackList: Equatable {
    static func == (l: TrackList, r: TrackList) -> Bool {
        l.items == r.items && l.searchText == r.searchText && l.showNumbers == r.showNumbers
            && l.totalCount == r.totalCount && l.showIndex == r.showIndex
            && l.currentTrack == r.currentTrack && l.accent == r.accent && l.favoritesRevision == r.favoritesRevision
            && (l.onMove == nil) == (r.onMove == nil)
    }
}

/// 플레이리스트/앨범 헤더: 제목 + 재생/셔플 버튼
private struct CollectionHeader: View {
    @ObservedObject var app: AppModel
    let title: String
    let subtitle: String?
    let enabled: Bool
    /// true 면 왼쪽에 앨범아트를 항상 표시(앨범 탭)
    var showsArt: Bool = false
    /// 재생 중에 이미 받아 둔 현재 곡 앨범아트(JPEG)
    var artJPEG: Data? = nil
    /// 앨범아트를 탭하면 호출(크게 보기)
    var onTapArt: (() -> Void)? = nil
    let onPlay: (_ shuffle: Bool) -> Void

    @State private var artImage: UIImage?

    var body: some View {
        Group {
            if showsArt {
                HStack(alignment: .center, spacing: 14) {
                    artView
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.headline)
                            .lineLimit(2)
                        if let s = subtitle, !s.isEmpty {
                            Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        HStack(spacing: 8) {
                            button("재생", icon: "play.fill", shuffle: false)
                            button("셔플", icon: "shuffle", shuffle: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)
            } else {
                VStack(spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    if let s = subtitle, !s.isEmpty {
                        Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    HStack(spacing: 12) {
                        button("재생", icon: "play.fill", shuffle: false)
                        button("셔플", icon: "shuffle", shuffle: true)
                    }
                    .padding(.top, 8)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        // 아트 데이터가 바뀔 때만 백그라운드에서 한 번 디코드
        .task(id: artJPEG) {
            let data = artJPEG
            artImage = await Task.detached(priority: .userInitiated) {
                data.flatMap { UIImage(data: $0) }
            }.value
        }
    }

    private var artView: some View {
        Group {
            if let artImage {
                Image(uiImage: artImage).resizable().scaledToFill()
            } else {
                Color.white.opacity(0.06)
                    .overlay(Image(systemName: "music.note")
                        .font(.system(size: 32, weight: .thin))
                        .foregroundStyle(.secondary))
            }
        }
        .frame(width: 120, height: 120)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.1), lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { onTapArt?() }
        .accessibilityLabel("앨범아트 크게 보기")
        .accessibilityAddTraits(.isButton)
    }

    private func button(_ title: String, icon: String, shuffle: Bool) -> some View {
        Button { onPlay(shuffle) } label: {
            Label(title, systemImage: icon)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .foregroundStyle(app.accent)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}

/// 앨범아트 크게 보기. 카탈로그 고해상도 이미지가 있으면 받아서 보여주고, 그동안/없으면 현재 곡 아트를 표시.
private struct AlbumArtSheet: View {
    let title: String
    let subtitle: String?
    let artworkURL: URL?
    let fallbackJPEG: Data?

    @Environment(\.dismiss) private var dismiss
    @State private var fallback: UIImage?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                Spacer(minLength: 0)
                artwork
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.6), radius: 20, y: 8)
                    .padding(.horizontal, 20)
                VStack(spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    if let s = subtitle, !s.isEmpty {
                        Text(s).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 24)
                Spacer(minLength: 0)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 28))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
            }
            .padding(16)
            .accessibilityLabel("닫기")
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .preferredColorScheme(.dark)
        .task {
            let data = fallbackJPEG
            fallback = await Task.detached { data.flatMap { UIImage(data: $0) } }.value
        }
    }

    @ViewBuilder private var artwork: some View {
        if let artworkURL {
            AsyncImage(url: artworkURL) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFit()
                } else {
                    fallbackView
                }
            }
        } else {
            fallbackView
        }
    }

    @ViewBuilder private var fallbackView: some View {
        if let fallback {
            Image(uiImage: fallback).resizable().scaledToFit()
        } else {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.white.opacity(0.06))
                .aspectRatio(1, contentMode: .fit)
                .overlay(Image(systemName: "music.note").font(.system(size: 60, weight: .thin))
                    .foregroundStyle(.secondary))
        }
    }
}

/// 전체 앨범(카탈로그) 수록곡을 현재 앨범 목록 자리에서 보여주고, 탭하면 재생한다.
private struct FullAlbumInlineList: View {
    let app: AppModel
    let tracks: [CatalogArtworkFetcher.AlbumTrack]?
    let loading: Bool
    let currentTitle: String
    var accent: Color = .white
    var canPlay: Bool = false
    /// 곡마다 보관함에 있는지 (알 수 없으면 nil). 없는 곡은 클라우드 아이콘으로 표시한다.
    var inLibrary: [Bool]? = nil
    /// 이 앨범의 아티스트(곡 항목에 실어 '다음에 재생' 대기열에 이름이 표시되게)
    var artist: String? = nil
    var onPlay: (CatalogArtworkFetcher.AlbumTrack) -> Void = { _ in }
    /// 길게 누르기 메뉴의 "플레이리스트에 추가"로 고른 곡
    @State private var pickerSong: LibraryItem?


    /// 이 곡부터 끝까지(보관함에 ID 가 있는 곡만)
    private func entriesFromHere(_ idx: Int) -> [QueueEntry] {
        (tracks ?? []).dropFirst(idx).compactMap { t in
            t.storeID.map { app.queueEntry(LibraryItem(id: "store:" + $0, title: t.title, subtitle: artist)) }
        }
    }

    var body: some View {
        if loading && tracks == nil {
            VStack(spacing: 10) {
                ProgressView()
                Text("전체 앨범을 불러오는 중…").font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let tracks, !tracks.isEmpty {
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { idx, tr in
                        let cur = tr.title.lowercased() == currentTitle.lowercased()
                        let playable = canPlay && tr.storeID != nil
                        // 카탈로그 곡은 store ID 로 대기열 추가·플레이리스트 추가를 한다(보관함 곡 목록과 같은 동작)
                        let item = tr.storeID.map { LibraryItem(id: "store:" + $0, title: tr.title, subtitle: artist) }
                        HStack(spacing: 0) {
                        // 맨 앞: 즐겨찾기 켜짐/꺼짐 (눌러서 토글). 곡 ID 가 없으면 자리만 둔다
                        if let item {
                            FavoriteStar(app: app, item: item, on: app.isFavorite(item: item))
                        } else {
                            Color.clear.frame(width: 20, height: 44)
                        }
                        Button {
                            Haptics.light()
                            guard playable else { return }
                            if let item { app.playNow(item, fromHere: { onPlay(tr) }) } else { onPlay(tr) }
                        } label: {
                            HStack(spacing: 12) {
                                // 앨범아트: 같은 앨범의 곡은 아트가 같으므로 첫 곡 ID 로 한 번만 조회해 모두 쓴다
                                CatalogThumb(storeID: tracks.first(where: { $0.storeID != nil })?.storeID ?? "", store: app.catalogArt)
                                    .overlay {
                                        if cur {
                                            RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.5))
                                                .overlay(Image(systemName: "speaker.wave.2.fill").font(.system(size: 14)).foregroundStyle(accent))
                                        }
                                    }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tr.title)
                                        .font(.callout.weight(cur ? .semibold : .regular))
                                        .foregroundStyle(cur ? accent : .white)
                                        .lineLimit(1)
                                    if let artist, !artist.isEmpty {
                                        Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                if let flags = inLibrary, idx < flags.count, !flags[idx] {
                                    Image(systemName: "icloud").font(.caption2).foregroundStyle(.tertiary)
                                        .accessibilityLabel("보관함에 없는 곡")
                                }
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!playable)
                            if let item { TrackMenu(app: app, item: item, onPlayFromHere: { if playable { onPlay(tr) } }, fromHere: { entriesFromHere(idx) }) }
                        }
                        .id(idx)
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if let item {
                                Button {
                                    app.enqueue(itemID: item.id, title: item.title, artist: item.artistName, storeID: item.storeID, next: true)
                                } label: { Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
                                    .tint(.blue)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if let item {
                                Button {
                                    app.enqueue(itemID: item.id, title: item.title, artist: item.artistName, storeID: item.storeID, next: false)
                                } label: { Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
                                    .tint(.orange)
                            }
                        }
                        .contextMenu {
                            if let item {
                                TrackActions(app: app, item: item, onAddToPlaylist: {
                                    app.requestLibrary(.playlistTree)
                                    pickerSong = item
                                }, onPlayFromHere: { if playable { onPlay(tr) } }, fromHere: { entriesFromHere(idx) })
                            }
                        }
                    }
                    Text((canPlay ? "전체 \(tracks.count)곡 · 탭해서 재생" : "전체 \(tracks.count)곡")
                         + ((inLibrary?.contains(false) ?? false) ? " · ☁︎ 표시는 보관함에 없는 곡" : ""))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                .listStyle(.plain)
                .bottomClearance()   // 미니플레이어에 마지막 항목이 가려지지 않게 하단 여유
                .sheet(item: $pickerSong) { song in
                    PlaylistPickerSheet(app: app, song: song)
                }
                .onAppear {
                    if let i = tracks.firstIndex(where: { $0.title.lowercased() == currentTitle.lowercased() }) {
                        proxy.scrollTo(i, anchor: .center)
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "square.stack").font(.system(size: 36, weight: .thin)).foregroundStyle(.secondary)
                Text("앨범 정보를 찾지 못했습니다.").font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}


private struct HostBannerVisibleKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// 화면 위에 "연결 끊김/본체 선택/PIN" 띠가 떠 있는지. 목록들이 첫 줄을 그만큼 내린다(`bottomClearance` 가 읽는다).
    var hostBannerVisible: Bool {
        get { self[HostBannerVisibleKey.self] }
        set { self[HostBannerVisibleKey.self] = newValue }
    }
}

/// 연결 띠를 띄우고, 그 사실을 아래 화면들에 알린다.
private struct HostBanner: ViewModifier {
    @ObservedObject var fw: FWPlayerClient
    func body(content: Content) -> some View {
        content
            .environment(\.hostBannerVisible, !LocalLoopback.isOn && !fw.isConnected)
            .overlay(alignment: .top) {
                // 내비게이션 바(뒤로 가기·안테나 버튼이 있는 줄) 아래에 띄워 버튼을 가리지 않는다
                HostPINPrompt(fw: fw).padding(.top, 58)
            }
    }
}

/// 리모트 역할: 본체가 PIN 을 요구하면(PIN 이 바뀌었거나 처음 연결) 어느 탭에서든 맨 위에 "PIN 입력" 띠가 뜨고,
/// 누르거나 자동으로 입력창이 열린다. 입력한 PIN 은 Apple Music 연결 코드로도 쓰인다(FWPlayerClient.onAuthenticated).
private struct HostPINPrompt: View {
    @ObservedObject var fw: FWPlayerClient
    @State private var show = false
    @State private var pin = ""
    @State private var showHostPicker = false

    private var needs: Bool { !LocalLoopback.isOn && (fw.needsPINEntry || fw.status == .awaitingPIN) }
    /// 본체가 둘 이상 보이는데 아직 어느 것에도 연결되지 않았다
    private var needsHostChoice: Bool {
        guard !LocalLoopback.isOn, !fw.isConnected, !needs else { return false }   // PIN 이 필요한 상태면 PIN 띠가 먼저다
        // 둘 이상 보이거나, 쓰던 본체는 안 보이고 다른 본체만 보일 때(자동으로 갈아타지 않으므로 직접 고르게 한다)
        return fw.players.count > 1 || fw.otherHostOnly != nil
    }

    var body: some View {
        // Group 이 아니라 VStack: Group 에 붙인 창·onAppear 는 안의 띠가 바뀔 때마다 새로 붙어, 선택 창이 되풀이해 열렸다
        VStack(spacing: 0) {
            if needsHostChoice {
                Button { showHostPicker = true } label: {
                    Label(fw.players.count > 1 ? "본체 \(fw.players.count)대 발견 — 눌러서 선택" : "\(fw.players.first?.name ?? "본체") 발견 — 눌러서 연결", systemImage: "externaldrive.connected.to.line.below")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Capsule().fill(Color.orange.opacity(0.9)))
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            } else if needs {
                Button { pin = ""; show = true } label: {
                    Label("\(fw.playerName ?? "본체") PIN 이 필요합니다 — 눌러서 입력", systemImage: "key.fill")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Capsule().fill(Color.orange.opacity(0.9)))
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            } else if !LocalLoopback.isOn, !fw.isConnected {
                Button { fw.rescan() } label: {
                    Label(fw.playerName != nil ? "본체와 연결이 끊김 · 본체 재생은 계속됨 · 눌러서 다시 찾기" : "AllPlayer 연결 안 됨 · 눌러서 다시 찾기", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Capsule().fill(.ultraThinMaterial))
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
        }
        .confirmationDialog("연결할 본체를 고르세요", isPresented: $showHostPicker, titleVisibility: .visible) {
            ForEach(fw.players) { p in
                Button(p.name + (p.name == fw.lastPlayerName ? " (마지막에 연결)" : "")) { fw.connect(to: p) }
            }
            Button("취소", role: .cancel) {}
        }
        // 선택 창은 띠를 눌렀을 때만 연다(저절로 열지 않는다). 연결되면 열려 있던 창은 닫는다
        .onChange(of: fw.isConnected) { _, now in if now { showHostPicker = false } }
        .onChange(of: needs) { _, now in if now { pin = ""; show = true } }
        .onAppear { if needs { pin = ""; show = true } }
        .alert("본체 PIN", isPresented: $show) {
            TextField("4자리 PIN", text: $pin).keyboardType(.numberPad)
            Button("연결") { fw.authenticate(with: pin.trimmingCharacters(in: .whitespaces)) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("\(fw.playerName ?? "본체")의 설정 ▸ 역할에 있는 PIN 을 입력하세요." + (fw.authError.map { "\n" + $0 } ?? ""))
        }
    }
}
