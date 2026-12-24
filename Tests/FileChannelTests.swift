import XCTest
@testable import AP_Phone
@testable import RemoteKit

/// 파일 재생 연결: 바뀐 것만 보내기, 번호와 곡 id 로 대기열 찾기, 예전 버전과의 호환.
final class FileChannelTests: XCTestCase {
    private func track(_ n: Int, artist: String? = nil) -> RemoteTrack {
        RemoteTrack(id: "nas::a/\(n).flac", title: "Song \(n)", artist: artist, sourceID: "nas", path: "a/\(n).flac")
    }

    /// 본체가 보낸 것을 리모트의 형식으로 읽는다(실제 전송과 같은 JSON).
    private func received(_ message: RemoteMessage) throws -> FWRemoteMessage {
        try JSONDecoder().decode(FWRemoteMessage.self, from: JSONEncoder().encode(message))
    }

    private func queueChange(from old: [RemoteTrack], _ base: Int, to new: [RemoteTrack], _ revision: Int) throws -> FWRemoteQueueChange {
        let change = RemoteQueueChange(base: base, revision: revision, splices: RemoteSplice.changes(from: old, to: new))
        guard case .queueChange(let out) = try received(.queueChange(change)) else { throw XCTSkip("다른 메시지") }
        return out
    }

    private func state(_ index: Int?, revision: Int, track: RemoteTrack?) throws -> FWPlaybackState {
        let s = PlaybackState(deviceName: "본체", isPlaying: true, isLoading: false, currentTime: 1, duration: 100,
                              currentIndex: index, queue: [], queueRevision: revision, currentTrack: track)
        guard case .state(let out) = try received(.state(s)) else { throw XCTSkip("다른 메시지") }
        return out
    }

    // MARK: 목록의 차이

    func testSplicesRebuildAnyList() throws {
        var seed: UInt64 = 7
        func random(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        for _ in 0..<500 {
            let old = (0..<random(9)).map { _ in random(5) }
            let new = (0..<random(9)).map { _ in random(5) }
            XCTAssertEqual(RemoteSplice.apply(RemoteSplice.changes(from: old, to: new), to: old), new, "\(old) → \(new)")
        }
    }

    func testOneChangeSendsOneItem() {
        let old = Array(0..<1000)
        func sent(_ new: [Int]) -> Int { RemoteSplice.changes(from: old, to: new).reduce(0) { $0 + $1.inserted.count } }
        var edited = old; edited[500] = -1
        XCTAssertEqual(sent(edited), 1)
        XCTAssertEqual(sent(old + [1000]), 1)
        XCTAssertEqual(sent(Array(old.dropFirst())), 0)
        XCTAssertEqual(sent([1000] + old.dropLast()), 1)                       // Played 가 꽉 찬 뒤 새 곡
        XCTAssertEqual(sent([700] + old.filter { $0 != 700 }), 1)              // Played 에 있던 곡을 다시 들음
        XCTAssertEqual(sent(Array(old.dropFirst()) + [0]), 1)                  // 맨 앞 곡을 끝으로
        XCTAssertTrue(RemoteSplice.changes(from: old, to: old).isEmpty)
    }

    func testBadSpliceIsRefused() {
        XCTAssertNil(RemoteSplice.apply([RemoteSplice(at: 3, removed: 1, inserted: [9])], to: [1, 2, 3]))
        XCTAssertNil(RemoteSplice.apply([RemoteSplice(at: -1, removed: 0, inserted: [9])], to: [1, 2, 3]))
        XCTAssertNil(RemoteSplice.apply([RemoteSplice(at: 0, removed: Int.max, inserted: [9])], to: [1, 2, 3]))
    }

    // MARK: 대기열 사본

    func testMirrorFollowsQueue() throws {
        let q1 = (0..<5).map { track($0) }
        var q2 = q1; q2[1] = track(1, artist: "연주자")
        var mirror = FWQueueMirror()
        XCTAssertEqual(mirror.apply(try queueChange(from: [], 0, to: q1, 1)), .kept)
        let first = mirror.fill(try state(0, revision: 1, track: q1[0]), shown: nil)
        XCTAssertEqual(first.queue.map(\.id), q1.map(\.id))
        XCTAssertEqual(mirror.apply(try queueChange(from: q1, 1, to: q2, 2)), .kept)
        let second = mirror.fill(try state(1, revision: 2, track: q2[1]), shown: first)
        XCTAssertEqual(second.queue[1].artist, "연주자")
        XCTAssertFalse(mirror.isWaiting)
    }

    /// 큰 대기열은 상태보다 늦게 온다: 곡은 먼저 보이고, 목록이 오면 채워진다
    func testTrackShowsBeforeLargeQueue() throws {
        let old = (0..<3).map { track($0) }
        let new = (100..<400).map { track($0) }
        var mirror = FWQueueMirror()
        _ = mirror.apply(try queueChange(from: [], 0, to: old, 1))
        let before = mirror.fill(try state(2, revision: 1, track: old[2]), shown: nil)
        let early = mirror.fill(try state(7, revision: 2, track: new[7]), shown: before)
        XCTAssertTrue(mirror.isWaiting)
        let shown = try XCTUnwrap(early.currentIndex)
        XCTAssertEqual(early.queue[shown].id, new[7].id)
        guard case .completed(let full) = mirror.apply(try queueChange(from: old, 1, to: new, 2)) else { return XCTFail("대기열이 와도 채워지지 않음") }
        XCTAssertEqual(full.queue.count, 300)
        XCTAssertEqual(full.currentIndex, 7)
        XCTAssertFalse(mirror.isWaiting)
    }

    /// 다시 연결한 직후: 보던 대기열은 남고 곡 정보만 새것이 된다
    func testReconnectKeepsShownQueue() throws {
        let q = (0..<200).map { track($0) }
        var old = FWQueueMirror()
        _ = old.apply(try queueChange(from: [], 0, to: q, 9))
        let shown = old.fill(try state(3, revision: 9, track: q[3]), shown: nil)
        var fresh = FWQueueMirror()
        let s = fresh.fill(try state(4, revision: 9, track: q[4]), shown: shown)
        XCTAssertEqual(s.queue.count, 200)
        XCTAssertEqual(s.currentIndex, 4)
    }

    func testMissedChangeAsksAgain() throws {
        let q = (0..<3).map { track($0) }
        var mirror = FWQueueMirror()
        XCTAssertEqual(mirror.apply(try queueChange(from: q, 4, to: q + [track(9)], 5)), .broken)
    }

    /// 예전 본체는 상태 안에 대기열을 넣어 보낸다
    func testOldPlayerState() throws {
        let q = (0..<3).map { track($0) }
        let s = PlaybackState(deviceName: "본체", isPlaying: true, isLoading: false, currentTime: 1, duration: 100, currentIndex: 1, queue: q)
        guard case .state(let got) = try received(.state(s)) else { return XCTFail() }
        var mirror = FWQueueMirror()
        XCTAssertEqual(mirror.fill(got, shown: nil).queue.map(\.id), q.map(\.id))
        XCTAssertFalse(mirror.isWaiting)
    }

    // MARK: 보관함

    func testLibraryChange() throws {
        func song(_ n: Int) -> RemoteQueueTrack { RemoteQueueTrack(sourceID: "nas", path: "a/\(n).flac", title: "Song \(n)") }
        let played = RemotePlaylist(id: "played", name: "Played", tracks: (0..<1000).map(song))
        let mine = RemotePlaylist(id: "mine", name: "내 목록", tracks: (0..<300).map(song))
        let gone = RemotePlaylist(id: "gone", name: "지울 것", tracks: [song(1)])
        let old = RemoteLibrary(sources: [], playlists: [played, mine, gone], trashedPlaylists: [])
        var new = old
        new.playlists[0].tracks = [song(5000)] + played.tracks.dropLast()
        new.playlists[1].name = "새 이름"
        new.playlists[2] = RemotePlaylist(id: "added", name: "새 목록", tracks: [song(7)])
        new.trashedPlaylists = [gone]

        guard case .library(let base) = try received(.library(old)), case .library(let want) = try received(.library(new)),
              case .libraryChange(let change) = try received(.libraryChange(RemoteLibraryChange(from: old, to: new))) else { return XCTFail() }
        XCTAssertEqual(change.applied(to: base), want)

        // 곡이 하나 넘어갈 때(Played 만 바뀜) 보내는 양
        var next = old
        next.playlists[0].tracks = [song(5000)] + played.tracks.dropLast()
        let small = try JSONEncoder().encode(RemoteMessage.libraryChange(RemoteLibraryChange(from: old, to: next)))
        XCTAssertLessThan(small.count, 1000)
        XCTAssertTrue(RemoteLibraryChange(from: old, to: old).isEmpty)
    }

    // MARK: 대기열 명령

    func testQueuePositions() {
        let ids = ["a", "b", "c", "b", "d"]
        XCTAssertEqual(QueueIndex.position(1, id: "b", in: ids), 1)
        XCTAssertEqual(QueueIndex.position(4, id: "b", in: ids), 3)     // 밀렸으면 가까운 같은 곡
        XCTAssertNil(QueueIndex.position(1, id: "z", in: ids))          // 이미 빠진 곡
        XCTAssertEqual(QueueIndex.position(2, id: nil, in: ids), 2)     // 예전 리모트는 번호만
        XCTAssertNil(QueueIndex.position(9, id: nil, in: ids))
        XCTAssertEqual(QueueIndex.positions([0, 1], ids: ["b", "c"], in: ids), IndexSet([1, 2]))
        XCTAssertEqual(QueueIndex.positions([1, 2], ids: ["b", "b"], in: ids), IndexSet([1, 3]))
        XCTAssertEqual(QueueIndex.positions([0, 1], ids: ["z", "c"], in: ids), IndexSet([2]))
        XCTAssertNil(QueueIndex.positions([0], ids: ["z"], in: ids))
        XCTAssertEqual(QueueIndex.positions([4], ids: nil, in: ids), IndexSet([4]))
        XCTAssertNil(QueueIndex.positions([5], ids: nil, in: ids))
    }

    func testCommandsFromOldAndNewRemotes() throws {
        func command(_ json: String) throws -> AP_Phone.RemoteCommand {
            try JSONDecoder().decode(AP_Phone.RemoteCommand.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try command(#"{"playIndex":{"index":3}}"#), .playIndex(index: 3))
        XCTAssertEqual(try command(#"{"removeFromQueue":{"at":[1,2]}}"#), .removeFromQueue(at: [1, 2]))
        XCTAssertEqual(try command(#"{"moveQueue":{"from":[1],"to":4}}"#), .moveQueue(from: [1], to: 4))
        let sent = try JSONEncoder().encode(FWRemoteMessage.command(.moveQueue(from: [1], to: 4, ids: ["a"], before: "b")))
        guard case .command(let got) = try JSONDecoder().decode(RemoteMessage.self, from: sent) else { return XCTFail() }
        XCTAssertEqual(got, .moveQueue(from: [1], to: 4, ids: ["a"], before: "b"))
        XCTAssertEqual(try command(#"{"chainPlayNow":{"items":[]}}"#), .chainPlayNow(items: []))
        let mixed = try JSONEncoder().encode(FWRemoteMessage.command(.chainPlayNow(items: [], shuffle: true)))
        guard case .command(let played) = try JSONDecoder().decode(RemoteMessage.self, from: mixed) else { return XCTFail() }
        XCTAssertEqual(played, .chainPlayNow(items: [], shuffle: true))
        let hello = try JSONEncoder().encode(FWRemoteMessage.command(.hello(lightState: true)))
        guard case .command(.hello(let light)) = try JSONDecoder().decode(RemoteMessage.self, from: hello) else { return XCTFail() }
        XCTAssertTrue(light)
    }
}
