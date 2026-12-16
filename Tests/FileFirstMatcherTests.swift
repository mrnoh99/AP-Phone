import XCTest
@testable import RemoteKit

final class FileFirstMatcherTests: XCTestCase {
    private func listing(_ src: String, _ files: [String]) -> FWRemoteListing {
        FWRemoteListing(sourceID: src, path: "", items: files.map {
            FWRemoteFileItem(path: $0, name: ($0 as NSString).lastPathComponent, kind: .audio, size: 1)
        })
    }

    func testFoundIgnoringParenthesesAndTrackNumber() {
        let idx = FileFirstMatcher.buildIndex(listings: [listing("A", ["home/Adele/21/03 Rolling in the Deep.flac"])])
        let r = FileFirstMatcher.match(title: "Rolling in the Deep (Remastered)", artist: "Adele", in: idx)
        XCTAssertEqual(r.status, .found)
    }

    func testMissing() {
        let idx = FileFirstMatcher.buildIndex(listings: [listing("A", ["home/Adele/21/03 Someone Like You.flac"])])
        XCTAssertEqual(FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx).status, .missing)
    }

    func testMirrorServersCountAsOneSong() {
        let idx = FileFirstMatcher.buildIndex(listings: [
            listing("home", ["homeTop/Adele/21/03 Hello.flac"]),
            listing("school", ["schoolTop/Adele/21/03 Hello.flac"])])
        XCTAssertEqual(FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx).status, .found)
    }

    func testSameServerFlacAndDsdAmbiguous() {
        let idx = FileFirstMatcher.buildIndex(listings: [listing("home", [
            "top/FLAC/Adele/21/03 Hello.flac", "top/DSD/Adele/21/03 Hello.dsf"])])
        XCTAssertEqual(FileFirstMatcher.match(title: "Hello", artist: "Adele", in: idx).status, .ambiguous)
    }
}
