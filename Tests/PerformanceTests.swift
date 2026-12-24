import XCTest
@testable import AP_Phone

/// 실제 크기(대기열 300곡)로 자주 도는 순수 로직의 시간을 잰다.
/// 숫자 기준은 두지 않고(시뮬레이터·CI 러너마다 다르다) `measure` 로 기록만 남긴다.
final class PerformanceTests: XCTestCase {
    private static let count = 300

    private static func queue(_ n: Int = count) -> [RemoteQueueTrack] {
        (0..<n).map { RemoteQueueTrack(sourceID: "smb:home", path: "Artist \($0 % 40)/Album \($0 % 25)/\($0) Song title number \($0).flac",
                                       title: "Song title number \($0)") }
    }

    /// 곡이 넘어갈 때마다: 한 곡이 맨 뒤로 간 대기열을 바뀐 부분만으로 보낸다
    func testSpliceOneMoveIn300() {
        let old = Self.queue()
        var new = old
        new.append(new.removeFirst())
        measure {
            for _ in 0..<100 {
                let s = RemoteSplice.changes(from: old, to: new)
                XCTAssertEqual(RemoteSplice.apply(s, to: old), new)
            }
        }
    }

    /// 셔플을 켰을 때: 300곡 전체가 바뀐 경우
    func testSpliceShuffled300() {
        let old = Self.queue()
        let new = old.shuffled()
        measure {
            for _ in 0..<100 {
                let s = RemoteSplice.changes(from: old, to: new)
                XCTAssertEqual(RemoteSplice.apply(s, to: old), new)
            }
        }
    }

    /// 대기열 300곡을 JSON 으로 만들고 LAN 압축·풀기까지
    func testEncodeAndPack300() throws {
        let q = Self.queue()
        let sample = try JSONEncoder().encode(q)
        XCTAssertNotNil(LANFrameCodec.packed(sample))
        measure {
            for _ in 0..<20 {
                guard let data = try? JSONEncoder().encode(q),
                      let packed = LANFrameCodec.packed(data),
                      let back = LANFrameCodec.unpacked(packed),
                      let decoded = try? JSONDecoder().decode([RemoteQueueTrack].self, from: back) else {
                    return XCTFail("encode/pack round trip failed")
                }
                XCTAssertEqual(decoded.count, q.count)
            }
        }
    }

    /// 셔플 켜고 끄기: 섞은 순서를 만들고 원래 순서로 되돌린다
    func testShuffleAndRestore300() {
        let q = Self.queue()
        measure {
            for _ in 0..<200 {
                let order = ShuffleOrder.shuffled(count: q.count, first: 150)
                let shuffled = order.original.map { q[$0] }
                XCTAssertEqual(order.restoring(shuffled), q)
            }
        }
    }

    /// Mac 에서 Music 앱이 알려 준 제목으로 대기열의 자리를 찾는다(곡 정보를 읽을 때마다)
    func testTitleMatchIn300() {
        let songs = Self.queue().map { (title: $0.title, artist: Optional("Artist")) }
        measure {
            for i in 0..<300 {
                _ = QueueTitleMatch.index(title: "Song title number \(i)", artist: "Artist", in: songs)
            }
        }
    }
}
