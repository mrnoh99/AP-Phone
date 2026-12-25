import XCTest
@testable import AP_Phone

/// Mac 에서 Music 앱의 앨범아트를 곡마다 한 번만 꺼내는 규칙
final class MacArtworkMemoTests: XCTestCase {
    private func info(_ title: String, artist: String = "A", album: String = "B") -> [String: Any] {
        [SystemMediaRemote.InfoKey.title: title, SystemMediaRemote.InfoKey.artist: artist, SystemMediaRemote.InfoKey.album: album]
    }

    func testSameTrackUsesStoredArtworkWithoutFetchingAgain() throws {
        var memo = MacArtworkMemo()
        let key = try XCTUnwrap(MacArtworkMemo.key(for: info("Faith")))
        let t0 = Date()
        XCTAssertEqual(memo.decide(key: key, now: t0), .fetch)
        memo.store(key: key, data: Data([1, 2, 3]), now: t0)
        for s in 1...60 {   // 1초마다 곡 정보를 읽어도 다시 꺼내지 않는다
            XCTAssertEqual(memo.decide(key: key, now: t0.addingTimeInterval(Double(s))), .use(Data([1, 2, 3])))
        }
    }

    func testNewTrackFetchesAgain() throws {
        var memo = MacArtworkMemo()
        let a = try XCTUnwrap(MacArtworkMemo.key(for: info("Faith")))
        let b = try XCTUnwrap(MacArtworkMemo.key(for: info("These Are The Days")))
        memo.store(key: a, data: Data([1]), now: Date())
        XCTAssertEqual(memo.decide(key: b, now: Date()), .fetch)
        // 같은 제목이라도 앨범이 다르면 다른 곡이다
        let live = try XCTUnwrap(MacArtworkMemo.key(for: info("Faith", album: "Live")))
        XCTAssertEqual(memo.decide(key: live, now: Date()), .fetch)
    }

    func testMissingArtworkRetriesEveryFiveSecondsAtMostThreeTimes() throws {
        var memo = MacArtworkMemo()
        let key = try XCTUnwrap(MacArtworkMemo.key(for: info("Streaming")))
        let t0 = Date()
        var fetches = 0
        for s in 0..<60 {
            let now = t0.addingTimeInterval(Double(s))
            if memo.decide(key: key, now: now) == .fetch {
                fetches += 1
                memo.store(key: key, data: nil, now: now)
            }
        }
        XCTAssertEqual(fetches, MacArtworkMemo.maxTries)
        // 나중에 받아지면 그 뒤로는 그것을 쓴다
        var later = MacArtworkMemo()
        later.store(key: key, data: nil, now: t0)
        XCTAssertEqual(later.decide(key: key, now: t0.addingTimeInterval(1)), .skip)
        XCTAssertEqual(later.decide(key: key, now: t0.addingTimeInterval(5)), .fetch)
        later.store(key: key, data: Data([9]), now: t0.addingTimeInterval(5))
        XCTAssertEqual(later.decide(key: key, now: t0.addingTimeInterval(6)), .use(Data([9])))
    }

    func testNoTitleNoKey() {
        XCTAssertNil(MacArtworkMemo.key(for: [:]))
        XCTAssertNil(MacArtworkMemo.key(for: info("")))
    }
}

/// 온라인 앨범아트 검색에서 찾던 앨범이 맞는 결과만 고르는 규칙(틀린 표지가 들어오던 것)
final class AlbumMatchTests: XCTestCase {
    private struct C { let title: String; let artist: String }
    private func pick(_ cs: [C], album: String, artist: String?) -> C? {
        AlbumMatch.best(cs, album: album, artist: artist, title: { $0.title }, artistName: { $0.artist })
    }

    func testSkipsFirstResultWhenItIsAnotherAlbum() {
        let cs = [C(title: "Greatest Hits", artist: "Queen"),
                  C(title: "A Night at the Opera", artist: "Queen")]
        XCTAssertEqual(pick(cs, album: "A Night At The Opera (2011 Remaster)", artist: "Queen")?.title, "A Night at the Opera")
    }

    func testRejectsWhenNothingMatches() {
        let cs = [C(title: "Kind of Blue", artist: "Miles Davis")]
        XCTAssertNil(pick(cs, album: "Abbey Road", artist: "The Beatles"))
    }

    func testRequiresTheArtistWhenKnown() {
        let cs = [C(title: "Symphony No. 5", artist: "Leonard Bernstein"),
                  C(title: "Beethoven: Symphony No. 5", artist: "Herbert von Karajan & Berliner Philharmoniker")]
        XCTAssertEqual(pick(cs, album: "Symphony No. 5", artist: "Berliner Philharmoniker, Karajan")?.artist,
                       "Herbert von Karajan & Berliner Philharmoniker")
    }

    func testIgnoresAccentsAndCase() {
        let cs = [C(title: "DVOŘÁK: NEW WORLD SYMPHONY", artist: "István Kertész")]
        XCTAssertNotNil(pick(cs, album: "Dvorak: New World Symphony", artist: "Istvan Kertesz"))
    }

    func testWithoutArtistTheTitleMustBeClose() {
        let cs = [C(title: "Live in Tokyo 1975", artist: "Someone")]
        XCTAssertNil(pick(cs, album: "Tokyo", artist: nil))
        XCTAssertNotNil(pick([C(title: "Blue Train", artist: "John Coltrane")], album: "Blue Train", artist: nil))
    }

    func testArtistInAnotherScriptFallsBackToTitle() {
        // 태그는 한글, 스토어는 로마자: 아티스트로 막지 않고 제목이 같으면 쓴다
        XCTAssertNotNil(pick([C(title: "Palette", artist: "IU")], album: "Palette", artist: "아이유"))
        // 제목이 다르면 여전히 쓰지 않는다
        XCTAssertNil(pick([C(title: "Lilac", artist: "IU")], album: "Palette", artist: "아이유"))
        // 같은 글자면 아티스트가 달라야 막는다
        XCTAssertNil(pick([C(title: "Palette", artist: "Someone Else")], album: "Palette", artist: "IU"))
    }

    func testFolderQueryUsesParentForDiscFolders() {
        XCTAssertEqual(AlbumMatch.query(forFolder: "Music/Pink Floyd - The Wall/CD1").album, "The Wall")
        XCTAssertEqual(AlbumMatch.query(forFolder: "Music/Pink Floyd - The Wall/Disc 2").artist, "Pink Floyd")
        XCTAssertEqual(AlbumMatch.query(forFolder: "Music/1977 - Aja").album, "Aja")
        XCTAssertNil(AlbumMatch.query(forFolder: "Music/1977 - Aja").artist)
        XCTAssertEqual(AlbumMatch.query(forFolder: "Music/Kind of Blue").album, "Kind of Blue")
        XCTAssertTrue(AlbumMatch.isDiscFolder("CD 3"))
        XCTAssertFalse(AlbumMatch.isDiscFolder("CDs of 1999"))
    }
}
