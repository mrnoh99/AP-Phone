import SwiftUI

// 재생 대기열 화면 · 곡 ⋯ 메뉴 · 플레이리스트 선택 시트 (MusicLibraryView.swift 에서 분리)

/// 재생 대기열 화면 (#5): 이 컬렉션의 수록곡을 큐처럼 보여주고 반복/셔플을 Apple Music 처럼 조작.
/// iOS 공개 API 로는 시스템 재생 큐를 읽을 수 없어, "재생될 곡 목록" 을 큐로 보여준다.
struct QueueView: View {
    @ObservedObject var app: AppModel
    let title: String
    let items: [LibraryItem]
    /// (곡 or nil=처음부터, 셔플) → 재생
    let onPlay: (LibraryItem?, Bool?) -> Void
    @Environment(\.dismiss) private var dismiss
    /// true 면 재생 화면 옆 패널로 끼워 넣은 것 — 곡을 골라도 화면을 닫지 않고 닫기 버튼도 숨긴다
    var embedded = false
    /// 이동 손잡이를 끄는 중인 곡과 세로 이동량, 행 높이(측정값)
    /// 길게 누른 메뉴에서 '플레이리스트에 추가'로 고른 곡
    @State private var pickerSong: LibraryItem?
    /// 전체 삭제 확인
    @State private var confirmClear = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    /// 플레이리스트로 저장 시트
    @State private var showSave = false
    /// 손잡이를 끄는 중인 행 번호와 세로 이동량. GestureState 라서 끌기가 끝나거나 취소되면(목록이 갱신돼 행이 다시 만들어진 경우 포함) 저절로 원래대로 돌아온다.
    @GestureState private var drag: QueueDragInfo?
    @State private var rowHeight: CGFloat = 56

    /// 끌어 옮긴 거리(translation)만큼 행을 건너 도착할 위치. 재생 중인 곡(맨 앞) 위로는 갈 수 없다.
    private func dragTarget(from: Int, translation: CGFloat) -> Int {
        let steps = Int((translation / max(rowHeight, 40)).rounded())
        return min(max(from + steps, 1), max(managedRows.count - 1, 1))
    }

    /// 대기열 항목의 앨범아트: 보관함 곡은 이 폰 썸네일, 스트리밍 곡은 곡 ID 로 받아 온 앨범아트
    private func leading(for e: QueueEntry) -> LibraryRow.Leading {
        e.id.hasPrefix(QueueLogic.storePrefix)
            ? .catalog(storeID: String(e.id.dropFirst(QueueLogic.storePrefix.count)), store: app.catalogArt)
            : .thumb(id: e.id, store: app.thumbs, placeholder: "music.note")
    }

    /// 이미 재생한 곡 행: ☆ · 앨범아트 · 제목/아티스트 · ⋯ (흐리게). 탭하면 그 곡을 지금 재생한다.
    @ViewBuilder private func historyRow(_ e: QueueEntry, index: Int) -> some View {
        let song = LibraryItem(id: e.id, title: e.title, subtitle: e.artist, storeID: e.storeID)
        HStack(spacing: 0) {
            FavoriteStar(app: app, item: song, on: app.isFavorite(item: song))
            Button {
                Haptics.light()
                app.playNow(song, fromHere: { app.playEntries([e]) })
            } label: {
                LibraryRow(title: e.title, subtitle: e.artist, leading: leading(for: e))
                    .opacity(0.6)
            }
            .buttonStyle(.plain)
            // 여기부터 재생: 이 곡부터 가장 최근에 들은 곡까지를 대기열 맨 앞에 넣는다
            TrackMenu(app: app, item: song, onPlayFromHere: { app.playFromHistory(at: index) },
                      fromHere: { Array(app.appQueueHistory[index...]) })
        }
    }

    /// 한 칸 위/아래로 이동(재생 중인 곡 = 맨 앞은 움직이지 않는다)
    private func moveRow(_ index: Int, by delta: Int) {
        var ids = managedRows.map(\.id)
        let to = index + delta
        guard index >= 1, to >= 1, to < ids.count else { return }
        Haptics.selection()
        ids.swapAt(index, to)
        app.editQueue(ids)
    }

    private func removeRow(_ index: Int) {
        var ids = managedRows.map(\.id)
        guard index >= 1, index < ids.count else { return }
        ids.remove(at: index)
        app.editQueue(ids)
    }

    /// 위로 끌 때는 도착 행의 위쪽에, 아래로 끌 때는 아래쪽에 선을 그린다
    private func dropLineAtTop(_ index: Int) -> Bool {
        guard let d = drag else { return true }
        return index <= d.index
    }

    private var shuffleOn: Bool { (app.nowPlaying?.shuffleMode ?? 0) != 0 }
    private var repeatMode: Int { app.nowPlaying?.repeatMode ?? 0 }
    private var repeatLabel: String {
        switch repeatMode { case 1: return "한 곡 반복"; case 2: return "전체 반복"; default: return "반복 안 함" }
    }
    private var repeatIcon: String { repeatMode == 1 ? "repeat.1" : "repeat" }

    /// 이 앱이 관리하는 대기열에서 '지금 곡부터' 남은 항목. 현재 곡을 못 찾으면 전체.
    private var managedRows: [QueueEntry] {
        // 현재 곡이 기록된 큐에 없으면(다른 곡을 재생 중) 낡은 큐 전체를 보여주지 않는다
        QueueLogic.upcoming(app.appQueue, cur: app.queueCurrent)
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 반복 / 셔플 토글 (현재 재생에 바로 적용)
                HStack(spacing: 12) {
                    toggle(title: repeatLabel, icon: repeatIcon, on: repeatMode != 0) {
                        app.toggleRemoteRepeat()
                    }
                    toggle(title: "셔플", icon: "shuffle", on: shuffleOn) {
                        app.toggleRemoteShuffle()
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)

                Button {
                    onPlay(nil, shuffleOn)
                    if !embedded { dismiss() }
                } label: {
                    Label(shuffleOn ? "셔플 재생" : "처음부터 재생",
                          systemImage: shuffleOn ? "shuffle" : "play.fill")
                        .font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(app.themeAccent.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
                .disabled(items.isEmpty)

                if selecting {
                    QueueSelectionPanel(sections: selectSections, selected: $selected, tint: app.themeAccent,
                                        onDelete: deleteSelected,
                                        onCancel: { selecting = false; selected = [] })
                } else if !managedRows.isEmpty || !app.appQueueHistory.isEmpty || !app.pendingChain.isEmpty || !app.playedFileTracks.isEmpty || app.fw.hasFileQueue {
                    ScrollViewReader { proxy in
                    List {
                        // 파일(외장하드)로 재생한 곡도 함께 보여 준다(앞쪽 = 더 오래된 곡)
                        if !app.playedFileTracks.isEmpty {
                            Section {
                                ForEach(Array(app.playedFileTracks.enumerated()), id: \.offset) { _, t in
                                    Button {
                                        if let q = FWMapping.queueTrack(from: t) { app.playFilesNow([q]) }
                                    } label: {
                                        LibraryRow(title: t.title, subtitle: t.artistLine ?? t.album, leading: .icon("externaldrive"))
                                            .opacity(0.55)
                                    }
                                    .buttonStyle(.plain)
                                }
                            } header: {
                                Text("재생한 곡 · 파일 (\(app.playedFileTracks.count)곡)")
                            }
                        }
                        // 이미 재생한 곡: 현재 곡 위에 오래된 것부터 보여 준다
                        if !app.appQueueHistory.isEmpty {
                            Section {
                                ForEach(Array(app.appQueueHistory.enumerated()), id: \.offset) { index, e in
                                    historyRow(e, index: index).id("h-\(index)")
                                }
                            } header: {
                                Text("재생한 곡 (\(app.appQueueHistory.count)곡)")
                            }
                        }
                        if !managedRows.isEmpty {
                        Section {
                            ForEach(Array(managedRows.enumerated()), id: \.offset) { index, e in
                                let song = LibraryItem(id: e.id, title: e.title, subtitle: e.artist, storeID: e.storeID)
                                let isCur = index == 0   // 재생 중인 곡은 항상 맨 앞 한 행(같은 곡이 뒤에 또 있어도 그 행은 재생 중이 아니다)
                                HStack(spacing: 0) {
                                    // Apple Music 편집 화면과 같은 구성: ☆ · 곡 · ⋯ 메뉴 · ∧∨ · ≡
                                    FavoriteStar(app: app, item: song, on: app.isFavorite(item: song))
                                    LibraryRow(title: e.title, subtitle: e.artist,
                                               leading: e.id.hasPrefix(QueueLogic.storePrefix)
                                                   ? .catalog(storeID: String(e.id.dropFirst(QueueLogic.storePrefix.count)), store: app.catalogArt)
                                                   : .thumb(id: e.id, store: app.thumbs, placeholder: "music.note"),
                                               highlight: isCur ? app.themeAccent : nil,
                                               playing: isCur)
                                    TrackMenu(app: app, item: song, onPlayFromHere: {
                                        // 대기열 안에서 이 곡부터 끝까지만 남겨 재생
                                        app.playEntries(Array(managedRows[index...]))
                                    }, fromHere: { Array(managedRows[index...]) }, moveUp: isCur ? nil : { moveRow(index, by: -1) },
                                       moveDown: isCur ? nil : { moveRow(index, by: 1) },
                                       canMoveUp: index > 1, canMoveDown: index < managedRows.count - 1,
                                       onRemove: isCur ? nil : { removeRow(index) })
                                    .foregroundStyle(app.themeAccent)
                                    // 이동 손잡이(≡): 위아래로 끌어 순서를 바꾼다. 재생 중인 곡은 옮기지 않는다.
                                    if !isCur {
                                        Image(systemName: "line.3.horizontal")
                                            .font(.body)
                                            .foregroundStyle(drag?.index == index ? app.themeAccent : Color.secondary)
                                            .frame(width: 48, height: 48)
                                            .contentShape(Rectangle())
                                            .gesture(
                                                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                                                    .updating($drag) { v, state, _ in
                                                        state = QueueDragInfo(index: index, y: v.translation.height)
                                                    }
                                                    .onEnded { v in
                                                        let to = dragTarget(from: index, translation: v.translation.height)
                                                        guard to != index else { return }
                                                        var ids = managedRows.map(\.id)
                                                        ids.insert(ids.remove(at: index), at: to)
                                                        app.editQueue(ids)
                                                    }
                                            )
                                            .accessibilityLabel("순서 이동")
                                    } else {
                                        Color.clear.frame(width: 48, height: 48)   // 재생 중인 행도 ⋯ 위치가 같게 자리를 둔다
                                    }
                                }
                                .background(GeometryReader { g in Color.clear.preference(key: QueueRowHeightKey.self, value: g.size.height) })
                                // 끄는 동안: 끌고 있는 행은 손가락을 따라가고, 놓을 자리에 선을 그린다
                                .offset(y: drag.map { $0.index == index ? $0.y : 0 } ?? 0)
                                .zIndex(drag?.index == index ? 1 : 0)
                                .background(drag?.index == index ? Color.white.opacity(0.10) : Color.clear)
                                .id("q-\(index)")
                                .overlay(alignment: dropLineAtTop(index) ? .top : .bottom) {
                                    if let d = drag, dragTarget(from: d.index, translation: d.y) == index, d.index != index {
                                        Rectangle().fill(app.themeAccent).frame(height: 2)
                                    }
                                }
                                .deleteDisabled(isCur)   // 재생 중인 곡은 지우지 않는다
                                .contextMenu {
                                    let song = LibraryItem(id: e.id, title: e.title, subtitle: e.artist)
                                    TrackActions(app: app, item: song, onAddToPlaylist: {
                                        app.requestLibrary(.playlistTree)
                                        pickerSong = song
                                    }, onPlayFromHere: {
                                        // 대기열 안에서 이 곡부터 끝까지만 남겨 재생
                                        app.playEntries(Array(managedRows[index...]))
                                    }, fromHere: { Array(managedRows[index...]) }, moveUp: isCur ? nil : { moveRow(index, by: -1) },
                                       moveDown: isCur ? nil : { moveRow(index, by: 1) },
                                       canMoveUp: index > 1, canMoveDown: index < managedRows.count - 1,
                                       onRemove: isCur ? nil : { removeRow(index) })
                                }
                            }
                            .onDelete { offsets in
                                var ids = managedRows.map(\.id)
                                ids.remove(atOffsets: offsets)
                                app.editQueue(ids)
                            }
                        } header: {
                            Text("재생 대기열 (\(managedRows.count)곡)")
                        }
                        }   // if !managedRows.isEmpty
                        FilesQueueSection(app: app, fw: app.fw)
                        PendingChainSection(app: app)
                    }
                    .listStyle(.plain)
                    .scrollDisabled(drag != nil || app.queueDragActive)   // 끄는 동안 목록이 같이 스크롤되지 않게
                    .onPreferenceChange(QueueRowHeightKey.self) { if $0 > 0 { rowHeight = $0 } }
                    .onAppear {
                        // 재생한 곡이 위에 있어도 열 때는 재생 중인 곡이 보이게 한다
                        guard !app.appQueueHistory.isEmpty, !managedRows.isEmpty else { return }
                        DispatchQueue.main.async { proxy.scrollTo("q-0", anchor: .top) }
                    }
                    }   // ScrollViewReader
                } else if items.isEmpty {
                    LibraryPlaceholder(icon: "music.note.list",
                                       text: "표시할 대기열이 없습니다. 이 앱에서 재생을 시작하거나 '다음에 재생'을 추가하면 여기에 나옵니다. (Music 앱에서 직접 재생한 곡의 대기열은 볼 수 없습니다.)")
                } else {
                    List {
                        Section("다음 재생 (\(items.count)곡)") {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                HStack(spacing: 0) {
                                    FavoriteStar(app: app, item: item, on: app.isFavorite(item: item))
                                    Button {
                                        onPlay(item, shuffleOn)
                                        if !embedded { dismiss() }
                                    } label: {
                                        LibraryRow(title: item.title, subtitle: item.subtitle,
                                                   duration: item.duration,
                                                   leading: .thumb(id: item.id, store: app.thumbs, placeholder: "music.note"))
                                    }
                                    .buttonStyle(.plain)
                                    TrackMenu(app: app, item: item, onPlayFromHere: {
                                        onPlay(item, shuffleOn)
                                        if !embedded { dismiss() }
                                    }, fromHere: { items[index...].map { app.queueEntry($0) } })
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if managedRows.count > 1 || !app.pendingChain.isEmpty {
                        Button(selecting ? "선택 끝" : "선택") { selecting.toggle(); selected = [] }
                    }
                    if !embedded { Button("닫기") { dismiss() } }
                }
                if !managedRows.isEmpty || !app.appQueueHistory.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button { showSave = true } label: {
                                Label("플레이리스트로 저장…", systemImage: "text.badge.plus")
                            }
                            if managedRows.count > 1 || !app.appQueueHistory.isEmpty {
                                Button(role: .destructive) { confirmClear = true } label: {
                                    Label("모두 지우기", systemImage: "trash")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
            .confirmationDialog("재생한 \(app.appQueueHistory.count)곡과 대기 중인 \(max(managedRows.count - 1, 0))곡, 이어서 재생 예정 \(app.pendingChain.count)곡을 모두 지울까요? (재생 중인 곡은 남습니다)",
                                isPresented: $confirmClear, titleVisibility: .visible) {
                Button("모두 지우기", role: .destructive) {
                    app.clearQueue()
                    app.clearPending()
                    app.showToast("재생한 곡과 대기열을 모두 지웠습니다. 지금 곡이 끝나면 재생이 멈춥니다")
                }
                Button("취소", role: .cancel) {}
            }
            .onAppear { app.sendCommand(.requestQueue) }
            .sheet(isPresented: $showSave) {
                SaveQueueSheet(app: app, queueCount: managedRows.count, historyCount: app.appQueueHistory.count)
            }
            .sheet(item: $pickerSong) { song in
                PlaylistPickerSheet(app: app, song: song)
            }
        }
        .presentationDetents([.large])
    }

    // MARK: 여러 곡 선택 삭제

    private var selectSections: [QueueSelectSection] {
        var out: [QueueSelectSection] = []
        // 맨 앞(0번)은 지금 재생 중인 곡이라 고르지 못한다
        if managedRows.count > 1 {
            out.append(QueueSelectSection(id: "upcoming", title: "재생 대기열 (\(managedRows.count - 1)곡)",
                items: managedRows.enumerated().dropFirst().map { QueueSelectItem(id: "q-\($0.offset)", title: $0.element.title, subtitle: $0.element.artist) }))
        }
        if let p = app.pendingSelectSection { out.append(p) }
        return out
    }

    private func deleteSelected() {
        let drop = Set(selected.compactMap { $0.hasPrefix("q-") ? Int($0.dropFirst(2)) : nil }.filter { $0 >= 1 })
        if !drop.isEmpty {
            let keep = managedRows.enumerated().filter { !drop.contains($0.offset) }.map(\.element.id)
            app.editQueue(keep)
        }
        let pids = Set(selected.compactMap { $0.hasPrefix("p-") ? String($0.dropFirst(2)) : nil })
        app.removePending(ids: pids)
        app.showToast("\(drop.count + pids.count)곡을 대기열에서 뺐습니다")
        Haptics.success()
        selected = []
        selecting = false
    }

    private func toggle(title: String, icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title).font(.footnote.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background((on ? app.themeAccent.opacity(0.9) : Color.white.opacity(0.08)),
                        in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(on ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

/// 곡 행 오른쪽의 ⋯ 메뉴 (Apple Music 처럼): 재생 큐에 추가 / 플레이리스트에 추가 / 앨범으로 이동
/// 이 폰·Mac 대기열 화면처럼, Apple Music 재생 중에도 파일(외장하드) 대기열을 함께 보여 준다.
/// 이 폰가 파일 곡을 일시정지로 남겨 두고 있으면(Apple Music 으로 넘어온 경우) 그 곡이 맨 위에 흐리게 나온다.
struct FilesQueueSection: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient

    private var queue: [FWRemoteTrack] { fw.state?.queue ?? [] }
    private var cur: Int {
        guard let i = fw.state?.currentIndex, queue.indices.contains(i) else { return 0 }
        return i
    }

    var body: some View {
        if !queue.isEmpty {
            Section {
                ForEach(cur..<queue.count, id: \.self) { i in
                    let t = queue[i]
                    let isCur = i == cur
                    Button {
                        Haptics.light()
                        fw.playIndex(i)
                    } label: {
                        LibraryRow(title: t.title, subtitle: t.artistLine ?? t.album, duration: t.duration,
                                   leading: .icon("externaldrive"),
                                   highlight: isCur && app.activeEngine == .files ? app.themeAccent : nil,
                                   playing: isCur && app.activeEngine == .files)
                            .opacity(isCur && app.activeEngine != .files ? 0.6 : 1)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("파일 대기열 (\(queue.count - cur)곡)")
            }
        }
    }
}

extension FWPlayerClient {
    /// 이 폰 파일 대기열에 곡이 있는가
    var hasFileQueue: Bool { !(state?.queue.isEmpty ?? true) }
}

struct TrackMenu: View {
    @ObservedObject var app: AppModel
    let item: LibraryItem
    /// '여기서부터 재생' — 이 곡이 속한 목록에서 이 곡부터 끝까지 재생(목록마다 방식이 달라 호출한 쪽이 정한다)
    var onPlayFromHere: (() -> Void)? = nil
    /// '여기부터 다음에 재생/대기열에 추가' — 이 곡부터 끝까지의 곡들(목록마다 호출한 쪽이 정한다)
    var fromHere: (() -> [QueueEntry])? = nil
    /// 순서를 바꿀 수 있는 목록(대기열·내 순서 편집)에서만: 위로/아래로 이동, 제거
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    var canMoveUp = true
    var canMoveDown = true
    var onRemove: (() -> Void)? = nil
    @State private var showPlaylistPicker = false

    var body: some View {
        Menu {
            TrackActions(app: app, item: item, onAddToPlaylist: {
                app.requestLibrary(.playlistTree)   // 목록이 없으면 받아 둔다
                showPlaylistPicker = true
            }, onPlayFromHere: onPlayFromHere, fromHere: fromHere, moveUp: moveUp, moveDown: moveDown,
               canMoveUp: canMoveUp, canMoveDown: canMoveDown, onRemove: onRemove)
        } label: {
            Image(systemName: "ellipsis")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .accessibilityLabel("\(item.title) 메뉴")
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showPlaylistPicker) {
            PlaylistPickerSheet(app: app, song: item)
        }
    }
}

/// 곡 한 개에 대한 동작 항목 — ⋯ 메뉴와 행 길게 누르기(컨텍스트 메뉴)가 같은 항목을 쓴다.
struct TrackActions: View {
    let app: AppModel
    let item: LibraryItem
    /// "플레이리스트에 추가" — 선택 시트는 호출한 쪽이 띄운다
    let onAddToPlaylist: () -> Void
    /// "여기서부터 재생" — 목록 안에서 이 곡부터 끝까지. 정해 주지 않으면 항목을 보이지 않는다.
    var onPlayFromHere: (() -> Void)? = nil
    /// '여기부터 다음에 재생/대기열에 추가'용 — 이 곡부터 끝까지
    var fromHere: (() -> [QueueEntry])? = nil
    /// 순서를 바꿀 수 있는 목록(대기열·내 순서 편집)에서만 넘긴다
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    var canMoveUp = true
    var canMoveDown = true
    var onRemove: (() -> Void)? = nil

    var body: some View {
        // 모든 화면(목록·전체 앨범·대기열)에서 같은 항목과 순서 (Apple Music 메뉴와 같은 모양)
        Button {
            Haptics.light()
            app.playNow(item, fromHere: { app.playEntries([app.queueEntry(item)]) })
        } label: { Label("지금 재생", systemImage: "play.fill") }
        if let onPlayFromHere {
            Button {
                Haptics.light()
                onPlayFromHere()
            } label: { Label("여기부터 재생", systemImage: "play.circle") }
        }
        Button {
            app.enqueue(itemID: item.id, title: item.title, artist: item.artistName, storeID: item.storeID, next: true)
        } label: { Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
        Button {
            app.enqueue(itemID: item.id, title: item.title, artist: item.artistName, storeID: item.storeID, next: false)
        } label: { Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
        if let fromHere {
            Button {
                let e = fromHere()
                app.enqueueEntries(e, next: true, label: "여기부터 \(e.count)곡")
            } label: { Label("여기부터 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button {
                let e = fromHere()
                app.enqueueEntries(e, next: false, label: "여기부터 \(e.count)곡")
            } label: { Label("여기부터 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
        }
        Button(action: onAddToPlaylist) { Label("플레이리스트에 추가", systemImage: "text.badge.plus") }

        if moveUp != nil || moveDown != nil {
            Divider()
            if let moveUp {
                Button(action: moveUp) { Label("위로 이동", systemImage: "arrow.up") }
                    .disabled(!canMoveUp)
            }
            if let moveDown {
                Button(action: moveDown) { Label("아래로 이동", systemImage: "arrow.down") }
                    .disabled(!canMoveDown)
            }
        }

        Divider()
        if let sid = item.favoriteStoreID {
            // '좋아하는 음악' 목록을 받았으면 상태를 알아 맞는 항목 하나만, 아직 모르면 추가·해제를 둘 다 보여 준다.
            // 해제는 Apple Music API 가 지원하지 않아 메뉴에서 뺐다(이미 즐겨찾기인 곡에는 추가 항목을 보이지 않는다)
            let isFav = app.isFavorite(item: item)
            if !isFav {
                Button { app.setFavorite(storeID: sid, loved: true, title: item.title) } label: {
                    Label("즐겨찾기에 추가", systemImage: "star")
                }
            }
        }

        if let albumID = item.albumID {
            Button {
                // 곡의 부제는 "아티스트 · 앨범" 형태라 아티스트 부분만 넘긴다(전체 앨범 보기의 카탈로그 검색용)
                app.pendingAlbumNav = LibraryCollectionRef(
                    category: .albums, id: albumID,
                    title: item.albumTitle ?? "앨범",
                    subtitle: item.subtitle?.components(separatedBy: " · ").first)
            } label: { Label("앨범으로 이동", systemImage: "square.stack") }
        }

        if let onRemove {
            Divider()
            Button(role: .destructive, action: onRemove) { Label("대기열에서 제거", systemImage: "trash") }
        }
    }
}

/// "플레이리스트에 추가" 대상 선택 시트 — 사용자 플레이리스트 목록(폴더 제외).
struct PlaylistPickerSheet: View {
    @ObservedObject var app: AppModel
    let song: LibraryItem
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var playlists: [LibraryItem] {
        let items = app.libraryLists[.playlistTree]?.items ?? []
        let nonFolder = items.filter { $0.isFolder != true }
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return nonFolder }
        return nonFolder.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if app.libraryLists[.playlistTree] == nil {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("플레이리스트 목록을 받아오는 중…")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if playlists.isEmpty {
                    LibraryPlaceholder(icon: "music.note.list",
                                       text: searchText.isEmpty ? "표시할 플레이리스트가 없습니다." : "검색 결과가 없습니다.")
                } else {
                    List(playlists) { pl in
                        Button {
                            app.addToPlaylist(itemID: song.id, playlistID: pl.id,
                                              songTitle: song.title, playlistTitle: pl.title,
                                              storeID: song.storeID)
                            dismiss()
                        } label: {
                            LibraryRow(title: pl.title, subtitle: pl.subtitle,
                                       leading: .thumb(id: pl.id, store: app.thumbs, placeholder: "music.note.list"))
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("플레이리스트에 추가")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "플레이리스트 검색")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("취소") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// 곡 행 맨 앞의 별: 켜짐(노란 ★) / 꺼짐(흐린 ☆). 누르면 즐겨찾기를 켜고 끈다. 폭을 좁게(20pt) 둔다.
/// Apple Music 곡 ID 가 없는 곡(로컬 파일)은 켜고 끌 수 없어 흐리게 비활성으로 보인다.
struct FavoriteStar: View {
    let app: AppModel
    let item: LibraryItem
    /// 켜짐 여부는 호출한 쪽이 계산해 넘긴다. 이 뷰 안에서 app 의 상태를 읽으면(app 은 관찰하지 않는다) 입력이 같다는 이유로
    /// 다시 그려지지 않아, 별을 눌러도 화면을 나갔다 돌아올 때까지 모양이 바뀌지 않았다.
    let on: Bool

    var body: some View {
        let sid = item.favoriteStoreID
        Button {
            if let sid { app.toggleFavorite(item: item, storeID: sid) }
        } label: {
            Image(systemName: on ? "star.fill" : "star")
                .font(.system(size: 11))
                .foregroundStyle(on ? Color.yellow : Color.white.opacity(0.28))
                .frame(width: 20, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(sid == nil)
        .opacity(sid == nil && !on ? 0.25 : 1)
        .accessibilityLabel(on ? "즐겨찾기 해제" : "즐겨찾기에 추가")
    }
}

/// 대기열 행 높이 측정(끌어서 옮길 때 몇 칸 이동했는지 계산)
private struct QueueRowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 대기열 손잡이를 끄는 중인 행(번호)과 세로 이동량
private struct QueueDragInfo: Equatable {
    var index: Int
    var y: CGFloat
}

/// 지금 대기열(과 재생한 곡)을 새 플레이리스트로 저장하는 시트
private struct SaveQueueSheet: View {
    @ObservedObject var app: AppModel
    let queueCount: Int
    let historyCount: Int
    @Environment(\.dismiss) private var dismiss
    @State private var name = PlaylistNaming.defaultName(for: Date())
    @State private var includeHistory = true

    private var total: Int { queueCount + (includeHistory ? historyCount : 0) }

    var body: some View {
        NavigationStack {
            Form {
                Section("플레이리스트 이름") {
                    TextField("이름", text: $name)
                }
                Section {
                    Toggle("이미 재생한 곡 포함 (\(historyCount)곡)", isOn: $includeHistory)
                        .disabled(historyCount == 0)
                } footer: {
                    Text("재생 중인 곡부터 남은 대기열 \(queueCount)곡을 저장합니다. 총 \(total)곡이 재생하는 기기 보관함에 새 플레이리스트로 만들어집니다.")
                }
            }
            .navigationTitle("플레이리스트로 저장")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("저장") {
                        app.saveQueueAsPlaylist(name: name, includeHistory: includeHistory && historyCount > 0)
                        dismiss()
                    }
                    .disabled(total == 0)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
