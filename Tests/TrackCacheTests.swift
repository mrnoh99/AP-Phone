import XCTest
@testable import AP_Phone

final class TrackCacheTests: XCTestCase {
    private var root: URL!
    private var cache: TrackCache!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TrackCacheTests-" + UUID().uuidString)
        cache = TrackCache(root: root)
        UserDefaults.standard.set(1, forKey: TrackCache.limitKey)       // 1 MB
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removeObject(forKey: TrackCache.limitKey)
    }

    private func tempFile(_ name: String, bytes: Int) throws -> URL {
        let url = try TemporaryDownloads.newFileURL(named: name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    func testAdoptThenLookup() throws {
        let file = try tempFile("a.flac", bytes: 1000)
        let stored = cache.adopt(file, sourceID: "smb:X", path: "dir/a.flac", pin: false)
        XCTAssertEqual(stored.lastPathComponent, "a.flac")
        XCTAssertEqual(cache.lookup(sourceID: "smb:X", path: "dir/a.flac"), stored)
        XCTAssertNil(cache.lookup(sourceID: "smb:X", path: "dir/b.flac"))
    }

    func testEvictsOldestUnpinnedButKeepsPinned() throws {
        // 한도 1 MB: 0.6 MB 짜리 8곡 = 4.8 MB, 첫 곡만 고정
        for i in 0..<8 {
            let f = try tempFile("t\(i).flac", bytes: 600_000)
            cache.adopt(f, sourceID: "smb:X", path: "t\(i).flac", pin: i == 0)
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertNotNil(cache.lookup(sourceID: "smb:X", path: "t0.flac"), "고정한 곡은 남는다")
        XCTAssertNotNil(cache.lookup(sourceID: "smb:X", path: "t7.flac"), "가장 최근 곡은 남는다")
        XCTAssertNil(cache.lookup(sourceID: "smb:X", path: "t1.flac"), "오래된 고정 안 한 곡은 지워진다")
    }

    func testDisabledKeepsFileInPlace() throws {
        UserDefaults.standard.set(0, forKey: TrackCache.limitKey)
        let file = try tempFile("c.flac", bytes: 100)
        XCTAssertEqual(cache.adopt(file, sourceID: "smb:X", path: "c.flac", pin: false), file)
        TemporaryDownloads.remove(file)
    }

    func testClearKeepsPinnedUnlessAsked() throws {
        cache.adopt(try tempFile("p.flac", bytes: 100), sourceID: "smb:X", path: "p.flac", pin: true)
        cache.adopt(try tempFile("q.flac", bytes: 100), sourceID: "smb:X", path: "q.flac", pin: false)
        cache.clear(includePinned: false)
        XCTAssertNotNil(cache.lookup(sourceID: "smb:X", path: "p.flac"))
        XCTAssertNil(cache.lookup(sourceID: "smb:X", path: "q.flac"))
        cache.clear(includePinned: true)
        XCTAssertNil(cache.lookup(sourceID: "smb:X", path: "p.flac"))
    }

    func testAutoPinReleasedWhenNoLongerWanted() throws {
        let f1 = try tempFile("k1.flac", bytes: 100)
        let f2 = try tempFile("k2.flac", bytes: 100)
        cache.adopt(f1, sourceID: "smb:X", path: "k1.flac", pin: true, auto: true)
        cache.adopt(f2, sourceID: "smb:X", path: "k2.flac", pin: true)            // 직접 고정
        let keep = cache.entryID(sourceID: "smb:X", path: "k1.flac")
        XCTAssertEqual(cache.releaseAutoPins(keeping: [keep]), 0, "목록에 남은 곡은 그대로")
        XCTAssertEqual(cache.releaseAutoPins(keeping: []), 1, "자동 고정만 풀린다")
        XCTAssertFalse(cache.isPinned(sourceID: "smb:X", path: "k1.flac"))
        XCTAssertTrue(cache.isPinned(sourceID: "smb:X", path: "k2.flac"), "직접 고정한 곡은 유지")
    }

    func testPartialClaimIsExclusive() {
        let a = cache.claimPartial(sourceID: "smb:X", path: "p.flac")
        XCTAssertNotNil(a)
        XCTAssertNil(cache.claimPartial(sourceID: "smb:X", path: "p.flac"), "같은 곡을 동시에 받지 않는다")
        cache.releasePartial(a!)
        XCTAssertNotNil(cache.claimPartial(sourceID: "smb:X", path: "p.flac"))
    }

    func testIndexStaysConsistentAfterChanges() throws {
        let a = try tempFile("a.flac", bytes: 500)
        let b = try tempFile("b.flac", bytes: 700)
        cache.adopt(a, sourceID: "smb:X", path: "d/a.flac", pin: true)
        cache.adopt(b, sourceID: "smb:X", path: "d/b.flac", pin: false)
        XCTAssertEqual(cache.list().count, 2)
        XCTAssertEqual(cache.usage().pinned, 500)
        XCTAssertEqual(cache.usage().cached, 700)
        cache.remove(ids: [cache.entryID(sourceID: "smb:X", path: "d/b.flac")])
        XCTAssertEqual(cache.list().count, 1, "지운 곡이 목록에서 빠진다")
        XCTAssertNil(cache.lookup(sourceID: "smb:X", path: "d/b.flac"))
        XCTAssertEqual(cache.list().first?.path, "d/a.flac")
    }

    func testMissingMetaRecoveredByNameAndSize() throws {
        // 옛 방식으로 저장돼 보관 폴더 이름이 다르고 정보 파일도 없는 곡
        let oldDir = root.appendingPathComponent("0123456789abcdef", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 321).write(to: oldDir.appendingPathComponent("x.flac"))
        FileManager.default.createFile(atPath: oldDir.appendingPathComponent(".pinned").path, contents: Data())
        XCTAssertNil(cache.list().first?.path)
        let n = cache.fillMissingMeta(candidates: [("smb:X", "alb/x.flac", 321), ("smb:X", "other/y.flac", 5)])
        XCTAssertEqual(n, 1)
        XCTAssertNotNil(cache.lookup(sourceID: "smb:X", path: "alb/x.flac"), "복구한 뒤에는 서버 정보로 캐시를 찾는다")
        XCTAssertEqual(cache.list().first?.path, "alb/x.flac")
    }

    func testMirrorServerSharesCachedTrack() throws {
        let f = try tempFile("x.flac", bytes: 2000)
        let stored = cache.adopt(f, sourceID: "smb:A", path: "/Home/Art/Alb/x.flac", pin: true)
        // 최상위 폴더만 다른 같은 곡은 다른 서버에서도 찾는다
        XCTAssertEqual(cache.lookup(sourceID: "smb:B", path: "/School/Art/Alb/x.flac"), stored)
        XCTAssertTrue(cache.isPinned(sourceID: "smb:B", path: "/School/Art/Alb/x.flac"))
        // 크기가 다르거나 경로가 다르거나 너무 짧으면 같은 곡으로 보지 않는다
        XCTAssertNil(cache.lookup(sourceID: "smb:B", path: "/School/Art/Alb/x.flac", expectedSize: 999))
        XCTAssertNotNil(cache.lookup(sourceID: "smb:B", path: "/School/Art/Alb/x.flac", expectedSize: 2000))
        XCTAssertNil(cache.lookup(sourceID: "smb:B", path: "/School/Art/Other/x.flac"))
        let g = try tempFile("y.flac", bytes: 100)
        cache.adopt(g, sourceID: "smb:A", path: "/Home/y.flac", pin: false)
        XCTAssertNil(cache.lookup(sourceID: "smb:B", path: "/School/y.flac"))
    }

    func testSameServerDifferentTopFolderIsNotMirror() throws {
        let f = try tempFile("z.flac", bytes: 500)
        cache.adopt(f, sourceID: "smb:A", path: "/FLAC/Art/Alb/z.flac", pin: true)
        // 같은 서버 안에서 최상위 폴더만 다른 곡(예: DSD 판)은 같은 곡으로 보지 않는다
        XCTAssertNil(cache.lookup(sourceID: "smb:A", path: "/DSD/Art/Alb/z.flac"))
        XCTAssertFalse(cache.isPinned(sourceID: "smb:A", path: "/DSD/Art/Alb/z.flac"))
    }
}
