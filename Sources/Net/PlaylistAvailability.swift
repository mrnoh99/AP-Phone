import Foundation

/// 플레이리스트 곡이 연결된 모든 파일 서버(SMB·폴더)에 있는지 미리 확인한다.
/// 집/학교처럼 같은 파일을 복사해 둔 서버 중 한쪽에만 있는 곡을 알려 주기 위한 것.
enum PlaylistAvailability {
    /// 한 번에 훑는 폴더 수 상한(서버당)
    static let maxDirs = 300

    /// `tracks` 중 `sources` 의 어느 한 곳이라도 빠져 있는 곡의 경로 집합.
    /// 폴더를 읽지 못한 서버는 그 곡이 없는 것으로 본다.
    static func partialPaths(tracks: [PlaylistEntry], sources: [any FileSource]) async -> Set<String> {
        guard sources.count >= 2 else { return [] }
        let dirs = Set(tracks.map { ($0.path as NSString).deletingLastPathComponent })
        guard dirs.count <= maxDirs else { return [] }
        // 서버별: 폴더 → 그 폴더의 파일 경로 집합(읽기 실패면 빈 집합)
        var listing: [String: [String: Set<String>]] = [:]
        for s in sources {
            var perDir: [String: Set<String>] = [:]
            for d in dirs {
                if let items = try? await s.list(path: d) {
                    perDir[d] = Set(items.map(\.path))
                } else {
                    perDir[d] = []   // 읽기 실패 — 그 폴더가 이 서버에 없음
                }
            }
            listing[s.id] = perDir
        }
        var partial = Set<String>()
        for t in tracks {
            let d = (t.path as NSString).deletingLastPathComponent
            var present = 0
            for s in sources {
                if listing[s.id]?[d]?.contains(t.path) == true { present += 1 }
            }
            if present > 0 && present < sources.count { partial.insert(t.path) }
        }
        return partial
    }
}
