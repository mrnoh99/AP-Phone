import Foundation

/// 리모트가 보고 있는 본체의 재생 상태(대기열·현재 곡·위치). 이 기기로 재생을 넘겨받을 때 쓴다.
public struct PlaybackHandoff {
    public var tracks: [DirectTrackRef]
    public var index: Int
    public var time: TimeInterval
    /// 본체의 재생을 멈춘다(두 기기에서 동시에 소리가 나지 않게)
    public var pauseRemote: () -> Void
    public init(tracks: [DirectTrackRef], index: Int, time: TimeInterval, pauseRemote: @escaping () -> Void) {
        self.tracks = tracks; self.index = index; self.time = time; self.pauseRemote = pauseRemote
    }
}

extension AppModel {
    /// 본체의 파일 재생 대기열을 그대로 옮길 수 있으면 그 내용을, 아니면 nil
    func makeHandoff() -> PlaybackHandoff? {
        guard fw.isConnected, !fw.isQueueIncomplete, let st = fw.state, let idx = st.currentIndex, st.queue.indices.contains(idx) else { return nil }
        var refs: [DirectTrackRef] = []
        for t in st.queue {
            // 경로를 모르는 곡이 섞여 있으면 순서가 어긋나므로 옮기지 않는다
            guard let sid = t.sourceID, let path = t.path else { return nil }
            refs.append(DirectTrackRef(sourceID: sid, path: path, title: t.title))
        }
        return PlaybackHandoff(tracks: refs, index: idx, time: st.currentTime, pauseRemote: { [weak self] in self?.fw.pause() })
    }
}
