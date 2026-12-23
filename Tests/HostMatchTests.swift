import XCTest
@testable import RemoteKit

final class HostMatchTests: XCTestCase {
    func testIDFromServiceName() {
        XCTAssertEqual(HostMatch.id(ofService: "PhoneToPad-AB12CD34"), "AB12CD34")
        XCTAssertEqual(HostMatch.id(ofService: "PhoneToPad-AB12CD34 (2)"), "AB12CD34")
        XCTAssertNil(HostMatch.id(ofService: "PhoneToPad-"))
        XCTAssertNil(HostMatch.id(ofService: "Other-AB12CD34"))
    }

    func testCandidatesPreferWantedHost() {
        let all = ["A", "B"]
        XCTAssertEqual(HostMatch.candidates(all, wanted: nil, confirmed: false) { $0 }, ["A", "B"])
        XCTAssertEqual(HostMatch.candidates(all, wanted: "B", confirmed: false) { $0 }, ["B"])
        // 지난번 본체가 안 보이면 다른 본체도 시도하지만, 이번에 확인된 본체면 기다린다
        XCTAssertEqual(HostMatch.candidates(["A"], wanted: "B", confirmed: false) { $0 }, ["A"])
        XCTAssertEqual(HostMatch.candidates(["A"], wanted: "B", confirmed: true) { $0 }, [])
    }

    func testAllows() {
        XCTAssertTrue(HostMatch.allows("A", wanted: nil, confirmed: true))
        XCTAssertTrue(HostMatch.allows("A", wanted: "B", confirmed: false))
        XCTAssertFalse(HostMatch.allows("A", wanted: "B", confirmed: true))
        XCTAssertFalse(HostMatch.allows(nil, wanted: "B", confirmed: true))
        XCTAssertTrue(HostMatch.allows("B", wanted: "B", confirmed: true))
    }

    func testRestartOnlyWhenHostDiffers() {
        XCTAssertFalse(HostMatch.needsRestart(previous: "A", new: "A", attached: ["A"]))
        XCTAssertFalse(HostMatch.needsRestart(previous: nil, new: "A", attached: []))
        XCTAssertTrue(HostMatch.needsRestart(previous: "A", new: "B", attached: []))
        XCTAssertTrue(HostMatch.needsRestart(previous: "A", new: "A", attached: ["B"]))
        XCTAssertTrue(HostMatch.needsRestart(previous: nil, new: "A", attached: [nil]))
        XCTAssertFalse(HostMatch.needsRestart(previous: "A", new: nil, attached: ["A"]))
    }
}

final class CollectionStartTests: XCTestCase {
    private let songs = ["a", "b", "c", "d"]

    func testStartsAtChosenSong() {
        XCTAssertEqual(CollectionStart.entries(songs, from: nil, shuffle: false) { $0 }, songs)
        XCTAssertEqual(CollectionStart.entries(songs, from: "c", shuffle: false) { $0 }, ["c", "d"])
        XCTAssertEqual(CollectionStart.entries(songs, from: "x", shuffle: false) { $0 }, [])   // 목록에 없으면 원래 방식으로
    }

    func testLimitAndShuffleKeepSongs() {
        XCTAssertEqual(CollectionStart.entries(songs, from: "b", shuffle: false, limit: 2) { $0 }, ["b", "c"])
        XCTAssertEqual(CollectionStart.entries(songs, from: nil, shuffle: true) { $0 }.sorted(), songs)
    }
}
