import XCTest
@testable import RemoteKit

final class PlayedHistoryTests: XCTestCase {
    private func t(_ s: TimeInterval) -> Date { Date(timeIntervalSince1970: s) }

    func testMergesByTime() {
        let rows = PlayedHistory.merge(fileStamps: [t(10), t(30)], appStamps: [t(20), t(40)])
        XCTAssertEqual(rows.map(\.isFile), [true, false, true, false])
        XCTAssertEqual(rows.map(\.index), [0, 0, 1, 1])
    }

    func testTieKeepsFilesFirst() {
        let rows = PlayedHistory.merge(fileStamps: [t(5)], appStamps: [t(5)])
        XCTAssertEqual(rows.map(\.isFile), [true, false])
    }

    func testOrderInsideOneHistoryIsKept() {
        // 두 번째 곡의 시각이 첫 곡보다 이르게 기록돼도 한 기록 안의 순서는 그대로
        let rows = PlayedHistory.merge(fileStamps: [], appStamps: [t(20), t(10), t(30)])
        XCTAssertEqual(rows.map(\.index), [0, 1, 2])
    }

    func testEmptyInputs() {
        XCTAssertTrue(PlayedHistory.merge(fileStamps: [], appStamps: []).isEmpty)
        XCTAssertEqual(PlayedHistory.merge(fileStamps: [t(1)], appStamps: []).count, 1)
    }
}
