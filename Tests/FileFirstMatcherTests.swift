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
}
