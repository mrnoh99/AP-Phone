import SwiftUI
import PhotosUI
import UIKit

// 보관함 > 외장하드(파일): 이 앱의 플레이어 가 읽을 수 있는 음악 소스(SMB 공유·외장하드 폴더)를 PhoneToPad 의 보관함 모양으로 탐색하고 재생한다.
// 목록은 폴더 단위다 — FWPlayer 는 목록에 파일 이름·폴더·크기만 보내므로 앨범/아티스트 정보는 재생을 시작한 곡에 대해서만 나온다.

/// 보관함 안에서 외장하드 화면으로 이동하는 길
enum FilesRoute: Hashable {
    case root
    case folder(sourceID: String, path: String, title: String)
    case playlist(id: String, title: String)
    case trash
    case cached
    case status
}

struct FilesRouteView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let route: FilesRoute

    var body: some View {
        switch route {
        case .root:
            FilesRootScreen(app: app, fw: fw)
        case .folder(let sourceID, let path, let title):
            FilesFolderScreen(app: app, fw: fw, sourceID: sourceID, path: path, title: title)
        case .playlist(let id, let title):
            FilesPlaylistScreen(app: app, fw: fw, playlistID: id, title: title)
        case .trash:
            FilesTrashScreen(fw: fw)
        case .cached:
            FilesCachedScreen(app: app, fw: fw)
        case .status:
            FilesStatusScreen(fw: fw)
        }
    }
}

// MARK: - 첫 화면: 연결 상태 · 소스 · 플레이리스트

private struct FilesRootScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    @State private var showPIN = false
    @State private var showManageSources = false
    @State private var coverScanSource: FWRemoteSource?
    @State private var pin = ""
    // 플레이리스트 목록 편집: 새로 만들기 · 이름 바꾸기 · 삭제
    @State private var showNewPlaylist = false
    @State private var renaming: FWRemotePlaylist?
    @State private var nameText = ""
    @State private var deleting: FWRemotePlaylist?

    private func editMenu(_ p: FWRemotePlaylist) -> some View {
        Group {
            if p.id != fwFavoritesPlaylistID {
                Button { nameText = p.name; renaming = p } label: { Label("이름 바꾸기", systemImage: "pencil") }
                Button(role: .destructive) { deleting = p } label: { Label("삭제", systemImage: "trash") }
            }
        }
    }

    private func refreshSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { fw.requestLibrary() }
    }

    private var statusColor: Color {
        switch fw.status {
        case .connected: return .green
        case .failed: return .red
        case .idle: return .secondary
        default: return .orange
        }
    }

    var body: some View {
        List {
            PredownloadBanner(fw: fw)
            NewSongsBanner(fw: fw)
            Section {
                HStack(spacing: 8) {
                    RoleChip()
                    Text((AppRole.stored() ?? .standalone).shortHint)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 10) {
                    Circle().fill(statusColor).frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(fw.isConnected ? "AllPlayer 연결됨" : "AllPlayer")
                            .font(.callout.weight(.semibold))
                        Text(fw.status.text + (fw.playerName.map { (fw.isConnected || fw.status == .awaitingPIN) ? " — \($0)" : "" } ?? "")
                             + (fw.status == .awaitingPIN ? (fw.authError.map { "\n\($0) (저장된 PIN 이 거절돼 지웠습니다)" } ?? "\n이 본체의 PIN 이 저장돼 있지 않습니다") : ""))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    if fw.status == .awaitingPIN {
                        Button("PIN 입력") { pin = ""; showPIN = true }
                            .buttonStyle(.bordered)
                    } else if !fw.isConnected {
                        Button("다시 찾기") { fw.rescan() }
                            .buttonStyle(.bordered)
                    }
                }
                if let note = fw.protocolNote {
                    Text(note).font(.caption).foregroundStyle(.orange)
                }
                // 같은 와이파이에 FWPlayer 가 둘 이상 보이면(예: Mac) 고른다 — 연결된 뒤에는 연결된 본체의 소스만 보인다
                if !fw.isConnected, fw.players.count > 1 {
                    ForEach(fw.players) { p in
                        Button { fw.connect(to: p) } label: {
                            Label(p.name, systemImage: "externaldrive.connected.to.line.below")
                        }
                    }
                }
            } footer: {
                if !fw.isConnected {
                    Text("이 앱의 재생 엔진에 자동으로 연결됩니다.")
                }
            }

            if fw.isConnected || fw.library != nil {   // 잠깐 끊겨도 보던 목록은 그대로 둔다
                if let down = fw.library?.unreachableSources, !down.isEmpty {
                    Section {
                        Label("서버 \(down.count)개에 닿지 않음 · 받아 둔 곡만 재생됩니다", systemImage: "wifi.slash")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                if let manage = RemoteKitHooks.manageSources {
                    Section {
                        Button { showManageSources = true } label: {
                            Label(RemoteKitHooks.manageTitle, systemImage: "externaldrive.badge.plus")
                        }
                    }
                    .sheet(isPresented: $showManageSources, onDismiss: { fw.requestLibrary() }) { manage() }
                }
                Section("음악 소스") {
                    if let sources = fw.library?.sources, !sources.isEmpty {
                        ForEach(sources) { s in
                            let down = fw.library?.unreachableSources?.contains(s.id) == true
                            NavigationLink(value: FilesRoute.folder(sourceID: s.id, path: "", title: s.displayName)) {
                                LibraryRow(title: s.displayName, subtitle: down ? "닿지 않음 — 집·사무실 네트워크에 연결하세요 (받아 둔 곡은 재생됩니다)" : nil, leading: .icon(s.symbolName))
                                    .opacity(down ? 0.6 : 1)
                            }
                            .contextMenu {
                                if s.symbolName == "network", !down {
                                    Button { coverScanSource = s } label: {
                                        Label("표지 일괄 찾기…", systemImage: "photo.stack")
                                    }
                                }
                            }
                        }
                    } else if fw.library == nil {
                        HStack { ProgressView(); Text("소스를 불러오는 중…").foregroundStyle(.secondary) }
                    } else {
                        Text(RemoteKitHooks.manageSources != nil ? "등록된 음악 소스가 없습니다. 위의 '소스 추가·관리'에서 외장하드 폴더나 SMB 공유를 추가하세요." : "AllPlayer 에 등록된 음악 소스가 없습니다. 이 앱에서 SMB 공유나 폴더를 추가하세요.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .sheet(item: $coverScanSource, onDismiss: { fw.clearCoverScan() }) { src in CoverScanView(fw: fw, source: src) }
                if let missing = fw.library?.missingSources, !missing.isEmpty {
                    Section {
                        ForEach(missing) { s in
                            LibraryRow(title: s.displayName, subtitle: "연결되어 있지 않음 — 드라이브를 연결하세요", leading: .icon("externaldrive.badge.xmark"))
                                .opacity(0.5)
                        }
                    } header: { Text("연결 안 된 드라이브") }
                }
                Section("AllPlayer 플레이리스트") {
                    Button { nameText = ""; showNewPlaylist = true } label: {
                        Label("새 플레이리스트…", systemImage: "plus")
                    }
                    ForEach(fw.library?.playlists ?? []) { p in
                        NavigationLink(value: FilesRoute.playlist(id: p.id, title: p.name)) {
                            LibraryRow(title: p.name,
                                       subtitle: "\(p.tracks.count)곡" + ((p.partialPaths?.count ?? 0) > 0 ? " · 한쪽 서버에만 있는 곡 \(p.partialPaths!.count)" : ""),
                                       leading: .icon("music.note.list"))
                        }
                        .contextMenu { editMenu(p) }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if p.id != fwFavoritesPlaylistID {
                                Button(role: .destructive) { deleting = p } label: { Label("삭제", systemImage: "trash") }
                                Button { nameText = p.name; renaming = p } label: { Label("이름", systemImage: "pencil") }.tint(.blue)
                            }
                        }
                    }
                    NavigationLink(value: FilesRoute.cached) {
                        let items = fw.cachedTracks?.items ?? []
                        LibraryRow(title: "받아 둔 곡",
                                   subtitle: fw.cachedTracks == nil ? "미리 받아 둔 곡·보관 중인 곡 보기"
                                       : "미리 받음 \(items.filter(\.pinned).count)곡 · 보관 중 \(items.filter { !$0.pinned }.count)곡",
                                   leading: .icon("arrow.down.circle"))
                    }
                    NavigationLink(value: FilesRoute.status) {
                        let failed = fw.cachedTracks?.failures?.count ?? 0
                        let newCount = (fw.cachedTracks?.keptFolders ?? []).compactMap { $0.recentNew?.count }.reduce(0, +)
                        LibraryRow(title: "받아 두기 상태",
                                   subtitle: !fw.missingFeatures.isEmpty ? "본체 앱 갱신 필요 — 일부 기능 사용 불가"
                                       : (failed > 0 ? "실패한 곡 \(failed)곡" : (newCount > 0 ? "✨ 새 곡 \(newCount)곡 발견" : "용량·이어받기·실패 기록")),
                                   leading: .icon("stethoscope"))
                    }
                    if let n = fw.library?.trashedPlaylists?.count, n > 0 {
                        NavigationLink(value: FilesRoute.trash) {
                            LibraryRow(title: "최근 삭제", subtitle: "\(n)개 · 30일 동안 복구할 수 있음", leading: .icon("trash"))
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .bottomClearance()
        .navigationTitle("외장하드")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { if fw.isConnected { fw.requestLibrary() } else { fw.rescan() } }
        .onAppear { if fw.isConnected { fw.requestLibrary(); fw.requestCachedTracks() } }
        .onChange(of: fw.needsPINEntry) { _, needs in if needs { pin = ""; showPIN = true } }
        .alert("새 플레이리스트", isPresented: $showNewPlaylist) {
            TextField("이름", text: $nameText)
            Button("만들기") { app.createFilesPlaylist(name: nameText, tracks: []); refreshSoon() }
            Button("취소", role: .cancel) {}
        }
        .alert("이름 바꾸기", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("이름", text: $nameText)
            Button("바꾸기") {
                let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if let p = renaming, !name.isEmpty { fw.send(.renamePlaylist(playlistID: p.id, name: name)); refreshSoon() }
                renaming = nil
            }
            Button("취소", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("플레이리스트 '\(deleting?.name ?? "")' 을(를) 삭제할까요? (음악 파일은 지워지지 않습니다)",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("삭제", role: .destructive) {
                if let p = deleting { fw.send(.deletePlaylist(playlistID: p.id)); refreshSoon() }
                deleting = nil
            }
            Button("취소", role: .cancel) { deleting = nil }
        }
        .alert("\(fw.playerName ?? "AllPlayer") PIN", isPresented: $showPIN) {
            TextField("PIN", text: $pin).keyboardType(.numberPad)
            Button("연결") { fw.authenticate(with: pin.trimmingCharacters(in: .whitespaces)) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("\(fw.playerName ?? "본체")의 PIN 을 입력하세요. (본체 기기의 설정 ▸ 역할에 있습니다)" + (fw.authError.map { "\n" + $0 } ?? ""))
        }
    }
}

// MARK: - 폴더

private extension String {
    var apEmptyToNil: String? { isEmpty ? nil : self }
}

/// 받아 둔 곡 표시용 색인. 집·학교 서버처럼 최상위 폴더만 다른 **다른 서버**의 같은 곡(최상위 폴더를 뺀 경로가 같음)도
/// 받아 둔 것으로 센다(본체의 `TrackCache.mirrorKey` 와 같은 규칙). 같은 서버 안의 다른 최상위 폴더(예: FLAC/DSD)는
/// 같은 곡으로 보지 않는다.
struct CachedIndex {
    var exact = Set<String>()                       // 서버\n경로
    var mirror: [String: Set<String>] = [:]         // 상대경로 → 받아 둔 서버들
    var folderExact: [String: Int] = [:]            // 서버\n폴더 → 곡 수
    var folderMirror: [String: [String: Int]] = [:] // 상대 폴더 → (서버 → 곡 수)

    /// 최상위 폴더를 뺀 경로. '폴더 + 파일' 이상일 때만 있다.
    static func relKey(_ path: String) -> String? {
        let parts = path.split(separator: "/").filter { !$0.isEmpty }
        guard parts.count >= 3 else { return nil }
        return parts.dropFirst().joined(separator: "/")
    }

    init() {}

    init(_ c: FWRemoteCachedTracks?) {
        for i in c?.items ?? [] {
            guard let s = i.sourceID, let p = i.path else { continue }
            exact.insert(s + "\n" + p)
            var dir = (p as NSString).deletingLastPathComponent
            while true {
                folderExact[s + "\n" + dir, default: 0] += 1
                if dir.isEmpty { break }
                dir = (dir as NSString).deletingLastPathComponent
            }
            guard let rel = Self.relKey(p) else { continue }
            mirror[rel, default: []].insert(s)
            var rdir = (rel as NSString).deletingLastPathComponent
            while !rdir.isEmpty {
                folderMirror[rdir, default: [:]][s, default: 0] += 1
                rdir = (rdir as NSString).deletingLastPathComponent
            }
        }
    }

    /// 이 곡을 본체가 받아 두었는가(다른 서버에 받은 같은 곡 포함)
    func contains(sourceID: String, path: String) -> Bool {
        if exact.contains(sourceID + "\n" + path) { return true }
        guard let rel = Self.relKey(path), let others = mirror[rel] else { return false }
        return others.contains { $0 != sourceID }
    }

    /// 이 서버의 이 폴더 아래 받아 둔 곡 수(다른 서버에 받은 같은 곡 포함)
    func count(sourceID: String, dir: String) -> Int {
        let own = folderExact[sourceID + "\n" + dir] ?? 0
        let parts = dir.split(separator: "/").filter { !$0.isEmpty }
        guard parts.count >= 2,
              let others = folderMirror[parts.dropFirst().joined(separator: "/")] else { return own }
        return max(own, others.filter { $0.key != sourceID }.map(\.value).max() ?? 0)
    }
}

private struct FilesFolderScreen: View {
    /// 폴더 '늘 받아 두기' 켜기/끄기(새 곡이 생기면 본체가 알아서 받는다)
    @ViewBuilder private func keepFolderButton(path: String, title: String) -> some View {
        let on = fw.isKeptFolder(sourceID: sourceID, path: path)
        Button { fw.setKeepFolder(sourceID: sourceID, path: path, title: title, on: !on) } label: {
            Label(on ? "늘 받아 두기 끄기" : "늘 받아 두기 켜기(새 곡도 자동)",
                  systemImage: on ? "arrow.down.circle.fill" : "arrow.down.circle.dotted")
        }
        .disabled((fw.state?.protocolVersion ?? 0) < 23)
    }

    /// 폴더 줄 밑의 받아 둔 곡 현황("N곡 중 M곡 받아 둠" / "모두 받아 둠")
    private func cachedFolderSubtitle(path: String) -> String? {
        let key = sourceID + "\n" + path
        let n = cachedKeys.count(sourceID: sourceID, dir: path)
        var parts: [String] = []
        if n > 0 {
            if let total = fw.cachedTracks?.folderTotals?[key], total > 0 {
                parts.append(n >= total ? "⬇︎ 모두 받아 둠 (\(total)곡)" : "⬇︎ \(total)곡 중 \(n)곡 받아 둠")
            } else {
                parts.append("⬇︎ 받아 둔 곡 \(n)곡")
            }
        }
        if let f = fw.cachedTracks?.keptFolders?.first(where: { $0.sourceID == sourceID && $0.path == path }) {
            parts.append(f.recentNew.map { "✨ 새 곡 \($0.count)곡" } ?? "늘 받아 두는 중")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let sourceID: String
    let path: String
    let title: String
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var artFolder: String?
    @State private var showFolderArtPicker = false
    @State private var pickedFolderArt: PhotosPickerItem?
    @State private var predownloadRequest: PredownloadRequest?
    /// 선택해서 받기: 선택 모드와 고른 항목(경로)
    @State private var selecting = false
    @State private var selectedPaths: Set<String> = []
    /// 본체에 받아 둔 곡(서버 + 경로). 파일 홈에서 이미 받아 온 목록을 쓴다
    @State private var cachedKeys = CachedIndex()
    /// 폴더(하위 포함)별로 받아 둔 곡 수 — 키는 서버 + "\n" + 폴더 경로
        /// 서버에 닿지 않을 때 받아 둔 곡만 보이게 하는 스위치
    @AppStorage("apphone.filesCachedOnly") private var cachedOnly = false
    private var serverDown: Bool { fw.library?.unreachableSources?.contains(sourceID) == true }

    var body: some View {
        Group {
            if let listing = fw.listing(sourceID: sourceID, path: path) {   // 잠깐 끊겨도 보던 목록은 그대로 둔다
                if let error = listing.error, !error.isEmpty {
                    LibraryPlaceholder(icon: "exclamationmark.triangle", text: error)
                } else if listing.items.isEmpty {
                    LibraryPlaceholder(icon: "folder", text: "비어 있는 폴더입니다.")
                } else {
                    list(listing)
                }
            } else if !fw.isConnected {
                LibraryPlaceholder(icon: "externaldrive", text: "AllPlayer 와 연결되면 폴더가 보입니다. (\(fw.status.text))")
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("불러오는 중…").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(title.isEmpty ? "폴더" : title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if selecting {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    let all = fw.listing(sourceID: sourceID, path: path)?.items ?? []
                    Button(selectedPaths.count == all.count ? "해제" : "전체") {
                        selectedPaths = selectedPaths.count == all.count ? [] : Set(all.map(\.path))
                    }
                    Button("받기 \(selectedPaths.count)") { requestSelectedDownload() }
                        .disabled(selectedPaths.isEmpty)
                    Button("취소") { selecting = false; selectedPaths = [] }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    let direct = fw.listing(sourceID: sourceID, path: path).map { FWMapping.audioTracks(in: $0) } ?? []
                    Button { selecting = true; selectedPaths = [] } label: {
                        Label("선택해서 미리 받기", systemImage: "checkmark.circle")
                    }
                    Divider()
                    let name = title.isEmpty ? "폴더" : title
                    Button { app.placeFolder(sourceID: sourceID, path: path, directTracks: direct, .now, label: name) } label: {
                        Label("이 폴더 전체 지금 재생", systemImage: "play.fill")
                    }
                    Button { app.placeFolder(sourceID: sourceID, path: path, directTracks: direct, .next, label: name) } label: {
                        Label("이 폴더 전체 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button { app.placeFolder(sourceID: sourceID, path: path, directTracks: direct, .later, label: name) } label: {
                        Label("이 폴더 전체 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    Divider()
                    Button { predownloadRequest = .folder(sourceID: sourceID, path: path, title: name) } label: {
                        Label("이 폴더 미리 받아 두기", systemImage: "arrow.down.circle")
                    }
                    keepFolderButton(path: path, title: name)
                    Divider()
                    folderArtworkMenu(folder: path)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(!fw.isConnected || selecting)
            }
        }
        .photosPicker(isPresented: $showFolderArtPicker, selection: $pickedFolderArt, matching: .images)
        .onChange(of: pickedFolderArt) { _, item in
            guard let item, let folder = artFolder else { return }
            pickedFolderArt = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let jpeg = Self.jpeg600(from: data) else { return }
                await MainActor.run { fw.setFolderArtwork(sourceID: sourceID, folder: folder, jpeg: jpeg) }
            }
        }
        // 요청이나 응답이 유실돼도 "불러오는 중…"에 멈추지 않게 몇 번 다시 요청한다
        .modifier(PredownloadConfirm(fw: fw, request: $predownloadRequest))
        .onChange(of: fw.cachedTracks) { c in cachedKeys = CachedIndex(c) }
        .task { cachedKeys = CachedIndex(fw.cachedTracks) }
        .task(id: "\(fw.isConnected)|\(path)") {
            guard fw.isConnected else { return }
            for attempt in 0..<4 {
                if fw.hasFreshListing(sourceID: sourceID, path: path) { return }
                fw.browse(sourceID: sourceID, path: path)
                try? await Task.sleep(nanoseconds: UInt64(2 + attempt) * 1_000_000_000)
            }
        }
    }

    /// 폴더 앨범아트 메뉴: 이미지 선택 / 온라인에서 다시 찾기 / 제거 (그 폴더 바로 아래 곡 전체, SMB 면 폴더의 cover.jpg)
    @ViewBuilder private func folderArtworkMenu(folder: String) -> some View {
        Button { artFolder = folder; showFolderArtPicker = true } label: {
            Label("폴더 앨범아트 선택…", systemImage: "photo.on.rectangle")
        }
        Button { fw.refreshFolderArtwork(sourceID: sourceID, folder: folder) } label: {
            Label("폴더 앨범아트 다시 찾기", systemImage: "photo.badge.arrow.down")
        }
        Button { fw.applyFolderCoverToAll(sourceID: sourceID, folder: folder) } label: {
            Label("폴더 표지를 하위 모든 곡에 적용", systemImage: "photo.stack")
        }
        Button(role: .destructive) { fw.removeFolderArtwork(sourceID: sourceID, folder: folder) } label: {
            Label("폴더 앨범아트 제거", systemImage: "photo.badge.minus")
        }
    }

    /// 고른 사진을 긴 쪽 600px 의 JPEG 로 줄인다.
    private static func jpeg600(from data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let scale = min(1, 600 / max(max(image.size.width, image.size.height), 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let small = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return small.jpegData(compressionQuality: 0.85)
    }

    private func list(_ listing: FWRemoteListing) -> some View {
        let dirs = listing.items.filter { $0.kind == .directory }
        let audio = listing.items.filter { $0.kind != .directory }
        // iPad(넓은 화면): 폴더 | 곡 두 칸으로 나눠 보여 준다
        if sizeClass == .regular, !dirs.isEmpty, !audio.isEmpty {
            return AnyView(HStack(spacing: 0) {
                itemList(listing, items: dirs, showVia: true)
                    .frame(maxWidth: 360)
                Divider()
                itemList(listing, items: audio, showVia: false)
            })
        }
        return AnyView(itemList(listing, items: listing.items, showVia: true))
    }

    private func itemList(_ listing: FWRemoteListing, items: [FWRemoteFileItem], showVia: Bool) -> some View {
        let tracks = FWMapping.audioTracks(in: listing)
        return ScrollViewReader { proxy in
            List {
                if showVia, let via = listing.via {
                    Label("이 서버에 닿지 않아 '\(via)' 의 같은 폴더를 보여 줍니다", systemImage: "arrow.triangle.swap")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if serverDown {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("서버에 닿지 않음 · 받아 둔 곡만 재생됩니다", systemImage: "wifi.slash")
                            .font(.footnote).foregroundStyle(.orange)
                        Toggle("받아 둔 곡만 보기", isOn: $cachedOnly).font(.footnote)
                    }
                }
                ForEach(items.filter { item in
                    guard serverDown, cachedOnly else { return true }
                    return item.kind == .directory
                        ? cachedKeys.count(sourceID: sourceID, dir: item.path) > 0
                        : cachedKeys.contains(sourceID: sourceID, path: item.path)
                }) { item in
                    if selecting {
                        selectableRow(item)
                    } else {
                    switch item.kind {
                    case .directory:
                        NavigationLink(value: FilesRoute.folder(sourceID: sourceID, path: item.path, title: item.name)) {
                            LibraryRow(title: item.name,
                                       subtitle: cachedFolderSubtitle(path: item.path),
                                       leading: .icon("folder.fill"))
                        }
                        .contextMenu {
                            Button { predownloadRequest = .folder(sourceID: sourceID, path: item.path, title: item.name) } label: {
                                Label("미리 받아 두기", systemImage: "arrow.down.circle")
                            }
                            keepFolderButton(path: item.path, title: item.name)
                            Divider()
                            folderArtworkMenu(folder: item.path)
                        }
                        .id(item.path)
                    case .audio:
                        FileTrackRow(app: app, fw: fw, sourceID: sourceID, item: item, folderTracks: tracks,
                                     cached: cachedKeys.contains(sourceID: sourceID, path: item.path))
                            .id(item.path)
                            .listRowBackground(isLocated(item) ? app.themeAccent.opacity(0.25) : nil)
                    }
                    }
                }
            }
            .listStyle(.plain)
            .bottomClearance()
            .refreshable { fw.browse(sourceID: sourceID, path: path) }
            .onAppear { revealLocated(in: listing, proxy: proxy) }
            .onChange(of: app.locatedFile) { _, _ in revealLocated(in: listing, proxy: proxy) }
        }
    }

    /// 선택 모드의 한 줄: 탭하면 고르거나 뺀다
    @ViewBuilder private func selectableRow(_ item: FWRemoteFileItem) -> some View {
        let on = selectedPaths.contains(item.path)
        Button {
            if on { selectedPaths.remove(item.path) } else { selectedPaths.insert(item.path) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(on ? app.themeAccent : Color.secondary)
                LibraryRow(title: item.name,
                           subtitle: item.kind == .directory ? cachedFolderSubtitle(path: item.path)
                               : (cachedKeys.contains(sourceID: sourceID, path: item.path) ? "⬇︎ 받아 둠" : nil),
                           leading: .icon(item.kind == .directory ? "folder.fill" : "music.note"))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(item.path)
    }

    /// 고른 폴더와 곡을 한꺼번에 미리 받아 둔다(예상 용량 확인 포함)
    private func requestSelectedDownload() {
        guard let listing = fw.listing(sourceID: sourceID, path: path) else { return }
        let chosen = listing.items.filter { selectedPaths.contains($0.path) }
        let folders = chosen.filter { $0.kind == .directory }.map(\.path)
        let tracks = chosen.filter { $0.kind == .audio }.map { FWMapping.queueTrack(sourceID: sourceID, item: $0) }
        guard !folders.isEmpty || !tracks.isEmpty else { return }
        let first = chosen.first?.name ?? ""
        let title = chosen.count == 1 ? first : "\(first) 외 \(chosen.count - 1)개"
        predownloadRequest = .selection(sourceID: sourceID, folders: folders, tracks: tracks, title: title)
        selecting = false
        selectedPaths = []
    }

    private func isLocated(_ item: FWRemoteFileItem) -> Bool {
        app.locatedFile == AppModel.FileLocation(sourceID: sourceID, path: item.path)
    }

    /// "파일 위치 보기"로 열렸으면 그 곡으로 스크롤하고, 몇 초 뒤 강조를 끈다.
    private func revealLocated(in listing: FWRemoteListing, proxy: ScrollViewProxy) {
        guard let loc = app.locatedFile, loc.sourceID == sourceID,
              listing.items.contains(where: { $0.path == loc.path }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            withAnimation { proxy.scrollTo(loc.path, anchor: .center) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if app.locatedFile == loc { withAnimation { app.locatedFile = nil } }
        }
    }
}

// MARK: - PhoneToPad 곡 행과 같은 구성 (☆ · 앨범아트 자리 · 제목/부제 · 길이 · ⋯)

/// 곡 행 맨 앞의 별 — PhoneToPad 의 곡 목록과 같은 모양(좁은 20pt, 켜지면 노란색). FWPlayer 의 Favorites 에 넣고 뺀다.
struct FileStar: View {
    @ObservedObject var fw: FWPlayerClient
    let track: FWRemoteQueueTrack?

    var body: some View {
        let on = track.map { fw.isFavorite($0) } ?? false
        Button {
            guard let track else { return }
            Haptics.light()
            fw.toggleFavorite(track)
        } label: {
            Image(systemName: on ? "star.fill" : "star")
                .font(.system(size: 11))
                .foregroundStyle(on ? Color.yellow : Color.white.opacity(0.28))
                .frame(width: 20, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(track == nil)
        .opacity(track == nil && !on ? 0.25 : 1)
        .accessibilityLabel(on ? "즐겨찾기 해제" : "즐겨찾기에 추가")
    }
}

/// 재생 화면 제목 줄의 별(파일 재생 중) — Apple Music 곡의 별 버튼과 같은 모양
struct FilesNowPlayingStar: View {
    @ObservedObject var fw: FWPlayerClient
    let track: FWRemoteQueueTrack

    var body: some View {
        let on = fw.isFavorite(track)
        Button {
            Haptics.light()
            fw.toggleFavorite(track)
        } label: {
            Image(systemName: on ? "star.fill" : "star")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(on ? Color.yellow : Color.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.white.opacity(0.18)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "즐겨찾기 해제" : "즐겨찾기에 추가")
    }
}

/// 파일 곡 한 행 — PhoneToPad 의 곡 행과 같은 구성: ☆ · 앨범아트 자리 · 제목/부제 · 길이 · ⋯ 메뉴.
/// 재생 중인 곡은 앨범아트 위에 스피커 배지, 이미 재생한 곡(dim)은 흐리게.
/// 파일 대기열 행의 순서 이동·제거 동작
struct FileRowEdit {
    var moveUp: () -> Void
    var moveDown: () -> Void
    var canMoveUp: Bool
    var canMoveDown: Bool
    var remove: (() -> Void)?
    var removeLabel = "대기열에서 제거"
}

private struct FileSongRow<MenuItems: View>: View {
    let app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let track: FWRemoteQueueTrack?
    let title: String
    var subtitle: String? = nil
    var duration: Double? = nil
    var art: Data? = nil
    var isCurrent = false
    var dim = false
    /// 대기열 행에서만: 위/아래 이동·제거(플레이리스트 항목 뒤에 둔다 — Apple Music 행과 같은 순서)
    var edit: FileRowEdit? = nil
    let onTap: () -> Void
    @ViewBuilder let menu: () -> MenuItems

    @State private var showNewPlaylist = false
    @State private var newPlaylistName = ""
    @State private var showArtPicker = false
    @State private var pickedArt: PhotosPickerItem?

    /// 재생 중인 곡의 큰 커버, 없으면 이 폰가 보내 준 목록용 작은 커버
    private var shownArt: Data? {
        art ?? track.flatMap { fw.thumbByTrack[FWPlayerClient.thumbID($0)] }
    }

    var body: some View {
        HStack(spacing: 0) {
            FileStar(fw: fw, track: track)
            Button {
                Haptics.light()
                onTap()
            } label: {
                LibraryRow(title: title, subtitle: subtitle, duration: duration,
                           leading: shownArt.map { LibraryRow.Leading.art($0) } ?? .icon("music.note"),
                           highlight: isCurrent ? app.themeAccent : nil, playing: isCurrent)
                    .opacity(dim ? 0.6 : 1)
            }
            .buttonStyle(.plain)
            Menu {
                fullMenu
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("\(title) 메뉴")
            }
            .buttonStyle(.plain)
        }
        .contextMenu { fullMenu }      // 행을 길게 눌러도 같은 메뉴
        .onAppear { if let track { fw.requestThumbnail(for: track) } }
        .photosPicker(isPresented: $showArtPicker, selection: $pickedArt, matching: .images)
        .onChange(of: pickedArt) { _, item in
            guard let item, let track else { return }
            pickedArt = nil
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data) else { return }
                let longest = max(image.size.width, image.size.height)
                let scale = min(1, 600 / max(longest, 1))
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                let small = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                if let jpeg = small.jpegData(compressionQuality: 0.85) {
                    await MainActor.run { fw.setArtwork(for: track, jpeg: jpeg) }
                }
            }
        }
        .alert("새 플레이리스트", isPresented: $showNewPlaylist) {
            TextField("이름", text: $newPlaylistName)
            Button("만들기") {
                if let track { app.createFilesPlaylist(name: newPlaylistName, tracks: [track]) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("AllPlayer 에 새 플레이리스트를 만들고 이 곡을 넣습니다.")
        }
    }

    /// Apple Music 곡 메뉴와 같은 순서: 재생·대기열 항목 → 플레이리스트에 추가 → 위/아래 이동·제거 → 폴더로 이동(Apple Music 의 "앨범으로 이동" 자리)
    @ViewBuilder private var fullMenu: some View {
        menu()
        if let track { addToPlaylistMenu(track) }
        if let edit {
            Divider()
            Button(action: edit.moveUp) { Label("위로 이동", systemImage: "arrow.up") }
                .disabled(!edit.canMoveUp)
            Button(action: edit.moveDown) { Label("아래로 이동", systemImage: "arrow.down") }
                .disabled(!edit.canMoveDown)
            if let remove = edit.remove {
                Button(role: .destructive, action: remove) { Label(edit.removeLabel, systemImage: "trash") }
            }
        }
        if let track {
            Divider()
            locateButton(track)
            // 메뉴가 길어 화면 아래가 잘리므로 앨범아트 항목은 하위 메뉴로 묶는다
            Menu {
                Button {
                    Haptics.light()
                    fw.refreshArtwork(for: track)
                } label: { Label("다시 찾기", systemImage: "photo.badge.arrow.down") }
                Button { showArtPicker = true } label: { Label("선택…", systemImage: "photo.on.rectangle") }
                Button(role: .destructive) {
                    Haptics.light()
                    fw.removeArtwork(for: track)
                } label: { Label("제거", systemImage: "photo.badge.minus") }
            } label: { Label("앨범아트", systemImage: "photo") }
        }
    }

    /// "폴더로 이동" — 그 곡이 들어 있는 폴더를 연다
    private func locateButton(_ track: FWRemoteQueueTrack) -> some View {
        Button { app.showFileLocation(sourceID: track.sourceID, path: track.path) } label: {
            Label("폴더로 이동", systemImage: "folder")
        }
    }

    /// "플레이리스트에 추가 ▸" — AllPlayer 의 플레이리스트 목록(즐겨찾기 포함)과 "새 플레이리스트…"
    @ViewBuilder
    private func addToPlaylistMenu(_ track: FWRemoteQueueTrack) -> some View {
        Menu {
            Button {
                newPlaylistName = ""
                showNewPlaylist = true
            } label: {
                Label("새 플레이리스트…", systemImage: "plus")
            }
            let playlists = fw.library?.playlists ?? []
            if !playlists.isEmpty { Divider() }
            ForEach(playlists) { playlist in
                Button(playlist.name) { app.addFilesToPlaylist(playlist, tracks: [track]) }
            }
        } label: {
            Label("플레이리스트에 추가", systemImage: "music.note.list")
        }
        .disabled(!fw.isConnected)
    }
}

/// 폴더 안의 파일 한 곡 행
private struct FileTrackRow: View {
    let app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let sourceID: String
    let item: FWRemoteFileItem
    let folderTracks: [FWRemoteQueueTrack]
    /// 본체에 받아 둔 곡이면 크기 앞에 표시한다
    var cached = false

    private var track: FWRemoteQueueTrack { FWMapping.queueTrack(sourceID: sourceID, item: item) }
    private var index: Int { folderTracks.firstIndex { $0.path == item.path } ?? 0 }
    /// 서버가 닿지 않는데 받아 둔 곡도 아니면 재생할 수 없다
    private var offlineBlocked: Bool {
        fw.library?.unreachableSources?.contains(sourceID) == true && !cached
    }
    private var isCurrent: Bool {
        guard let c = fw.currentTrack else { return false }
        return c.sourceID == sourceID && c.path == item.path
    }

    var body: some View {
        FileSongRow(app: app, fw: fw, track: track, title: track.title,
                    subtitle: [cached ? "⬇︎ 받아 둠" : nil, item.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }]
                        .compactMap { $0 }.joined(separator: " · ").apEmptyToNil,
                    art: isCurrent ? fw.currentTrack.flatMap { fw.artworkByTrack[$0.id] } : nil,
                    isCurrent: isCurrent,
                    dim: offlineBlocked,
                    onTap: {
                        if offlineBlocked { app.showToast("서버에 닿지 않아 재생할 수 없습니다. 받아 둔 곡만 재생됩니다"); return }
                        app.playFilesFrom(folderTracks, startAt: index)
                    }) {   // 탭: 이 폴더에서 이 곡부터(듣던 대기열은 지우지 않고 뒤로 민다)
            SongPlaybackItems(
                playNow: { app.playFilesNow([track]) },
                playFromHere: { app.playFilesFrom(folderTracks, startAt: index) },
                playNext: { app.queueFiles([track], next: true, label: track.title) },
                addToQueue: { app.queueFiles([track], next: false, label: track.title) },
                nextFromHere: { app.queueFiles(Array(folderTracks[index...]), next: true, label: "여기부터 \(folderTracks.count - index)곡") },
                queueFromHere: { app.queueFiles(Array(folderTracks[index...]), next: false, label: "여기부터 \(folderTracks.count - index)곡") })
            Divider()
            Button { fw.predownload(tracks: [track]) } label: { Label("이 곡 미리 받아 두기", systemImage: "arrow.down.circle") }
        }
        // 다른 곡 목록과 같은 스와이프: 오른쪽으로 밀면 다음에 재생, 왼쪽으로 밀면 대기열에 추가
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button { app.queueFiles([track], next: true, label: track.title) } label: {
                Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .tint(.blue)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button { app.queueFiles([track], next: false, label: track.title) } label: {
                Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
            }
            .tint(.orange)
        }
    }
}

// MARK: - FWPlayer 플레이리스트

private struct FilesPlaylistScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let playlistID: String
    let title: String
    /// 드라이브별 보기: nil 이면 전체, 아니면 그 소스(드라이브)의 곡만
    @State private var filterSource: String?
    @Environment(\.dismiss) private var dismiss
    @State private var editMode: EditMode = .inactive
    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmDelete = false
    @State private var confirmClear = false
    @State private var predownloadRequest: PredownloadRequest?
    /// 본체에 받아 둔 곡(서버 + 경로) — 서버가 닿지 않을 때 재생 가능 여부 판단용
    @State private var cachedKeys = CachedIndex()
    @State private var selecting = false
    @State private var selected: Set<String> = []

    /// 선택해서 지우기에 쓰는 목록(실제 번호가 id — 드라이브 필터가 켜져 있어도 맞는 곡이 지워진다)
    private var selectSections: [QueueSelectSection] {
        let all = playlist?.tracks ?? []
        return [QueueSelectSection(id: "pl", title: "\(title) (\(shownIndices.count)곡)",
                                   items: shownIndices.map { QueueSelectItem(id: "pl-\($0)", title: all[$0].title, subtitle: nil) })]
    }

    private func deleteSelected() {
        let indices = selected.compactMap { $0.hasPrefix("pl-") ? Int($0.dropFirst(3)) : nil }.sorted()
        guard !indices.isEmpty else { return }
        fw.send(.removePlaylistEntry(playlistID: playlistID, at: indices))
        refreshSoon()
        app.showToast("\(indices.count)곡을 플레이리스트에서 뺐습니다")
        Haptics.success()
        selected = []
        selecting = false
    }

    /// 즐겨찾기처럼 이름 바꾸기·삭제를 못 하는 기본 플레이리스트
    private var isBuiltIn: Bool { playlistID == fwFavoritesPlaylistID }
    /// 지금 보이는 곡이 플레이리스트 안에서 놓인 실제 번호(드라이브 필터가 켜져 있으면 건너뛴다)
    private var shownIndices: [Int] {
        let all = playlist?.tracks ?? []
        guard let f = filterSource else { return Array(all.indices) }
        return all.indices.filter { all[$0].sourceID == f }
    }
    /// 플레이리스트를 고친 뒤 목록을 다시 받는다(플레이어가 알려 주기 전에 화면을 맞춘다)
    private func refreshSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { fw.requestLibrary() }
    }

    private var playlist: FWRemotePlaylist? { fw.library?.playlists.first { $0.id == playlistID } }

    /// 연결돼 있지 않은 드라이브의 곡들이 플레이리스트 안에서 놓인 자리(번호)
    private var offlineIndices: [Int] {
        guard let lib = fw.library else { return [] }
        let live = Set(lib.sources.map(\.id))
        return (playlist?.tracks ?? []).enumerated().filter { !live.contains($0.element.sourceID) }.map(\.offset)
    }

    /// 지금 보이는 곡(드라이브 필터 적용). 재생·전체 재생도 이 목록을 쓴다.
    private var shown: [FWRemoteQueueTrack] {
        let all = playlist?.tracks ?? []
        guard let f = filterSource else { return all }
        return all.filter { $0.sourceID == f }
    }

    /// 이 플레이리스트에 곡이 있는 드라이브들(연결 여부와 이름)
    private var driveChoices: [(id: String, name: String, connected: Bool)] {
        guard let lib = fw.library else { return [] }
        var seen = Set<String>(); var out: [(String, String, Bool)] = []
        for t in playlist?.tracks ?? [] where seen.insert(t.sourceID).inserted {
            if let s = lib.sources.first(where: { $0.id == t.sourceID }) { out.append((t.sourceID, s.displayName, true)) }
            else { out.append((t.sourceID, lib.missingSources?.first { $0.id == t.sourceID }?.displayName ?? "알 수 없는 드라이브", false)) }
        }
        return out
    }

    /// 원래 드라이브는 없지만 다른 드라이브에서 대신 재생을 시도할 곡인가
    private func substituted(_ t: FWRemoteQueueTrack) -> Bool {
        guard let lib = fw.library, lib.substitutesMissing == true, t.sourceID.hasPrefix("local:"),
              !lib.sources.contains(where: { $0.id == t.sourceID }) else { return false }
        return true
    }

    /// 곡이 있는 서버가 지금 닿지 않으면 그 서버 이름(재생을 시도하지 않는다)
    private func unreachable(_ t: FWRemoteQueueTrack) -> String? {
        guard let lib = fw.library, lib.unreachableSources?.contains(t.sourceID) == true else { return nil }
        if cachedKeys.contains(sourceID: t.sourceID, path: t.path) { return nil }      // 본체에 받아 둔 곡은 서버가 닿지 않아도 재생된다
        return lib.sources.first { $0.id == t.sourceID }?.displayName ?? "서버"
    }

    /// 서버는 닿지 않지만 본체에 받아 둔 곡이라 재생할 수 있는가
    private func offlineCached(_ t: FWRemoteQueueTrack) -> Bool {
        fw.library?.unreachableSources?.contains(t.sourceID) == true && cachedKeys.contains(sourceID: t.sourceID, path: t.path)
    }

    /// 곡이 있는 드라이브가 지금 연결돼 있지 않으면 그 드라이브 이름(모르면 빈 문자열), 사용 가능하면 nil
    private func unavailable(_ t: FWRemoteQueueTrack) -> String? {
        guard let lib = fw.library, !lib.sources.contains(where: { $0.id == t.sourceID }) else { return nil }
        // 다른 드라이브에 같은 경로의 파일이 있으면 그것으로 재생을 시도한다(없으면 재생 시 오류)
        if lib.substitutesMissing == true, t.sourceID.hasPrefix("local:") { return nil }
        return lib.missingSources?.first { $0.id == t.sourceID }?.displayName ?? ""
    }

    var body: some View {
        Group {
            if let playlist, !playlist.tracks.isEmpty, selecting {
                QueueSelectionPanel(sections: selectSections, selected: $selected, tint: app.themeAccent,
                                    onDelete: deleteSelected,
                                    onCancel: { selecting = false; selected = [] })
            } else if let playlist, !playlist.tracks.isEmpty {
                List {
                    ForEach(Array(shown.enumerated()), id: \.offset) { i, t in
                        let real = shownIndices.indices.contains(i) ? shownIndices[i] : i
                        let isCurrent = fw.currentTrack.map { $0.sourceID == t.sourceID && $0.path == t.path } ?? false
                        let down = unreachable(t)
                        let off = down ?? unavailable(t)
                        FileSongRow(app: app, fw: fw, track: t, title: t.title,
                                    subtitle: down.map { "\($0) 서버에 닿지 않음" } ?? off.map { $0.isEmpty ? "드라이브 연결 필요" : "\($0) 드라이브 연결 필요" }
                                        ?? (offlineCached(t) ? "서버에 닿지 않음 · 받아 둔 곡으로 재생" : nil)
                                        ?? (substituted(t) ? "다른 드라이브의 같은 곡으로 재생"
                                            : (playlist.partialPaths?.contains(t.path) == true ? "⚠︎ 일부 서버에만 있는 곡" : nil)),
                                    art: isCurrent ? fw.currentTrack.flatMap { fw.artworkByTrack[$0.id] } : nil,
                                    isCurrent: isCurrent,
                                    dim: off != nil,
                                    edit: FileRowEdit(
                                        moveUp: { fw.send(.movePlaylistEntry(playlistID: playlistID, from: [real], to: real - 1)); refreshSoon() },
                                        moveDown: { fw.send(.movePlaylistEntry(playlistID: playlistID, from: [real], to: real + 2)); refreshSoon() },
                                        canMoveUp: filterSource == nil && real > 0,
                                        canMoveDown: filterSource == nil && real < playlist.tracks.count - 1,
                                        remove: { fw.send(.removePlaylistEntry(playlistID: playlistID, at: [real])); refreshSoon() },
                                        removeLabel: "플레이리스트에서 제거"),
                                    onTap: { if off == nil { app.playFilesFrom(shown, startAt: i, playlistID: filterSource == nil ? playlistID : nil) } }) {
                            let rest = (i < shown.count ? Array(shown[i...]) : []).filter { unavailable($0) == nil }   // 연결 안 된 드라이브의 곡은 뺀다
                            SongPlaybackItems(
                                playNow: { app.playFilesNow([t]) },
                                playFromHere: { app.playFilesFrom(shown, startAt: i, playlistID: filterSource == nil ? playlistID : nil) },
                                playNext: { app.queueFiles([t], next: true, label: t.title) },
                                addToQueue: { app.queueFiles([t], next: false, label: t.title) },
                                nextFromHere: { app.queueFiles(rest, next: true, label: "여기부터 \(rest.count)곡") },
                                queueFromHere: { app.queueFiles(rest, next: false, label: "여기부터 \(rest.count)곡") })
                            if off == nil {
                                Divider()
                                Button { fw.predownload(tracks: [t]) } label: { Label("이 곡 미리 받아 두기", systemImage: "arrow.down.circle") }
                            }
                        }
                    }
                    .onMove(perform: filterSource == nil ? { from, to in
                        fw.send(.movePlaylistEntry(playlistID: playlistID, from: Array(from), to: to))
                        refreshSoon()
                    } : nil)
                    .onDelete { offsets in
                        let reals = offsets.compactMap { shownIndices.indices.contains($0) ? shownIndices[$0] : nil }
                        guard !reals.isEmpty else { return }
                        fw.send(.removePlaylistEntry(playlistID: playlistID, at: reals))
                        refreshSoon()
                    }
                }
                .listStyle(.plain)
                .environment(\.editMode, $editMode)
                .bottomClearance()
            } else {
                LibraryPlaceholder(icon: "music.note.list", text: "곡이 없거나 AllPlayer 와 연결되어 있지 않습니다. 외장하드의 곡 ⋯ 메뉴에서 '플레이리스트에 추가'를 고르세요. (오른쪽 위 ⋯ 에서 이름 바꾸기·삭제)")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    let tracks = shown
                    Button { app.placeFiles(tracks, .now, label: title) } label: {
                        Label("전체 지금 재생", systemImage: "play.fill")
                    }
                    Button { app.placeFiles(tracks, .next, label: title) } label: {
                        Label("전체 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button { app.placeFiles(tracks, .later, label: title) } label: {
                        Label("전체 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    Button { predownloadRequest = .tracks(shown, title: title) } label: {
                        Label("미리 받아 두기", systemImage: "arrow.down.circle")
                    }
                    let keeping = fw.library?.playlists.first(where: { $0.id == playlistID })?.keepCached == true
                    Button { fw.setKeepPlaylist(id: playlistID, on: !keeping) } label: {
                        Label(keeping ? "늘 받아 두기 끄기" : "늘 받아 두기 켜기", systemImage: keeping ? "arrow.down.circle.fill" : "arrow.down.circle.dotted")
                    }
                    if driveChoices.count > 1 || filterSource != nil {
                        Divider()
                        Picker("드라이브별 보기", selection: $filterSource) {
                            Text("전체").tag(String?.none)
                            ForEach(driveChoices, id: \.id) { d in
                                Text(d.connected ? d.name : d.name + " (연결 안 됨)").tag(String?.some(d.id))
                            }
                        }
                    }
                    Divider()
                    Button { selected = []; selecting = true } label: {
                        Label("선택하여 지우기", systemImage: "checkmark.circle")
                    }
                    if filterSource == nil {
                        Button {
                            withAnimation { editMode = editMode == .active ? .inactive : .active }
                        } label: {
                            Label(editMode == .active ? "순서 편집 완료" : "순서 편집", systemImage: "arrow.up.arrow.down")
                        }
                    }
                    if !isBuiltIn {
                        Button { renameText = title; showRename = true } label: { Label("이름 바꾸기", systemImage: "pencil") }
                    }
                    Button(role: .destructive) { confirmClear = true } label: { Label("모든 곡 비우기", systemImage: "trash.slash") }
                    if !isBuiltIn {
                        Button(role: .destructive) { confirmDelete = true } label: { Label("플레이리스트 삭제", systemImage: "trash") }
                    }
                    let offline = offlineIndices
                    if !offline.isEmpty {
                        Divider()
                        Button(role: .destructive) {
                            fw.send(.removePlaylistEntry(playlistID: playlistID, at: offline))
                            filterSource = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { fw.requestLibrary() }
                        } label: {
                            Label("연결 안 된 드라이브의 곡 \(offline.count)곡 제거", systemImage: "trash")
                        }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .disabled(!fw.isConnected)
            }
        }
        .alert("이름 바꾸기", isPresented: $showRename) {
            TextField("이름", text: $renameText)
            Button("바꾸기") {
                let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                fw.send(.renamePlaylist(playlistID: playlistID, name: name))
                refreshSoon()
            }
            Button("취소", role: .cancel) {}
        }
        .modifier(PredownloadConfirm(fw: fw, request: $predownloadRequest))
        .onAppear { fw.requestCachedTracks() }
        .onChange(of: fw.cachedTracks) { c in cachedKeys = CachedIndex(c) }
        .task { cachedKeys = CachedIndex(fw.cachedTracks) }
        .confirmationDialog("'\(title)' 의 모든 곡을 비울까요? (플레이리스트는 남습니다)", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("모두 비우기", role: .destructive) {
                fw.send(.clearPlaylist(playlistID: playlistID))
                filterSource = nil
                refreshSoon()
            }
            Button("취소", role: .cancel) {}
        }
        .confirmationDialog("플레이리스트 '\(title)' 을(를) 삭제할까요? (음악 파일은 지워지지 않습니다)", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("삭제", role: .destructive) {
                fw.send(.deletePlaylist(playlistID: playlistID))
                refreshSoon()
                dismiss()
            }
            Button("취소", role: .cancel) {}
        }
    }
}

// MARK: - 파일 재생 대기열 (재생 화면의 대기열 버튼) — PhoneToPad 대기열 화면과 같은 구성

/// 끌고 있는 행(대기열 번호)과 세로 이동량
private struct FilesDragInfo: Equatable {
    var index: Int
    var y: CGFloat
}

private struct FilesRowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 외장하드(파일) 재생 중의 대기열 — FWPlayer 의 대기열이다. Apple Music 대기열과 따로 있다.
/// PhoneToPad 의 대기열 화면과 같은 구성: 위에 반복/셔플/처음부터 재생, 이미 재생한 곡(현재 곡 위, 흐리게), 재생 대기열(현재 곡부터),
/// 행은 ☆ · 앨범아트 자리 · 제목/아티스트 · 길이 · ⋯ · ≡(끌어서 순서 변경). 편집은 곧바로 반영된다.
struct FilesQueueView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    /// true 면 재생 화면 옆 패널로 끼워 넣은 것 — 닫기 버튼을 숨긴다
    var embedded = false
    /// 옆 패널로 떠 있을 때의 닫기(시트가 아니라 dismiss 가 듣지 않는다)
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var showSave = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @GestureState private var drag: FilesDragInfo?
    @State private var rowHeight: CGFloat = 56

    private var queue: [FWRemoteTrack] { fw.state?.queue ?? [] }
    private var hasCurrent: Bool { fw.state?.currentIndex != nil && !queue.isEmpty }
    /// 현재 곡의 대기열 번호(현재 곡이 없으면 0)
    private var cur: Int { hasCurrent ? min(max(fw.state?.currentIndex ?? 0, 0), queue.count - 1) : 0 }
    private var shuffleOn: Bool { fw.state?.isShuffled ?? false }
    private var repeatMode: Int { fw.state?.repeatMode ?? 0 }   // FWPlayer: 0 끔 / 1 전체 / 2 한 곡
    private var repeatLabel: String {
        switch repeatMode { case 1: return "전체 반복"; case 2: return "한 곡 반복"; default: return "반복 안 함" }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                controls
                if queue.isEmpty && app.pendingChain.isEmpty && app.appQueueHistory.isEmpty {
                    LibraryPlaceholder(icon: "music.note.list", text: "파일 재생 대기열이 비어 있습니다. 보관함의 외장하드에서 곡을 고르세요.")
                } else if selecting {
                    QueueSelectionPanel(sections: selectSections, selected: $selected, tint: app.themeAccent,
                                        onDelete: deleteSelected,
                                        onCancel: { selecting = false; selected = [] })
                } else {
                    ScrollViewReader { _ in
                        List {
                            if !queue.isEmpty {
                                Section {
                                    ForEach(cur..<queue.count, id: \.self) { i in
                                        upcomingRow(queue[i], index: i).id("fq-\(i)")
                                    }
                                } header: {
                                    Text("재생 대기열 (\(queue.count - cur)곡)")
                                }
                            }
                            PendingChainSection(app: app)
                            // 재생한 곡은 아래로: 열면 앞으로 재생할 곡이 맨 위에서 시작한다
                            if !app.appQueueHistory.isEmpty {
                                Section {
                                    ForEach(Array(app.appQueueHistory.enumerated()), id: \.offset) { _, e in
                                        Button { app.playEntriesNow([e]) } label: {
                                            LibraryRow(title: e.title, subtitle: e.artist, leading: .icon("music.note"))
                                                .opacity(0.55)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                } header: {
                                    Text("재생한 곡 · Apple Music (\(app.appQueueHistory.count)곡)")
                                }
                            }
                            if hasCurrent, cur > 0 {
                                Section {
                                    ForEach(0..<cur, id: \.self) { i in
                                        playedRow(queue[i], index: i).id("fq-\(i)")
                                    }
                                } header: {
                                    Text("재생한 곡 (\(cur)곡)")
                                }
                            }
                        }
                        .listStyle(.plain)
                        .scrollDisabled(drag != nil || app.queueDragActive)
                        .onPreferenceChange(FilesRowHeightKey.self) { if $0 > 0 { rowHeight = $0 } }
                    }
                }
            }
            .navigationTitle("재생 대기열")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !(queue.isEmpty && app.pendingChain.isEmpty) {
                        Button(selecting ? "선택 끝" : "선택") { selecting.toggle(); selected = [] }
                    }
                    if !embedded { Button("닫기") { if let onClose { onClose() } else { dismiss() } } }
                }
                if !queue.isEmpty {
                    // Apple Music 대기열 화면과 같은 메뉴: 플레이리스트로 저장 · 모두 지우기
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button { showSave = true } label: {
                                Label("플레이리스트로 저장…", systemImage: "text.badge.plus")
                            }
                            Button(role: .destructive) { confirmClear = true } label: {
                                Label("모두 지우기", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
            .confirmationDialog("재생한 \(cur)곡과 대기 중인 \(max(queue.count - cur - 1, 0))곡, 이어서 재생 예정 \(app.pendingChain.count)곡을 모두 지울까요? (재생 중인 곡은 남습니다)",
                                isPresented: $confirmClear, titleVisibility: .visible) {
                Button("모두 지우기", role: .destructive) {
                    fw.clearQueue()
                    app.clearPending()
                    app.showToast("대기열을 모두 지웠습니다. 지금 곡이 끝나면 재생이 멈춥니다")
                }
                Button("취소", role: .cancel) {}
            }
            .sheet(isPresented: $showSave) {
                SaveFilesQueueSheet(fw: fw, tracks: queue, current: cur)
            }
        }
        .presentationDetents([.large])
    }

    // MARK: 여러 곡 선택 삭제

    private var selectSections: [QueueSelectSection] {
        var out: [QueueSelectSection] = []
        let played = hasCurrent ? Array(0..<cur) : []
        if !played.isEmpty {
            out.append(QueueSelectSection(id: "played", title: "재생한 곡 (\(played.count)곡)",
                items: played.map { QueueSelectItem(id: "f-\($0)|\(queue[$0].id)", title: queue[$0].title, subtitle: queue[$0].artistLine ?? queue[$0].album) }))
        }
        // 지금 재생 중인 곡은 고르지 못한다(지우면 재생이 끊긴다)
        let from = hasCurrent ? cur + 1 : 0
        if from < queue.count {
            out.append(QueueSelectSection(id: "upcoming", title: "재생 대기열 (\(queue.count - from)곡)",
                items: (from..<queue.count).map { QueueSelectItem(id: "f-\($0)|\(queue[$0].id)", title: queue[$0].title, subtitle: queue[$0].artistLine ?? queue[$0].album) }))
        }
        if let p = app.pendingSelectSection { out.append(p) }
        return out
    }

    private func deleteSelected() {
        // 고른 곡 = 번호와 곡 id. 고르는 동안 대기열이 바뀌었어도 본체가 id 로 같은 곡을 찾는다.
        let picked = selected.compactMap { s -> (index: Int, id: String)? in
            guard s.hasPrefix("f-"), let bar = s.firstIndex(of: "|"), let i = Int(s[..<bar].dropFirst(2)) else { return nil }
            let id = String(s[s.index(after: bar)...])
            if hasCurrent, i == cur, queue[cur].id == id { return nil }   // 재생 중인 곡은 남긴다
            return (index: i, id: id)
        }.sorted { $0.index < $1.index }
        let indices = picked.map(\.index)
        if !indices.isEmpty { fw.removeFromQueue(at: indices, ids: picked.map(\.id)) }
        let pids = Set(selected.compactMap { $0.hasPrefix("p-") ? String($0.dropFirst(2)) : nil })
        app.removePending(ids: pids)
        app.showToast("\(indices.count + pids.count)곡을 대기열에서 뺐습니다")
        Haptics.success()
        selected = []
        selecting = false
    }

    // MARK: 위쪽 조작(PhoneToPad 대기열 화면과 같은 구성)

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                toggle(title: repeatLabel, icon: repeatMode == 2 ? "repeat.1" : "repeat", on: repeatMode != 0) {
                    Haptics.light(); fw.cycleRepeat()
                }
                toggle(title: "셔플", icon: "shuffle", on: shuffleOn) {
                    Haptics.light(); fw.toggleShuffle()
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)

            Button {
                Haptics.light()
                fw.playIndex(0)
            } label: {
                Label("처음부터 재생", systemImage: "play.fill")
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(app.themeAccent.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            .disabled(queue.isEmpty)
        }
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

    // MARK: 행

    private func artwork(for t: FWRemoteTrack, isCurrent: Bool) -> Data? {
        isCurrent ? fw.artworkByTrack[t.id] : nil
    }

    /// 이미 재생한 곡: 흐리게. 탭하면 그 곡을 다시 재생한다.
    private func playedRow(_ t: FWRemoteTrack, index: Int) -> some View {
        let qt = FWMapping.queueTrack(from: t)
        return FileSongRow(app: app, fw: fw, track: qt, title: t.title, subtitle: t.artistLine ?? t.album,
                           duration: t.duration, dim: true,
                           onTap: { fw.playIndex(index, id: t.id) }) {
            SongPlaybackItems(
                playNow: { fw.playIndex(index, id: t.id) },
                playFromHere: { fw.playIndex(index, id: t.id) },
                playNext: qt.map { q in { app.queueFiles([q], next: true, label: t.title) } },
                addToQueue: qt.map { q in { app.queueFiles([q], next: false, label: t.title) } },
                nextFromHere: { app.queueFiles(fromHere(index), next: true, label: "여기부터 \(fromHere(index).count)곡") },
                queueFromHere: { app.queueFiles(fromHere(index), next: false, label: "여기부터 \(fromHere(index).count)곡") })
            if let q = qt {
                Divider()
                Button { fw.predownload(tracks: [q]) } label: { Label("이 곡 미리 받아 두기", systemImage: "arrow.down.circle") }
            }
        }
    }

    /// 대기열의 이 곡부터 끝까지(파일 곡만)
    private func fromHere(_ index: Int) -> [FWRemoteQueueTrack] {
        queue.dropFirst(index).compactMap { FWMapping.queueTrack(from: $0) }
    }

    /// 현재 곡 + 남은 곡. 현재 곡은 앨범아트 위에 스피커 배지, ≡ 자리는 비워 ⋯ 위치를 맞춘다.
    /// 대기열 곡의 준비 상태(작은 글씨 부제). 본체가 알려 준 곡만 보인다.
    private func readyText(_ t: FWRemoteTrack) -> String? {
        guard let p = fw.queueReady[t.id] else { return nil }
        if p >= 100 { return "준비 100%" }
        if p < 0 { return "스트리밍(아직 안 받음)" }
        return "받는 중 \(p)%"
    }

    private func upcomingRow(_ t: FWRemoteTrack, index: Int) -> some View {
        let isCurrent = hasCurrent && index == cur
        let qt = FWMapping.queueTrack(from: t)
        let isLast = index == queue.count - 1
        return HStack(spacing: 0) {
            FileSongRow(app: app, fw: fw, track: qt, title: t.title, subtitle: [t.artistLine ?? t.album, isCurrent ? nil : readyText(t)].compactMap { $0 }.joined(separator: " · "),
                        duration: t.duration, art: artwork(for: t, isCurrent: isCurrent), isCurrent: isCurrent,
                        edit: FileRowEdit(
                            moveUp: { fw.moveQueue(from: index, id: t.id, to: index - 1) },
                            moveDown: { fw.moveQueue(from: index, id: t.id, to: index + 2) },
                            canMoveUp: !isCurrent && index > cur + 1,
                            canMoveDown: !isCurrent && !isLast,
                            remove: isCurrent ? nil : { fw.removeFromQueue(at: [index], ids: [t.id]) }),
                        onTap: { fw.playIndex(index, id: t.id) }) {
                SongPlaybackItems(
                    playNow: { fw.playIndex(index, id: t.id) },
                    playFromHere: { fw.playIndex(index, id: t.id) },
                    playNext: qt.map { q in { app.queueFiles([q], next: true, label: t.title) } },
                    addToQueue: qt.map { q in { app.queueFiles([q], next: false, label: t.title) } },
                    nextFromHere: { app.queueFiles(fromHere(index), next: true, label: "여기부터 \(fromHere(index).count)곡") },
                    queueFromHere: { app.queueFiles(fromHere(index), next: false, label: "여기부터 \(fromHere(index).count)곡") })
                if let q = qt {
                    Divider()
                    Button { fw.predownload(tracks: [q]) } label: { Label("이 곡 미리 받아 두기", systemImage: "arrow.down.circle") }
                }
            }
            if !isCurrent {
                handle(index: index, id: t.id)
            } else {
                Color.clear.frame(width: 48, height: 48)
            }
        }
        .background(GeometryReader { g in Color.clear.preference(key: FilesRowHeightKey.self, value: g.size.height) })
        // 끄는 동안: 끌고 있는 행은 손가락을 따라가고, 놓을 자리에 선을 그린다
        .offset(y: drag.map { $0.index == index ? $0.y : 0 } ?? 0)
        .zIndex(drag?.index == index ? 1 : 0)
        .background(drag?.index == index ? Color.white.opacity(0.10) : Color.clear)
        .overlay(alignment: dropLineAtTop(index) ? .top : .bottom) {
            if let d = drag, d.index != index, target(from: d.index, translation: d.y) == index {
                Rectangle().fill(app.themeAccent).frame(height: 2)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: !isCurrent) {
            if !isCurrent {
                Button(role: .destructive) { fw.removeFromQueue(at: [index], ids: [t.id]) } label: { Label("제거", systemImage: "trash") }
            }
        }
    }

    /// 이동 손잡이(≡): 위아래로 끌어 순서를 바꾼다. 현재 곡 위(이미 들은 곡 쪽)로는 옮기지 않는다.
    private func handle(index: Int, id: String) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.body)
            .foregroundStyle(drag?.index == index ? app.themeAccent : Color.secondary)
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($drag) { v, state, _ in
                        state = FilesDragInfo(index: index, y: v.translation.height)
                    }
                    .onEnded { v in
                        let to = target(from: index, translation: v.translation.height)
                        guard to != index else { return }
                        // FWPlayer 의 moveQueue 는 '이 번호 앞으로' 이므로 아래로 갈 때는 한 칸 더한다
                        fw.moveQueue(from: index, id: id, to: to > index ? to + 1 : to)
                        Haptics.selection()
                    }
            )
            .accessibilityLabel("순서 이동")
    }

    /// 끌어 옮긴 거리만큼 행을 건너 도착할 대기열 번호(현재 곡 다음 ~ 맨 끝)
    private func target(from: Int, translation: CGFloat) -> Int {
        let steps = Int((translation / max(rowHeight, 40)).rounded())
        return min(max(from + steps, cur + 1), queue.count - 1)
    }

    private func dropLineAtTop(_ index: Int) -> Bool {
        guard let d = drag else { return true }
        return index <= d.index
    }
}


// MARK: - 외장하드 이름 검색 (검색 탭)

/// 검색 탭의 "외장하드" 범위: 이 폰 AllPlayer 의 모든 소스에서 폴더·파일 이름으로 찾는다.
struct FilesSearchView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let query: String

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if !fw.isConnected {
                LibraryPlaceholder(icon: "externaldrive", text: "이 앱의 플레이어가 준비되면 외장하드 음악을 찾을 수 있습니다. (\(fw.status.text))")
            } else if trimmed.isEmpty {
                LibraryPlaceholder(icon: "magnifyingglass", text: "찾을 곡·폴더 이름을 입력하세요.")
            } else if let r = fw.searchResults, r.query == trimmed {
                if r.groups.allSatisfy({ $0.items.isEmpty }) {
                    LibraryPlaceholder(icon: "magnifyingglass", text: "검색 결과가 없습니다.")
                } else {
                    resultList(r)
                }
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("찾는 중…").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 입력이 멈추면 찾는다(타이핑마다 보내지 않는다)
        .task(id: "\(fw.isConnected)|\(trimmed)") {
            guard fw.isConnected, !trimmed.isEmpty else { fw.clearSearch(); return }
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            fw.search(trimmed)
        }
    }

    private func resultList(_ r: FWRemoteSearchResults) -> some View {
        List {
            ForEach(r.groups.filter { !$0.items.isEmpty }) { group in
                Section(group.sourceName) {
                    ForEach(group.items) { item in
                        switch item.kind {
                        case .directory:
                            // 폴더 안의 하위 폴더 링크와 같은 방식(값으로 이동)으로 통일한다
                            NavigationLink(value: FilesRoute.folder(sourceID: group.sourceID, path: item.path, title: item.name)) {
                                LibraryRow(title: item.name, subtitle: nil, leading: .icon("folder.fill"))
                            }
                        case .audio:
                            FileTrackRow(app: app, fw: fw, sourceID: group.sourceID, item: item,
                                         folderTracks: [FWMapping.queueTrack(sourceID: group.sourceID, item: item)])
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .bottomClearance()
    }
}


/// 파일 대기열(재생 중인 곡부터)을 이 폰 AllPlayer 의 새 플레이리스트로 저장하는 시트
private struct SaveFilesQueueSheet: View {
    @ObservedObject var fw: FWPlayerClient
    let tracks: [FWRemoteTrack]
    let current: Int
    @Environment(\.dismiss) private var dismiss
    @State private var name = PlaylistNaming.defaultName(for: Date())
    @State private var includePlayed = false

    private var chosen: [FWRemoteTrack] { includePlayed ? tracks : Array(tracks[min(current, tracks.count)...]) }

    var body: some View {
        NavigationStack {
            Form {
                Section("플레이리스트 이름") { TextField("이름", text: $name) }
                Section {
                    Toggle("이미 재생한 곡 포함 (\(current)곡)", isOn: $includePlayed)
                        .disabled(current == 0)
                } footer: {
                    Text("재생 중인 곡부터 남은 대기열을 저장합니다. 총 \(chosen.count)곡이 재생하는 기기에 새 플레이리스트로 만들어집니다.")
                }
            }
            .navigationTitle("플레이리스트로 저장")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("저장") {
                        let q = chosen.compactMap { FWMapping.queueTrack(from: $0) }
                        fw.createPlaylist(name: name, tracks: q)
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}


// MARK: - 최근 삭제 (30일 복구)

struct FilesTrashScreen: View {
    @ObservedObject var fw: FWPlayerClient
    private var items: [FWRemotePlaylist] { fw.library?.trashedPlaylists ?? [] }

    var body: some View {
        List {
            if items.isEmpty {
                Text("최근에 지운 플레이리스트가 없습니다.").foregroundStyle(.secondary)
            }
            ForEach(items) { p in
                LibraryRow(title: p.name, subtitle: "\(p.tracks.count)곡 · \(note(p))", leading: .icon("music.note.list"))
                    .swipeActions(edge: .leading) {
                        Button { act(.restorePlaylist(playlistID: p.id)) } label: { Label("복구", systemImage: "arrow.uturn.backward") }.tint(.green)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { act(.purgePlaylist(playlistID: p.id)) } label: { Label("영구 삭제", systemImage: "trash") }
                    }
                    .contextMenu {
                        Button { act(.restorePlaylist(playlistID: p.id)) } label: { Label("복구", systemImage: "arrow.uturn.backward") }
                        Button(role: .destructive) { act(.purgePlaylist(playlistID: p.id)) } label: { Label("영구 삭제", systemImage: "trash") }
                    }
            }
        }
        .listStyle(.plain)
        .navigationTitle("최근 삭제")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { fw.requestLibrary() }
    }

    private func note(_ p: FWRemotePlaylist) -> String {
        guard let d = p.deletedAt else { return "" }
        let days = Int(Date().timeIntervalSince1970 - d) / 86400
        return "지운 지 \(days)일 · \(max(0, 30 - days))일 후 자동 삭제"
    }

    private func act(_ c: FWRemoteCommand) {
        fw.send(c)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { fw.requestLibrary() }
    }
}

/// 본체에 받아 둔 곡(미리 받아 둔 곡 + 재생하면서 보관된 곡)의 목록
/// 본체가 곡을 미리 받는 중일 때 보이는 진행 줄
/// 미리 받기 요청(폴더 또는 곡 목록). 확인창에서 본체가 계산한 예상 용량을 보여 준다.
enum PredownloadRequest: Equatable {
    case folder(sourceID: String, path: String, title: String)
    case tracks([FWRemoteQueueTrack], title: String)
    /// 파일 목록에서 고른 폴더(경로)와 곡
    case selection(sourceID: String, folders: [String], tracks: [FWRemoteQueueTrack], title: String)

    var title: String {
        switch self { case .folder(_, _, let t), .tracks(_, let t), .selection(_, _, _, let t): return t }
    }
}

struct PredownloadConfirm: ViewModifier {
    @ObservedObject var fw: FWPlayerClient
    @Binding var request: PredownloadRequest?
    @State private var key = ""
    /// 확인 중인 요청(예상 용량이 올 때까지 기다린 뒤 확인창을 띄운다)
    @State private var active: PredownloadRequest?
    @State private var ready = false
    @State private var timedOut = false

    private func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    private var estimate: FWRemotePredownloadEstimate? {
        fw.predownloadEstimate.flatMap { $0.key == key ? $0 : nil }
    }
    /// 남은 공간의 80% 를 넘으면 받을 수 없다
    private var tooBig: Bool {
        guard let e = estimate, e.unavailable != true, let free = e.freeBytes else { return false }
        return e.bytes > Int64(Double(free) * 0.8)
    }
    private var supportsEstimate: Bool { (fw.state?.protocolVersion ?? 0) >= 20 }
    private var message: String {
        guard supportsEstimate else {
            return "본체 저장 공간을 쓰고 시간이 걸릴 수 있습니다. 와이파이가 좋은 곳에서 하세요. (본체를 새 버전으로 갱신하면 예상 용량이 보입니다)"
        }
        guard let e = estimate, e.unavailable != true else {
            return "예상 용량을 계산하지 못했습니다(서버 목록을 아직 읽지 않은 폴더일 수 있습니다). 그래도 받을 수 있습니다. 와이파이가 좋은 곳에서 하세요."
        }
        var t = e.count == 0 ? "새로 받을 곡이 없습니다" : "새로 받을 곡 \(e.count)개 · 약 \(size(e.bytes))"
        if e.unknownCount > 0 { t += " (크기를 모르는 \(e.unknownCount)곡 제외)" }
        if e.alreadyCount > 0 { t += "\n이미 받아 둔 곡 \(e.alreadyCount)개는 건너뜁니다" }
        if let free = e.freeBytes { t += "\n본체 남은 공간 \(size(free))" }
        if tooBig { t += "\n남은 공간의 80%를 넘어 받을 수 없습니다" }
        return t
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: request) { r in
                guard let r else { return }
                request = nil
                active = r
                ready = false
                timedOut = false
                key = UUID().uuidString
                guard supportsEstimate else { ready = true; return }
                switch r {
                case .folder(let sid, let p, _): fw.requestPredownloadEstimate(key: key, sourceID: sid, path: p, tracks: nil)
                case .tracks(let t, _): fw.requestPredownloadEstimate(key: key, sourceID: nil, path: nil, tracks: t)
                case .selection(let sid, let folders, let t, _):
                    if folders.isEmpty {
                        fw.requestPredownloadEstimate(key: key, sourceID: nil, path: nil, tracks: t)
                    } else if (fw.state?.protocolVersion ?? 0) >= 24 {
                        fw.requestPredownloadEstimate(key: key, sourceID: sid, path: nil, tracks: t, folders: folders)
                    } else {
                        ready = true; return
                    }
                }
                // 확인창은 한 번 뜨면 내용이 갱신되지 않을 수 있어, 예상 용량이 올 때까지(최대 20초) 기다렸다가 띄운다
                let mine = key
                Task {
                    for _ in 0..<40 {
                        if key != mine { return }
                        if estimate != nil { break }
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                    guard key == mine else { return }
                    timedOut = estimate == nil
                    ready = true
                }
            }
            .overlay {
                if active != nil && !ready {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("예상 용량 계산 중…").font(.footnote)
                        Button("취소", role: .cancel) { active = nil; key = "" }
                            .buttonStyle(.bordered)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .confirmationDialog("'\(active?.title ?? "")' 을(를) 본체에 미리 받아 둘까요?",
                                isPresented: Binding(get: { ready && active != nil },
                                                     set: { if !$0 { ready = false; active = nil } }),
                                titleVisibility: .visible) {
                Button("미리 받아 두기") {
                    switch active {
                    case .folder(let sid, let p, _): fw.predownload(sourceID: sid, path: p)
                    case .tracks(let t, _): fw.predownload(tracks: t)
                    case .selection(let sid, let folders, let t, _): fw.predownloadSelection(sourceID: sid, folders: folders, tracks: t)
                    case nil: break
                    }
                    ready = false
                    active = nil
                }
                .disabled(tooBig)
                Button("취소", role: .cancel) { ready = false; active = nil }
            } message: {
                Text(message)
            }
    }
}

extension FWRemoteKeptFolder {
    /// 최근(이틀 안)에 찾은 새 곡
    var recentNew: (count: Int, at: Date)? {
        guard let n = lastNewFound, n > 0, let t = lastNewAt else { return nil }
        let at = Date(timeIntervalSince1970: t)
        return Date().timeIntervalSince(at) < 2 * 86400 ? (n, at) : nil
    }
}

/// 늘 받아 두는 폴더에서 최근 찾은 새 곡 알림(파일 홈 위쪽)
struct NewSongsBanner: View {
    @ObservedObject var fw: FWPlayerClient

    var body: some View {
        let fresh = (fw.cachedTracks?.keptFolders ?? []).compactMap { f in f.recentNew.map { (f, $0) } }
        if !fresh.isEmpty {
            Section {
                ForEach(fresh, id: \.0.id) { f, n in
                    NavigationLink(value: FilesRoute.folder(sourceID: f.sourceID, path: f.path, title: f.title)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("✨ 새 곡 \(n.count)곡 · \(f.title)").font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text((fw.predownload != nil ? "받는 중 · " : "받아 둠 · ")
                                 + RelativeDateTimeFormatter().localizedString(for: n.at, relativeTo: Date()))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

struct PredownloadBanner: View {
    @ObservedObject var fw: FWPlayerClient

    private func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    private func eta(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s < 60 ? "\(s)초" : "\(s / 60)분 \(s % 60)초"
    }

    var body: some View {
        if let p = fw.predownload {
            Section {
                if p.running {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("미리 받는 중 \(min(p.done + 1, p.total))/\(p.total)").font(.subheadline.weight(.semibold))
                            if p.failed > 0 { Text("· 실패 \(p.failed)").font(.caption).foregroundStyle(.red) }
                            Spacer()
                            Button("취소", role: .destructive) { fw.cancelPredownload() }
                                .buttonStyle(.borderless)
                        }
                        ProgressView(value: fraction(p), total: 1)
                        if let reason = p.pausedReason {
                            Label(reason, systemImage: "pause.circle").font(.caption).foregroundStyle(.orange)
                        } else if let reason = p.slowReason {
                            Label(reason, systemImage: "tortoise").font(.caption).foregroundStyle(.secondary)
                        }
                        if let c = p.current {
                            Text(c).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let d = p.bytesDone, let t = p.bytesTotal, t > 0 {
                            Text(size(d) + " / " + size(t) + (p.pausedReason == nil ? (p.bytesPerSecond.map { " · " + size(Int64($0)) + "/초" + ($0 > 1 ? " · 이 곡 약 " + eta(Double(t - d) / $0) : "") } ?? "") : ""))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                } else if let n = p.pending, n > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("미리 받기가 멈췄습니다 · \(n)곡 남음").font(.subheadline.weight(.semibold))
                        if let at = p.retryAt, at > Date().timeIntervalSince1970 {
                            let m = max(1, Int((at - Date().timeIntervalSince1970) / 60))
                            Text("약 \(m)분 뒤 본체가 자동으로 다시 시도합니다").font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("이어받기") { fw.resumePredownload() }.buttonStyle(.borderedProminent)
                            Button("버리기", role: .destructive) { fw.cancelPredownload() }.buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    /// 전체 진행(받은 곡 + 지금 곡의 받은 비율)
    private func fraction(_ p: FWRemotePredownloadProgress) -> Double {
        guard p.total > 0 else { return 0 }
        var cur = 0.0
        if let d = p.bytesDone, let t = p.bytesTotal, t > 0 { cur = min(1, Double(d) / Double(t)) }
        return min(1, (Double(p.done) + cur) / Double(p.total))
    }
}

/// 받아 두기(캐시·미리 받기)의 상태를 한곳에 모아 보여 주는 화면. 기능이 안 보이거나 곡이 안 받아질 때 원인을 찾는 용도.
struct FilesStatusScreen: View {
    @ObservedObject var fw: FWPlayerClient

    private func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    private var cached: FWRemoteCachedTracks? { fw.cachedTracks }
    private var items: [FWRemoteCachedTrack] { cached?.items ?? [] }
    private var appBuild: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }

    /// 본체의 USB DAC·외장 디스크 연결 점검
    @ViewBuilder private var hostCheckSection: some View {
        Section {
            if let h = cached?.hostCheck {
                let ok = Color.green, warn = Color.orange
                switch h.outputKind {
                case "usb":
                    row("출력", "USB · " + (h.outputName ?? "DAC"), ok)
                case "bluetooth":
                    row("출력", "블루투스 · " + (h.outputName ?? ""), warn)
                    Text("블루투스는 압축 음질입니다. 하이레졸루션·DSD 는 USB 로 연결하세요.").font(.caption).foregroundStyle(warn)
                case "builtIn":
                    row("출력", "내장 스피커/헤드폰 · " + (h.outputName ?? ""), warn)
                    Text("USB DAC 를 연결하면 여기에 USB 로 나타납니다.").font(.caption).foregroundStyle(.secondary)
                case "none":
                    row("출력", "출력 장치 없음", .red)
                default:
                    row("출력", (h.outputName ?? h.outputKind), nil)
                }
                if let r = h.outputRate, r > 0 {
                    row("출력 샘플레이트", String(format: r.truncatingRemainder(dividingBy: 1000) == 0 ? "%.0f kHz" : "%.1f kHz", r / 1000), nil)
                }
                if h.drives.isEmpty {
                    row("외장 디스크", "등록된 폴더 없음", warn)
                    Text("본체 앱의 소스에서 외장 드라이브 폴더를 추가하면 여기서 연결 상태를 볼 수 있습니다.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(h.drives) { d in
                    let cap = [d.freeBytes.map { "여유 " + size($0) }, d.totalBytes.map { "전체 " + size($0) }].compactMap { $0 }.joined(separator: " · ")
                    row(d.name + (d.removable == true ? " (외장)" : ""),
                        d.connected ? "연결됨" + (cap.isEmpty ? "" : " · " + cap) : "연결 안 됨 — 뽑혀 있습니다",
                        d.connected ? ok : .red)
                }
                let ready = h.outputKind == "usb" && h.drives.contains(where: \.connected)
                if ready {
                    Label("USB DAC 와 디스크가 모두 연결되어 있습니다", systemImage: "checkmark.seal.fill")
                        .font(.footnote).foregroundStyle(ok)
                }
            } else {
                Text(fw.isConnected ? "불러오는 중… (본체 앱을 새 버전으로 갱신해야 보입니다)" : "본체에 연결되어 있지 않습니다.")
                    .foregroundStyle(.secondary)
            }
            Button("다시 확인") { fw.requestCachedTracks() }
        } header: {
            Text("본체 연결 점검 (USB DAC · 외장 디스크)")
        } footer: {
            Text("iPhone 본체는 단자가 하나라서 DAC 와 디스크를 함께 쓰려면 전원이 있는 USB 허브가 필요할 수 있습니다. 꽂은 뒤 '다시 확인'을 누르세요.")
        }
    }

    private func keptSubtitle(_ f: FWRemoteKeptFolder) -> String {
        if let e = f.lastError { return e + (f.lastCheck.map { " · 마지막 확인 " + Self.timeText($0) } ?? "") }
        guard let t = f.lastCheck else { return "아직 확인 전" }
        let n = f.lastNew ?? 0
        return "마지막 확인 " + Self.timeText(t) + (n > 0 ? " · 새 곡 \(n)곡 받는 중" : " · 새 곡 없음")
    }
    private static func timeText(_ t: Double) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: Date(timeIntervalSince1970: t), relativeTo: Date())
    }

    /// 공유할 진단 문서: 본체 로그(서버가 가림) + 이 기기 로그(주소 가림)
    private var diagnosticsReport: String {
        var local = AppLog.shared.text
        for (p, r) in [(#"smb://[^\s,"']+"#, "smb://<서버>"), (#"\b\d{1,3}(\.\d{1,3}){3}\b"#, "x.x.x.x"),
                       (#"(?i)(password|passwd|pwd|token)\s*[=:]\s*\S+"#, "$1=<가림>")] {
            local = local.replacingOccurrences(of: p, with: r, options: .regularExpression)
        }
        return "== 이 기기 (빌드 \(appBuild), 프로토콜 \(fwRemoteProtocolVersion)) ==\n" + (local.isEmpty ? "(기록 없음)" : local)
            + "\n\n== 본체 ==\n" + (fw.diagnosticsText ?? "(받지 못함 — 본체가 프로토콜 22 미만이거나 연결 안 됨)")
    }

    var body: some View {
        List {
            PredownloadBanner(fw: fw)
            Section("연결") {
                row("본체", fw.isConnected ? "연결됨" : "연결 안 됨", fw.isConnected ? nil : .red)
                let v = fw.state?.protocolVersion
                row("프로토콜", v.map { "본체 \($0) · 이 앱 \(fwRemoteProtocolVersion)" } ?? "알 수 없음",
                    (v ?? fwRemoteProtocolVersion) == fwRemoteProtocolVersion ? nil : .orange)
                row("빌드", "이 앱 \(appBuild)" + (cached?.hostBuild.map { " · 본체 \($0)" } ?? ""), nil)
                if !fw.missingFeatures.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("본체 앱을 갱신해야 쓸 수 있는 기능").font(.caption).foregroundStyle(.orange)
                        ForEach(fw.missingFeatures, id: \.self) { Text("· " + $0).font(.footnote) }
                    }
                }
            }
            hostCheckSection
            Section("저장 공간 (본체)") {
                if let c = cached {
                    row("미리 받아 둔 곡", "\(items.filter(\.pinned).count)곡 · " + size(items.filter(\.pinned).reduce(0) { $0 + $1.size }), nil)
                    row("보관 중인 곡", "\(items.filter { !$0.pinned }.count)곡 · " + size(items.filter { !$0.pinned }.reduce(0) { $0 + $1.size }), nil)
                    row("보관 용량 한도", c.limitBytes > 0 ? size(c.limitBytes) : "끔", nil)
                    if let f = c.freeBytes { row("남은 공간", size(f), f < 1 << 30 ? .red : nil) }
                    if let p = c.partialBytes, p > 0 { row("받다 만 파일", size(p), nil) }
                    let unknown = items.filter { $0.path == nil }.count
                    if unknown > 0 {
                        row("서버 정보 없는 곡", "\(unknown)곡 — 지우고 다시 받아야 재생됩니다", .orange)
                        Button("서버 정보 없는 곡 모두 지우기", role: .destructive) {
                            fw.removeCachedTracks(ids: items.filter { $0.path == nil }.map(\.id))
                        }
                    }
                } else {
                    Text(fw.isConnected ? "불러오는 중…" : "본체에 연결되어 있지 않습니다.").foregroundStyle(.secondary)
                }
            }
            Section {
                ShareLink(item: diagnosticsReport) { Label("진단 로그 공유", systemImage: "square.and.arrow.up") }
            } footer: {
                Text("본체와 이 기기의 최근 재생·받기 기록입니다. 서버 주소·IP·비밀번호는 가렸지만, 보내기 전에 내용을 한 번 확인하세요.")
            }
            if let kept = cached?.keptFolders, !kept.isEmpty {
                Section {
                    ForEach(kept) { f in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.title).lineLimit(1)
                            Text(keptSubtitle(f)).font(.caption).foregroundStyle(f.lastError == nil ? Color.secondary : Color.red)
                            Text((f.path as NSString).deletingLastPathComponent).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .swipeActions {
                            Button("끄기", role: .destructive) { fw.setKeepFolder(sourceID: f.sourceID, path: f.path, title: f.title, on: false) }
                        }
                    }
                    Button("지금 새 곡 확인") { fw.checkKeptFolders() }
                } header: {
                    Text("늘 받아 두는 폴더 \(kept.count)곳")
                } footer: {
                    Text("서버에 새 곡이 생기면 본체가 30분마다(앱이 켜져 있을 때) 확인해 자동으로 받습니다. 밀어서 끌 수 있습니다.")
                }
            }
            if let n = cached?.pendingCount, n > 0, fw.predownload == nil {
                Section("남은 미리 받기") {
                    row("멈춘 곡", "\(n)곡", .orange)
                    Button("이어받기") { fw.resumePredownload() }
                    Button("버리기", role: .destructive) { fw.cancelPredownload() }
                }
            }
            if let failures = cached?.failures, !failures.isEmpty {
                Section("실패한 곡 \(failures.count)곡") {
                    ForEach(failures.sorted { $0.at > $1.at }) { f in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name).lineLimit(1)
                            Text(f.reason).font(.caption).foregroundStyle(.red)
                            Text((f.path as NSString).deletingLastPathComponent).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Button("실패한 곡 다시 받기") { fw.retryFailedPredownload() }
                        .disabled(fw.predownload != nil || (fw.state?.protocolVersion ?? 0) < 21)
                }
            }
        }
        .listStyle(.insetGrouped)
        .bottomClearance()
        .navigationTitle("받아 두기 상태")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { fw.requestCachedTracks(); fw.requestDiagnostics() }
        .refreshable { fw.requestCachedTracks() }
    }

    private func row(_ title: String, _ value: String, _ color: Color?) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(color ?? .secondary).multilineTextAlignment(.trailing)
        }
    }
}

struct FilesCachedScreen: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    @State private var confirmAll = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var query = ""
    @State private var predownloadRequest: PredownloadRequest?
    @AppStorage("apphone.cachedGrouped") private var grouped = true
    @AppStorage("apphone.cachedSort") private var sortRaw = "name"      // name / recent / size

    private var items: [FWRemoteCachedTrack] { fw.cachedTracks?.items ?? [] }
    /// 검색어에 맞는 곡
    private var filtered: [FWRemoteCachedTrack] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? items : items.filter { ($0.path ?? $0.name).localizedCaseInsensitiveContains(q) }
    }
    private func ordered(_ a: [FWRemoteCachedTrack]) -> [FWRemoteCachedTrack] {
        switch sortRaw {
        case "recent": return a.sorted { $0.date > $1.date }
        case "size": return a.sorted { $0.size > $1.size }
        default: return a.sorted { ($0.path ?? $0.name) < ($1.path ?? $1.name) }
        }
    }
    private var pinned: [FWRemoteCachedTrack] { ordered(filtered.filter(\.pinned)) }
    private var kept: [FWRemoteCachedTrack] { ordered(filtered.filter { !$0.pinned }) }

    /// 앨범(폴더) 묶음
    private struct Album: Identifiable {
        var id: String
        var title: String
        var parent: String
        var tracks: [FWRemoteCachedTrack]
        var sourceID: String? { tracks.first?.sourceID }
        var bytes: Int64 { tracks.reduce(0) { $0 + $1.size } }
    }
    private var albums: [Album] {
        let noInfo = "\u{0}none"
        let groups = Dictionary(grouping: filtered) { t in t.path.map { ($0 as NSString).deletingLastPathComponent } ?? noInfo }
        let list = groups.map { key, tracks -> Album in
            let title = key == noInfo ? "서버 정보 없는 곡" : (key.isEmpty ? "(최상위)" : (key as NSString).lastPathComponent)
            let parent = key == noInfo || key.isEmpty ? "" : (key as NSString).deletingLastPathComponent
            return Album(id: key, title: title, parent: parent, tracks: ordered(tracks))
        }
        switch sortRaw {
        case "recent": return list.sorted { ($0.tracks.map(\.date).max() ?? 0) > ($1.tracks.map(\.date).max() ?? 0) }
        case "size": return list.sorted { $0.bytes > $1.bytes }
        default: return list.sorted { $0.id < $1.id }
        }
    }

    private func queueTracks(_ list: [FWRemoteCachedTrack]) -> [FWRemoteQueueTrack] {
        list.compactMap { t in
            guard let sid = t.sourceID, let path = t.path else { return nil }
            return FWRemoteQueueTrack(sourceID: sid, path: path, title: (t.name as NSString).deletingPathExtension)
        }
    }

    /// 화면에 보이는 순서대로 재생할 곡
    private var playable: [FWRemoteQueueTrack] {
        grouped ? queueTracks(albums.flatMap(\.tracks)) : queueTracks(pinned + kept)
    }

    @ViewBuilder private func albumHeader(_ a: Album) -> some View {
        let q = queueTracks(a.tracks)
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(a.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(albumCountText(a) + " · \(size(a.bytes))" + (a.parent.isEmpty ? "" : " · " + a.parent))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Menu {
                Button { app.placeFiles(q, .now, label: a.title) } label: { Label("앨범 재생", systemImage: "play.fill") }
                    .disabled(q.isEmpty)
                Button { app.placeFiles(q.shuffled(), .now, label: a.title) } label: { Label("앨범 셔플 재생", systemImage: "shuffle") }
                    .disabled(q.isEmpty)
                Button { app.placeFiles(q, .next, label: a.title) } label: {
                    Label("앨범 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                .disabled(q.isEmpty)
                Button { app.placeFiles(q, .later, label: a.title) } label: {
                    Label("앨범 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
                }
                .disabled(q.isEmpty)
                if let sid = a.sourceID, a.id != "\u{0}none", !a.id.isEmpty, isPartial(a) {
                    Button { predownloadRequest = .folder(sourceID: sid, path: a.id, title: a.title) } label: {
                        Label("나머지 받기", systemImage: "arrow.down.circle")
                    }
                }
                Divider()
                Button(role: .destructive) { fw.removeCachedTracks(ids: a.tracks.map(\.id)) } label: {
                    Label("이 앨범 지우기", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
            .disabled(!fw.isConnected)
        }
        .textCase(nil)
    }

    private func total(_ a: Album) -> Int? {
        guard let sid = a.sourceID, a.id != "\u{0}none" else { return nil }
        return fw.cachedTracks?.folderTotals?[sid + "\n" + a.id].flatMap { $0 > 0 ? $0 : nil }
    }
    private func isPartial(_ a: Album) -> Bool { total(a).map { a.tracks.count < $0 } ?? false }
    private func albumCountText(_ a: Album) -> String {
        guard let t = total(a) else { return "\(a.tracks.count)곡" }
        return a.tracks.count >= t ? "\(t)곡 모두" : "\(t)곡 중 \(a.tracks.count)곡"
    }

    private func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var body: some View {
        List {
            PredownloadBanner(fw: fw)
            if fw.cachedTracks == nil {
                Text(fw.isConnected ? "불러오는 중… (본체를 새 버전으로 갱신해야 보입니다)" : "본체에 연결되어 있지 않습니다.")
                    .foregroundStyle(.secondary)
            } else if items.isEmpty {
                Text("받아 둔 곡이 없습니다. 폴더나 플레이리스트의 ⋯ 메뉴에서 '미리 받아 두기'를 쓰세요.").foregroundStyle(.secondary)
            }
            if !playable.isEmpty, !selecting {
                Section {
                    HStack(spacing: 12) {
                        Button { app.placeFiles(playable, .now, label: "받아 둔 곡") } label: {
                            Label("전체 재생", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        Button { app.placeFiles(playable.shuffled(), .now, label: "받아 둔 곡") } label: {
                            Label("셔플 재생", systemImage: "shuffle").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
            if grouped {
                ForEach(albums) { album in
                    Section { ForEach(album.tracks) { row($0) } } header: { albumHeader(album) }
                }
            } else {
                if !pinned.isEmpty {
                    Section("미리 받아 둔 곡 (\(pinned.count)곡 · \(size(pinned.reduce(0) { $0 + $1.size })))") {
                        ForEach(pinned) { row($0) }
                    }
                }
                if !kept.isEmpty {
                    Section("보관 중 (\(kept.count)곡 · \(size(kept.reduce(0) { $0 + $1.size })) · 오래 안 들으면 자동으로 지워짐)") {
                        ForEach(kept) { row($0) }
                    }
                }
            }
            if !query.isEmpty, filtered.isEmpty {
                Text("'\(query)' 와 맞는 곡이 없습니다.").foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, prompt: "받아 둔 곡 검색")
        .modifier(PredownloadConfirm(fw: fw, request: $predownloadRequest))
        .bottomClearance()
        .navigationTitle("받아 둔 곡")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { app.placeFiles(playable, .now, label: "받아 둔 곡") } label: {
                        Label("전체 재생", systemImage: "play.fill")
                    }
                    .disabled(playable.isEmpty)
                    Button { app.placeFiles(playable.shuffled(), .now, label: "받아 둔 곡") } label: {
                        Label("셔플 재생", systemImage: "shuffle")
                    }
                    .disabled(playable.isEmpty)
                    Button { app.placeFiles(playable, .next, label: "받아 둔 곡") } label: {
                        Label("전체 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    .disabled(playable.isEmpty)
                    Button { app.placeFiles(playable, .later, label: "받아 둔 곡") } label: {
                        Label("전체 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    .disabled(playable.isEmpty)
                    Divider()
                    Toggle(isOn: $grouped) { Label("앨범별로 묶기", systemImage: "rectangle.stack") }
                    Picker("정렬", selection: $sortRaw) {
                        Text("이름순").tag("name")
                        Text("최근 받은 순").tag("recent")
                        Text("용량 큰 순").tag("size")
                    }
                    Divider()
                    Button { selected = []; selecting.toggle() } label: {
                        Label(selecting ? "선택 끝내기" : "선택하여 지우기", systemImage: "checkmark.circle")
                    }
                    .disabled(items.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
                .disabled(!fw.isConnected)
            }
            // 지우기 메뉴는 따로 둔다(한 메뉴에 항목이 많으면 아래쪽 '미리 받아 둔 곡까지 모두 지우기'가 화면 밖으로 밀려 가려진다)
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) { fw.removeCachedTracks(ids: items.filter { $0.path == nil }.map(\.id)) } label: {
                        Label("서버 정보 없는 곡 모두 지우기", systemImage: "questionmark.folder")
                    }
                    .disabled(!items.contains { $0.path == nil })
                    Button(role: .destructive) { fw.removeCachedTracks(ids: items.filter { !$0.pinned }.map(\.id)) } label: {
                        Label("보관 중인 곡 모두 지우기", systemImage: "trash")
                    }
                    .disabled(kept.isEmpty)
                    Button(role: .destructive) { confirmAll = true } label: {
                        Label("미리 받아 둔 곡까지 모두 지우기", systemImage: "trash.slash")
                    }
                    .disabled(items.isEmpty)
                } label: { Image(systemName: "trash") }
                .disabled(!fw.isConnected || items.isEmpty)
            }
        }
        .confirmationDialog("미리 받아 둔 곡을 포함해 \(items.count)곡을 모두 지울까요?", isPresented: $confirmAll, titleVisibility: .visible) {
            Button("모두 지우기", role: .destructive) { fw.removeCachedTracks(ids: items.map(\.id)) }
            Button("취소", role: .cancel) {}
        }
        .refreshable { fw.requestCachedTracks() }
        .onAppear { fw.requestCachedTracks() }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                Button(role: .destructive) {
                    fw.removeCachedTracks(ids: Array(selected))
                    selected = []
                    selecting = false
                } label: {
                    Text(selected.isEmpty ? "지울 곡을 고르세요" : "선택한 \(selected.count)곡 지우기").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty)
                .padding()
                .background(.bar)
            }
        }
    }

    @ViewBuilder private func row(_ t: FWRemoteCachedTrack) -> some View {
        let folder = t.path.map { ($0 as NSString).deletingLastPathComponent } ?? ""
        let sub = [folder.isEmpty ? nil : folder, size(t.size), t.path == nil ? "서버 정보 없음 · 지우고 다시 받으면 재생 가능" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        Button {
            if selecting {
                if selected.contains(t.id) { selected.remove(t.id) } else { selected.insert(t.id) }
                return
            }
            guard let sid = t.sourceID, let path = t.path else {
                app.showToast("이 곡은 서버 정보가 없어 재생할 수 없습니다. 지우고 다시 받아 주세요")
                return
            }
            app.placeFiles([FWRemoteQueueTrack(sourceID: sid, path: path, title: (t.name as NSString).deletingPathExtension)], .now, label: t.name)
        } label: {
            HStack {
                if selecting {
                    Image(systemName: selected.contains(t.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected.contains(t.id) ? Color.accentColor : .secondary)
                }
                LibraryRow(title: t.name, subtitle: sub, leading: .icon(t.pinned ? "arrow.down.circle.fill" : "externaldrive"))
            }
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if let q = queueTrack(t) {
                Button { app.queueFiles([q], next: true, label: q.title) } label: {
                    Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward")
                }
                .tint(.blue)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { fw.removeCachedTracks(ids: [t.id]) } label: { Label("지우기", systemImage: "trash") }
            if let q = queueTrack(t) {
                Button { app.queueFiles([q], next: false, label: q.title) } label: {
                    Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward")
                }
                .tint(.orange)
            }
        }
        .contextMenu {
            if let q = queueTrack(t) {
                let list = playable
                let i = list.firstIndex { $0.sourceID == q.sourceID && $0.path == q.path } ?? 0
                SongPlaybackItems(
                    playNow: { app.playFilesNow([q]) },
                    playFromHere: { app.playFilesFrom(list, startAt: i) },
                    playNext: { app.queueFiles([q], next: true, label: q.title) },
                    addToQueue: { app.queueFiles([q], next: false, label: q.title) },
                    nextFromHere: { app.queueFiles(Array(list[i...]), next: true, label: "여기부터 \(list.count - i)곡") },
                    queueFromHere: { app.queueFiles(Array(list[i...]), next: false, label: "여기부터 \(list.count - i)곡") })
                Divider()
            }
            Button(role: .destructive) { fw.removeCachedTracks(ids: [t.id]) } label: { Label("이 곡 지우기", systemImage: "trash") }
        }
    }

    private func queueTrack(_ t: FWRemoteCachedTrack) -> FWRemoteQueueTrack? {
        guard let sid = t.sourceID, let path = t.path else { return nil }
        return FWRemoteQueueTrack(sourceID: sid, path: path, title: (t.name as NSString).deletingPathExtension)
    }
}
