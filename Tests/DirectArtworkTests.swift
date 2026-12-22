import XCTest
@testable import RemoteKit

final class DirectArtworkTests: XCTestCase {
    func testKeys() {
        XCTAssertEqual(DirectArtwork.keys(storeID: "12", title: "A", artist: "B"), ["id:12", "t:a|b"])
        XCTAssertEqual(DirectArtwork.keys(storeID: "0", title: "A", artist: ""), ["t:a|"])
        XCTAssertEqual(DirectArtwork.keys(storeID: nil, title: "", artist: ""), [])
    }

    func testSameAlbum() {
        XCTAssertTrue(DirectArtwork.sameAlbum("Abbey Road (Remastered)", "Abbey Road"))
        XCTAssertTrue(DirectArtwork.sameAlbum("Song - Single", "song"))
        XCTAssertFalse(DirectArtwork.sameAlbum("Greatest Hits", "Abbey Road"))
        XCTAssertFalse(DirectArtwork.sameAlbum(nil, "Abbey Road"))
    }

    func testResizedURL() {
        let u = URL(string: "https://example.com/a/b.jpg/160x160bb.jpg")!
        XCTAssertEqual(CatalogArtStore.resized(u, to: 600).absoluteString, "https://example.com/a/b.jpg/600x600bb.jpg")
        let plain = URL(string: "https://example.com/a.jpg")!
        XCTAssertEqual(CatalogArtStore.resized(plain, to: 600), plain)
    }
}
