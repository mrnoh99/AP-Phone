import SwiftUI

/// 곡 메뉴의 "재생·대기열" 묶음 — Apple Music 곡 메뉴와 파일 곡 메뉴(폴더·플레이리스트·재생 대기열)가
/// 모두 이것을 써서, 항목·문구·아이콘·순서가 한 곳에서만 정해진다. 값이 nil 인 항목은 보이지 않는다.
struct SongPlaybackItems: View {
    var playNow: (() -> Void)?
    var playFromHere: (() -> Void)?
    var playNext: (() -> Void)?
    var addToQueue: (() -> Void)?
    var nextFromHere: (() -> Void)?
    var queueFromHere: (() -> Void)?

    var body: some View {
        if let playNow {
            Button(action: playNow) { Label("지금 재생", systemImage: "play.fill") }
        }
        if let playFromHere {
            Button(action: playFromHere) { Label("여기부터 재생", systemImage: "play.circle") }
        }
        if let playNext {
            Button(action: playNext) { Label("다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
        }
        if let addToQueue {
            Button(action: addToQueue) { Label("대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
        }
        if let nextFromHere {
            Button(action: nextFromHere) { Label("여기부터 다음에 재생", systemImage: "text.line.first.and.arrowtriangle.forward") }
        }
        if let queueFromHere {
            Button(action: queueFromHere) { Label("여기부터 대기열에 추가", systemImage: "text.line.last.and.arrowtriangle.forward") }
        }
    }
}
