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
}
