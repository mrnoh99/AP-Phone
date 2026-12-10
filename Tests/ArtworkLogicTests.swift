import XCTest
@testable import AP_Phone

final class ArtworkLogicTests: XCTestCase {
    func testPickCoverPrefersCoverNamesOverBiggerImages() {
        let list: [(name: String, size: Int64)] = [("scan.jpg", 900), ("Folder.jpg", 100)]
        XCTAssertEqual(AlbumArtwork.pickCover(list), 1)
    }

    func testPickCoverSkipsBackAndBookletUnlessAlone() {
        XCTAssertEqual(AlbumArtwork.pickCover([("back.jpg", 500), ("photo.jpg", 100)]), 1)
        XCTAssertEqual(AlbumArtwork.pickCover([("back.jpg", 500)]), 0)
        XCTAssertNil(AlbumArtwork.pickCover([]))
    }

    func testPickCoverIgnoresHugeImages() {
        XCTAssertEqual(AlbumArtwork.pickCover([("cover.jpg", 30 << 20), ("small.jpg", 10)]), 1)
    }

    func testDiscFolderNames() {
        for name in ["CD1", "cd 2", "Disc 2", "Disk-3", "disc", "DVD1", "디스크1"] {
            XCTAssertTrue(AlbumArtwork.isDiscFolder(name), name)
        }
        for name in ["Discovery", "Cdbaby", "Album", "Eagles 1972"] {
            XCTAssertFalse(AlbumArtwork.isDiscFolder(name), name)
        }
    }

    func testArtFolderNames() {
        for name in ["Scans", "artwork", "Covers", "Booklet", "스캔", "앨범아트"] {
            XCTAssertTrue(AlbumArtwork.isArtFolder(name), name)
        }
        XCTAssertFalse(AlbumArtwork.isArtFolder("CD1"))
    }

    func testCoverMarkerKeepsJPEGAndIsDetectable() {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x02, 0xFF, 0xD9])
        let marked = AppCoverMarker.marked(jpeg)
        XCTAssertEqual(Array(marked.prefix(2)), [0xFF, 0xD8])
        XCTAssertNotNil(marked.range(of: AppCoverMarker.bytes))
        XCTAssertEqual(Array(marked.suffix(jpeg.count - 2)), Array(jpeg.dropFirst(2)))
        XCTAssertNil(jpeg.range(of: AppCoverMarker.bytes))
        let notJPEG = Data([1, 2, 3, 4])
        XCTAssertEqual(AppCoverMarker.marked(notJPEG), notJPEG)
    }

    func testID3PictureV23() {
        let picture = Data([0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9])
        var body = Data([0])                                   // ISO-8859-1
        body.append(Data("image/jpeg".utf8)); body.append(0)
        body.append(3)                                         // front cover
        body.append(0)                                         // empty description
        body.append(picture)
        var frame = Data("APIC".utf8)
        let n = body.count
        frame.append(contentsOf: [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF), 0, 0])
        frame.append(body)
        let size = frame.count
        var tag = Data("ID3".utf8)
        tag.append(contentsOf: [3, 0, 0, UInt8(size >> 21 & 0x7F), UInt8(size >> 14 & 0x7F), UInt8(size >> 7 & 0x7F), UInt8(size & 0x7F)])
        tag.append(frame)
        XCTAssertEqual(AlbumArtwork.id3Picture(tag), picture)
        XCTAssertNil(AlbumArtwork.id3Picture(Data("not a tag at all".utf8)))
    }

    private typealias Img = (path: String, name: String, size: Int64)

    private func find(_ folder: String, files: [String: [Img]], dirs: [String: [String]]) async throws -> String? {
        try await AlbumArtwork.findCover(in: folder, images: { files[$0] ?? [] }, subdirs: { dirs[$0] ?? [] })
    }

    func testFindCoverInFolderThenPictureFolder() async throws {
        let direct = try await find("A", files: ["A": [("A/cover.jpg", "cover.jpg", 10)]], dirs: [:])
        XCTAssertEqual(direct, "A/cover.jpg")
        let nested = try await find("A", files: ["A/Scans": [("A/Scans/front.jpg", "front.jpg", 10)]], dirs: ["A": ["Scans", "Music"]])
        XCTAssertEqual(nested, "A/Scans/front.jpg")
    }

    func testFindCoverBookletUsesFirstPage() async throws {
        let pages: [Img] = [("A/Booklet/02.jpg", "02.jpg", 50), ("A/Booklet/01.jpg", "01.jpg", 10)]
        let found = try await find("A", files: ["A/Booklet": pages], dirs: ["A": ["Booklet"]])
        XCTAssertEqual(found, "A/Booklet/01.jpg")
    }

    func testDiscFolderFallsBackToAlbumFolderOnly() async throws {
        let files: [String: [Img]] = ["Album": [("Album/folder.jpg", "folder.jpg", 10)]]
        let fromDisc = try await find("Album/CD1", files: files, dirs: [:])
        XCTAssertEqual(fromDisc, "Album/folder.jpg")
        let fromPlain = try await find("Album/Live", files: files, dirs: [:])
        XCTAssertNil(fromPlain)
    }
}
