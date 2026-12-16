import SwiftUI

extension AppModel {
    /// 파일·Apple Music 이 섞인 목록을 지금 재생한다(본체의 예약 목록으로).
    func playMixedNow(_ items: [PendingItem]) {
        guard !items.isEmpty, fw.isConnected else { return }
        Haptics.light()
        if items.first?.file == nil { prepareAppleMusicEngine() }
        fw.chainPlayNow(items.map(\.wire))
        markAwaitingPlayback()
        withAnimation { showNowPlaying = true }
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
        let result: FileFirstMatcher.Result
    }

    @State private var rows: [Row] = []
    /// 곡 순번 → 고른 파일 후보(없으면 Apple Music)
    @State private var chosen: [Int: FileFirstMatcher.Candidate] = [:]
    @State private var indexCount = 0
    @State private var loaded = false

    private var foundCount: Int { rows.filter { $0.result.status == .found }.count }
    private var ambiguousCount: Int { rows.filter { $0.result.status == .ambiguous }.count }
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
        if indexCount == 0 {
            return "본체에 저장된 폴더 목록이 아직 없습니다. 파일 탭에서 폴더를 한 번 열어 두면 찾을 수 있어요."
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
            if row.result.status == .ambiguous {
                Menu {
                    Button("Apple Music 으로") { chosen[row.id] = nil }
                    ForEach(row.result.candidates) { c in
                        Button(c.path) { chosen[row.id] = c }
                    }
                } label: {
                    Text(chosen[row.id].map { "선택: \($0.name)" } ?? "후보 \(row.result.candidates.count)개 — 눌러서 고르기")
                        .font(.caption)
                }
            } else if row.result.status == .found, let c = row.result.candidates.first {
                Text(c.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func statusView(_ row: Row) -> some View {
        switch row.result.status {
        case .found:
            Toggle("파일", isOn: Binding(
                get: { chosen[row.id] != nil },
                set: { chosen[row.id] = $0 ? row.result.candidates.first : nil }))
                .labelsHidden()
        case .ambiguous:
            Image(systemName: chosen[row.id] != nil ? "doc.fill" : "questionmark.circle").foregroundStyle(.orange)
        case .missing:
            Text("Apple Music").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func selectAllFound() {
        for r in rows where r.result.status == .found { chosen[r.id] = r.result.candidates.first }
    }

    private func compute() {
        let all = Array(fw.listings.values)
        let list = entries
        Task.detached(priority: .userInitiated) {
            let index = FileFirstMatcher.buildIndex(listings: all)
            let out = list.enumerated().map { i, e in
                Row(id: i, entry: e, result: FileFirstMatcher.match(title: e.title, artist: e.artist, in: index))
            }
            await MainActor.run {
                indexCount = index.count
                rows = out
                chosen = Dictionary(uniqueKeysWithValues: out.compactMap { r in
                    r.result.status == .found ? r.result.candidates.first.map { (r.id, $0) } : nil
                })
                loaded = true
            }
        }
    }

    private func play() {
        let items: [PendingItem] = rows.map { r in
            if let c = chosen[r.id] {
                let name = (c.name as NSString).deletingPathExtension
                return PendingItem(file: FWRemoteQueueTrack(sourceID: c.sourceID, path: c.path, title: name))
            }
            return PendingItem(entry: r.entry)
        }
        app.playMixedNow(items)
        dismiss()
    }
}
