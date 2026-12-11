import Foundation

/// 이미 재생한 곡을 파일 엔진과 Apple Music 두 기록에서 모아 재생한 시각 순서로 합치는 규칙(순수 로직).
enum PlayedHistory {
    struct Row: Equatable {
        var isFile: Bool
        /// 각 기록 안에서의 번호
        var index: Int
    }

    /// 각 기록은 오래된 곡부터 정렬돼 있다. 한 기록 안의 순서는 바꾸지 않고(시각이 거꾸로여도 앞 곡 시각으로 맞춘다),
    /// 두 기록을 시각 순으로 섞는다. 시각이 같으면 파일 → Apple Music 순.
    static func merge(fileStamps: [Date], appStamps: [Date]) -> [Row] {
        func monotonic(_ stamps: [Date]) -> [Date] {
            var out: [Date] = []
            for s in stamps { out.append(max(s, out.last ?? s)) }
            return out
        }
        let f = monotonic(fileStamps), a = monotonic(appStamps)
        var rows: [Row] = []
        var i = 0, j = 0
        while i < f.count || j < a.count {
            if j >= a.count || (i < f.count && f[i] <= a[j]) {
                rows.append(Row(isFile: true, index: i)); i += 1
            } else {
                rows.append(Row(isFile: false, index: j)); j += 1
            }
        }
        return rows
    }
}
