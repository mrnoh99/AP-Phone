import SwiftUI
import UIKit

/// Apple Music 보관함 첫 화면: 분류 목록(플레이리스트·아티스트·앨범·곡) + '최근 추가' 앨범 그리드.
/// 분류를 누르면 목록 화면(정렬·검색)으로, 앨범 카드를 누르면 앨범 화면으로 이동한다.
struct LibraryHome: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    @ObservedObject var thumbs: ThumbStore

    /// Apple Music 의 분홍빛 빨강
    static let pink = Color(red: 0.98, green: 0.17, blue: 0.33)

    /// 앨범 3000여 개 전체가 아니라 그리드에 쓸 20개만 요청한다(응답이 작고 빠르다)
    private let recentRequest = LibraryRequest.homeRecent
    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]
    private static let categories: [(category: LibraryCategory, icon: String, title: String)] = [
        (.playlists, "music.note.list", "플레이리스트"),
        (.artistLibrary, "music.mic", "아티스트"),
        (.albumLibrary, "square.stack", "앨범"),
        (.songLibrary, "music.note", "곡"),
        (.genreLibrary, "guitars", "장르"),
        (.composerLibrary, "music.quarternote.3", "작곡가"),
        (.downloadedLibrary, "arrow.down.circle", "다운로드됨"),
    ]

    /// 최근 추가를 마지막으로 새로 받은 시각 (너무 자주 아이패드에 요청하지 않도록)
    @State private var lastRecentFetch = Date.distantPast

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Self.categories, id: \.category) { c in
                    NavigationLink(value: c.category) { row(icon: c.icon, title: c.title) }
                        .buttonStyle(.plain)
                    Divider().padding(.leading, 58)
                }
                // 외장하드(파일): 아이패드의 FWPlayer 가 읽는 SMB 공유·폴더
                NavigationLink(value: FilesRoute.root) { row(icon: "externaldrive.fill", title: "외장하드(파일)") }
                    .buttonStyle(.plain)
                Divider().padding(.leading, 58)
                NavigationLink(value: CurrentAlbumRef()) { row(icon: "waveform", title: "현재 재생 중인 앨범") }
                    .buttonStyle(.plain)
                    .disabled(!net.isConnected)
                    .opacity(net.isConnected ? 1 : 0.4)
                Divider().padding(.leading, 58)

                recentSection
            }
        }
        .bottomClearance()   // 미니플레이어에 마지막 항목이 가려지지 않게 하단 여유
        .refreshable { await app.refreshLibrary(recentRequest); lastRecentFetch = Date() }
        .onAppear { loadRecentIfNeeded() }
        .onChange(of: net.isConnected) { _, connected in if connected { loadRecentIfNeeded(force: true) } }
    }

    private func row(icon: String, title: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundStyle(Self.pink)
                .frame(width: 30)
            Text(title).font(.title3).foregroundStyle(.white)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var recentSection: some View {
        Text("최근 추가")
            .font(.title2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.top, 24)
            .padding(.bottom, 12)

        if let list = app.libraryLists[recentRequest], list.error == nil {
            let items = Array(list.items.prefix(20))
            if items.isEmpty {
                Text("표시할 앨범이 없습니다.")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 16)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(items) { item in
                        NavigationLink(value: LibraryCollectionRef(category: .albums, id: item.id,
                                                                   title: item.title, subtitle: item.subtitle)) {
                            AlbumCard(item: item, thumbs: thumbs)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        } else if let err = app.libraryLists[recentRequest]?.error {
            Text(err).font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 16)
        } else if !net.isConnected {
            Text("아이패드(플레이어) 연결을 기다리는 중")
                .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 16)
        } else {
            HStack(spacing: 10) {
                ProgressView()
                Text("최근 추가한 앨범을 불러오는 중…").font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
        }
    }

    /// 처음이거나 2분이 지났을 때만 아이패드에 새로 요청한다(최근 추가 계산은 곡 수에 따라 몇 초 걸린다).
    private func loadRecentIfNeeded(force: Bool = false) {
        guard net.isConnected else { return }
        let stale = Date().timeIntervalSince(lastRecentFetch) > 120
        guard force || stale || app.libraryLists[recentRequest] == nil else { return }
        lastRecentFetch = Date()
        app.requestLibrary(recentRequest, force: app.libraryLists[recentRequest] != nil)
    }
}

/// '최근 추가' 그리드의 앨범 카드: 정사각 앨범아트 + 제목 + 아티스트
struct AlbumCard: View {
    let item: LibraryItem
    @ObservedObject var thumbs: ThumbStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 큰 앨범아트("L:" ID, 400px)를 우선, 없으면 목록 썸네일
            AlbumCardArt(data: thumbs.data(for: "L:" + item.id) ?? thumbs.data(for: item.id))
                .aspectRatio(1, contentMode: .fit)
            Text(item.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            if let s = item.subtitle, !s.isEmpty {
                Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .onAppear { thumbs.request("L:" + item.id) }
    }
}

/// 카드의 정사각 앨범아트 — 데이터가 바뀔 때만 1회 디코드
struct AlbumCardArt: View {
    let data: Data?
    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geo in
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.06)
                        .overlay(Image(systemName: "music.note")
                            .font(.system(size: 28, weight: .thin)).foregroundStyle(.secondary))
                }
            }
            .frame(width: geo.size.width, height: geo.size.width)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.08), lineWidth: 1))
        }
        .task(id: data) {
            let d = data
            image = await Task.detached(priority: .userInitiated) { d.flatMap { UIImage(data: $0) } }.value
        }
    }
}
