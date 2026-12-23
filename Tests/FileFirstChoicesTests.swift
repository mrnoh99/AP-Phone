import XCTest
@testable import RemoteKit

final class FileFirstChoicesTests: XCTestCase {
    private func c(_ src: String, _ path: String) -> FWRemoteMatchCandidate {
        FWRemoteMatchCandidate(sourceID: src, path: path, name: (path as NSString).lastPathComponent)
    }

    func testFoundTakesFirst() {
        let r = FWRemoteMatchResult(status: "found", candidates: [c("a", "top/x/1.flac")])
        XCTAssertEqual(FileFirstChoices.resolve(title: "T", artist: nil, result: r, prefer: "pcm", memory: [:])?.path, "top/x/1.flac")
    }

    func testAmbiguousUsesPreference() {
        let r = FWRemoteMatchResult(status: "ambiguous", candidates: [c("a", "top/FLAC/x/1.flac"), c("a", "top/DSD/x/1.dsf")])
        XCTAssertEqual(FileFirstChoices.resolve(title: "T", artist: nil, result: r, prefer: "pcm", memory: [:])?.path, "top/FLAC/x/1.flac")
        XCTAssertEqual(FileFirstChoices.resolve(title: "T", artist: nil, result: r, prefer: "dsd", memory: [:])?.path, "top/DSD/x/1.dsf")
        XCTAssertNil(FileFirstChoices.resolve(title: "T", artist: nil, result: r, prefer: "ask", memory: [:]))
    }

    func testRememberedChoiceWinsAndAppleMusicChoiceSticks() {
        let r = FWRemoteMatchResult(status: "ambiguous", candidates: [c("a", "top/FLAC/x/1.flac"), c("a", "top/DSD/x/1.dsf")])
        let k = FileFirstChoices.key(title: "T (Remaster)", artist: "A")
        let pick = FileFirstChoices.resolve(title: "T", artist: "A", result: r, prefer: "pcm", memory: [k: "a\ntop/DSD/x/1.dsf"])
        XCTAssertEqual(pick?.path, "top/DSD/x/1.dsf")
        XCTAssertNil(FileFirstChoices.resolve(title: "T", artist: "A", result: r, prefer: "pcm", memory: [k: "-"]))
    }

    func testExternalDriveAndServerCopiesAreOneChoice() {
        let r = FWRemoteMatchResult(status: "ambiguous", candidates: [c("usb", "Adele/21/1.flac"), c("nas", "Music/FLAC/Adele/21/1.flac"),
                                                                      c("nas", "Music/DSD/Adele/21/1.dsf")])
        XCTAssertEqual(FileFirstChoices.resolve(title: "T", artist: nil, result: r, prefer: "pcm", memory: [:])?.sourceID, "usb")
    }
}
