import XCTest
@testable import RemoteKit

@MainActor
final class HostNameTests: XCTestCase {
    func testBaseName() {
        XCTAssertEqual(FWPlayerClient.baseName("아이폰 (2)"), "아이폰")
        XCTAssertEqual(FWPlayerClient.baseName("거실 (큰방)"), "거실 (큰방)")
        XCTAssertEqual(FWPlayerClient.baseName("iPad"), "iPad")
    }

    func testRenumbered() {
        XCTAssertEqual(FWPlayerClient.renumbered("iPad", in: ["iPad (2)", "Mac"]), "iPad (2)")
        XCTAssertEqual(FWPlayerClient.renumbered("iPad (2)", in: ["iPad"]), "iPad")
        XCTAssertNil(FWPlayerClient.renumbered("iPad", in: ["iPad (2)", "iPad (3)"]))
        XCTAssertNil(FWPlayerClient.renumbered("iPad", in: ["Mac"]))
    }
}
