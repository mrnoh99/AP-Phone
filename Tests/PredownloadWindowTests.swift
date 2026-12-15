import XCTest
@testable import AP_Phone

final class PredownloadWindowTests: XCTestCase {
    func testSameDayWindow() {
        XCTAssertTrue(PredownloadPolicy.inWindow(hour: 9, start: 9, end: 17))
        XCTAssertFalse(PredownloadPolicy.inWindow(hour: 17, start: 9, end: 17))
        XCTAssertFalse(PredownloadPolicy.inWindow(hour: 8, start: 9, end: 17))
    }
    func testOvernightWindow() {
        XCTAssertTrue(PredownloadPolicy.inWindow(hour: 23, start: 23, end: 7))
        XCTAssertTrue(PredownloadPolicy.inWindow(hour: 3, start: 23, end: 7))
        XCTAssertFalse(PredownloadPolicy.inWindow(hour: 7, start: 23, end: 7))
        XCTAssertFalse(PredownloadPolicy.inWindow(hour: 12, start: 23, end: 7))
    }
    func testEqualMeansAlways() {
        XCTAssertTrue(PredownloadPolicy.inWindow(hour: 5, start: 4, end: 4))
    }
}
