import XCTest
@testable import AP_Phone

/// 서버에는 닿지만 공유 폴더가 없을 때처럼 읽기가 곧바로 실패하는 SMB 서버.
/// (빌드 219: 다른 서버로 다시 시도하는 요청이 0.6초 '두 번 누름' 방지에 걸려 '불러오는 중'에 갇혔다)
private final class InstantFailSMB: FileSource {
    let id: String
    let displayName: String
    let kind: SourceKind = .smb
    let symbolName = "server.rack"
    private(set) var reads = 0

    init(id: String) { self.id = id; self.displayName = id }

    func list(path: String) async throws -> [FileItem] { throw FileSourceError.notConnected }
    func fileURL(forPath path: String) async throws -> URL {
        reads += 1
        throw FileSourceError.notConnected
    }
    func directURL(forPath path: String) -> URL? { nil }
    func releaseTemporaryURL(_ url: URL) {}
    func refresh(path: String) async throws -> [FileItem] { throw FileSourceError.notConnected }
    func audioItems(in path: String, recursive: Bool) async throws -> [FileItem] { [] }
    func subfolderHasPlayableAudio(in path: String) async -> Bool { false }
    func search(terms: [String], limit: Int) async -> [FileItem] { [] }
}

@MainActor
final class LoadFailureTests: XCTestCase {
    // AudioPlayer 는 registry·playlists 를 unowned 로 잡으므로 테스트가 끝날 때까지 여기서 붙들어 둔다.
    private var registry: SourceRegistry!
    private var playlists: PlaylistManager!
    private var artwork: ArtworkStore!
    private var player: AudioPlayer!
    private var defaultsSuite: String!

    override func tearDown() {
        player?.pausePlayback()
        player = nil
        artwork = nil
        playlists = nil
        registry = nil
        if let suite = defaultsSuite { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    /// 곡이 있던 서버와 대체 서버 모두 읽기가 곧바로 실패해도, '불러오는 중'에 머물지 않고 실패를 알린다.
    func testInstantReadFailureOnBothServersDoesNotStickInLoading() async throws {
        let home = InstantFailSMB(id: "smb:home")
        let office = InstantFailSMB(id: "smb:office")
        registry = SourceRegistry()
        registry.setStateForTesting(sources: [home, office], missing: [])
        defaultsSuite = "LoadFailureTests-\(UUID().uuidString)"
        playlists = PlaylistManager(defaults: UserDefaults(suiteName: defaultsSuite)!)
        artwork = ArtworkStore()
        player = AudioPlayer(registry: registry, playlists: playlists, artwork: artwork)
        player.skipUnplayable = true

        player.play(tracks: [Track(sourceID: home.id, path: "Album/01 Song.mp3", title: "Song")], startAt: 0)
        XCTAssertTrue(player.isLoading)

        let deadline = Date().addingTimeInterval(3)
        while player.isLoading, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertFalse(player.isLoading, "읽기가 곧바로 실패했는데 '불러오는 중'에 갇혀 있다")
        XCTAssertNotNil(player.errorMessage, "실패 이유를 알려야 한다")
        XCTAssertEqual(home.reads, 1, "원래 서버를 한 번 읽어야 한다")
        XCTAssertEqual(office.reads, 1, "대체 서버로 한 번 다시 시도해야 한다")
        XCTAssertTrue(registry.unreachableSMB.contains(home.id))
    }
}
