import XCTest
@testable import RemoteKit

@MainActor
final class HostNameTests: XCTestCase {
    func testBaseName() {
        XCTAssertEqual(FWPlayerClient.baseName("아이폰 (2)"), "아이폰")
        XCTAssertEqual(FWPlayerClient.baseName("거실 (큰방)"), "거실 (큰방)")
        XCTAssertEqual(FWPlayerClient.baseName("iPad"), "iPad")
    }

    func testRenumbered() {
        XCTAssertEqual(FWPlayerClient.renumbered("iPad", in: ["iPad (2)", "Mac"]), "iPad (2)")
        XCTAssertEqual(FWPlayerClient.renumbered("iPad (2)", in: ["iPad"]), "iPad")
        XCTAssertNil(FWPlayerClient.renumbered("iPad", in: ["iPad (2)", "iPad (3)"]))
        XCTAssertNil(FWPlayerClient.renumbered("iPad", in: ["Mac"]))
    }
}

/// 열어 둔 메뉴의 스크롤이 튀지 않으려면, 달라진 것이 없는 상태 메시지는 화면에 알리지 않아야 한다
@MainActor
final class RemoteRedrawTests: XCTestCase {
    private func state(time: TimeInterval, playing: Bool) -> FWPlaybackState {
        FWPlaybackState(deviceName: "시험", isPlaying: playing, isLoading: false, currentTime: time, duration: 100,
                        currentIndex: nil, queue: [])
    }

    func testOnlyRealChangesNotify() {
        let fw = FWPlayerClient()
        fw.applyState(state(time: 10, playing: false))
        var changes = 0
        var ticks = 0
        let a = fw.objectWillChange.sink { changes += 1 }
        let b = fw.positionTick.sink { ticks += 1 }
        defer { a.cancel(); b.cancel() }

        fw.applyState(state(time: 10, playing: false))   // 정지 중 2초마다 오는 같은 상태
        fw.applyState(state(time: 11, playing: false))   // 위치만 바뀜
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(ticks, 2)
        XCTAssertEqual(fw.currentTime, 11)

        fw.applyState(state(time: 11, playing: true))
        XCTAssertEqual(changes, 1)
    }

    func testSameReadinessDoesNotNotify() {
        let readiness = FWQueueReadiness()
        readiness.update(["a": 10])
        var changes = 0
        let a = readiness.objectWillChange.sink { changes += 1 }
        defer { a.cancel() }
        readiness.update(["a": 10])
        XCTAssertEqual(changes, 0)
        readiness.update(["a": 20])
        XCTAssertEqual(changes, 1)
    }
}
