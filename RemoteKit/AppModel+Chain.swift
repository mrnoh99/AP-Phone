import SwiftUI

/// '이어서 재생 예정' 항목: 지금 재생 중인 엔진과 다른 엔진의 곡. 사용자는 곡이 어디서 오는지 구분하지 않고
/// 그냥 대기열에 더하고 뺀다. 이 목록은 이 폰가 소유한다 — 현재 대기열이 끝나면 이 폰가 알아서 다른 엔진으로
/// 이어 재생한다(곡 사이는 끊긴다). 리모컨은 이 폰가 보내는 목록을 보여 주고 편집 명령만 보낸다.
struct PendingItem: Identifiable {
    var id: String = UUID().uuidString   // 이 폰가 정한 항목 id(보내기 전에는 임시 값)
    var file: FWRemoteQueueTrack?   // 외장하드 파일 곡
    var entry: QueueEntry?          // Apple Music 곡
    var fallback: QueueEntry?       // 파일 곡이 열리지 않을 때 대신 재생할 Apple Music 곡

    init(file: FWRemoteQueueTrack) { self.file = file }
    init(entry: QueueEntry) { self.entry = entry }
    init(item: FWRemoteChainItem) {
        id = item.id
        file = item.file
        entry = item.music.map { QueueEntry(id: $0.id, title: $0.title, artist: $0.artist, storeID: $0.storeID) }
    }

    var title: String { file?.title ?? entry?.title ?? "" }
    var subtitle: String? { entry?.artist }

    /// 이 폰로 보내는 모양(id 는 이 폰가 새로 정한다)
    var wire: FWRemoteChainItem {
        if let f = file {
            return FWRemoteChainItem(file: f, fallback: fallback.map {
                FWRemoteChainMusic(id: $0.id, title: $0.title, artist: $0.artist, storeID: $0.storeID)
            })
        }
        let e = entry ?? QueueEntry(id: "", title: "")
        return FWRemoteChainItem(music: FWRemoteChainMusic(id: e.id, title: e.title, artist: e.artist, storeID: e.storeID))
    }
}

extension AppModel {
    /// 지금 Apple Music 이 소리를 내고 있는가
    var appleMusicIsPlayingNow: Bool { activeEngine == .appleMusic && nowPlaying?.isPlaying == true }
    /// 지금 파일 재생이 소리를 내고 있는가
    var filesArePlayingNow: Bool { activeEngine == .files && fw.state?.isPlaying == true }

    /// 이어서 재생 예정에 더한다. next(다음에 재생)면 지금 곡 바로 다음, 아니면 맨 뒤.
    /// 어디에 어떻게 끼워 넣을지(남은 곡을 옮기는 일 포함)는 이 폰가 정한다.
    func addPending(_ items: [PendingItem], next: Bool, label: String) {
        guard !items.isEmpty else { return }
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다")
            return
        }
        fw.chainAdd(items.map(\.wire), placement: next ? "next" : "later")
        showToast((next ? "다음에 재생: " : "대기열에 추가: ") + label)
        Haptics.success()
    }

    /// 예정 곡을 탭/메뉴로 바로 재생한다. fromHere 면 이 곡부터(같은 엔진 곡이 이어지는 구간, 앞쪽은 건너뜀), 아니면 이 곡 하나만.
    func playPending(at index: Int, fromHere: Bool) {
        guard pendingChain.indices.contains(index) else { return }
        fw.chainPlay(id: pendingChain[index].id, fromHere: fromHere)
        withAnimation { showNowPlaying = true }
    }

    /// 예정 곡을 현재 대기열의 '다음에 재생' 자리로 옮긴다(지우고 바로 다음으로 다시 추가). 어느 자리에 넣을지는 이 폰가 정한다.
    func promotePending(at index: Int) {
        guard pendingChain.indices.contains(index) else { return }
        guard fw.isConnected else {
            showToast("⚠️ 이 앱의 플레이어와 연결되어 있지 않습니다")
            return
        }
        let item = pendingChain[index]
        fw.chainRemove([item.id])
        fw.chainAdd([item.wire], placement: "next")
        showToast("현재 대기열 다음으로 옮김: " + item.title)
        Haptics.success()
    }

    func removePending(at offsets: IndexSet) {
        removePending(ids: Set(offsets.compactMap { pendingChain.indices.contains($0) ? pendingChain[$0].id : nil }))
    }

    /// 선택 삭제용: 이 id 의 예정 곡들을 지운다.
    func removePending(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        fw.chainRemove(Array(ids))
    }

    /// 선택 화면용 '이어서 재생 예정' 구역(없으면 nil)
    var pendingSelectSection: QueueSelectSection? {
        guard !pendingChain.isEmpty else { return nil }
        return QueueSelectSection(id: "pending", title: "이어서 재생 예정 (\(pendingChain.count)곡)",
                                  items: pendingChain.map { QueueSelectItem(id: "p-\($0.id)", title: $0.title, subtitle: $0.subtitle) })
    }

    /// 예정 곡 하나를 다른 자리로 옮긴다(to 는 옮긴 뒤의 번호).
    func movePending(from index: Int, to target: Int) {
        guard pendingChain.indices.contains(index) else { return }
        let to = min(max(target, 0), pendingChain.count - 1)
        guard to != index else { return }
        Haptics.selection()
        fw.chainMove(id: pendingChain[index].id, toIndex: to)
    }

    func clearPending() {
        fw.chainClear()
    }
}

/// 끌고 있는 '이어서 재생 예정' 행(번호)과 세로 이동량
private struct PendingDragInfo: Equatable {
    var index: Int
    var y: CGFloat
}

private struct PendingRowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 대기열 화면 맨 끝: '이어서 재생 예정' 구역. 행 모양과 메뉴는 파일·Apple Music 대기열 행과 같다:
/// ☆ · 앨범아트 · 제목 · ⋯ 메뉴 · ≡(끌어서 순서 변경).
struct PendingChainSection: View {
    @ObservedObject var app: AppModel
    @State private var drag: PendingDragInfo?
    @State private var rowHeight: CGFloat = 56

    private func target(from: Int, translation: CGFloat) -> Int {
        let steps = Int((translation / max(rowHeight, 40)).rounded())
        return min(max(from + steps, 0), app.pendingChain.count - 1)
    }

    var body: some View {
        if !app.pendingChain.isEmpty {
            Section {
                ForEach(Array(app.pendingChain.enumerated()), id: \.element.id) { index, item in
                    PendingRow(app: app, fw: app.fw, item: item, index: index, count: app.pendingChain.count,
                               dragging: drag?.index == index,
                               onDrag: { y in
                                   if drag == nil { app.queueDragActive = true }
                                   drag = PendingDragInfo(index: index, y: y)
                               },
                               onDrop: { y in
                                   let to = target(from: index, translation: y)
                                   drag = nil
                                   app.queueDragActive = false
                                   app.movePending(from: index, to: to)
                               })
                    .background(GeometryReader { g in Color.clear.preference(key: PendingRowHeightKey.self, value: g.size.height) })
                    // 끄는 동안: 끌고 있는 행은 손가락을 따라가고, 놓을 자리에 선을 그린다
                    .offset(y: drag.map { $0.index == index ? $0.y : 0 } ?? 0)
                    .zIndex(drag?.index == index ? 1 : 0)
                    .background(drag?.index == index ? Color.white.opacity(0.10) : Color.clear)
                    .overlay(alignment: (drag.map { index <= $0.index } ?? true) ? .top : .bottom) {
                        if let d = drag, d.index != index, target(from: d.index, translation: d.y) == index {
                            Rectangle().fill(app.themeAccent).frame(height: 2)
                        }
                    }
                }
                .onDelete { app.removePending(at: $0) }
            } header: {
                HStack {
                    Text("이어서 재생 예정 (\(app.pendingChain.count)곡)")
                    Spacer()
                    Button("모두 지우기", role: .destructive) { app.clearPending() }
                        .font(.caption)
                }
            }
            .onPreferenceChange(PendingRowHeightKey.self) { if $0 > 0 { rowHeight = $0 } }
        }
    }
}

private struct PendingRow: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let item: PendingItem
    let index: Int
    let count: Int
    let dragging: Bool
    let onDrag: (CGFloat) -> Void
    let onDrop: (CGFloat) -> Void

    @State private var pickerSong: LibraryItem?
    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""

    private var song: LibraryItem? {
        item.entry.map { LibraryItem(id: $0.id, title: $0.title, subtitle: $0.artist, storeID: $0.storeID) }
    }

    private var leading: LibraryRow.Leading {
        if let f = item.file { return fw.thumbByTrack[FWPlayerClient.thumbID(f)].map { .art($0) } ?? .icon("music.note") }
        if let e = item.entry, e.id.hasPrefix(QueueLogic.storePrefix) {
            return .catalog(storeID: String(e.id.dropFirst(QueueLogic.storePrefix.count)), store: app.catalogArt)
        }
        if let e = item.entry { return .thumb(id: e.id, store: app.thumbs, placeholder: "music.note") }
        return .icon("music.note")
    }

    var body: some View {
        HStack(spacing: 0) {
            if let f = item.file {
                FileStar(fw: fw, track: f)
            } else if let song {
                FavoriteStar(app: app, item: song, on: app.isFavorite(item: song))
            }
            Button {
                Haptics.light()
                app.playPending(at: index, fromHere: true)
            } label: {
                LibraryRow(title: item.title, subtitle: item.subtitle, leading: leading)
            }
            .buttonStyle(.plain)
            menu
            Image(systemName: "line.3.horizontal")
                .font(.body)
                .foregroundStyle(dragging ? app.themeAccent : Color.secondary)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { onDrag($0.translation.height) }
                        .onEnded { onDrop($0.translation.height) }
                )
                .accessibilityLabel("순서 이동")
        }
        .onAppear { if let f = item.file { fw.requestThumbnail(for: f) } }
        .sheet(item: $pickerSong) { PlaylistPickerSheet(app: app, song: $0) }
        .alert("새 플레이리스트", isPresented: $showNewPlaylist) {
            TextField("이름", text: $newPlaylistName)
            Button("만들기") {
                if let f = item.file { app.createFilesPlaylist(name: newPlaylistName, tracks: [f]) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("AllPlayer 에 새 플레이리스트를 만들고 이 곡을 넣습니다.")
        }
    }

    /// 파일·Apple Music 대기열 행과 같은 순서의 ⋯ 메뉴
    private var menu: some View {
        Menu {
            Button { app.playPending(at: index, fromHere: false) } label: {
                Label("지금 재생", systemImage: "play.fill")
            }
            Button { app.playPending(at: index, fromHere: true) } label: {
                Label("여기부터 재생", systemImage: "play.circle")
            }
            Button { app.promotePending(at: index) } label: {
                Label("현재 대기열 다음으로", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            if let f = item.file {
                Menu {
                    Button {
                        newPlaylistName = ""
                        showNewPlaylist = true
                    } label: { Label("새 플레이리스트…", systemImage: "plus") }
                    let lists = fw.library?.playlists ?? []
                    if !lists.isEmpty { Divider() }
                    ForEach(lists) { list in
                        Button(list.name) { app.addFilesToPlaylist(list, tracks: [f]) }
                    }
                } label: { Label("플레이리스트에 추가", systemImage: "music.note.list") }
                .disabled(!fw.isConnected)
            } else if let song {
                Button {
                    app.requestLibrary(.playlistTree)
                    pickerSong = song
                } label: { Label("플레이리스트에 추가", systemImage: "text.badge.plus") }
            }
            Divider()
            Button { app.movePending(from: index, to: 0) } label: { Label("맨 위로", systemImage: "arrow.up.to.line") }
                .disabled(index == 0)
            Button { app.movePending(from: index, to: index - 1) } label: { Label("위로 이동", systemImage: "arrow.up") }
                .disabled(index == 0)
            Button { app.movePending(from: index, to: index + 1) } label: { Label("아래로 이동", systemImage: "arrow.down") }
                .disabled(index >= count - 1)
            Button { app.movePending(from: index, to: count - 1) } label: { Label("맨 아래로", systemImage: "arrow.down.to.line") }
                .disabled(index >= count - 1)
            if let song, let sid = song.favoriteStoreID, !app.isFavorite(item: song) {
                Divider()
                Button { app.setFavorite(storeID: sid, loved: true, title: song.title) } label: {
                    Label("즐겨찾기에 추가", systemImage: "star")
                }
            }
            Divider()
            Button(role: .destructive) { app.removePending(at: IndexSet(integer: index)) } label: {
                Label("대기열에서 제거", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .accessibilityLabel("\(item.title) 메뉴")
        }
        .buttonStyle(.plain)
    }
}
