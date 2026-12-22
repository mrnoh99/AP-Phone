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
}
