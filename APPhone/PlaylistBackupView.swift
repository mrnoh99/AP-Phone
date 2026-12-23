import SwiftUI
import UniformTypeIdentifiers

/// 설정 > 플레이리스트 백업: 파일로 내보내기와 되돌리기.
struct PlaylistBackupView: View {
    @ObservedObject var playlists: PlaylistManager
    @ObservedObject var registry: SourceRegistry
    @State private var document: PlaylistBackupDocument?
    @State private var exporting = false
    @State private var importing = false
    @State private var pending: PlaylistBackup?
    @State private var message: String?

    private var saved: [Playlist] { playlists.playlists.filter { $0.id != PlaylistManager.playedID } }
    private var songCount: Int { saved.reduce(0) { $0 + $1.entries.count } }

    var body: some View {
        List {
            Section {
                Button { export() } label: { Label("파일로 내보내기", systemImage: "square.and.arrow.up") }
                    .disabled(songCount == 0)
                Button { importing = true } label: { Label("백업 파일에서 되돌리기", systemImage: "square.and.arrow.down") }
            } header: {
                Text("플레이리스트 \(saved.count)개 · \(songCount)곡")
            } footer: {
                Text("파일 플레이리스트와 즐겨찾기의 곡 목록을 저장합니다. 음악 파일과 서버 비밀번호는 들어가지 않습니다. Apple Music 플레이리스트는 Apple 이 보관하므로 빠집니다.\n\n되돌려도 지금 있는 플레이리스트는 그대로입니다. 없어진 것은 다시 넣고, 내용이 달라진 것은 '이름 (백업)' 으로 따로 넣고, 즐겨찾기는 빠진 곡만 더합니다.")
            }
            if let message {
                Section { Text(message).font(.footnote) }
            }
        }
        .navigationTitle("플레이리스트 백업")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: fileName) { result in
            switch result {
            case .success: message = "백업 파일을 저장했습니다."
            case .failure(let error): message = "저장하지 못했습니다: \(error.localizedDescription)"
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do { pending = try read(try result.get()); message = nil }
            catch { message = "읽지 못했습니다: \(error.localizedDescription)" }
        }
        .confirmationDialog("이 백업을 되돌릴까요?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { backup in
            Button("되돌리기") { restore(backup) }
            Button("취소", role: .cancel) {}
        } message: { backup in
            Text("\(backup.created.formatted(date: .long, time: .shortened))에 만든 백업 · 플레이리스트 \(backup.playlists.count)개")
        }
    }

    private var fileName: String {
        "AllPlayer 플레이리스트 " + Date().formatted(.iso8601.year().month().day())
    }

    private func export() {
        do {
            document = PlaylistBackupDocument(data: try playlists.makeBackup(sourceNames: registry.sourceNames).encoded())
            exporting = true
        } catch {
            message = "백업을 만들지 못했습니다: \(error.localizedDescription)"
        }
    }

    private func read(_ url: URL) throws -> PlaylistBackup {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try PlaylistBackup.read(try Data(contentsOf: url))
    }

    private func restore(_ backup: PlaylistBackup) {
        let r = playlists.restore(backup, sourceNames: registry.sourceNames)
        if r.added == 0 && r.favorites == 0 {
            message = "되돌릴 것이 없습니다. 백업의 내용이 이미 모두 있습니다."
        } else {
            message = "플레이리스트 \(r.added)개를 넣고, 즐겨찾기에 \(r.favorites)곡을 더했습니다."
        }
    }
}

struct PlaylistBackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
