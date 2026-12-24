import Foundation

// MARK: - AllPlayerRemote Control wire protocol
//
// This file defines the messages exchanged between an FWPlayer instance (the
// "player", which hosts a Bonjour `_allplayer._tcp` service) and an FWPlayerRemote
// controller app. It is intentionally self-contained and IDENTICAL in both the
// FWPlayer and FWPlayerRemote projects so the two sides stay in sync. If you
// change it here, copy the same change to the other repository.
//
// v2 pairing flow:
// 1. Player → Remote: `pairingRequired` (device name) immediately after TCP connect.
// 2. Remote → Player: `authenticate(pin:)` with the PIN shown on the player.
// 3. Player → Remote: `authResult` then `state` (PlaybackState) on success.
// 4. All other commands are rejected until step 3 succeeds.

/// Bonjour service type advertised by FWPlayer and browsed for by the remote.
let fwRemoteServiceType = "_allplayer._tcp"

/// A protocol version so the two sides can detect a mismatch.
let fwRemoteProtocolVersion = 27

/// The fixed id of the built-in Favorites playlist, so the remote can offer an
/// "Add to Favorites" action. Mirrors `PlaylistManager.favoritesID`.
let fwFavoritesPlaylistID = "FA000000-0000-0000-0000-000000000001"

/// The fixed id of the built-in Played playlist (every track played, oldest
/// first). Mirrors `PlaylistManager.playedID`; it can't be renamed or deleted.
let fwPlayedPlaylistID = "FA000000-0000-0000-0000-000000000002"

/// A track as exposed to the remote. A trimmed-down, transport-friendly mirror
/// of the player's internal `Track`.
struct RemoteTrack: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var artist: String?
    var album: String?
    /// Release year, e.g. "1986", if known.
    var year: String?
    /// Primary genre, e.g. "Jazz", if known (from the Apple Music Catalog).
    var genre: String?
    var duration: TimeInterval?
    /// Source + path the track came from, so the remote can "Locate File" it in
    /// the player's library. Optional for compatibility with older players.
    var sourceID: String?
    var path: String?
    /// Classical: composer and work from the file's tags. Optional for compatibility
    /// with older players (which don't send them).
    var composer: String?
    var work: String?

    /// Composer, work and performers on one line; nil when none is known. The work is
    /// left out when the title already says it.
    var artistLine: String? {
        var parts: [String] = []
        if let composer, !composer.isEmpty { parts.append(composer) }
        if let work, !work.isEmpty, !title.localizedCaseInsensitiveContains(work) { parts.append(work) }
        if let artist, !artist.isEmpty { parts.append(artist) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A full snapshot of the player's transport state, pushed to every connected
/// remote whenever anything changes.
struct PlaybackState: Codable, Hashable {
    var protocolVersion: Int = fwRemoteProtocolVersion
    var deviceName: String
    var isPlaying: Bool
    var isLoading: Bool
    var currentTime: TimeInterval
    var duration: TimeInterval
    var currentIndex: Int?
    var queue: [RemoteTrack]
    /// Recently played tracks, most recent first.
    var history: [RemoteTrack] = []
    var errorMessage: String?
    /// Current output format, e.g. "96 kHz · 24-bit · Stereo".
    var audioFormat: String?
    /// Whether shuffle is on.
    var isShuffled: Bool = false
    /// Repeat mode: 0 = off, 1 = all, 2 = one (mirrors `RepeatMode.rawValue`).
    var repeatMode: Int = 0
    /// Output volume, 0.0…1.0, so the remote can show and adjust the level.
    var volume: Double = 1.0
    /// 실제 출력 정보(장치 종류·이름, 출력 샘플레이트, 곡과 다르면 변환 안내). 줄바꿈으로 구분. 없으면 nil.
    var outputInfo: String? = nil
    /// 사용자가 누르지 않았는데 재생이 멈춘 이유(전화·장치 분리 등). 없으면 nil.
    var pauseReason: String? = nil
    /// 지금 소리가 나가는 장치(예: "USB 오디오 · 장치 이름"). 곡이 없어도 항상 보낸다. 없을 수 있다.
    var outputDevice: String? = nil
    /// Only for a remote that said `hello(lightState:)`: `queue` and `history` are left empty, and these say which
    /// queue (see `queueChange`) `currentIndex` counts in and which track that is.
    var queueRevision: Int? = nil
    var currentTrack: RemoteTrack? = nil
}

extension PlaybackState {
    /// Fields added after the first release take their defaults when an older player
    /// leaves them out, instead of failing the whole state.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try c.decodeIfPresent(Int.self, forKey: .protocolVersion) ?? 0
        deviceName = try c.decode(String.self, forKey: .deviceName)
        isPlaying = try c.decode(Bool.self, forKey: .isPlaying)
        isLoading = try c.decode(Bool.self, forKey: .isLoading)
        currentTime = try c.decode(TimeInterval.self, forKey: .currentTime)
        duration = try c.decode(TimeInterval.self, forKey: .duration)
        currentIndex = try c.decodeIfPresent(Int.self, forKey: .currentIndex)
        queue = try c.decode([RemoteTrack].self, forKey: .queue)
        history = try c.decodeIfPresent([RemoteTrack].self, forKey: .history) ?? []
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        audioFormat = try c.decodeIfPresent(String.self, forKey: .audioFormat)
        isShuffled = try c.decodeIfPresent(Bool.self, forKey: .isShuffled) ?? false
        repeatMode = try c.decodeIfPresent(Int.self, forKey: .repeatMode) ?? 0
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1.0
        outputInfo = try c.decodeIfPresent(String.self, forKey: .outputInfo)
        pauseReason = try c.decodeIfPresent(String.self, forKey: .pauseReason)
        outputDevice = try c.decodeIfPresent(String.self, forKey: .outputDevice)
        queueRevision = try c.decodeIfPresent(Int.self, forKey: .queueRevision)
        currentTrack = try c.decodeIfPresent(RemoteTrack.self, forKey: .currentTrack)
    }
}

/// Sent immediately after TCP connect; the remote must authenticate with the
/// PIN shown on the player before any other command is accepted.
struct PairingRequired: Codable, Hashable {
    var deviceName: String
    /// 본체의 고정 번호(Apple Music 연결의 광고 이름에 실린 것과 같다). 리모트가 두 연결을 같은 본체로 맞추는 데 쓴다.
    var hostID: String? = nil
}

/// Result of a PIN authentication attempt.
struct AuthResult: Codable, Hashable {
    var success: Bool
    var message: String?
}

/// A minimal description of a track the remote wants to enqueue. Carries exactly
/// the fields the player needs to rebuild an internal `Track` and resolve it back
/// to a playable file.
struct RemoteQueueTrack: Codable, Hashable {
    var sourceID: String
    var path: String
    var title: String
}

/// A browsable file location on the player (its on-device folder, an added
/// folder, or an SMB share).
struct RemoteSource: Codable, Hashable, Identifiable {
    var id: String
    var displayName: String
    var symbolName: String
}

/// A playlist on the player, with its full ordered track list so the remote can
/// queue it directly.
struct RemotePlaylist: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var tracks: [RemoteQueueTrack]
    /// 최근 삭제 목록의 항목이면 지운 시각(초, 1970 기준)
    var deletedAt: Double? = nil
    /// 연결된 파일 서버 중 일부에만 있는 곡의 경로(집·학교 서버 한쪽에만 있는 곡). 없을 수 있다.
    var partialPaths: [String]? = nil
    /// 이 플레이리스트의 곡을 늘 본체에 받아 둔다(프로토콜 20 이상). 꺼져 있으면 nil
    var keepCached: Bool? = nil
}

/// The player's library: the sources you can browse and the playlists you can
/// queue. Sent in response to `requestLibrary`.
struct RemoteLibrary: Codable, Hashable {
    var sources: [RemoteSource]
    var playlists: [RemotePlaylist]
    /// 등록돼 있지만 지금 연결되지 않은 폴더(뽑아 둔 외장하드). 옛 버전과 호환되도록 없을 수 있다.
    var missingSources: [RemoteSource]? = nil
    /// true 면 연결 안 된 드라이브의 곡도 다른 드라이브의 같은 경로 파일로 재생을 시도한다.
    var substitutesMissing: Bool? = nil
    /// 지금 닿지 않는 SMB 서버의 id(대신 쓸 다른 서버도 없는 것). 이 서버의 곡은 재생을 시도하지 않는다. 없을 수 있다.
    var unreachableSources: [String]? = nil
    /// 최근에 지운 플레이리스트(복구용). 옛 버전과 호환되도록 없을 수 있다.
    var trashedPlaylists: [RemotePlaylist]? = nil
}

/// A single entry inside a browsed folder.
struct RemoteFileItem: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case directory, audio }
    var path: String
    var name: String
    var kind: Kind
    var size: Int64?

    var id: String { path }
}

/// 본체에 받아 둔 곡 하나. `sourceID`·`path` 는 예전에 받은 곡에서는 없을 수 있다.
struct RemoteCachedTrack: Codable, Hashable, Identifiable {
    var id: String
    var sourceID: String?
    var path: String?
    var name: String
    var size: Int64
    var pinned: Bool
    /// 마지막으로 쓴 시각(초, 1970 기준)
    var date: Double
}

/// 미리 받기에 실패한 곡과 이유(프로토콜 21 이상)
struct RemotePredownloadFailure: Codable, Hashable, Identifiable {
    var sourceID: String
    var path: String
    var name: String
    var reason: String
    /// 실패한 시각(초, 1970 기준)
    var at: Double
    var id: String { sourceID + "\n" + path }
}

struct RemoteCachedTracks: Codable, Hashable {
    var items: [RemoteCachedTrack]
    var limitBytes: Int64
    /// 프로토콜 21 이상: 상태 화면용 본체 정보(없을 수 있다)
    var freeBytes: Int64? = nil
    var partialBytes: Int64? = nil
    var pendingCount: Int? = nil
    var failures: [RemotePredownloadFailure]? = nil
    var hostBuild: String? = nil
    /// 프로토콜 22 이상: 폴더별 전체 곡 수(저장된 폴더 목록 기준). 키 = sourceID + "\n" + 폴더 경로
    var folderTotals: [String: Int]? = nil
    /// 프로토콜 23 이상: 늘 받아 두기로 지정한 폴더
    var keptFolders: [RemoteKeptFolder]? = nil
    /// 본체의 출력 장치와 외장 디스크 연결 점검(상태 화면용, 없을 수 있다)
    var hostCheck: RemoteHostCheck? = nil
}

/// 본체의 소리 출력 장치와 외장 디스크 상태. 계정·주소 같은 정보는 없다.
struct RemoteHostCheck: Codable, Hashable {
    /// "usb" / "bluetooth" / "builtIn" / "airPlay" / "hdmi" / "other" / "none"
    var outputKind: String
    var outputName: String?
    /// 지금 출력 장치가 도는 샘플레이트(Hz)
    var outputRate: Double?
    var drives: [RemoteHostDrive]
}

struct RemoteHostDrive: Codable, Hashable, Identifiable {
    var name: String
    var connected: Bool
    /// 뽑을 수 있는(외장) 볼륨인가. 모르면 nil
    var removable: Bool?
    var freeBytes: Int64?
    var totalBytes: Int64?
    var id: String { name }
}

/// 늘 받아 두기로 지정한 폴더(프로토콜 23 이상). 서버에 새 곡이 생기면 본체가 알아서 받는다.
struct RemoteKeptFolder: Codable, Hashable, Identifiable {
    var sourceID: String
    var path: String
    var title: String
    /// 서버에서 마지막으로 새 곡을 확인한 시각(초, 1970 기준). 아직 없으면 nil
    var lastCheck: Double? = nil
    /// 마지막 확인에서 새로 생긴 곡 수
    var lastNew: Int? = nil
    /// 확인에 실패한 이유(서버에 닿지 않음 등). 성공했으면 nil
    var lastError: String? = nil
    /// 마지막으로 새 곡을 찾은 시각과 곡 수(새 곡이 없었던 확인에서는 바뀌지 않는다)
    var lastNewAt: Double? = nil
    var lastNewFound: Int? = nil
    var id: String { sourceID + "\n" + path }
}

/// 미리 받기 전에 보여 주는 예상 용량(프로토콜 20 이상). `key` 는 요청한 쪽이 보낸 값 그대로.
struct RemotePredownloadEstimate: Codable, Hashable {
    var key: String
    /// 새로 받아야 하는 곡 수와 용량(이미 받아 둔 곡은 뺀다)
    var count: Int
    var bytes: Int64
    /// 크기를 알 수 없어 용량에 넣지 못한 곡 수
    var unknownCount: Int
    /// 이미 받아 둔 곡 수
    var alreadyCount: Int
    /// 본체의 남은 저장 공간
    var freeBytes: Int64?
    /// 폴더의 곡 목록을 아직 읽어 두지 않아 계산하지 못했다(받는 것은 가능). 없으면 nil
    var unavailable: Bool? = nil
}

/// 미리 받기 진행 상황(프로토콜 19 이상). 곡 단위로 갱신한다.
struct RemotePredownloadProgress: Codable, Hashable {
    var total: Int
    var done: Int
    var failed: Int
    /// 지금 받는 곡 이름
    var current: String?
    var running: Bool
    /// 지금 받는 곡의 받은 바이트 / 전체 바이트, 초당 바이트(프로토콜 20 이상, 없을 수 있다)
    var bytesDone: Int64? = nil
    var bytesTotal: Int64? = nil
    var bytesPerSecond: Double? = nil
    /// 받기를 잠시 멈춘 이유(셀룰러·충전 아님·재생 중). 멈추지 않았으면 nil
    var pausedReason: String? = nil
    /// 멈추지는 않지만 속도를 낮춰 받는 이유(재생 중). 없으면 nil
    var slowReason: String? = nil
    /// 중단돼 남아 있는 곡 수(`running` 이 false 일 때만). 있으면 `resumePredownload` 로 이어받을 수 있다.
    var pending: Int? = nil
    /// 멈춘 미리 받기를 본체가 자동으로 다시 시도할 시각(초, 1970 기준). 없으면 nil
    var retryAt: Double? = nil
}

/// 저장된 폴더 목록 묶음의 한 조각(`requestListingBundle` 의 응답).
struct RemoteListingBundle: Codable, Hashable {
    var sourceID: String
    var part: Int
    var total: Int
    var folders: [RemoteListing]
}

/// The contents of one folder within a source. Sent in response to `browse`.
struct RemoteListing: Codable, Hashable {
    var sourceID: String
    var path: String
    var items: [RemoteFileItem]
    var error: String?
    /// 원래 서버에 닿지 않아 이 서버의 같은 폴더를 대신 보여 줄 때 그 서버 이름. 없을 수 있다.
    var via: String? = nil
}

/// One source's matches in a library search.
struct RemoteSearchGroup: Codable, Hashable, Identifiable {
    var sourceID: String
    var sourceName: String
    var items: [RemoteFileItem]

    var id: String { sourceID }
}

/// The answer to a `search` command: folders and files whose names match, per source. `query`
/// echoes what was asked so the remote can tell a late answer from the current one.
struct RemoteSearchResults: Codable, Hashable {
    var query: String
    var groups: [RemoteSearchGroup]
}

/// A command sent from the remote to the player.
enum RemoteCommand: Codable, Hashable {
    /// Must be sent first with the PIN shown on the player screen.
    case authenticate(pin: String)
    /// Sent as soon as the connection is up, before pairing: this remote takes the lists as edits
    /// (`queueChange`, `libraryChange`). Also starts them over from the beginning. Older players drop it.
    case hello(lightState: Bool)
    // Transport.
    case requestState
    case togglePlayPause
    case play
    case pause
    case next
    case previous
    case seek(time: TimeInterval)
    /// `id` is that track's id: the player finds it again if the queue has moved on since.
    case playIndex(index: Int, id: String? = nil)
    case stop
    /// Give up on a track that is still loading (e.g. the music server can't be reached),
    /// keeping the queue and the selected track.
    case cancelLoading
    /// The remote opened its Now Playing screen: bring the player's Now Playing screen up too.
    case showNowPlaying
    /// Find folders and files by name across every source; answered with `searchResults`.
    case search(query: String)
    /// Ask for small covers of these files (list rows); answered with `thumbnails`. Files with no
    /// readable cover (e.g. on a network share) are simply left out of the answer.
    case requestThumbnails(tracks: [RemoteQueueTrack])
    /// Look the cover of these files up again (forgetting what was cached or found missing,
    /// and trying the online sources too); answered with `thumbnails`.
    case refreshArtwork(tracks: [RemoteQueueTrack])
    /// Scan a share for music folders without any image and look their covers up online;
    /// progress and candidates come back as `coverScan`. Nothing is written until `applyCovers`.
    /// Drop these files' covers (cache, and a `cover.jpg` this app wrote in their folder).
    case removeArtwork(tracks: [RemoteQueueTrack])
    /// The same for a whole folder: every file directly in it (and the folder's `cover.jpg` on a share).
    case setFolderArtwork(sourceID: String, folder: String, jpegBase64: String)
    case removeFolderArtwork(sourceID: String, folder: String)
    /// Use the folder's own cover image for every file under it (subfolders included), even where a file has art of its own.
    case applyFolderCoverToAll(sourceID: String, folder: String)
    case refreshFolderArtwork(sourceID: String, folder: String)
    /// Use this image (JPEG, base64) as the file's cover; on a share it is also saved as the folder's `cover.jpg`.
    case setArtwork(track: RemoteQueueTrack, jpegBase64: String)
    case startCoverScan(sourceID: String)
    case cancelCoverScan
    /// Write the found covers of these folders as `cover.jpg` on the share.
    case applyCovers(sourceID: String, folders: [String])
    /// Toggle shuffle on/off.
    case toggleShuffle
    /// Cycle repeat: off → all → one → off.
    case cycleRepeat
    /// Set the output volume, 0.0…1.0.
    case setVolume(volume: Double)
    // Library browsing & queue construction.
    case requestLibrary
    case browse(sourceID: String, path: String)
    /// 이 서버의 저장된(스캔해 둔) 폴더 목록 전체를 `listingBundle` 여러 개로 보내 달라고 한다(프로토콜 15 이상).
    case requestListingBundle(sourceID: String)
    /// 프로토콜 26: 곡 이름(+아티스트)으로 본체가 저장해 둔 폴더 목록에서 같은 곡 파일을 찾아 `fileMatches` 로 답한다.
    case matchFiles(tag: String, queries: [RemoteMatchQuery])
    /// 이 폴더(하위 포함)의 곡을 본체에 미리 받아 고정해 둔다(프로토콜 16 이상). 진행은 `notice` 로 알린다.
    case predownloadFolder(sourceID: String, path: String)
    /// 본체에 받아 둔(캐시·미리 받은) 곡의 목록을 `cachedTracks` 로 보내 달라고 한다(프로토콜 18 이상).
    case requestCachedTracks
    /// 진행 중인 미리 받기를 멈춘다(프로토콜 19 이상).
    case cancelPredownload
    /// 앱이 꺼지거나 실패해서 남은 미리 받기를 이어서 한다(프로토콜 20 이상).
    case resumePredownload
    /// 실패한 곡만 다시 받는다(프로토콜 21 이상).
    case retryFailedPredownload
    /// 본체의 진단 로그를 `diagnostics` 로 보내 달라고 한다(프로토콜 22 이상).
    case requestDiagnostics
    /// 파일 목록에서 고른 폴더(하위 포함)와 곡을 한꺼번에 본체에 미리 받아 둔다(프로토콜 24 이상). 모두 같은 서버(`sourceID`)의 경로.
    case predownloadSelection(sourceID: String, folders: [String], tracks: [String])
    /// 폴더를 늘 받아 두기로 켜고 끈다(프로토콜 23 이상). 새 곡이 생기면 본체가 알아서 받는다.
    case setKeepFolder(sourceID: String, path: String, title: String, on: Bool)
    /// 늘 받아 두는 폴더에 새 곡이 있는지 지금 서버에서 확인한다(프로토콜 23 이상).
    case checkKeptFolders
    /// 미리 받기 전에 예상 용량을 `predownloadEstimate` 로 알려 달라고 한다. 폴더(`sourceID`+`path`) 또는 곡 목록 중 하나를 준다.
    case estimatePredownload(key: String, sourceID: String?, path: String?, tracks: [RemoteQueueTrack]?, folders: [String]? = nil)
    /// 플레이리스트의 곡을 늘 받아 두도록 켜고 끈다(프로토콜 20 이상). 곡이 바뀌면 본체가 알아서 받는다.
    case setKeepPlaylist(playlistID: String, on: Bool)
    /// 받아 둔 곡을 id 로 지운다. 지운 뒤의 목록을 `cachedTracks` 로 다시 보낸다.
    case removeCachedTracks(ids: [String])
    /// 이 곡들(플레이리스트 등)을 본체에 미리 받아 고정해 둔다(프로토콜 17 이상).
    case predownloadTracks(tracks: [RemoteQueueTrack])
    /// Replace the queue with `tracks` and start playing at `startAt`.
    case setQueue(tracks: [RemoteQueueTrack], startAt: Int, playlistID: String? = nil)
    /// Append `tracks` to the end of the current queue.
    case enqueue(tracks: [RemoteQueueTrack])
    /// Insert `tracks` right after the current track so they play next.
    case playNext(tracks: [RemoteQueueTrack])
    /// Remove tracks at the given zero-based indices from the current queue.
    /// `ids` are those tracks' ids, so the right ones go even if the queue has moved on since.
    case removeFromQueue(at: [Int], ids: [String]? = nil)
    /// Remove every track from the queue.
    case clearQueue
    /// Move the tracks at `from` (zero-based) to before index `to`.
    /// `ids`: the ids of the moved tracks; `before`: of the track now at `to` (nil with `ids` set: the end).
    case moveQueue(from: [Int], to: Int, ids: [String]? = nil, before: String? = nil)
    /// Play every audio file under a folder, optionally including subfolders.
    /// `placement` decides what happens to the current queue: nil replaces it (old remotes), "now" puts the folder
    /// right after the current track and starts it (the current track is not queued again), "next" inserts after the current track,
    /// "later" appends. The queue is never cleared except by an explicit clear.
    case playFolder(sourceID: String, path: String, recursive: Bool, placement: String? = nil)
    /// Create a new playlist named `name` (empty names become "New Playlist"),
    /// optionally seeded with `tracks`.
    case createPlaylist(name: String, tracks: [RemoteQueueTrack])
    /// Rename a playlist (the built-in Favorites playlist is left alone).
    case renamePlaylist(playlistID: String, name: String)
    /// Delete a playlist (the built-in Favorites playlist can't be deleted).
    case deletePlaylist(playlistID: String)
    /// Remove every track from a playlist (the playlist itself stays).
    case clearPlaylist(playlistID: String)
    /// 최근 삭제에서 플레이리스트를 되살린다.
    case restorePlaylist(playlistID: String)
    /// 최근 삭제에서 플레이리스트를 완전히 지운다.
    case purgePlaylist(playlistID: String)
    /// Append `tracks` to the playlist with the given id.
    case addToPlaylist(playlistID: String, tracks: [RemoteQueueTrack])
    /// Move the playlist entries at `from` (zero-based) to before index `to`.
    case movePlaylistEntry(playlistID: String, from: [Int], to: Int)
    /// Remove the playlist entries at the given zero-based indices.
    case removePlaylistEntry(playlistID: String, at: [Int])
    /// Toggle a track's membership in the built-in Favorites playlist.
    case toggleFavorite(track: RemoteQueueTrack)
    /// Replace the "play next, after the current queue" list. When the playing engine's queue finishes,
    /// the first run starts on its engine (files or Apple Music), then the next run, and so on. Empty clears it.
    case setChain(runs: [RemoteChainRun])
    // The player owns the "after the current queue" list (the remote only shows it and sends these edits). Every change is
    // broadcast back as `RemoteMessage.chain`. `placement` is "next" (right after the current track) or "later" (the very end).
    case chainAdd(items: [RemoteChainItem], placement: String)
    /// Play these now: they start right away and the upcoming tracks follow them. The current track is not queued again.
    /// `shuffle` (protocol 27): true mixes them and turns shuffle on, false keeps the order and turns it off, nil follows the current setting.
    case chainPlayNow(items: [RemoteChainItem], shuffle: Bool? = nil)
    case chainRemove(ids: [String])
    /// Move one item so it ends up at `toIndex` in the list.
    case chainMove(id: String, toIndex: Int)
    case chainClear
    /// Play a listed item now (`fromHere`: and the items after it of the same engine; earlier ones are dropped).
    case chainPlay(id: String, fromHere: Bool)
}

/// One entry of the player-owned list: exactly one of `file` / `music` is set. `id` is assigned by the player.
struct RemoteChainItem: Codable, Hashable, Identifiable {
    var id: String = ""
    var file: RemoteQueueTrack? = nil
    var music: RemoteChainMusic? = nil
    /// 프로토콜 26: 파일 곡이 열리지 않을 때(서버에 못 닿음) 대신 재생할 같은 곡의 Apple Music 버전
    var fallback: RemoteChainMusic? = nil
}

/// One Apple Music song inside a chain run.
struct RemoteChainMusic: Codable, Hashable {
    var id: String
    var title: String
    var artist: String? = nil
    var storeID: String? = nil
}

/// A run of consecutive songs for one engine: exactly one of `files` / `music` is set.
struct RemoteChainRun: Codable, Hashable {
    var files: [RemoteQueueTrack]? = nil
    var music: [RemoteChainMusic]? = nil
}

/// Album artwork for one track, sent player → remote (separately from the
/// frequent state push so the image isn't re-sent on every update). The JPEG is
/// Base64-encoded and downscaled.
struct RemoteArtwork: Codable, Hashable {
    var trackID: String
    var jpegBase64: String
}

/// A small cover for one file in a list (not necessarily the playing track). `trackID` is
/// `sourceID::path`, the same id the remote derives from a queue track.
struct CoverCandidate: Codable, Hashable {
    var folder: String
    var name: String
    var jpegBase64: String
}

/// Progress of a share-wide cover scan / write. `added` holds only the candidates found since the last update.
struct CoverScanUpdate: Codable, Hashable {
    var sourceID: String
    /// scanning, ready, writing, done, failed
    var phase: String
    var checked: Int
    var total: Int
    var added: [CoverCandidate]
    var written: Int
    var failed: Int
    var message: String?
}

struct RemoteThumbnail: Codable, Hashable {
    var trackID: String
    var jpegBase64: String
}

/// Rich details for the current track (Apple Music Catalog metadata resolved by
/// the player via MusicKit, plus any lyrics embedded in the file). Sent player →
/// remote separately from the frequent state push (like artwork) and shown in
/// the remote's collapsible details section. All fields optional for forward
/// compatibility.
struct RemoteCatalogInfo: Codable, Hashable {
    var trackID: String
    var albumTitle: String?
    var artistName: String?
    var genre: String?
    var year: String?
    /// Localized release date, pre-formatted by the player.
    var releaseDate: String?
    var trackCount: Int?
    var recordLabel: String?
    var contentRating: String?
    var editorialNotes: String?
    var copyright: String?
    var lyrics: String?
    /// Where the metadata came from: "Apple Music", "iTunes", or "file tags".
    var source: String?
    /// The lyrics line by line with start times, when known, so the remote can follow
    /// playback. Optional: older players don't send it and older remotes ignore it.
    var syncedLyrics: [RemoteLyricLine]?
}

/// One line of time-synced lyrics: `text` starts `time` seconds into the track.
struct RemoteLyricLine: Codable, Hashable {
    var time: TimeInterval
    var text: String
}

extension Array where Element == RemoteLyricLine {
    /// The line being sung at `time`: the last one starting at or before it.
    func lineIndex(at time: TimeInterval) -> Int? {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }
}

/// The envelope exchanged over the wire. Commands flow remote → player; state,
/// library, folder listings, and artwork flow player → remote.
enum RemoteMessage: Codable {
    case command(RemoteCommand)
    case pairingRequired(PairingRequired)
    case authResult(AuthResult)
    case state(PlaybackState)
    /// The queue's edits since the last one, for a remote that said `hello(lightState:)`.
    case queueChange(RemoteQueueChange)
    case library(RemoteLibrary)
    /// The library's changes since the last one, for a remote that said `hello(lightState:)`.
    case libraryChange(RemoteLibraryChange)
    case listing(RemoteListing)
    /// 저장된 폴더 목록 묶음의 한 조각. 조각이 0개(`total` 0)면 보낼 목록이 없다는 뜻.
    case listingBundle(RemoteListingBundle)
    /// 본체에 받아 둔 곡의 목록(`requestCachedTracks` 의 응답).
    case cachedTracks(RemoteCachedTracks)
    /// 미리 받기 진행 상황(프로토콜 19 이상).
    case predownloadProgress(RemotePredownloadProgress)
    /// 미리 받기 예상 용량(`estimatePredownload` 의 응답).
    case predownloadEstimate(RemotePredownloadEstimate)
    /// 서버 주소를 가린 진단 로그(`requestDiagnostics` 의 응답).
    case diagnostics(String)
    /// 프로토콜 25: 재생 대기열 곡의 준비 상태(받아 둔 비율). 바뀔 때만 보낸다.
    case queueReady([RemoteQueueReady])
    /// 프로토콜 26: `matchFiles` 의 답. `tag` 는 요청과 같은 값.
    case fileMatches(RemoteFileMatches)
    case artwork(RemoteArtwork)
    case catalogInfo(RemoteCatalogInfo)
    case searchResults(RemoteSearchResults)
    case thumbnails([RemoteThumbnail])
    case coverScan(CoverScanUpdate)
    /// A short result line for the remote to show (cover found / not found, written to the share or not…).
    case notice(String)
    /// The player-owned "play after the current queue" list, sent whenever it changes (and on connect).
    case chain([RemoteChainItem])
}

/// 재생 대기열의 한 곡이 얼마나 준비됐는지(프로토콜 25). `percent`: 100 = 받아 뒀거나 이 기기에 있음,
/// 0~99 = 받는 중/일부만 받음, -1 = 아직 받지 않음(재생할 때 스트리밍하거나 받는다).
struct RemoteQueueReady: Codable, Hashable {
    var id: String
    var percent: Int
}

/// 파일 찾기 요청의 한 곡(프로토콜 26).
struct RemoteMatchQuery: Codable, Hashable {
    var title: String
    var artist: String? = nil
}

struct RemoteMatchCandidate: Codable, Hashable {
    var sourceID: String
    var path: String
    var name: String
}

/// `status`: "found"(하나로 정해짐) / "ambiguous"(후보 여럿) / "missing"(없음, 또는 서버에 닿지 않고 받아 둔 복사본도 없음).
struct RemoteMatchResult: Codable, Hashable {
    var status: String
    var candidates: [RemoteMatchCandidate]
}

struct RemoteFileMatches: Codable, Hashable {
    var tag: String
    /// 본체가 저장해 둔 폴더 수(0 이면 폴더 목록이 없어 찾을 수 없다)
    var indexedFolders: Int
    var results: [RemoteMatchResult]
}

// MARK: - Sending only what changed
//
// A remote that sends `hello(lightState: true)` gets `state` without the queue and the history,
// and lists only as edits of what it was sent before on the same connection. Remotes that don't
// (older apps, the Muse bridge) keep getting everything in `state` and `library`.

/// One edit of a list: at `at`, take out `removed` items and put `inserted` in their place.
struct RemoteSplice<Element: Codable & Hashable>: Codable, Hashable {
    var at: Int
    var removed: Int
    var inserted: [Element]

    /// The edits, applied in order, that turn `old` into `new`. Everything outside the changed
    /// stretch is left alone, and one item that only moved is sent as one item.
    static func changes(from old: [Element], to new: [Element]) -> [RemoteSplice] {
        if old == new { return [] }
        let shorter = min(old.count, new.count)
        var head = 0
        while head < shorter, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < shorter - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        let before = old[head..<(old.count - tail)]
        let after = new[head..<(new.count - tail)]
        if before.count == after.count, before.count > 2, let first = after.first, let last = after.last {
            let end = head + before.count - 1
            // The last one went to the front (a replayed song in Played) …
            if after.dropFirst().elementsEqual(before.dropLast()) {
                return [RemoteSplice(at: end, removed: 1, inserted: []), RemoteSplice(at: head, removed: 0, inserted: [first])]
            }
            // … or the first one to the end.
            if after.dropLast().elementsEqual(before.dropFirst()) {
                return [RemoteSplice(at: head, removed: 1, inserted: []), RemoteSplice(at: end, removed: 0, inserted: [last])]
            }
        }
        return [RemoteSplice(at: head, removed: before.count, inserted: Array(after))]
    }

    /// `list` with the edits applied, or nil when one doesn't fit it.
    static func apply(_ splices: [RemoteSplice], to list: [Element]) -> [Element]? {
        var out = list
        for s in splices {
            guard s.at >= 0, s.removed >= 0, s.at <= out.count, s.removed <= out.count - s.at else { return nil }
            out.replaceSubrange(s.at..<(s.at + s.removed), with: s.inserted)
        }
        return out
    }
}

/// The queue went from revision `base` (0: an empty list) to `revision`.
struct RemoteQueueChange: Codable, Hashable {
    var base: Int
    var revision: Int
    var splices: [RemoteSplice<RemoteTrack>]

    /// How many tracks it carries (whether it is small enough to go ahead of the state).
    var trackCount: Int { splices.reduce(0) { $0 + $1.inserted.count } }
}

/// What changed in one playlist: `info` (everything but the tracks) when that changed, and the edits of its tracks.
struct RemotePlaylistChange: Codable, Hashable {
    var id: String
    var info: RemotePlaylist?
    var splices: [RemoteSplice<RemoteQueueTrack>]
}

/// What changed in the library since the last one sent on this connection. A nil field didn't change.
struct RemoteLibraryChange: Codable, Hashable {
    /// Everything but the playlists and the recently deleted ones.
    var info: RemoteLibrary?
    var trashed: [RemotePlaylist]?
    /// The ids of all playlists in order, when that changed.
    var order: [String]?
    var playlists: [RemotePlaylistChange]

    var isEmpty: Bool { info == nil && trashed == nil && order == nil && playlists.isEmpty }

    private static func bare(_ library: RemoteLibrary) -> RemoteLibrary {
        var out = library
        out.playlists = []
        out.trashedPlaylists = nil
        return out
    }

    private static func bare(_ playlist: RemotePlaylist) -> RemotePlaylist {
        var out = playlist
        out.tracks = []
        return out
    }

    init(from old: RemoteLibrary, to new: RemoteLibrary) {
        let info = Self.bare(new)
        self.info = info == Self.bare(old) ? nil : info
        trashed = (new.trashedPlaylists ?? []) == (old.trashedPlaylists ?? []) ? nil : (new.trashedPlaylists ?? [])
        let ids = new.playlists.map(\.id)
        order = ids == old.playlists.map(\.id) ? nil : ids
        let known = Dictionary(old.playlists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        playlists = new.playlists.compactMap { p in
            let before = known[p.id]
            let info = Self.bare(p)
            let change = RemotePlaylistChange(
                id: p.id, info: before.map { Self.bare($0) } == info ? nil : info,
                splices: RemoteSplice.changes(from: before?.tracks ?? [], to: p.tracks))
            return change.info == nil && change.splices.isEmpty ? nil : change
        }
    }

    /// `library` with the changes applied, or nil when they don't fit it.
    func applied(to library: RemoteLibrary) -> RemoteLibrary? {
        var out = info ?? library
        out.trashedPlaylists = trashed ?? library.trashedPlaylists
        var known = Dictionary(library.playlists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for change in playlists {
            guard var p = change.info ?? known[change.id],
                  let tracks = RemoteSplice.apply(change.splices, to: known[change.id]?.tracks ?? []) else { return nil }
            p.tracks = tracks
            known[change.id] = p
        }
        let ids = order ?? library.playlists.map(\.id)
        out.playlists = ids.compactMap { known[$0] }
        return out.playlists.count == ids.count ? out : nil
    }
}
