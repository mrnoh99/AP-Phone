import XCTest
@testable import AP_Phone

@MainActor
final class PlaylistBackupTests: XCTestCase {
    private var suite = ""

    override func setUp() { super.setUp(); suite = "backup-tests-" + UUID().uuidString }
    override func tearDown() { UserDefaults().removePersistentDomain(forName: suite); super.tearDown() }

    private func manager(_ lists: [Playlist] = []) throws -> PlaylistManager {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let m = PlaylistManager(defaults: defaults)
        m.load()
        m.replaceAll(m.playlists + lists)
        return m
    }

    private func entry(_ source: String, _ path: String) -> PlaylistEntry { PlaylistEntry(sourceID: source, path: path, title: path) }
    private func user(_ m: PlaylistManager) -> [Playlist] { m.playlists.filter { !PlaylistManager.isBuiltIn($0.id) } }

    func testFileRoundTripAndRejectsOtherFiles() throws {
        let m = try manager([Playlist(name: "밤", entries: [entry("usb", "A/1.flac")])])
        let backup = m.makeBackup(sourceNames: ["usb": "집 드라이브"], now: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(try PlaylistBackup.read(try backup.encoded()), backup)
        XCTAssertFalse(backup.playlists.contains { $0.id == PlaylistManager.playedID })
        XCTAssertThrowsError(try PlaylistBackup.read(Data("{}".utf8)))
        var newer = backup
        newer.version = PlaylistBackup.currentVersion + 1
        XCTAssertThrowsError(try PlaylistBackup.read(try newer.encoded()))
    }

    func testRestoresDeletedPlaylistOnce() throws {
        let list = Playlist(name: "밤", entries: [entry("usb", "A/1.flac")])
        let m = try manager([list])
        let backup = m.makeBackup(sourceNames: [:])
        m.delete(list.id)
        XCTAssertEqual(m.restore(backup, sourceNames: [:]).added, 1)
        XCTAssertEqual(user(m), [list])
        XCTAssertEqual(m.restore(backup, sourceNames: [:]), .init(added: 0, favorites: 0, unchanged: 1))
        XCTAssertEqual(user(m), [list])
    }

    func testChangedPlaylistIsKeptAndBackupAddedBeside() throws {
        let list = Playlist(name: "밤", entries: [entry("usb", "A/1.flac"), entry("usb", "A/2.flac")])
        let m = try manager([list])
        let backup = m.makeBackup(sourceNames: [:])
        m.removeEntries(at: [0], from: list.id)
        XCTAssertEqual(m.restore(backup, sourceNames: [:]).added, 1)
        XCTAssertEqual(user(m).map(\.name), ["밤", "밤 (백업)"])
        XCTAssertEqual(user(m).map(\.entries.count), [1, 2])
        XCTAssertEqual(m.restore(backup, sourceNames: [:]).added, 0)   // 두 번 되돌려도 늘지 않는다
    }

    func testFavoritesGetOnlyMissingSongs() throws {
        let m = try manager()
        var lists = m.playlists
        lists[0].entries = [entry("usb", "1.flac"), entry("usb", "2.flac")]
        m.replaceAll(lists)
        let backup = m.makeBackup(sourceNames: [:])
        lists[0].entries = [entry("usb", "3.flac"), entry("usb", "1.flac")]
        m.replaceAll(lists)
        XCTAssertEqual(m.restore(backup, sourceNames: [:]).favorites, 1)
        XCTAssertEqual(m.favorites?.entries.map(\.path), ["3.flac", "1.flac", "2.flac"])
    }

    func testReRegisteredDriveIsFoundByName() {
        let backup = PlaylistBackup(created: Date(), playlists: [Playlist(name: "밤", entries: [entry("old", "1.flac"), entry("nas", "2.flac")])],
                                    sourceNames: ["old": "집 드라이브", "nas": "NAS"])
        let out = backup.resolved(for: ["new": "집 드라이브", "nas": "NAS"])
        XCTAssertEqual(out[0].entries.map(\.sourceID), ["new", "nas"])
        // 같은 이름이 둘이면 어느 쪽인지 알 수 없으므로 그대로 둔다
        let unsure = backup.resolved(for: ["new": "집 드라이브", "new2": "집 드라이브"])
        XCTAssertEqual(unsure[0].entries[0].sourceID, "old")
    }
}
