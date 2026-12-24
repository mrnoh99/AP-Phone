import XCTest
@testable import AP_Phone

final class LANFrameCodecTests: XCTestCase {
    func testRoundTrip() throws {
        let c = LANFrameCodec(code: "4822")
        let frame = try XCTUnwrap(c.encode(tag: LANFrameCodec.tagData, payload: Data("안녕".utf8)))
        let len = try XCTUnwrap(LANFrameCodec.length(fromHeader: frame.prefix(4)))
        XCTAssertEqual(len, frame.count - 4)
        let out = try XCTUnwrap(c.decode(body: frame.dropFirst(4)))
        XCTAssertEqual(out.tag, LANFrameCodec.tagData)
        XCTAssertEqual(String(decoding: out.payload, as: UTF8.self), "안녕")
    }

    func testWrongPINFails() throws {
        let frame = try XCTUnwrap(LANFrameCodec(code: "4822").encode(tag: 1, payload: Data([1, 2, 3])))
        XCTAssertNil(LANFrameCodec(code: "1111").decode(body: frame.dropFirst(4)))
    }

    /// 재생한 곡 목록처럼 되풀이가 많은 데이터는 크게 줄고, 풀면 그대로여야 한다
    func testPacking() throws {
        let list = QueueMessage(entries: [], history: (0..<200).map { QueueEntry(id: "\(1_000_000 + $0 * 7919)", title: "Suite No. \($0)", artist: "Artist") })
        let raw = try JSONEncoder().encode(list)
        let z = try XCTUnwrap(LANFrameCodec.packed(raw))
        XCTAssertLessThan(z.count, raw.count / 2)
        XCTAssertEqual(LANFrameCodec.unpacked(z), raw)
        XCTAssertNil(LANFrameCodec.packed(Data("짧음".utf8)))
    }

    func testHelloMark() {
        let new = LANFrameCodec.parseHello("Iphone16" + LANFrameCodec.packedMark)
        XCTAssertEqual(new.name, "Iphone16"); XCTAssertTrue(new.packs)
        let old = LANFrameCodec.parseHello("Iphone16")
        XCTAssertEqual(old.name, "Iphone16"); XCTAssertFalse(old.packs)
    }

    func testHeaderBounds() {
        XCTAssertNil(LANFrameCodec.length(fromHeader: Data([0, 0, 0, 1])))
        XCTAssertNil(LANFrameCodec.length(fromHeader: Data([0xFF, 0xFF, 0xFF, 0xFF])))
        XCTAssertNil(LANFrameCodec.length(fromHeader: Data([0, 0])))
        XCTAssertEqual(LANFrameCodec.length(fromHeader: Data([0, 0, 0, 64])), 64)
    }
}

final class QueueLogicTests: XCTestCase {
    private func e(_ id: String) -> QueueEntry { QueueEntry(id: id, title: id) }
    private var q: [QueueEntry] { ["a", "b", "c", "d"].map(e) }

    func testUpcomingAndNext() {
        let cur = QueueLogic.Current(itemID: "b", storeID: nil)
        XCTAssertEqual(QueueLogic.upcoming(q, cur: cur).map(\.id), ["b", "c", "d"])
        XCTAssertEqual(QueueLogic.next(q, cur: cur)?.id, "c")
        XCTAssertNil(QueueLogic.next(q, cur: .init(itemID: "d", storeID: nil)))
    }

    /// '지금 재생' 뒤에 '다음 곡'을 누르면 듣던 곡이 아니라 원래 다음 곡이 나온다
    func testPlayNowDoesNotQueueTheCurrentTrackAgain() {
        let cur = QueueLogic.Current(itemID: "b", storeID: nil)
        let out = QueueLogic.keepingQueue(new: [e("x"), e("y")], existing: q, cur: cur)
        XCTAssertEqual(out.map(\.id), ["x", "y", "c", "d"])
        XCTAssertEqual(QueueLogic.next(out, cur: .init(itemID: "y", storeID: nil))?.id, "c")
        XCTAssertEqual(QueueLogic.keepingQueue(new: [e("x")], existing: q, cur: .init(itemID: "d", storeID: nil)).map(\.id), ["x"])
        XCTAssertEqual(QueueLogic.keepingQueue(new: [e("x")], existing: q, cur: .init(itemID: "z", storeID: nil)).map(\.id), ["x"])

        let files = QueueIndex.playingNow(["x", "y"], in: ["a", "b", "c", "d"], current: 1)
        XCTAssertEqual(files.queue, ["a", "b", "x", "y", "c", "d"])   // 듣던 b 는 재생한 곡으로 남는다
        XCTAssertEqual(files.start, 2)
        XCTAssertEqual(QueueIndex.playingNow(["x"], in: ["a"], current: 0).queue, ["a", "x"])
    }

    func testInterruptedSongIsAddedToHistoryOnce() {
        let h = QueueLogic.adding(e("b"), to: [e("a")])
        XCTAssertEqual(h.map(\.id), ["a", "b"])
        XCTAssertEqual(QueueLogic.adding(e("b"), to: h).map(\.id), ["a", "b"])
        XCTAssertEqual(QueueLogic.pushingHistory(h, last: e("b"), new: e("c")).map(\.id), ["a", "b"])   // 뒤늦게 다시 와도 한 번만
    }

    func testNextAndPreviousStopAtTheEndsUnlessRepeating() {
        XCTAssertEqual(QueueIndex.next(after: 0, count: 3, wraps: false), 1)
        XCTAssertNil(QueueIndex.next(after: 2, count: 3, wraps: false))
        XCTAssertNil(QueueIndex.next(after: 0, count: 1, wraps: false))
        XCTAssertEqual(QueueIndex.next(after: 2, count: 3, wraps: true), 0)
        XCTAssertEqual(QueueIndex.previous(before: 2, count: 3, wraps: false), 1)
        XCTAssertNil(QueueIndex.previous(before: 0, count: 3, wraps: false))
        XCTAssertEqual(QueueIndex.previous(before: 0, count: 3, wraps: true), 2)
        XCTAssertNil(QueueIndex.previous(before: 0, count: 1, wraps: true))
    }

    /// 셔플 중에 끼워 넣은 곡은 셔플 전 순서에서도 지금 곡 뒤에 놓여, 셔플을 꺼도 남은 곡이 이어진다
    func testInsertedTrackKeepsItsPlaceInTheUnshuffledOrder() {
        var order = ShuffleOrder(original: [1, 3, 0, 2])          // 2, 4, 1, 3 순으로 섞인 1~4
        var queue = ["2", "4", "1", "3"]
        XCTAssertEqual(order.restoring(queue), ["1", "2", "3", "4"])
        order.insert(1, after: 0); queue.insert("x", at: 1)
        XCTAssertEqual(order.restoring(queue), ["1", "2", "x", "3", "4"])
        order.append(1); queue.append("y")
        XCTAssertEqual(order.restoring(queue), ["1", "2", "x", "3", "4", "y"])
        XCTAssertNil(order.restoring(["1"]))
    }

    /// 같은 곡이 두 번 있을 때 하나만 지우거나 옮겨도, 셔플을 끄면 나머지 하나는 제자리에 남는다
    func testShuffleOrderFollowsPlacesNotNames() {
        var order = ShuffleOrder(original: [2, 0, 3, 1])          // a b a c → a(뒤쪽), a(앞쪽), c, b
        var queue = ["a", "a", "c", "b"]
        XCTAssertEqual(order.original[0], 2)
        order.remove(IndexSet(integer: 1)); queue.remove(at: 1)
        XCTAssertEqual(order.restoring(queue), ["b", "a", "c"])
        let places = QueueIndex.moving(Array(queue.indices), from: IndexSet(integer: 2), to: 1)
        order.reorder(places)
        XCTAssertEqual(order.restoring(places.map { queue[$0] }), ["b", "a", "c"])

        let mixed = ShuffleOrder.shuffled(count: 6, first: 4)
        XCTAssertEqual(mixed.original.first, 4)
        XCTAssertEqual(mixed.original.sorted(), Array(0..<6))
    }

    func testMovingKeepsTheRest() {
        let q = ["a", "b", "c", "d", "e"]
        XCTAssertEqual(QueueIndex.moving(q, from: IndexSet(integer: 0), to: 3), ["b", "c", "a", "d", "e"])
        XCTAssertEqual(QueueIndex.moving(q, from: IndexSet(integer: 4), to: 1), ["a", "e", "b", "c", "d"])
        XCTAssertEqual(QueueIndex.moving(q, from: IndexSet([0, 3]), to: 5), ["b", "c", "e", "a", "d"])
        XCTAssertEqual(QueueIndex.moving(q, from: IndexSet(integer: 2), to: 2), q)
        // 같은 곡(a)이 두 번 있을 때 뒤쪽 a(2번)를 듣는 중 e 를 그 앞으로 옮기면, 지금 자리는 3번이 된다
        let places = QueueIndex.moving(Array(0..<5), from: IndexSet(integer: 4), to: 1)
        XCTAssertEqual(places.firstIndex(of: 2), 3)
    }

    /// '지금 재생'한 곡이 뒤에 또 있을 때, 뒤쪽 것이 나오면 이미 들은 곡들이 남은 곡으로 되살아나지 않는다
    func testPassedCopyIsDropped() {
        let queue = ["7", "4", "5", "6", "7", "8"].map(e)
        let seven = QueueLogic.Current(itemID: "7", storeID: nil)
        let trimmed = QueueLogic.droppingPassedCopy(queue, last: "6", cur: seven)
        XCTAssertEqual(QueueLogic.upcoming(trimmed, cur: seven).map(\.id), ["7", "8"])
        XCTAssertEqual(QueueLogic.keepingQueue(new: [e("x")], existing: trimmed, cur: seven).map(\.id), ["x", "8"])
        // 바로 앞 곡으로 되돌아간 것이면 그대로 둔다
        XCTAssertEqual(QueueLogic.droppingPassedCopy(queue, last: "4", cur: seven), queue)
        // 겹치지 않는 곡·기록에 없는 곡도 그대로
        XCTAssertEqual(QueueLogic.droppingPassedCopy(queue, last: "4", cur: .init(itemID: "5", storeID: nil)), queue)
        XCTAssertEqual(QueueLogic.droppingPassedCopy(queue, last: "zzz", cur: seven), queue)
    }

    func testUnknownCurrentGivesEmpty() {
        let cur = QueueLogic.Current(itemID: "zzz", storeID: nil)
        XCTAssertTrue(QueueLogic.upcoming(q, cur: cur).isEmpty)
    }

    func testStoreIDMatches() {
        let entries = [e("store:99")]
        XCTAssertEqual(QueueLogic.index(of: .init(itemID: nil, storeID: "99"), in: entries), 0)
    }

    func testApplyingOrderKeepsCurrentFirst() {
        let cur = QueueLogic.Current(itemID: "b", storeID: nil)
        let r = QueueLogic.applying(order: ["d", "c"], to: q, cur: cur)
        XCTAssertEqual(r?.map(\.id), ["a", "b", "d", "c"])
    }

    func testPushingHistoryCap() {
        var h: [QueueEntry] = []
        for i in 0..<5 { h = QueueLogic.pushingHistory(h, last: e("x\(i)"), new: e("y\(i)"), cap: 3) }
        XCTAssertEqual(h.map(\.id), ["x2", "x3", "x4"])
    }

    func testSteppingBack() {
        let cur = QueueLogic.Current(itemID: "b", storeID: nil)
        let r = QueueLogic.steppingBack(history: [e("z")], queue: q, cur: cur)
        XCTAssertEqual(r?.entries.map(\.id), ["z", "b", "c", "d"])
        XCTAssertEqual(r?.history.count, 0)
        XCTAssertNil(QueueLogic.steppingBack(history: [], queue: q, cur: cur))
    }

    /// 뒤에 이어질 곡을 모르면 '이전 곡'이 시스템 큐를 한 곡짜리로 바꾸면 안 된다
    func testStepBackWay() {
        func way(_ id: String?, _ unknown: Bool) -> QueueLogic.StepBackWay {
            QueueLogic.stepBackWay(queue: q, cur: .init(itemID: id, storeID: nil), tailUnknown: unknown)
        }
        XCTAssertEqual(way("b", false), .rebuild)
        XCTAssertEqual(way("b", true), .insert)
        XCTAssertEqual(way("zzz", false), .insert)
        XCTAssertEqual(way(nil, false), .rebuild)
    }

    /// 불러오는 중이라 무슨 곡인지 모를 때 대기열을 낡은 것으로 보고 지우면 안 된다
    func testLoadingTrackIsNotForeign() {
        XCTAssertFalse(QueueLogic.isForeign(entries: q, cur: .init(itemID: nil, storeID: nil), age: 60))
        XCTAssertFalse(QueueLogic.isForeign(entries: q, cur: .init(itemID: "0", storeID: nil), age: 60))
        XCTAssertTrue(QueueLogic.isForeign(entries: q, cur: .init(itemID: "zzz", storeID: nil), age: 60))
    }

    /// '이전 곡' 직후: 떠난 곡 b 의 뒤늦은 알림은 순서가 어떻든 재생한 곡에 쌓이지 않는다
    func testLeavingEcho() {
        let now = Date(), b = QueueLogic.Current(itemID: "b", storeID: nil)
        func echo(_ id: String?, after s: TimeInterval) -> Bool {
            QueueLogic.isLeavingEcho(.init(itemID: id, storeID: nil), leaving: b, until: now.addingTimeInterval(5), now: now.addingTimeInterval(s))
        }
        XCTAssertTrue(echo("b", after: 0.2))
        XCTAssertTrue(echo(nil, after: 0.3))
        XCTAssertFalse(echo("a", after: 0.5))
        XCTAssertTrue(echo("b", after: 0.8))
        XCTAssertFalse(echo("b", after: 6))
        XCTAssertFalse(QueueLogic.isLeavingEcho(b, leaving: nil, until: .distantPast, now: now))
    }

    func testSameTrackByEitherID() {
        let a = QueueLogic.Current(itemID: "0", storeID: "9")
        XCTAssertTrue(a.isSame(as: .init(itemID: "5", storeID: "9")))
        XCTAssertFalse(a.isSame(as: .init(itemID: "0", storeID: nil)))
    }

    func testInsertingNextAndLast() {
        let cur = QueueLogic.Current(itemID: "a", storeID: nil)
        XCTAssertEqual(QueueLogic.inserting(e("n"), into: q, next: true, cur: cur, seed: nil).map(\.id), ["a", "n", "b", "c", "d"])
        XCTAssertEqual(QueueLogic.inserting(e("n"), into: q, next: false, cur: cur, seed: nil).last?.id, "n")
    }

    func testEntriesAfter() {
        XCTAssertEqual(QueueLogic.entriesAfter(anchor: "c", in: q)?.map(\.id), ["d"])
        XCTAssertNil(QueueLogic.entriesAfter(anchor: "x", in: q))
    }
}

final class OrderAndNamingTests: XCTestCase {
    func testCustomOrder() {
        let r = CustomOrder.apply(["a", "b", "c"], order: ["c", "a"], id: { $0 })
        XCTAssertEqual(r, ["c", "a", "b"])
        XCTAssertEqual(CustomOrder.apply(["a", "b"], order: nil, id: { $0 }), ["a", "b"])
        XCTAssertEqual(CustomOrder.prune(["a", "x", "b"], keeping: ["a", "b"]), ["a", "b"])
    }

    func testPlaylistNaming() {
        XCTAssertEqual(PlaylistNaming.sanitized("  내 목록 \n", fallback: "f"), "내 목록")
        XCTAssertEqual(PlaylistNaming.sanitized("   ", fallback: "f"), "f")
        XCTAssertEqual(PlaylistNaming.sanitized(String(repeating: "가", count: 200), fallback: "f").count, PlaylistNaming.maxLength)
    }
}

/// 열리지 않는 곡을 만났을 때의 다음 행동
final class UnplayableStepTests: XCTestCase {
    private func step(_ index: Int, of count: Int, skips: Int = 0, skipping: Bool = true, all: Bool = false,
                      one: Bool = false, chain: Bool = false) -> UnplayableStep {
        UnplayableStep.after(index: index, count: count, skips: skips, skipping: skipping, repeatsAll: all, repeatsOne: one,
                             chainPending: chain)
    }

    func testLastTrackMovesOnToTheChain() {
        XCTAssertEqual(step(2, of: 3, chain: true), .chain)
        XCTAssertEqual(step(0, of: 1, chain: true), .chain)              // 섞은 대기열은 한 곡짜리 구간이 흔하다
        XCTAssertEqual(step(2, of: 3, skips: 2, chain: true), .chain)    // 구간 전체가 안 열려도 다음 구간은 재생한다
        XCTAssertEqual(step(0, of: 3, chain: true), .track(1))
    }

    func testWithoutChain() {
        XCTAssertEqual(step(0, of: 3), .track(1))
        XCTAssertEqual(step(2, of: 3), .stop)
        XCTAssertEqual(step(2, of: 3, all: true), .track(0))
        XCTAssertEqual(step(1, of: 3, skips: 2, all: true), .stop)       // 한 바퀴가 다 안 열리면 멈춘다
        XCTAssertEqual(step(0, of: 1, all: true), .stop)
    }

    func testRepeatAndSettingAreRespected() {
        XCTAssertEqual(step(2, of: 3, all: true, chain: true), .track(0))
        XCTAssertEqual(step(2, of: 3, one: true, chain: true), .stop)
        XCTAssertEqual(step(0, of: 3, skipping: false, chain: true), .stop)
    }
}

final class ManagedQueueStoreTests: XCTestCase {
    func testRoundTripAndEmptyRemoves() {
        let d = UserDefaults(suiteName: "ManagedQueueStoreTests")!
        d.removePersistentDomain(forName: "ManagedQueueStoreTests")
        let q = [QueueEntry(id: "1", title: "a"), QueueEntry(id: "store:2", title: "b", artist: "x", storeID: "2")]
        ManagedQueueStore.save(q, to: d)
        XCTAssertEqual(ManagedQueueStore.load(from: d), q)
        ManagedQueueStore.save([], to: d)
        XCTAssertTrue(ManagedQueueStore.load(from: d).isEmpty)
    }
}

@MainActor
final class PlaylistTrashTests: XCTestCase {
    func testPrunedDropsOlderThan30Days() {
        let now = Date()
        let fresh = PlaylistManager.Trashed(playlist: Playlist(name: "a"), deletedAt: now.addingTimeInterval(-29 * 86400))
        let old = PlaylistManager.Trashed(playlist: Playlist(name: "b"), deletedAt: now.addingTimeInterval(-31 * 86400))
        let out = PlaylistManager.pruned([fresh, old], now: now)
        XCTAssertEqual(out.map(\.playlist.name), ["a"])
    }
}

final class QueueTitleMatchTests: XCTestCase {
    private let songs: [(title: String, artist: String?)] = [("Intro", "A"), ("Song", "A"), ("Intro", "B"), ("Solo", nil)]

    func testFindsSongByTitleAndArtist() {
        XCTAssertEqual(QueueTitleMatch.index(title: "intro ", artist: "b", in: songs), 2)
        XCTAssertEqual(QueueTitleMatch.index(title: "Song", artist: "A & C", in: songs), 1)     // 제목이 하나뿐
        XCTAssertEqual(QueueTitleMatch.index(title: "Solo", artist: "", in: songs), 3)
        XCTAssertNil(QueueTitleMatch.index(title: "Intro", artist: "C", in: songs))              // 어느 쪽인지 모름
        XCTAssertNil(QueueTitleMatch.index(title: "", artist: "A", in: songs))
        XCTAssertNil(QueueTitleMatch.index(title: "Other", artist: "A", in: songs))
    }
}

final class ShuffleMemoryTests: XCTestCase {
    private func restore(_ items: [String], current: String?, original: [String]) -> [String] {
        ShuffleMemory(original: original).restoring(items, current: current) { $0 }
    }

    func testTurningOffGoesOnFromCurrentSong() {
        // 1~5 를 섞어 3 을 듣는 중: 4, 5 다음에 앞쪽의 1, 2 — 안 들은 곡을 빠뜨리지 않는다
        XCTAssertEqual(restore(["5", "1", "4", "2"], current: "3", original: ["1", "2", "3", "4", "5"]), ["4", "5", "1", "2"])
        XCTAssertEqual(restore(["2", "1"], current: nil, original: ["1", "2"]), ["1", "2"])
        XCTAssertEqual(restore([], current: "1", original: []), [])
    }

    func testAddedAndRepeatedSongs() {
        XCTAssertEqual(restore(["c", "x", "b"], current: "a", original: ["a", "b", "c"]), ["x", "b", "c"])   // x 는 기억에 없는 곡
        XCTAssertEqual(restore(["a", "c", "b"], current: "a", original: ["a", "b", "a", "c"]), ["b", "a", "c"])
        XCTAssertEqual(restore(["b", "a"], current: "z", original: []), ["b", "a"])
    }

    func testMixingChangesTheOrderAndKeepsSongs() {
        for songs in [["a", "b"], ["a", "b", "c"], (0..<30).map(String.init)] {
            let out = ShuffleMemory.mixed(songs) { $0 }
            XCTAssertNotEqual(out, songs)
            XCTAssertEqual(out.sorted(), songs.sorted())
        }
        XCTAssertEqual(ShuffleMemory.mixed(["a"]) { $0 }, ["a"])
        XCTAssertEqual(ShuffleMemory.mixed(["a", "a"]) { $0 }, ["a", "a"])
    }

    func testStartOrderPlaysChosenSongFirst() {
        XCTAssertEqual(ShuffleMemory.startOrder(count: 4, start: 2, shuffle: false), [0, 1, 2, 3])
        let mixed = ShuffleMemory.startOrder(count: 6, start: 4, shuffle: true)
        XCTAssertEqual(mixed.first, 4)
        XCTAssertEqual(mixed.sorted(), Array(0..<6))
        XCTAssertEqual(ShuffleMemory.startOrder(count: 6, start: nil, shuffle: true).sorted(), Array(0..<6))
    }

    func testReplayingAListDoesNotPileUp() {
        XCTAssertEqual(ShuffleMemory.leavingOut(["a", "b"], from: ["b", "c", "a", "b"]) { $0 }, ["c"])
        XCTAssertEqual(ShuffleMemory.leavingOut([], from: ["a"]) { $0 }, ["a"])
    }

    func testLeftoverSystemShuffleDoesNotBlockTheButton() {
        XCTAssertFalse(ShuffleMemory.isOn(own: false, knowsOrder: true, system: true))
        XCTAssertTrue(ShuffleMemory.isOn(own: true, knowsOrder: true, system: false))
        XCTAssertTrue(ShuffleMemory.isOn(own: false, knowsOrder: false, system: true))     // Music 앱에서 시작한 재생
        XCTAssertFalse(ShuffleMemory.isOn(own: false, knowsOrder: false, system: false))
    }

    func testOnlyUnheardSongsBeforeTheCurrentOneJoin() {
        let queue = ["1", "2", "3", "4"]
        XCTAssertEqual(ShuffleMemory.unheard(before: 3, in: queue, heard: []), IndexSet([0, 1, 2]))      // 네 번째 곡부터 재생
        XCTAssertEqual(ShuffleMemory.unheard(before: 3, in: queue, heard: ["3", "2"]), IndexSet([0]))
        XCTAssertTrue(ShuffleMemory.unheard(before: 0, in: queue, heard: []).isEmpty)
    }
}

/// Mac: Music 이 멈췄을 때 곡이 끝난 것인지 도중에 멈춘 것인지
final class MacStopTests: XCTestCase {
    private func at(_ elapsed: Double, of duration: Double) -> MacNowPlayingFetcher.MusicPosition {
        .init(elapsed: elapsed, duration: duration, isPlaying: true)
    }

    func testStoppedAtTheEndCountsAsFinished() {
        XCTAssertTrue(MacNowPlayingFetcher.stoppedNearEnd(at(256.9, of: 257.8)))
    }

    func testStoppedInTheMiddleIsNotFinished() {
        XCTAssertFalse(MacNowPlayingFetcher.stoppedNearEnd(at(94, of: 257.8)))
    }

    func testUnknownPositionCountsAsFinished() {
        XCTAssertTrue(MacNowPlayingFetcher.stoppedNearEnd(nil))
        XCTAssertTrue(MacNowPlayingFetcher.stoppedNearEnd(at(0, of: 0)))
    }
}
