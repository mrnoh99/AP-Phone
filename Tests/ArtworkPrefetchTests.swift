import XCTest
@testable import AP_Phone

final class ArtworkPrefetchTests: XCTestCase {
    private func e(_ id: String) -> QueueEntry { QueueEntry(id: id, title: id) }

    func testAlbumKey() {
        XCTAssertNil(ArtworkPrefetchLogic.albumKey(artist: "A", album: ""))
        XCTAssertEqual(ArtworkPrefetchLogic.albumKey(artist: "A", album: "B"), "a|b")
    }

    func testSameAlbum() {
        XCTAssertTrue(ArtworkPrefetchLogic.sameAlbum("Blue (Remastered)", "blue"))
        XCTAssertFalse(ArtworkPrefetchLogic.sameAlbum("Greatest Hits", "Blue"))
        XCTAssertFalse(ArtworkPrefetchLogic.sameAlbum(nil, "Blue"))
        XCTAssertFalse(ArtworkPrefetchLogic.sameAlbum("Blue", ""))
    }

    func testTargets() {
        let t = ArtworkPrefetchLogic.targets(upcoming: [e("2"), e("3"), e("4")], history: [e("0"), e("x"), e("1")], currentID: "1")
        XCTAssertEqual(t.map(\.id), ["2", "3", "x"])
        XCTAssertEqual(ArtworkPrefetchLogic.targets(upcoming: [e("1"), e("2")], history: [e("2")], currentID: "1").map(\.id), ["2"])
        XCTAssertTrue(ArtworkPrefetchLogic.targets(upcoming: [], history: [], currentID: "1").isEmpty)
    }

    /// 곡이 바뀐 직후 시스템이 이전 곡을 가리킬 때 그 아트를 새 곡에 쓰면 안 된다
    func testArtworkIsNotBorrowedFromPreviousTrack() {
        func ok(_ t: String, _ al: String, _ ft: String, _ fal: String) -> Bool {
            ArtworkPrefetchLogic.canBorrowArtwork(title: t, album: al, fromTitle: ft, fromAlbum: fal)
        }
        XCTAssertFalse(ok("Clair de lune", "A", "Andata", "B"))
        XCTAssertFalse(ok("Clair de lune", "", "Andata", ""))
        XCTAssertFalse(ok("Clair de lune", "A", "로드 중…", ""))
        XCTAssertTrue(ok("Clair de lune", "A", "clair de lune (Live)", "B"))
        XCTAssertTrue(ok("II. Andante", "Quartet", "I. Allegro", "Quartet"))
    }
}
