import Foundation

/// 지금 재생을 맡은 엔진: 이 폰 PhoneToPad 가 조종하는 Apple Music, 또는 이 폰 FWPlayer 가 재생하는 외장하드(파일).
enum PlaybackEngine: String {
    case appleMusic
    case files
}

/// FWPlayer 의 상태·목록을 PhoneToPad 의 표시용 구조로 바꾸는 순수 규칙(화면 없이 테스트 가능).
/// PhoneToPad 의 재생 화면·미니 플레이어는 NowPlayingMessage / PlaybackPosition 만 보므로, 이렇게 바꿔 넣으면
/// 같은 화면이 파일 재생 정보를 그대로 보여 준다.
enum FWMapping {

    /// "96 kHz · 24-bit · Stereo" / "44.1 kHz" 에서 샘플레이트(Hz). 읽을 수 없으면 nil (예: "DSD64").
    static func sampleRate(fromFormat format: String?) -> Double? {
        guard let format,
              let r = format.range(of: #"[0-9]+(?:\.[0-9]+)?\s*kHz"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let digits = String(format[r]).lowercased()
            .replacingOccurrences(of: "khz", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let k = Double(digits) else { return nil }
        return k * 1000
    }

    /// 반복 모드: FWPlayer 는 0 끔 / 1 전체 / 2 한 곡, PhoneToPad 는 0 끔 / 1 한 곡 / 2 전체.
    static func phoneToPadRepeat(fromFW mode: Int) -> Int {
        switch mode {
        case 1: return 2
        case 2: return 1
        default: return 0
        }
    }

    /// 지금 곡의 정보(곡이 없으면 nil).
    static func nowPlaying(from state: FWPlaybackState, artwork: Data?, catalog: FWRemoteCatalogInfo?) -> NowPlayingMessage? {
        guard let index = state.currentIndex, state.queue.indices.contains(index) else { return nil }
        let t = state.queue[index]
        // 불러오는 중도 재생으로 본다: 버튼이 '일시정지'로 보이고, 누르면 불러오기를 멈춘다(진행 위치는 실제 재생 때만 움직인다)
        var np = NowPlayingMessage(title: t.title, artist: t.artist ?? "", album: t.album ?? "",
                                   isPlaying: state.isPlaying || state.isLoading, volume: Float(state.volume), artworkJPEG: artwork)
        np.composer = t.composer
        np.releaseDate = t.year
        np.repeatMode = phoneToPadRepeat(fromFW: state.repeatMode)
        np.shuffleMode = state.isShuffled ? 1 : 0
        if let format = state.audioFormat, !format.isEmpty {
            // FWPlayer 가 알려 준 음원 형식. 이 폰 오디오 세션 값이 아니므로 portType 으로 구별한다.
            np.output = AudioOutputInfo(portName: format, portType: "FWPlayer",
                                        sampleRate: sampleRate(fromFormat: format), channels: nil)
        }
        if let c = catalog {
            var info = CatalogInfo()
            info.source = "FWPlayer" + (c.source.map { " · \($0)" } ?? "")
            info.albumTitle = c.albumTitle
            info.genres = c.genre.map { [$0] }
            info.releaseDate = c.releaseDate
            info.composerName = t.composer
            np.catalog = info
            if let lyrics = c.lyrics, !lyrics.isEmpty { np.lyrics = lyrics }
        }
        return np
    }

    /// 진행 위치(곡이 없으면 nil).
    static func position(from state: FWPlaybackState) -> PlaybackPosition? {
        guard let index = state.currentIndex, state.queue.indices.contains(index) else { return nil }
        let duration = max(state.duration, state.queue[index].duration ?? 0)
        return PlaybackPosition(elapsed: state.currentTime, duration: duration, isPlaying: state.isPlaying)
    }

    // MARK: - 파일 목록

    /// 파일 이름에서 확장자를 뗀 표시 이름("01 Intro.flac" → "01 Intro").
    static func displayName(forFile name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        let ext = name[name.index(after: dot)...]
        guard !ext.isEmpty, ext.count <= 5, !ext.contains(" ") else { return name }
        return String(name[..<dot])
    }

    static func queueTrack(sourceID: String, item: FWRemoteFileItem) -> FWRemoteQueueTrack {
        FWRemoteQueueTrack(sourceID: sourceID, path: item.path, title: displayName(forFile: item.name))
    }

    /// 한 폴더 목록에서 재생할 수 있는 파일들(폴더 제외)을 순서대로.
    static func audioTracks(in listing: FWRemoteListing) -> [FWRemoteQueueTrack] {
        listing.items.filter { $0.kind == .audio }.map { queueTrack(sourceID: listing.sourceID, item: $0) }
    }

    /// 재생 중인 곡을 다시 대기열 명령에 쓸 수 있게(소스·경로를 모르면 nil).
    static func queueTrack(from track: FWRemoteTrack) -> FWRemoteQueueTrack? {
        guard let sourceID = track.sourceID, let path = track.path else { return nil }
        return FWRemoteQueueTrack(sourceID: sourceID, path: path, title: track.title)
    }
}
