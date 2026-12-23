import SwiftUI

// 보관함 탭의 앨범 · 아티스트 · 곡 목록 (이 폰 보관함 전체)

/// 제목/부제 검색 (대소문자·로캘 무시)
private func browseFilter(_ items: [LibraryItem], _ query: String) -> [LibraryItem] {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return items }
    return items.filter {
        $0.title.localizedCaseInsensitiveContains(q) || ($0.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
    }
}

/// 앨범/아티스트 공용 행 목록. 입력이 같으면 body 를 다시 계산하지 않는다(초당 재생 위치 갱신으로 수천 행을
/// 다시 그리지 않도록 AppModel 을 관찰하지 않는다). 호출부에서 `.equatable()` 로 쓴다.
struct BrowseRows: View, Equatable {
    let items: [LibraryItem]
    let thumbs: ThumbStore
    /// 행을 탭했을 때 이동할 컬렉션 분류 (앨범 → .albums, 아티스트 → .artistLibrary)
    let target: LibraryCategory
    let placeholder: String
    /// 당겨서 새로고침 (비교에서는 제외)
    var onRefresh: (() async -> Void)? = nil
    /// 지정하면 썸네일 대신 이 아이콘을 쓴다(장르·작곡가처럼 앨범아트가 없는 목록)
    var icon: String? = nil

    static func == (l: BrowseRows, r: BrowseRows) -> Bool {
        l.items == r.items && l.target == r.target && l.placeholder == r.placeholder && l.icon == r.icon
    }

    var body: some View {
        List(items) { item in
            NavigationLink(value: LibraryCollectionRef(category: target, id: item.id,
                                                       title: item.title, subtitle: item.subtitle)) {
                LibraryRow(title: item.title, subtitle: item.subtitle,
                           leading: icon.map { LibraryRow.Leading.icon($0) } ?? .thumb(id: item.id, store: thumbs, placeholder: placeholder))
            }
        }
        .listStyle(.plain)
        .bottomClearance()
        .refreshableIf(onRefresh)
    }
}

/// 보관함 > 앨범: 탭하면 수록곡 화면
struct AlbumLibraryList: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let searchText: String
    var sort: LibrarySort = .title

    private var request: LibraryRequest { .browse(.albumLibrary, sort: sort) }

    var body: some View {
        LibraryLoadState(app: app, net: net, request: request) { list in
            let rows = browseFilter(list.items, searchText)
            if rows.isEmpty {
                LibraryPlaceholder(icon: "square.stack", text: searchText.isEmpty ? "표시할 앨범이 없습니다." : "검색 결과가 없습니다.")
            } else {
                BrowseRows(items: rows, thumbs: app.thumbs, target: .albums, placeholder: "square.stack",
                           onRefresh: { await app.refreshLibrary(request) }).equatable()
            }
        }
    }
}

/// 보관함 > 아티스트: 탭하면 그 아티스트의 곡 화면
struct ArtistLibraryList: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let searchText: String
    var sort: LibrarySort = .title

    private var request: LibraryRequest { .browse(.artistLibrary, sort: sort) }

    var body: some View {
        LibraryLoadState(app: app, net: net, request: request) { list in
            let rows = browseFilter(list.items, searchText)
            if rows.isEmpty {
                LibraryPlaceholder(icon: "music.mic", text: searchText.isEmpty ? "표시할 아티스트가 없습니다." : "검색 결과가 없습니다.")
            } else {
                BrowseRows(items: rows, thumbs: app.thumbs, target: .artistLibrary, placeholder: "music.mic",
                           onRefresh: { await app.refreshLibrary(request) }).equatable()
            }
        }
    }
}

/// 보관함 > 곡: 전체 곡 목록. 탭하면 그 곡부터 전체 곡 순서대로 재생.
struct SongLibraryList: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let searchText: String
    var sort: LibrarySort = .title
    /// .songLibrary(전체 곡) 또는 .downloadedLibrary(내려받은 곡)
    var category: LibraryCategory = .songLibrary

    private var request: LibraryRequest { .browse(category, sort: sort) }

    var body: some View {
        LibraryLoadState(app: app, net: net, request: request) { list in
            TrackList(app: app, accent: app.accent, currentTrack: app.currentTrackKey, favoritesRevision: app.favoritesRevision,
                      items: list.items, searchText: searchText, showNumbers: false,
                      totalCount: list.totalCount, showIndex: sort == .title,   // 가나다 색인은 제목순일 때만
                      onRefresh: { await app.refreshLibrary(request) }) { item in
                // 고른 정렬 순서 그대로 큐를 만들어 그 곡부터 재생
                // 듣던 대기열이 있으면 지우지 않고 이 곡만 맨 앞에 끼워 넣는다
                app.playNow(item, fromHere: {
                    app.playCollection(app.qualityFirstReady ? list.items.map { app.queueEntry($0) } : [], from: item.id,
                                       limit: CollectionStart.wholeLibraryLimit) {
                        app.playLibrary(PlayLibraryRequest(category: category, collectionID: "all", itemID: item.id,
                                                           sort: sort == .title ? nil : sort))
                    }
                })
            }
            .equatable()
        }
    }
}

/// 보관함 > 장르 / 작곡가: 이름 목록. 탭하면 그 장르·작곡가의 곡 화면.
struct NameLibraryList: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let searchText: String
    /// .genreLibrary 또는 .composerLibrary
    let category: LibraryCategory
    let icon: String
    let emptyText: String

    private var request: LibraryRequest { .browse(category) }

    var body: some View {
        LibraryLoadState(app: app, net: net, request: request) { list in
            let rows = browseFilter(list.items, searchText)
            if rows.isEmpty {
                LibraryPlaceholder(icon: icon, text: searchText.isEmpty ? emptyText : "검색 결과가 없습니다.")
            } else {
                BrowseRows(items: rows, thumbs: app.thumbs, target: category, placeholder: icon,
                           onRefresh: { await app.refreshLibrary(request) }, icon: icon).equatable()
            }
        }
    }
}
