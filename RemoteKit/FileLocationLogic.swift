import Foundation

/// "파일 위치 보기" 의 경로 계산 — 순수 로직(단위 테스트 대상).
enum FileLocationLogic {
    /// 곡 경로에서 그 곡이 들어 있는 폴더 경로와 화면 제목을 구한다.
    /// 폴더가 소스의 맨 위(경로 없음)면 제목은 소스 이름, 그것도 없으면 "폴더".
    /// SACD ISO 안의 곡(`dir/disc.iso/03 제목.sacdtrack`)은 ISO 를 폴더처럼 열므로 그대로 부모가 ISO 경로가 된다.
    static func parentFolder(of path: String, sourceName: String?) -> (parent: String, title: String) {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let parent = (trimmed as NSString).deletingLastPathComponent
        if parent.isEmpty { return ("", sourceName.flatMap { $0.isEmpty ? nil : $0 } ?? "폴더") }
        return (parent, (parent as NSString).lastPathComponent)
    }
}
