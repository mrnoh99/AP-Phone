import XCTest
@testable import RemoteKit

final class LANCandidateOrderTests: XCTestCase {
    func testUntriedFirstThenOldestFailure() {
        let now = Date()
        XCTAssertNil(LANCandidateOrder.next([String](), failedAt: [:]))
        XCTAssertEqual(LANCandidateOrder.next(["a", "b"], failedAt: [:]), "a")
        XCTAssertEqual(LANCandidateOrder.next(["a", "b"], failedAt: ["a": now]), "b")
        XCTAssertEqual(LANCandidateOrder.next(["a", "b"], failedAt: ["a": now, "b": now.addingTimeInterval(-5)]), "b")
        XCTAssertEqual(LANCandidateOrder.next(["a"], failedAt: ["a": now]), "a")
    }
}
