import XCTest
@testable import AP_Phone

/// 사무실/집 드라이브 대체 규칙: 원래 드라이브가 없을 때만, 같은 상대 경로의 파일이 있는 다른 로컬 폴더로 연결한다.
@MainActor
final class SourceSubstitutionTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func makeRoot(files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for f in files {
            let url = root.appendingPathComponent(f)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0]).write(to: url)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        dirs.append(root)
        return root
    }

    private func local(_ id: String, _ root: URL) -> LocalFileSource {
        LocalFileSource(id: id, displayName: id, rootURL: root, kind: .localFolder, isSecurityScoped: false)
    }

    func testHasFile() throws {
        let src = local("home", try makeRoot(files: ["A/b.flac"]))
        XCTAssertTrue(src.hasFile(atPath: "A/b.flac"))
        XCTAssertFalse(src.hasFile(atPath: "A/none.flac"))
    }

    func testSubstitutesWhenOriginalMissing() throws {
        let home = local("home", try makeRoot(files: ["A/b.flac"]))
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home], missing: [.init(id: "office", name: "office")])
        XCTAssertEqual(reg.source(for: "office", path: "A/b.flac")?.id, "home")
        XCTAssertNil(reg.source(for: "office", path: "A/other.flac"))
        XCTAssertTrue(reg.canSubstituteMissingFolders)
    }

    func testConnectedSourceWinsAndUnknownIDDoesNotSubstitute() throws {
        let home = local("home", try makeRoot(files: ["A/b.flac"]))
        let office = local("office", try makeRoot(files: ["A/b.flac"]))
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [home, office], missing: [])
        XCTAssertEqual(reg.source(for: "office", path: "A/b.flac")?.id, "office")
        XCTAssertNil(reg.source(for: "ghost", path: "A/b.flac"))   // 등록된 적 없는 ID 는 대체하지 않는다
        XCTAssertFalse(reg.canSubstituteMissingFolders)
    }

    func testNothingToSubstituteWithoutConnectedFolder() {
        let reg = SourceRegistry()
        reg.setStateForTesting(sources: [], missing: [.init(id: "office", name: "office")])
        XCTAssertNil(reg.source(for: "office", path: "A/b.flac"))
        XCTAssertFalse(reg.canSubstituteMissingFolders)
    }
}
