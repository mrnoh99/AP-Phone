import SwiftUI

/// 목록에서 실제로 재생할 구간 — 순수 로직(단위 테스트 대상).
enum CollectionStart {
    /// "곡" 화면처럼 보관함 전체가 목록일 때 한 번에 파일을 찾아볼 곡 수(더 많으면 본체가 답하는 데 너무 오래 걸린다)
    static let wholeLibraryLimit = 300

    /// 고른 곡부터 끝까지(고른 곡이 목록에 없으면 빈 배열), 섞기면 섞어서. `limit` 을 주면 그만큼만.
    static func entries<T>(_ all: [T], from itemID: String?, shuffle: Bool, limit: Int? = nil, id: (T) -> String) -> [T] {
        if let itemID {
            guard let start = all.firstIndex(where: { id($0) == itemID }) else { return [] }
            return Array(all[start...].prefix(limit ?? .max))
        }
        return Array((shuffle ? all.shuffled() : all).prefix(limit ?? .max))
    }
}

extension AppModel {
    /// 파일·Apple Music 이 섞인 목록을 지금 재생한다(본체의 예약 목록으로).
    func playMixedNow(_ items: [PendingItem], shuffle: Bool? = nil) {
        guard !items.isEmpty, fw.isConnected else { return }
        Haptics.light()
        if items.first?.file == nil { prepareAppleMusicEngine() }
        fw.chainPlayNow(items.map(\.wire), shuffle: shuffle)
        markAwaitingPlayback()
        withAnimation { showNowPlaying = true }
    }
}

extension AppModel {
    static let qualityFirstKey = "apphone.qualityFirst"
    /// 음질 우선 자동 모드: 같은 곡 파일이 있으면 파일로, 없거나 서버에 못 닿으면 Apple Music 으로 재생한다.
    var qualityFirstOn: Bool { UserDefaults.standard.bool(forKey: Self.qualityFirstKey) }

    /// 음질 우선이 켜져 있고 본체에 물어볼 수 있는가
    var qualityFirstReady: Bool { qualityFirstOn && fw.isConnected }

    /// 앨범·목록 전체 재생: 음질 우선이면 같은 곡 파일로 바꿔 재생하고, 꺼져 있거나 파일이 없으면 `original`(원래 방식)을 실행한다.
    /// - entries: 목록의 곡 전부를 화면 순서대로. 다 받지 못했으면 빈 배열(원래 방식으로 재생)
    /// - from: 이 곡부터 재생(고른 곡의 id)
    /// - shuffle: true 섞어서 / false 순서대로 / nil 지금 셔플 상태대로
    func playCollection(_ entries: [QueueEntry], from itemID: String? = nil, shuffle: Bool? = nil, limit: Int? = nil,
                        original: @escaping () -> Void) {
        guard qualityFirstReady else { original(); return }
        // 섞는 것은 본체가 한다(셔플을 끄면 원래 순서로 돌아가게). 곡 수를 자를 때만 여기서 먼저 섞는다
        let list = CollectionStart.entries(entries, from: itemID, shuffle: shuffle == true && limit != nil, limit: limit, id: { $0.id })
        guard !list.isEmpty else { original(); return }
        Task { @MainActor in
            if await playQualityFirst(list, shuffle: shuffle) { return }
            original()
        }
    }

    /// 받아 둔 목록의 곡 전부. 일부만 받았거나 폴더가 섞였으면 빈 배열.
    func loadedEntries(_ request: LibraryRequest) -> [QueueEntry] {
        guard let list = libraryLists[request], list.items.count >= list.totalCount,
              !list.items.contains(where: { $0.isFolder == true }) else { return [] }
        return list.items.map { queueEntry($0) }
    }

    /// 곡들을 파일 우선으로 바꾼다. 후보가 여럿이거나 답이 없으면 그 곡은 Apple Music 그대로. (바꾼 곡 수, 전체)
    func qualityFirstItems(_ entries: [QueueEntry]) async -> (items: [PendingItem], files: Int, why: String?) {
        let plain = entries.map { PendingItem(entry: $0) }
        guard fw.isConnected else { return (plain, 0, "본체와 연결이 없음") }
        guard (fw.state?.protocolVersion ?? 0) >= 26 else { return (plain, 0, "본체 앱이 오래됨(업데이트 필요)") }
        guard let res = await fw.matchFiles(entries.map { FWRemoteMatchQuery(title: $0.title, artist: $0.artist) }, timeout: 12),
              res.results.count == entries.count else { return (plain, 0, "본체가 12초 안에 답하지 않음") }
        guard res.indexedFolders > 0 else { return (plain, 0, "저장된 폴더 목록이 없음 — 본체의 설정 > 음악 소스에서 ↻(다시 스캔)") }
        var files = 0
        var substituted: [(candidate: FWRemoteMatchCandidate, original: QueueEntry)] = []
        let mem = UserDefaults.standard.dictionary(forKey: "apphone.qualityChoices") as? [String: String] ?? [:]
        let items = zip(entries, res.results).map { e, r -> PendingItem in
            guard let c = FileFirstChoices.resolve(title: e.title, artist: e.artist, result: r, memory: mem) else { return PendingItem(entry: e) }
            files += 1
            substituted.append((c, e))
            var p = PendingItem(file: FWRemoteQueueTrack(sourceID: c.sourceID, path: c.path,
                                                         title: (c.name as NSString).deletingPathExtension))
            p.fallback = e
            return p
        }
        FileFirstChoices.noteSubstitutions(substituted)
        return (items, files, nil)
    }

    /// 음질 우선으로 지금 재생. 파일이 하나도 없으면 false(호출한 쪽이 원래 방식으로 재생한다).
    @MainActor
    func playQualityFirst(_ entries: [QueueEntry], shuffle: Bool? = nil) async -> Bool {
        guard !entries.isEmpty else { return false }
        showToast("같은 곡 파일 찾는 중…")
        let r = await qualityFirstItems(entries)
        guard r.files > 0 else {
            showToast("Apple Music 으로 재생 — " + (r.why ?? "같은 곡 파일이 없음"))
            return false
        }
        showToast("음질 우선: 파일 \(r.files)곡 · Apple Music \(entries.count - r.files)곡")
        playMixedNow(r.items, shuffle: shuffle)
        return true
    }
}

extension AppModel {
    /// 파일로 바뀌어 재생되는 곡 대신 원곡을 지금 재생하고, 앞으로도 이 곡은 원곡으로 둔다.
    func playAppleMusicOriginal(_ entry: QueueEntry) {
        FileFirstChoices.setPinned(true, title: entry.title, artist: entry.artist)
        playEntriesNow([entry], qualityFirst: false)
        showToast("Apple Music 원곡으로 재생 — 앞으로도 원곡: " + entry.title)
    }
}

/// Apple Music 곡 메뉴: 음질 우선이 파일을 잘못 찾는 곡은 늘 원곡으로 재생하게 고정한다.
struct OriginalSongToggle: View {
    let app: AppModel
    let entry: QueueEntry
    /// 고정이 바뀌면 메뉴 글씨도 바뀌게
    @AppStorage(FileFirstChoices.pinRevisionKey) private var revision = 0

    var body: some View {
        let _ = revision
        if app.qualityFirstOn {
            let pinned = FileFirstChoices.isPinned(title: entry.title, artist: entry.artist)
            Button {
                Haptics.selection()
                FileFirstChoices.setPinned(!pinned, title: entry.title, artist: entry.artist)
                app.showToast((pinned ? "같은 곡 파일이 있으면 파일로 재생: " : "앞으로 Apple Music 원곡으로 재생: ") + entry.title)
            } label: {
                Label(pinned ? "파일 우선 다시 허용" : "항상 Apple Music 원곡으로", systemImage: pinned ? "externaldrive" : "applelogo")
            }
        }
    }
}

/// 파일 곡 메뉴: Apple Music 곡 대신 재생된 파일이면 원곡으로 바꿔 듣는다.
struct PlayOriginalButton: View {
    let app: AppModel
    let track: FWRemoteQueueTrack
    /// 원곡을 재생하기 전에 할 일(예정 목록에서 그 파일을 빼기 등)
    var before: () -> Void = {}

    var body: some View {
        if let entry = FileFirstChoices.original(sourceID: track.sourceID, path: track.path) {
            Button {
                before()
                app.playAppleMusicOriginal(entry)
            } label: { Label("Apple Music 원곡으로 바꿔 듣기", systemImage: "applelogo") }
        }
    }
}

/// 플레이리스트의 곡마다 NAS 에 같은 곡 파일이 있는지 보여 주고, 파일(더 좋은 음질)로 바꿔 재생한다.
/// 파일이 없는 곡은 Apple Music 으로 그대로 재생한다(번갈아 나올 수 있고, 엔진이 바뀔 때 잠깐 끊긴다).
struct FileFirstSheet: View {
    @ObservedObject var app: AppModel
    @ObservedObject var fw: FWPlayerClient
    let title: String
    let entries: [QueueEntry]
    @Environment(\.dismiss) private var dismiss

    private struct Row: Identifiable {
        let id: Int
        let entry: QueueEntry
        let result: FWRemoteMatchResult
    }

    @State private var rows: [Row] = []
    /// 곡 순번 → 고른 파일 후보(없으면 Apple Music)
    @State private var chosen: [Int: FWRemoteMatchCandidate] = [:]
    @State private var indexCount = 0
    @State private var failed = false
    /// 사용자가 직접 바꾼 곡(재생할 때 기억해 둔다)
    @State private var touched: Set<Int> = []
    @State private var loaded = false

    private var foundCount: Int { rows.filter { $0.result.status == "found" }.count }
    private var ambiguousCount: Int { rows.filter { $0.result.status == "ambiguous" }.count }
    private var useCount: Int { chosen.count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(summary).font(.footnote).foregroundStyle(.secondary)
                    if useCount > 0 || foundCount > 0 {
                        HStack {
                            Button("찾은 곡 모두 파일로") { selectAllFound() }
                            Spacer()
                            Button("모두 Apple Music") { chosen = [:] }
                        }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                    }
                }
                Section {
                    ForEach(rows) { row in rowView(row) }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("파일 우선 재생")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("재생") { play() }
                        .disabled(rows.isEmpty || !fw.isConnected)
                }
            }
            .overlay { if !loaded { ProgressView() } }
        }
        .onAppear { compute() }
    }

    private var summary: String {
        if failed { return "본체에서 답이 없습니다(연결이나 본체 버전을 확인하세요). 모두 Apple Music 으로 재생합니다." }
        if indexCount == 0 {
            return "본체에 저장해 둔 폴더 목록이 없습니다. 본체의 설정 > 음악 소스에서 ↻(다시 스캔)로 폴더를 한 번 읽어 두면 찾을 수 있어요."
        }
        var s = "\(rows.count)곡 중 파일 \(foundCount)곡 찾음"
        if ambiguousCount > 0 { s += " · 후보 여럿 \(ambiguousCount)곡" }
        s += " · 파일로 재생 \(useCount)곡. 나머지는 Apple Music 으로 재생합니다."
        return s
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.entry.title).lineLimit(1)
                    if let a = row.entry.artist, !a.isEmpty {
                        Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                statusView(row)
            }
            if row.result.status == "ambiguous" {
                Menu {
                    Button("Apple Music 으로") { chosen[row.id] = nil; touched.insert(row.id) }
                    // 외장하드와 NAS 에 같은 경로가 있을 수 있으므로 어느 쪽인지 함께 보이고, 순번으로 구별한다
                    ForEach(Array(row.result.candidates.enumerated()), id: \.offset) { _, c in
                        Button(place(c) + c.path) { chosen[row.id] = c; touched.insert(row.id) }
                    }
                } label: {
                    Text(chosen[row.id].map { "선택: \(place($0))\($0.name)" } ?? "후보 \(row.result.candidates.count)개 — 눌러서 고르기")
                        .font(.caption)
                }
            } else if row.result.status == "found", let c = row.result.candidates.first {
                Text(place(c) + c.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    /// 파일이 있는 곳의 이름("외장하드 · ")
    private func place(_ c: FWRemoteMatchCandidate) -> String {
        fw.library?.sources.first { $0.id == c.sourceID }.map { $0.displayName + " · " } ?? ""
    }

    @ViewBuilder
    private func statusView(_ row: Row) -> some View {
        switch row.result.status {
        case "found":
            Toggle("파일", isOn: Binding(
                get: { chosen[row.id] != nil },
                set: { chosen[row.id] = $0 ? row.result.candidates.first : nil; touched.insert(row.id) }))
                .labelsHidden()
        case "ambiguous":
            Image(systemName: chosen[row.id] != nil ? "doc.fill" : "questionmark.circle").foregroundStyle(.orange)
        default:
            Text("Apple Music").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func selectAllFound() {
        for r in rows where r.result.status == "found" { chosen[r.id] = r.result.candidates.first }
    }

    private func compute() {
        let list = entries
        Task {
            let res = await fw.matchFiles(list.map { FWRemoteMatchQuery(title: $0.title, artist: $0.artist) }, timeout: 15)
            guard let res, res.results.count == list.count else {
                rows = list.enumerated().map { Row(id: $0.offset, entry: $0.element, result: FWRemoteMatchResult(status: "missing", candidates: [])) }
                failed = true; loaded = true
                return
            }
            rows = list.enumerated().map { Row(id: $0.offset, entry: $0.element, result: res.results[$0.offset]) }
            indexCount = res.indexedFolders
            chosen = Dictionary(uniqueKeysWithValues: rows.compactMap { r in
                FileFirstChoices.resolve(title: r.entry.title, artist: r.entry.artist, result: r.result).map { (r.id, $0) }
            })
            loaded = true
        }
    }

    private func play() {
        for r in rows where touched.contains(r.id) {
            FileFirstChoices.remember(title: r.entry.title, artist: r.entry.artist, choice: chosen[r.id])
        }
        let items: [PendingItem] = rows.map { r in
            if let c = chosen[r.id] {
                let name = (c.name as NSString).deletingPathExtension
                var p = PendingItem(file: FWRemoteQueueTrack(sourceID: c.sourceID, path: c.path, title: name))
                p.fallback = r.entry
                return p
            }
            return PendingItem(entry: r.entry)
        }
        FileFirstChoices.noteSubstitutions(rows.compactMap { r in chosen[r.id].map { ($0, r.entry) } })
        app.playMixedNow(items)
        dismiss()
    }
}
