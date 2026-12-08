import XCTest
@testable import AP_Phone

/// iCloud 합치기 규칙: 새 기기가 기존 데이터를 덮어쓰지 않고, 삭제가 전파되고, 나중에 바꾼 쪽이 이긴다.
final class CloudMergeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    private struct Run {
        var changed = false
        var applied: [String: String?] = [:]
        var cloud: [String: CloudItem<String>]
        var known: [String: CloudKnown]
    }

    private func run(local: [String: String], cloud: [String: CloudItem<String>] = [:], known: [String: CloudKnown] = [:],
                     now: Date, union: @escaping (String, String, String?) -> String? = { _, _, _ in nil }) -> Run {
        var r = Run(cloud: cloud, known: known)
        var applied: [String: String?] = [:]
        r.changed = CloudMerge.merge(now: now, local: local, cloud: &r.cloud, known: &r.known,
                                     firstSightUnion: union, apply: { applied[$0] = $1 })
        r.applied = applied
        return r
    }

    private func known(_ v: String, _ m: Date) -> CloudKnown { CloudKnown(hash: CloudMerge.hash(v), modified: m, deleted: false) }

    func testNewDeviceReceivesCloudItem() {
        let r = run(local: [:], cloud: ["a": CloudItem(value: "A", modified: at(10))], now: at(100))
        XCTAssertEqual(r.applied["a"], .some("A"))
        XCTAssertFalse(r.changed)
    }

    func testNewDeviceDoesNotOverwriteCloudWithItsOwnCopy() {
        // 이 기기에도 같은 id 가 있지만 처음 만났다 → 클라우드 값이 이긴다
        let r = run(local: ["a": "local"], cloud: ["a": CloudItem(value: "cloud", modified: at(10))], now: at(100))
        XCTAssertEqual(r.applied["a"], .some("cloud"))
        XCTAssertEqual(r.cloud["a"]?.value, "cloud")
        XCTAssertFalse(r.changed)
    }

    func testFirstSightUnionIsPushed() {
        let r = run(local: ["a": "L"], cloud: ["a": CloudItem(value: "C", modified: at(10))], now: at(100),
                    union: { _, l, c in l + (c ?? "") })
        XCTAssertEqual(r.applied["a"], .some("LC"))
        XCTAssertEqual(r.cloud["a"]?.value, "LC")
        XCTAssertTrue(r.changed)
    }

    func testNewLocalItemIsPushed() {
        let r = run(local: ["a": "A"], now: at(100))
        XCTAssertEqual(r.cloud["a"]?.value, "A")
        XCTAssertEqual(r.cloud["a"]?.modified, at(100))
        XCTAssertTrue(r.changed)
        XCTAssertTrue(r.applied.isEmpty)
    }

    func testNothingChangedDoesNothing() {
        let r = run(local: ["a": "A"], cloud: ["a": CloudItem(value: "A", modified: at(10))],
                    known: ["a": known("A", at(10))], now: at(100))
        XCTAssertFalse(r.changed)
        XCTAssertTrue(r.applied.isEmpty)
    }

    func testLocalEditAfterKnownIsPushed() {
        let r = run(local: ["a": "A2"], cloud: ["a": CloudItem(value: "A", modified: at(10))],
                    known: ["a": known("A", at(10))], now: at(100))
        XCTAssertEqual(r.cloud["a"]?.value, "A2")
        XCTAssertTrue(r.changed)
        XCTAssertTrue(r.applied.isEmpty)
    }

    func testNewerCloudEditIsApplied() {
        let r = run(local: ["a": "A"], cloud: ["a": CloudItem(value: "A2", modified: at(50))],
                    known: ["a": known("A", at(10))], now: at(100))
        XCTAssertEqual(r.applied["a"], .some("A2"))
        XCTAssertFalse(r.changed)
        XCTAssertEqual(r.known["a"]?.hash, CloudMerge.hash("A2"))
    }

    func testBothEditedLaterWins() {
        // 이 기기가 지금(100) 고쳤고 클라우드는 50 에 고쳐짐 → 이 기기 값이 이긴다
        let mine = run(local: ["a": "mine"], cloud: ["a": CloudItem(value: "theirs", modified: at(50))],
                       known: ["a": known("A", at(10))], now: at(100))
        XCTAssertEqual(mine.cloud["a"]?.value, "mine")
        XCTAssertTrue(mine.changed)
        // 클라우드가 더 나중이면 클라우드 값이 이긴다
        let theirs = run(local: ["a": "A"], cloud: ["a": CloudItem(value: "theirs", modified: at(200))],
                         known: ["a": known("A", at(10))], now: at(100))
        XCTAssertEqual(theirs.applied["a"], .some("theirs"))
    }

    func testLocalDeletionBecomesTombstone() {
        let r = run(local: [:], cloud: ["a": CloudItem(value: "A", modified: at(10))],
                    known: ["a": known("A", at(10))], now: at(100))
        XCTAssertTrue(r.changed)
        XCTAssertNotNil(r.cloud["a"])
        XCTAssertNil(r.cloud["a"]?.value)
        XCTAssertEqual(r.known["a"]?.deleted, true)
    }

    func testCloudTombstoneDeletesLocalCopy() {
        let r = run(local: ["a": "A"], cloud: ["a": CloudItem(value: nil, modified: at(50))],
                    known: ["a": known("A", at(10))], now: at(100))
        XCTAssertTrue(r.applied.keys.contains("a"))
        XCTAssertEqual(r.applied["a"] ?? "x", nil)
        XCTAssertFalse(r.changed)
    }

    func testDeletedLocallyThenEditedElsewhereLaterRestores() {
        // 이 기기에서 지웠지만(10), 다른 기기가 그 뒤(50)에 고쳤다 → 되살린다
        var kn = ["a": CloudKnown(hash: "", modified: at(10), deleted: true)]
        let r = run(local: [:], cloud: ["a": CloudItem(value: "A2", modified: at(50))], known: kn, now: at(100))
        XCTAssertEqual(r.applied["a"], .some("A2"))
        kn = r.known
        XCTAssertEqual(kn["a"]?.deleted, false)
    }
}
