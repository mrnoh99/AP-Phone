import Foundation

/// 보관함 앨범과 카탈로그(Apple Music) 앨범을 견주는 규칙 — 순수 로직(단위 테스트 대상).
/// 보관함에는 앨범의 일부 곡만 있을 수 있어, 카탈로그의 전체 수록곡과 비교해 표시한다.
enum AlbumLogic {
    /// 제목 비교용 정규화: 소문자·악센트·전각 차이를 없애고 글자·숫자만 남긴다(공백·기호·괄호 모양 무시, 한글은 유지).
    /// 예: "Think for Yourself - 2020 Mix" 와 "Think For Yourself (2020 Mix)" 는 같다.
    static func normalize(_ title: String) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var out = String.UnicodeScalarView()
        for u in folded.unicodeScalars where CharacterSet.alphanumerics.contains(u) { out.append(u) }
        return String(out)
    }

    /// 카탈로그 곡마다 보관함에 있는지(제목이 정규화 후 같으면 있는 것으로 본다).
    static func inLibrary(catalogTitles: [String], libraryTitles: [String]) -> [Bool] {
        let library = Set(libraryTitles.map(normalize))
        return catalogTitles.map { library.contains(normalize($0)) }
    }

    /// 보관함 곡이 카탈로그 곡보다 적으면 처음부터 전체 앨범을 보여준다.
    /// (보관함이 더 많은 경우는 에디션이 달라서일 수 있어 바꾸지 않는다.)
    static func shouldAutoShowFull(libraryCount: Int, catalogCount: Int) -> Bool {
        catalogCount > 0 && libraryCount < catalogCount
    }

    /// "보관함 4곡 / 전체 12곡". 보관함이 전부이거나 더 많으면 "전체 N곡".
    static func coverageText(libraryCount: Int, catalogCount: Int) -> String? {
        guard catalogCount > 0 else { return nil }
        return libraryCount >= catalogCount ? "전체 \(catalogCount)곡"
                                            : "보관함 \(libraryCount)곡 / 전체 \(catalogCount)곡"
    }
}
