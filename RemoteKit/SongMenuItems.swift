import SwiftUI

/// 곡 메뉴의 "재생·대기열" 묶음 — Apple Music 곡 메뉴와 파일 곡 메뉴(폴더·플레이리스트·재생 대기열)가
/// 모두 이것을 써서, 항목·문구·아이콘·순서가 한 곳에서만 정해진다. 값이 nil 인 항목은 보이지 않는다.
struct SongPlaybackItems: View {
    var playNow: (() -> Void)?
    var playFromHere: (() -> Void)?
    var playNext: (() -> Void)?
    var addToQueue: (() -> Void)?
    var nextFromHere: (() -> Void)?
    var queueFromHere: (() -> Void)?

    var body: some View {
        if let playNow {
            Button(action: playNow) { Label("지금 재생", systemImage: "play.fill") }
        }
        if let playFromHere {
            Button(action: playFromHere) { Label("여기부터 재생", systemImage: "play.circle") }
        }
        if let playNext {
            Button(action: playNext) { Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
        }
        if let addToQueue {
            Button(action: addToQueue) { Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
        }
        if let nextFromHere {
            Button(action: nextFromHere) { Label("여기부터 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
        }
        if let queueFromHere {
            Button(action: queueFromHere) { Label("여기부터 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
        }
    }
}

/// 순서를 바꾸거나 뺄 수 있는 목록(대기열·플레이리스트)의 행에서 할 수 있는 일. 값이 nil 인 항목은 보이지 않는다.
struct SongRowEdit {
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    var canMoveUp = true
    var canMoveDown = true
    var moveToTop: (() -> Void)? = nil
    var moveToBottom: (() -> Void)? = nil
    var remove: (() -> Void)? = nil
    var removeLabel = "대기열에서 제거"

    var canMove: Bool { moveUp != nil || moveDown != nil || moveToTop != nil || moveToBottom != nil }
}

/// 즐겨찾기 항목: 지금 켜져 있는지와 눌렀을 때 할 일
struct SongMenuFavorite {
    let isOn: Bool
    let action: () -> Void
}

/// 그 곡이 들어 있는 곳으로 가기: Apple Music 은 "앨범으로 이동", 파일은 "폴더로 이동"
struct SongMenuPlace {
    let title: String
    let icon: String
    let action: () -> Void

    static func album(_ action: @escaping () -> Void) -> SongMenuPlace {
        SongMenuPlace(title: "앨범으로 이동", icon: "square.stack", action: action)
    }
    static func folder(_ action: @escaping () -> Void) -> SongMenuPlace {
        SongMenuPlace(title: "폴더로 이동", icon: "folder", action: action)
    }
}

/// 곡 메뉴 전체의 틀 — Apple Music 곡, 파일 곡, 이어서 재생 예정 곡이 모두 이것을 쓴다. 순서는 여기서만 정한다:
/// 재생·대기열 → 플레이리스트에 추가 → 순서 이동 → 즐겨찾기·이동 → 그 곡에만 있는 항목(`more`) → 제거.
struct SongMenu<Playlist: View, More: View>: View {
    let playback: SongPlaybackItems
    let edit: SongRowEdit?
    let favorite: SongMenuFavorite?
    let place: SongMenuPlace?
    let playlist: Playlist
    let more: More

    init(playback: SongPlaybackItems, edit: SongRowEdit? = nil, favorite: SongMenuFavorite? = nil, place: SongMenuPlace? = nil,
         @ViewBuilder playlist: () -> Playlist, @ViewBuilder more: () -> More) {
        self.playback = playback
        self.edit = edit
        self.favorite = favorite
        self.place = place
        self.playlist = playlist()
        self.more = more()
    }

    var body: some View {
        playback
        playlist
        if let edit, edit.canMove {
            Divider()
            moveItems(edit)
        }
        Divider()
        if let favorite {
            Button(action: favorite.action) {
                Label(favorite.isOn ? "즐겨찾기 해제" : "즐겨찾기에 추가", systemImage: favorite.isOn ? "star.slash" : "star")
            }
        }
        if let place {
            Button(action: place.action) { Label(place.title, systemImage: place.icon) }
        }
        more
        if let edit, let remove = edit.remove {
            Divider()
            Button(role: .destructive, action: remove) { Label(edit.removeLabel, systemImage: "trash") }
        }
    }

    @ViewBuilder private func moveItems(_ edit: SongRowEdit) -> some View {
        if let top = edit.moveToTop {
            Button(action: top) { Label("맨 위로", systemImage: "arrow.up.to.line") }.disabled(!edit.canMoveUp)
        }
        if let up = edit.moveUp {
            Button(action: up) { Label("위로 이동", systemImage: "arrow.up") }.disabled(!edit.canMoveUp)
        }
        if let down = edit.moveDown {
            Button(action: down) { Label("아래로 이동", systemImage: "arrow.down") }.disabled(!edit.canMoveDown)
        }
        if let bottom = edit.moveToBottom {
            Button(action: bottom) { Label("맨 아래로", systemImage: "arrow.down.to.line") }.disabled(!edit.canMoveDown)
        }
    }
}

/// "플레이리스트에 추가" — Apple Music 곡(고르는 시트는 호출한 쪽이 띄운다)
struct AddToPlaylistButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Label("플레이리스트에 추가", systemImage: "text.badge.plus") }
    }
}

/// "플레이리스트에 추가 ▸" — 파일 곡: AllPlayer 의 플레이리스트 목록(즐겨찾기 포함)과 "새 플레이리스트…"
struct AddToFilePlaylistMenu: View {
    let app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let track: FWRemoteQueueTrack
    /// "새 플레이리스트…" — 이름 입력창은 호출한 쪽이 띄운다
    let onNew: () -> Void

    var body: some View {
        Menu {
            Button(action: onNew) { Label("새 플레이리스트…", systemImage: "plus") }
            let playlists = fw.library?.playlists ?? []
            if !playlists.isEmpty { Divider() }
            ForEach(playlists) { playlist in
                Button(playlist.name) { app.addFilesToPlaylist(playlist, tracks: [track]) }
            }
        } label: {
            Label("플레이리스트에 추가", systemImage: "text.badge.plus")
        }
        .disabled(!fw.isConnected)
    }
}
