import XCTest
@testable import AP_Phone

final class NetworkQualityTests: XCTestCase {
    override func setUp() {
        UserDefaults.standard.removeObject(forKey: NetworkQuality.modeKey)
        NetworkQuality.shared.reset()
    }
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: NetworkQuality.modeKey)
        NetworkQuality.shared.reset()
    }

    func testUnknownSpeedStreams() {
        XCTAssertFalse(NetworkQuality.shared.preferDownloadFirst)
    }

    func testSlowReadsSwitchToDownloadFirstAndRecover() {
        let q = NetworkQuality.shared
        q.record(bytes: 4 << 20, seconds: 8)           // 0.5 MB/s
        XCTAssertTrue(q.preferDownloadFirst)
        for _ in 0..<6 { q.record(bytes: 4 << 20, seconds: 0.4) }   // 10 MB/s 가 이어지면 풀린다
        XCTAssertFalse(q.preferDownloadFirst)
    }

    func testTinyReadsAreIgnored() {
        NetworkQuality.shared.record(bytes: 1000, seconds: 5)
        XCTAssertNil(NetworkQuality.shared.bytesPerSecond)
    }

    func testModeOverrides() {
        NetworkQuality.shared.record(bytes: 4 << 20, seconds: 8)
        UserDefaults.standard.set(2, forKey: NetworkQuality.modeKey)     // 항상 스트리밍
        XCTAssertFalse(NetworkQuality.shared.preferDownloadFirst)
        NetworkQuality.shared.reset()
        UserDefaults.standard.set(1, forKey: NetworkQuality.modeKey)     // 항상 받은 뒤 재생
        XCTAssertTrue(NetworkQuality.shared.preferDownloadFirst)
    }

    func testNeedBasedDecision() {
        let q = NetworkQuality.shared
        q.record(bytes: 4 << 20, seconds: 2)                    // 약 2 MB/s
        let cd = NetworkQuality.streamNeed(isDSD: false, sampleRate: 44_100, bitDepth: 16)   // 약 0.6 MB/s
        let dsd128 = NetworkQuality.streamNeed(isDSD: true, sampleRate: 5_644_800, bitDepth: nil) // 1.4 MB/s
        XCTAssertFalse(q.preferDownloadFirst(need: cd), "CD 음질은 느려도 스트리밍")
        XCTAssertTrue(q.preferDownloadFirst(need: dsd128), "DSD128 은 2MB/s 로는 모자라 먼저 받는다")
    }

    func testStreamNeedEstimates() {
        XCTAssertEqual(NetworkQuality.streamNeed(isDSD: true, sampleRate: 2_822_400, bitDepth: nil), 705_600, accuracy: 1)
        XCTAssertEqual(NetworkQuality.streamNeed(isDSD: false, sampleRate: nil, bitDepth: nil), 0.6e6, accuracy: 1)
        XCTAssertGreaterThan(NetworkQuality.streamNeed(isDSD: false, sampleRate: 192_000, bitDepth: 24),
                             NetworkQuality.streamNeed(isDSD: false, sampleRate: 44_100, bitDepth: 16))
    }

    func testMarginalWhenSlowerThanEightMBps() {
        XCTAssertFalse(NetworkQuality.shared.isMarginal)
        NetworkQuality.shared.record(bytes: 4 << 20, seconds: 1)     // 4 MB/s
        XCTAssertTrue(NetworkQuality.shared.isMarginal)
    }
}
