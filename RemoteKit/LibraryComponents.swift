import SwiftUI
import UIKit

// 보관함 공용 구성 요소: 로딩 상태 · 빈 화면 · 목록 행 · 썸네일 (MusicLibraryView.swift 에서 분리)

// MARK: - 공용 구성 요소

/// 요청한 목록의 상태(연결 대기 / 로딩 / 에러 / 완료)를 처리하고, 완료되면 content 를 그린다.
/// 화면이 보일 때와 (재)연결될 때 자동으로 요청한다.
struct LibraryLoadState<Content: View>: View {
    @ObservedObject var app: AppModel
    @ObservedObject var net: MultipeerService
    let request: LibraryRequest
    @ViewBuilder let content: (LibraryListMessage) -> Content

    var body: some View {
        Group {
            if let list = app.libraryLists[request] {
                VStack(spacing: 0) {
                    if !net.isConnected {
                        Label("오프라인 — 마지막으로 받은 목록입니다", systemImage: "wifi.slash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.05))
                    } else if list.playerBuild == nil {   // build 번호는 AllPlayer/AllPlayerRemote 가 따로 올라가 비교하지 않는다 — 빌드를 알리지 못하는 아주 옛 플레이어만 경고
                        BuildMismatchBanner(playerBuild: list.playerBuild)
                    }
                    if let err = list.error {
                        LibraryPlaceholder(icon: "exclamationmark.triangle", text: err, detail: list.detail) {
                            app.requestLibrary(request, force: true)
                        }
                    } else if list.items.isEmpty, request.current == true || list.playerBuild == nil {
                        LibraryPlaceholder(icon: "music.note", text: "표시할 항목이 없습니다.", detail: list.detail) {
                            app.requestLibrary(request, force: true)
                        }
                    } else {
                        content(list)
                    }
                }
            } else if !net.isConnected {
                LibraryPlaceholder(icon: "iphone", text: "플레이어 연결을 기다리는 중")
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("목록을 받아오는 중…").font(.subheadline).foregroundStyle(.secondary)
                    // 두 기기의 앱 빌드가 다르면(예: 아이폰만 새 빌드) 새 분류 요청을 이 폰가 해석하지 못해 응답이 오지 않는다
                    if let peer = net.peerBuild, peer != AppInfo.build {
                        Text("본체 앱 빌드(\(peer))가 이 기기(\(AppInfo.build))와 달라 목록을 받지 못할 수 있습니다. 두 기기를 같은 빌드로 맞춰 주세요.")
                            .font(.caption).foregroundStyle(.orange)
                            .multilineTextAlignment(.center).padding(.horizontal, 24)
                    }
                    if !app.libraryLoading.contains(request) {
                        Button("다시 시도") { app.requestLibrary(request, force: true) }
                            .font(.footnote)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { app.requestLibrary(request) }
        .onChange(of: request) { _, newValue in app.requestLibrary(newValue) }
        .onChange(of: net.isConnected) { _, connected in
            if connected { app.requestLibrary(request) }
        }
    }
}

struct LibraryPlaceholder: View {
    let icon: String
    let text: String
    /// 실패 원인 진단(플레이어가 보내온 단계별 기록)
    var detail: String? = nil
    var retry: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 36, weight: .thin)).foregroundStyle(.secondary)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let retry {
                    Button("다시 시도", action: retry).font(.footnote)
                }
                if let d = detail, !d.isEmpty {
                    Text(d)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                        .textSelection(.enabled)
                        .padding(.top, 8)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 플레이어(이 폰)와 리모컨의 build 가 다를 때 경고
struct BuildMismatchBanner: View {
    let playerBuild: String?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text("본체 앱이 너무 오래된 버전입니다(build \(playerBuild ?? "3 이하")).\n"
                 + "이 앱의 플레이어 를 최신으로 다시 설치해야 앨범 목차 등이 동작합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// 목록 한 줄
struct LibraryRow: View {
    enum Leading {
        case icon(String)
        case number(Int)
        case playing
        case art(Data?)
        /// 화면에 보일 때 플레이어에 요청해 받는 썸네일(placeholder: 없을 때 아이콘)
        case thumb(id: String, store: ThumbStore, placeholder: String)
        /// Apple Music 카탈로그 곡의 앨범아트(URL)
        case remote(URL?)
        /// 스트리밍 곡 ID 로 앨범아트를 받아 보여 준다(행이 나타날 때 요청)
        case catalog(storeID: String, store: CatalogArtStore)
    }

    let title: String
    var subtitle: String? = nil
    var duration: Double? = nil
    var leading: Leading
    var highlight: Color? = nil
    /// 지금 재생 중인 곡: 앨범아트 자리를 그대로 두고 그 위에 스피커 배지를 얹는다(행마다 글자 시작 위치가 같게)
    var playing: Bool = false
    var body: some View {
        HStack(spacing: 12) {
            leadingView
                .overlay {
                    if playing {
                        RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.5))
                            .frame(width: 40, height: 40)
                            .overlay(Image(systemName: "speaker.wave.2.fill").font(.system(size: 14))
                                .foregroundStyle(highlight ?? .white))
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(highlight == nil ? .regular : .semibold))
                    .foregroundStyle(highlight ?? .white)
                    .lineLimit(1)
                if let s = subtitle, !s.isEmpty {
                    Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let d = duration {
                Text(String(format: "%d:%02d", Int(d) / 60, Int(d) % 60))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var leadingView: some View {
        switch leading {
        case .icon(let name):
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.06))
                .frame(width: 40, height: 40)
                .overlay(Image(systemName: name).font(.system(size: 16)).foregroundStyle(.secondary))
        case .number(let n):
            Text("\(n)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .trailing)
        case .playing:
            Image(systemName: "speaker.wave.2.fill")
                .font(.system(size: 14))
                .foregroundStyle(highlight ?? .white)
                .frame(width: 28, alignment: .trailing)
        case .art(let data):
            LibraryThumb(data: data)
        case .thumb(let id, let store, let placeholder):
            LazyLibraryThumb(id: id, store: store, placeholder: placeholder)
        case .catalog(let storeID, let store):
            CatalogThumb(storeID: storeID, store: store)
        case .remote(let url):
            AsyncImage(url: url) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.06)
                        .overlay(Image(systemName: "music.note").font(.system(size: 16)).foregroundStyle(.secondary))
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }
}

/// 지연 로딩 썸네일 — 행이 나타나면 요청하고, 도착하면 이 행만 갱신된다.
struct LazyLibraryThumb: View {
    let id: String
    @ObservedObject var store: ThumbStore
    let placeholder: String
    var body: some View {
        LibraryThumb(data: store.data(for: id), placeholder: placeholder)
            .onAppear { store.request(id) }
    }
}

/// 목록 썸네일 — 아트 데이터가 바뀔 때만 1회 디코드
struct LibraryThumb: View {
    let data: Data?
    var placeholder: String = "music.note"
    @State private var img: UIImage?
    var body: some View {
        Group {
            if let img {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                Color.white.opacity(0.06)
                    .overlay(Image(systemName: placeholder).font(.system(size: 16)).foregroundStyle(.secondary))
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: data) {
            let d = data
            img = await Task.detached(priority: .userInitiated) { d.flatMap { UIImage(data: $0) } }.value
        }
    }
}

/// 목록 오른쪽 가장자리의 색인(가나다·ABC). 누르거나 끌면 해당 글자의 첫 항목으로 이동한다.
struct IndexBar: View {
    let letters: [String]
    let onSelect: (Int) -> Void
    @State private var active: Int?

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ForEach(Array(letters.enumerated()), id: \.offset) { i, letter in
                    Text(letter)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(active == i ? Color.white : Color.secondary)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: 20)
            .background(Color.black.opacity(0.001))     // 글자 사이 빈 곳도 터치되도록
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard geo.size.height > 0, !letters.isEmpty else { return }
                        let i = min(max(Int(g.location.y / geo.size.height * CGFloat(letters.count)), 0), letters.count - 1)
                        if i != active {
                            active = i
                            UISelectionFeedbackGenerator().selectionChanged()
                            onSelect(i)
                        }
                    }
                    .onEnded { _ in active = nil }
            )
        }
        .frame(width: 20)
        .padding(.vertical, 10)
        .accessibilityHidden(true)
    }
}

/// 재생 중인 곡을 목록에서 찾기 위한 값 (AppModel 전체를 관찰하지 않고 이 값만 비교하기 위함)
struct CurrentTrackKey: Equatable {
    var itemID: String?
    var storeID: String?
    var title: String?
}

/// "다음 곡" 한 줄 미리보기 — 이 앱이 관리하는 재생 대기열 기준(Music 앱에서 직접 바꾼 큐는 반영되지 않음).
struct NextUpRow: View {
    @ObservedObject var app: AppModel

    var body: some View {
        if let next = app.nextQueueEntry {
            HStack(spacing: 8) {
                Text("다음 곡")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.5))
                Text([next.title, next.artist ?? ""].filter { !$0.isEmpty }.joined(separator: " — "))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
        }
    }
}

extension View {
    /// 스크롤 목록 맨 아래에 여유 공간을 둬서, 하단 미니플레이어 위로 마지막 항목이 한 줄 더 올라오게 한다.
    func bottomClearance(_ height: CGFloat? = nil) -> some View {
        // iOS 26 의 떠 있는 하단 액세서리 미니플레이어는 더 높고 콘텐츠 위로 겹치므로 여유를 더 준다
        modifier(ListClearance(bottom: height ?? (usesBottomAccessory ? 104 : 64)))
    }
}

/// 목록 아래(미니플레이어)와 위(연결 띠가 떠 있을 때만)에 여유를 둔다. 띠가 없으면 위쪽은 시스템 기본값 그대로다.
private struct ListClearance: ViewModifier {
    let bottom: CGFloat
    @Environment(\.hostBannerVisible) private var bannerVisible
    func body(content: Content) -> some View {
        content
            .contentMargins(.bottom, bottom, for: .scrollContent)
            .contentMargins(.top, bannerVisible ? 46 : nil, for: .scrollContent)
    }
}

extension View {
    /// action 이 있을 때만 당겨서 새로고침을 붙인다.
    @ViewBuilder func refreshableIf(_ action: (() async -> Void)?) -> some View {
        if let action { self.refreshable { await action() } } else { self }
    }
}
