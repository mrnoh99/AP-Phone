import XCTest
@testable import AP_Phone

final class FileFirstMatcherTests: XCTestCase {
    private func index(_ src: String, _ files: [String]) -> [FileFirstMatcher.File] {
        var out: [FileFirstMatcher.File] = []
        let items = files.map { FileItem(path: $0, name: ($0 as NSString).lastPathComponent, kind: .audio, size: 1, modified: nil) }
        FileFirstMatcher.buildIndex(sourceID: src, entries: ["x": items], into: &out)
        return out
    }

    func testFoundIgnoringParenthesesAndTrackNumber() {
        let idx = index("A", ["home/Adele/21/03 Rolling in the Deep.flac"])
        XCTAssertEqual(FileFirstMatcher.match(title: "Rolling in the Deep (Remastered)", artist: "Adele", in: idx).status, .found)
    }

    func testMissing() {
        let idx = index("A", ["home/Adele/21/03 Someone Like You.flac"])
        XCTAssertEqual(FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx).status, .missing)
    }

    func testMirrorServersCountAsOneSong() {
        let idx = index("home", ["homeTop/Adele/21/03 Hello.flac"]) + index("school", ["schoolTop/Adele/21/03 Hello.flac"])
        XCTAssertEqual(FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx).status, .found)
    }

    func testSameServerFlacAndDsdAmbiguous() {
        let idx = index("home", ["top/FLAC/Adele/21/03 Hello.flac", "top/DSD/Adele/21/03 Hello.dsf"])
        XCTAssertEqual(FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx).status, .ambiguous)
    }

    func testUnreachableServerFallsBackToMissing() {
        let idx = index("home", ["top/Adele/21/03 Hello.flac"])
        let r = FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx) { _ in false }
        XCTAssertEqual(r.status, .missing)
    }

    func testMp3IsNotIndexed() {
        let idx = index("A", ["home/Adele/21/03 Hello.mp3"])
        XCTAssertTrue(idx.isEmpty)
        XCTAssertEqual(FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx).status, .missing)
    }

    func testExternalDriveCopyCountsAsOneSongAndIsPreferred() {
        // NAS 는 위 폴더가 더 깊다. 같은 앨범의 사본이므로 하나로 보고, 이 기기에 붙은 쪽을 쓴다
        var all = index("nas", ["Music/FLAC/Adele/21/03 Hello.flac"])
        let item = FileItem(path: "Adele/21/03 Hello.flac", name: "03 Hello.flac", kind: .audio, size: 1, modified: nil)
        FileFirstMatcher.buildIndex(sourceID: "usb", entries: ["Adele/21": [item]], rank: 0, into: &all)
        let r = FileFirstMatcher.match(title: "Hello", artist: "Adele", in: all)
        XCTAssertEqual(r.status, .found)
        XCTAssertEqual(r.candidates.first?.sourceID, "usb")
    }

    func testDifferentAlbumsAreNotCopies() {
        XCTAssertFalse(FileFirstMatcher.isCopy("Adele/21/03 Hello.flac", "Music/Adele/Live/03 Hello.flac"))
        XCTAssertTrue(FileFirstMatcher.isCopy("21/03 Hello.flac", "Music/Adele/21/03 hello.flac"))
        XCTAssertFalse(FileFirstMatcher.isCopy("03 Hello.flac", "Music/Adele/21/03 Hello.flac"))   // 폴더가 없으면 같은 곡인지 알 수 없다
    }

    func testIndexNeedsEveryWordOfTheTitle() {
        let idx = FileFirstMatcher.Index(index("A", ["t/a/01 Blue Moon.flac", "t/a/02 Blue Sky.flac", "t/a/03 Moon River.flac"]))
        XCTAssertEqual(idx.files(containing: ["blue", "moon"]).map(\.name), ["01 Blue Moon.flac"])
        XCTAssertTrue(idx.files(containing: ["blue", "river"]).isEmpty)
        XCTAssertTrue(idx.files(containing: ["none"]).isEmpty)
    }

    func testManySongsInLargeLibraryIsFast() {
        let idx = FileFirstMatcher.Index(index("A", (0..<20_000).map { "t/Artist\($0 % 500)/Album/Song \($0).flac" }))
        let start = Date()
        for i in 0..<300 {
            XCTAssertEqual(FileFirstMatcher.match(title: "Song \(i)", artist: "Artist\(i % 500)", in: idx).status, .found)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
