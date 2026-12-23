import XCTest
@testable import AP_Phone

final class ListingBundleTests: XCTestCase {
    private func item(_ path: String, _ kind: FileItem.Kind = .audio) -> FileItem {
        FileItem(path: path, name: (path as NSString).lastPathComponent, kind: kind, size: 1, modified: nil)
    }

    func testMergeKeepsExistingFolders() async {
        let id = "test-" + UUID().uuidString
        let cache = FolderListingCache(subdirectory: "ListingBundleTests", sourceID: id)
        await cache.store(path: "a", items: [item("a/1.flac")], persist: false)
        await cache.merge(["a": [item("a/other.flac")], "b": [item("b/2.flac")]], persist: false)
        let a = await cache.listing(path: "a")
        let b = await cache.listing(path: "b")
        XCTAssertEqual(a?.map(\.path), ["a/1.flac"])      // 이 기기가 직접 읽은 목록은 덮어쓰지 않는다
        XCTAssertEqual(b?.map(\.path), ["b/2.flac"])      // 없던 폴더는 채운다
        let count = await cache.folderCount
        XCTAssertEqual(count, 2)
        await cache.clear()
    }

    /// 저장된 목록은 처음 쓸 때 읽는다: 읽기 전에 새 폴더를 저장하거나 합쳐도 저장돼 있던 것을 잃지 않는다
    func testStoredListingSurvivesReloadAndEarlyWrites() async {
        let id = "test-" + UUID().uuidString
        let first = FolderListingCache(subdirectory: "ListingBundleTests", sourceID: id)
        await first.store(path: "a", items: [item("a/1.flac")], persist: true)
        let second = FolderListingCache(subdirectory: "ListingBundleTests", sourceID: id)
        await second.store(path: "b", items: [item("b/2.flac")], persist: true)
        let third = FolderListingCache(subdirectory: "ListingBundleTests", sourceID: id)
        await third.merge(["a": [item("a/other.flac")]], persist: false)
        let a = await third.listing(path: "a")
        let b = await third.listing(path: "b")
        XCTAssertEqual(a?.map(\.path), ["a/1.flac"])
        XCTAssertEqual(b?.map(\.path), ["b/2.flac"])
        await third.clear()
        let empty = await third.isEmpty
        XCTAssertTrue(empty)
    }

    func testBundleRoundTripsAsJSON() throws {
        let listing = RemoteListing(sourceID: "smb:X", path: "a", items: [RemoteFileItem(path: "a/1.flac", name: "1.flac", kind: .audio, size: 5)], error: nil)
        let msg = RemoteMessage.listingBundle(RemoteListingBundle(sourceID: "smb:X", part: 1, total: 3, folders: [listing]))
        let data = try JSONEncoder().encode(msg)
        guard case .listingBundle(let back) = try JSONDecoder().decode(RemoteMessage.self, from: data) else { return XCTFail("다른 메시지로 풀림") }
        XCTAssertEqual(back.part, 1)
        XCTAssertEqual(back.total, 3)
        XCTAssertEqual(back.folders.first?.items.first?.name, "1.flac")
    }
}
