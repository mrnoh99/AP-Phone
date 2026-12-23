import XCTest
@testable import AP_Phone

/// 사무실/집 드라이브 대체 규칙: 원래 드라이브가 없을 때만, 같은 상대 경로의 파일이 있는 다른 로컬 폴더로 연결한다.
@MainActor
final class SourceSubstitutionTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func makeRoot(files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for f in files {
            let url = root.appendingPathComponent(f)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0]).write(to: url)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        dirs.append(root)
        return root
    }

    private func local(_ id: String, _ root: URL) -> LocalFileSource {
        LocalFileSource(id: id, displayName: id, rootURL: root, kind: .localFolder, isSecurityScoped: false)
    }

    func testPartialPathsFindsOneSidedTracks() async throws {
        let home = local("home", try makeRoot(files: ["A/both.flac", "A/homeonly.flac", "B/x.flac"]))
        let office = local("office", try makeRoot(files: ["A/both.flac", "A/officeonly.flac"]))
        let entries = ["A/both.flac", "A/homeonly.flac", "A/officeonly.flac", "B/x.flac"].map {
            PlaylistEntry(sourceID: "home", path: $0, title: $0)
        }
        let partial = await PlaylistAvailability.partialPaths(tracks: entries, sources: [home, office])
        XCTAssertEqual(partial, ["A/homeonly.flac", "A/officeonly.flac", "B/x.flac"])
        let single = await PlaylistAvailability.partialPaths(tracks: entries, sources: [home])
        XCTAssertTrue(single.isEmpty)
    }

    /// 위 폴더만 열어 본 상태에서 폴더 전체를 재생해도, 열어 보지 않은 하위 폴더의 곡이 빠지지 않는다
    func testFolderPlaybackIncludesUnopenedSubfolders() async throws {
        let src = local(UUID().uuidString, try makeRoot(files: ["A/1.flac", "A/CD2/2.flac", "B/3.flac"]))
        _ = try await src.list(path: "")
        _ = try await src.list(path: "A")
        let songs = try await src.audioItems(in: "A", recursive: true)
        XCTAssertEqual(songs.map(\.path), ["A/1.flac", "A/CD2/2.flac"])
        let direct = try await src.audioItems(in: "B", recursive: false)   // 열어 보지 않은 폴더
        XCTAssertEqual(direct.map(\.path), ["B/3.flac"])
    }

    func testCollectStopsAskingAfterTwoFailuresButKeepsKnownSongs() async throws {
        func dir(_ p: String) -> FileItem { FileItem(path: p, name: p, kind: .directory, size: nil, modified: nil) }
        let known: [String: [FileItem]] = [
            "": [dir("a"), dir("b"), dir("c"), dir("d")],
            "a": [FileItem(path: "a/1.flac", name: "1.flac", kind: .audio, size: nil, modified: nil)],
        ]
        var asked = 0
        let songs = try await FolderAudio.collect(in: "", cached: { known[$0] }, read: { _ in asked += 1; throw FileSourceError.timedOut })
        XCTAssertEqual(songs.map(\.path), ["a/1.flac"])
        XCTAssertEqual(asked, 2)
        do {
            _ = try await FolderAudio.collect(in: "x", cached: { _ in nil }, read: { _ in throw FileSourceError.timedOut })
            XCTFail("맨 위 폴더를 못 읽으면 오류여야 한다")
        } catch {}
    }

    func testScanForMatchingStoresSongsAndKeepsOldListWhenDriveIsGone() async throws {
        let root = try makeRoot(files: ["A/1.flac", "A/CD2/2.flac"])
        let src = local(UUID().uuidString, root)
        let ok = await src.scanForMatching { _ in }
        XCTAssertTrue(ok)
        let stored = await src.matchEntries()
        XCTAssertEqual(Set(stored.keys), ["A", "A/CD2"])
        try FileManager.default.removeItem(at: root)
        let again = await src.scanForMatching { _ in }
        XCTAssertFalse(again)
        let count = await src.matchFolderCount()
        XCTAssertEqual(count, 2)
    }

    func testHasFile() throws {
        let src = local("home", try makeRoot(files: ["A/b.flac"]))
        XCTAssertTrue(src.hasFile(atPath: "A/b.flac"))
        XCTAssertFalse(src.hasFile(atPath: "A/none.flac"))
    }

    func testSubstitutesWhenOriginalMissing() throws {
        let home = local("home", try makeRoot(files: ["A/b.flac"]))
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home], missing: [.init(id: "office", name: "office")])
        XCTAssertEqual(reg.source(for: "office", path: "A/b.flac")?.id, "home")
        XCTAssertNil(reg.source(for: "office", path: "A/other.flac"))
        XCTAssertTrue(reg.canSubstituteMissingFolders)
    }

    func testConnectedSourceWinsAndUnknownIDDoesNotSubstitute() throws {
        let home = local("home", try makeRoot(files: ["A/b.flac"]))
        let office = local("office", try makeRoot(files: ["A/b.flac"]))
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home, office], missing: [])
        XCTAssertEqual(reg.source(for: "office", path: "A/b.flac")?.id, "office")
        XCTAssertNil(reg.source(for: "ghost", path: "A/b.flac"))   // 등록된 적 없는 ID 는 대체하지 않는다
        XCTAssertFalse(reg.canSubstituteMissingFolders)
    }

    func testNothingToSubstituteWithoutConnectedFolder() {
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [], missing: [.init(id: "office", name: "office")])
        XCTAssertNil(reg.source(for: "office", path: "A/b.flac"))
        XCTAssertFalse(reg.canSubstituteMissingFolders)
    }

    // MARK: - SMB (집/사무실 서버)

    private func smb(_ name: String) -> SMBFileSource {
        SMBFileSource(config: SMBServerConfig(displayName: name, host: "\(name).invalid", share: "music"), password: "")
    }

    func testUnreachableSMBFallsBackToOtherSMB() {
        let home = smb("home"), office = smb("office")
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home, office], missing: [], unreachable: [home.id])
        XCTAssertEqual(reg.source(for: home.id, path: "A/b.flac")?.id, office.id)
        XCTAssertEqual(reg.source(for: office.id, path: "A/b.flac")?.id, office.id)
    }

    func testReachableSMBIsUsedAsIs() {
        let home = smb("home"), office = smb("office")
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home, office], missing: [], unreachable: [])
        XCTAssertEqual(reg.source(for: home.id, path: "A/b.flac")?.id, home.id)
    }

    func testBrowsingAlternative() {
        let home = smb("home"), office = smb("office")
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home, office], missing: [], unreachable: [home.id])
        XCTAssertEqual(reg.browsingAlternative(forUnreachable: home.id)?.id, office.id)
        XCTAssertNil(reg.browsingAlternative(forUnreachable: office.id))   // 닿는 서버는 대체 없음
        reg.setStateForTesting(sources: [home, office], missing: [], unreachable: [home.id, office.id])
        XCTAssertNil(reg.browsingAlternative(forUnreachable: home.id))
    }

    func testBothUnreachableKeepsOriginal() {
        let home = smb("home"), office = smb("office")
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home, office], missing: [], unreachable: [home.id, office.id])
        XCTAssertEqual(reg.source(for: home.id, path: "A/b.flac")?.id, home.id)   // 갈 곳이 없으면 원래대로(오류는 재생 쪽에서)
    }

    func testMarkUnreachableNeedsAnAlternative() {
        let only = smb("only")
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [only], missing: [])
        XCTAssertFalse(reg.markUnreachableIfAlternativeExists(only.id))
        let other = smb("other")
        reg.setStateForTesting(sources: [only, other], missing: [])
        XCTAssertTrue(reg.markUnreachableIfAlternativeExists(only.id))
        XCTAssertEqual(reg.source(for: only.id, path: "x.flac")?.id, other.id)
    }
}
