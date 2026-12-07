import XCTest
@testable import RemoteKit

final class FileLocationLogicTests: XCTestCase {
    func testNestedFile() {
        let r = FileLocationLogic.parentFolder(of: "Jazz/Miles/So What.flac", sourceName: "NAS")
        XCTAssertEqual(r.parent, "Jazz/Miles")
        XCTAssertEqual(r.title, "Miles")
    }

    func testFileAtSourceRootUsesSourceName() {
        let r = FileLocationLogic.parentFolder(of: "a.flac", sourceName: "NAS")
        XCTAssertEqual(r.parent, "")
        XCTAssertEqual(r.title, "NAS")
    }

    func testRootWithoutSourceNameFallsBack() {
        XCTAssertEqual(FileLocationLogic.parentFolder(of: "a.flac", sourceName: nil).title, "폴더")
        XCTAssertEqual(FileLocationLogic.parentFolder(of: "a.flac", sourceName: "").title, "폴더")
    }

    func testLeadingSlashIsIgnored() {
        let r = FileLocationLogic.parentFolder(of: "/Rock/x.flac", sourceName: nil)
        XCTAssertEqual(r.parent, "Rock")
    }

    func testSACDTrackOpensTheISO() {
        let r = FileLocationLogic.parentFolder(of: "SACD/disc.iso/03 Title.sacdtrack", sourceName: nil)
        XCTAssertEqual(r.parent, "SACD/disc.iso")
        XCTAssertEqual(r.title, "disc.iso")
    }
}
