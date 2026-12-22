import XCTest
@testable import AP_Phone

final class MultipeerRoutingTests: XCTestCase {
    func testName() {
        XCTAssertEqual(MultipeerRouting.name(ofPeer: "거실 iPad#1a2b"), "거실 iPad")
        XCTAssertEqual(MultipeerRouting.name(ofPeer: "A#1#ff00"), "A#1")
        XCTAssertEqual(MultipeerRouting.name(ofPeer: "iPad"), "iPad")
    }

    /// 본체 화면만 LAN 이고 리모트는 Multipeer 로만 붙은 경우: 리모트에 보내야 한다
    func testMultipeerOnlyRemoteIsServed() {
        XCTAssertEqual(MultipeerRouting.targets(peers: ["iPad#1"], lanNames: []), [0])
    }

    func testRemoteOnLANIsNotServedTwice() {
        XCTAssertEqual(MultipeerRouting.targets(peers: ["iPad#1", "iPhone#2"], lanNames: ["iPad"]), [1])
    }

    func testSameNamesAreAllServedWhenUnsure() {
        XCTAssertEqual(MultipeerRouting.targets(peers: ["iPad#1", "iPad#2"], lanNames: ["iPad"]), [0, 1])
        XCTAssertEqual(MultipeerRouting.targets(peers: ["iPad#1", "iPad#2"], lanNames: ["iPad", "iPad"]), [])
    }
}
