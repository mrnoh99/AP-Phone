import XCTest
@testable import AP_Phone

final class HybridByteSourceTests: XCTestCase {
    func testSwitchesToLocalCopyKeepingOffsets() async throws {
        let remote = MemoryByteSource(bytes: Array(0..<200).map { UInt8($0) })
        let h = HybridByteSource(remote: remote)
        XCTAssertEqual(h.size, 200)
        XCTAssertFalse(h.isLocal)
        XCTAssertEqual(try h.read(at: 10, length: 3), Data([10, 11, 12]))

        // 로컬 복사본: 같은 바이트이지만 표시를 위해 첫 바이트만 다르게 해 전환을 확인한다
        var local = Array(0..<200).map { UInt8($0) }
        local[10] = 99
        h.attachLocal(MemoryByteSource(bytes: local))
        XCTAssertTrue(h.isLocal)
        XCTAssertEqual(try h.read(at: 10, length: 3), Data([99, 11, 12]))
    }

    func testRequestLocalCopyFetchesOnlyOnce() async throws {
        let h = HybridByteSource(remote: MemoryByteSource(bytes: [1, 2, 3]))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hybrid-" + UUID().uuidString)
        try Data([1, 2, 3]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let counter = Counter()
        let switched = expectation(description: "switched")
        h.fetch = { counter.bump(); return url }
        h.onSwitched = { switched.fulfill() }
        h.requestLocalCopy()
        h.requestLocalCopy()
        await fulfillment(of: [switched], timeout: 30)   // 느린 CI 에서 낮은 우선순위 작업이 늦게 도는 경우가 있다
        XCTAssertEqual(counter.value, 1)
        XCTAssertTrue(h.isLocal)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
}
