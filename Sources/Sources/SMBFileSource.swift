import Foundation
import Network

#if canImport(SMBClient)
import SMBClient
#endif

/// A `FileSource` backed by a remote SMB (CIFS) share, reached directly over
/// the local network. Files are downloaded to a temporary location for
/// playback. All access to the underlying connection is serialized by an actor.
///
/// The actual SMB protocol work is provided by the `SMBClient` Swift package.
/// When that package is not present the source still compiles, but every
/// operation reports `FileSourceError.smbUnavailable`.
final class SMBFileSource: FileSource, PrewarmableFileSource {
    let id: String
    let displayName: String
    let kind: SourceKind = .smb
    let symbolName = "network"

    let config: SMBServerConfig

    /// Persistent on-disk cache of this server's folder listings.
    private let listingCache: FolderListingCache

    #if canImport(SMBClient)
    /// Directory listings (interactive browsing) and file downloads (playback)
    /// each get their own SMB session. A single shared session serializes
    /// everything, so prefetching upcoming tracks would block folder browsing
    /// during playback. Two sessions let a browse complete without waiting behind
    /// downloads.
    private let listConnection: SMBConnection
    private let downloadConnection: SMBConnection
    #endif

    /// Downloads left behind when the app last quit mid-track are removed once, before
    /// any source downloads anything.
    private static let clearedLeftoverDownloads: Void = TemporaryDownloads.removeAll()

    init(config: SMBServerConfig, password: String) {
        _ = Self.clearedLeftoverDownloads
        self.id = config.sourceID
        self.displayName = config.displayName
        self.config = config
        self.listingCache = FolderListingCache(subdirectory: "SMBCache", sourceID: config.id.uuidString)
        #if canImport(SMBClient)
        self.listConnection = SMBConnection(config: config, password: password)
        self.downloadConnection = SMBConnection(config: config, password: password)
        Task { [listingCache] in
            let cacheEmpty = await listingCache.isEmpty
            if !cacheEmpty {
                await listingCache.computePlayabilityIndex()
            }
        }
        #endif
    }

    func needsPrewarm() async -> Bool {
        await listingCache.isEmpty
    }

    func search(terms: [String], limit: Int) async -> [FileItem] {
        await listingCache.search(terms: terms, limit: limit)
    }

    /// 저장된 폴더 목록 전체와 폴더 수(리모트에 보내거나, 받은 목록을 합칠 때 쓴다)
    func allCachedListings() async -> [String: [FileItem]] { await listingCache.allEntries() }
    func cachedFolderCount() async -> Int { await listingCache.folderCount }
    /// 저장된 폴더 목록이 있는가(없으면 폴더 전체를 서버에서 훑어야 해서 오래 걸린다)
    /// 이 폴더(하위 포함)의 저장된 목록에서 센 곡 수. 목록을 저장해 두지 않았으면 nil
    func cachedAudioCount(in dir: String) async -> Int? {
        guard await listingCache.listing(path: dir) != nil else { return nil }
        return await listingCache.recursiveAudio(in: dir).count
    }
    /// 하위 폴더까지 목록이 빠짐없이 저장돼 있을 때만 그 곡들(서버에 묻지 않는다)
    func completeCachedAudio(in dir: String) async -> [FileItem]? { await listingCache.completeAudio(in: dir) }
    /// 저장된 목록에서 이 폴더(하위 포함)의 곡. 이 폴더의 목록을 저장해 두지 않았으면 nil
    func cachedAudioItems(in dir: String) async -> [FileItem]? {
        guard await listingCache.listing(path: dir) != nil else { return nil }
        return await listingCache.recursiveAudio(in: dir)
    }

    /// 이 폴더 아래만 서버에서 다시 읽어 목록을 갱신하고, 새로 생긴 곡을 돌려 준다(서버에 추가만 있다는 전제).
    /// 새 곡 = 저장된 목록이 있던 폴더에 늘어난 곡, 또는 새로 생긴 폴더(앨범) 안의 곡. 한 번도 읽은 적 없는 폴더의
    /// 곡은 새 곡으로 세지 않는다. 읽다 실패하면 nil 이고 저장된 목록은 그대로 둔다.
    func rescanSubtree(_ root: String) async -> (new: [FileItem], first: Bool)? {
        #if canImport(SMBClient)
        let hadListing = await listingCache.listing(path: root) != nil
        var found: [String: [FileItem]] = [:]
        var fresh: [FileItem] = []
        var stack: [(path: String, isNewDir: Bool)] = [(root, false)]
        while let (p, isNewDir) = stack.popLast() {
            let items: [FileItem]
            do { items = try await listFolder(path: p) }
            catch { if smbErrorIsObjectNotFound(error) { items = [] } else { return nil } }
            let old = await listingCache.listing(path: p)
            let oldPaths = Set((old ?? []).map(\.path))
            for it in items {
                if it.kind == .audio {
                    if (old != nil && !oldPaths.contains(it.path)) || (old == nil && isNewDir) { fresh.append(it) }
                } else if it.kind == .directory && !SACDVirtualPath.isImage(it.path) {
                    // 저장된 목록이 있는 폴더 안에 없던 하위 폴더 = 새 앨범. 새 폴더 아래는 모두 새것이다.
                    stack.append((it.path, isNewDir || (old != nil && !oldPaths.contains(it.path))))
                }
            }
            found[p] = items
        }
        for (p, items) in found { await listingCache.store(path: p, items: items, persist: false) }
        await listingCache.flush()
        await listingCache.computePlayabilityIndex()
        return (fresh, !hadListing)
        #else
        return nil
        #endif
    }

    func hasCachedListings() async -> Bool { !(await listingCache.isEmpty) }
    func mergeCachedListings(_ incoming: [String: [FileItem]], persist: Bool) async {
        await listingCache.merge(incoming, persist: persist)
        if persist { await listingCache.computePlayabilityIndex() }
    }

    /// 저장해 둔 목록만(서버에 접속하지 않음). 없으면 nil
    func cachedItems(path: String) async -> [FileItem]? {
        await listingCache.listing(path: path)
    }

    func list(path: String) async throws -> [FileItem] {
        #if canImport(SMBClient)
        // The on-disk cache makes browsing instant after the one-time pre-scan
        // (and across app restarts).
        if let cached = await listingCache.listing(path: path) { return cached }
        if SACDVirtualPath.isImage(path) {                         // an SACD image: list its tracks
            let items = try await imageTracks(path: path)
            await listingCache.store(path: path, items: items)
            return items
        }
        do {
            let items = try await listFolder(path: path)
            await listingCache.store(path: path, items: items)
            return items
        } catch {
            if smbErrorIsObjectNotFound(error) {
                await listingCache.store(path: path, items: [])
                return []
            }
            throw error
        }
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    func refresh(path: String) async throws -> [FileItem] {
        #if canImport(SMBClient)
        if SACDVirtualPath.isImage(path) {
            let items = try await imageTracks(path: path)
            await listingCache.store(path: path, items: items)
            return items
        }
        let items = try await listFolder(path: path)
        await listingCache.store(path: path, items: items)
        return items
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    #if canImport(SMBClient)
    /// Lists a folder. An error that isn't "not found" may mean the cached connection went
    /// bad (a long-idle or half-dead session), so reconnect and try once more; a second
    /// failure is reported with its real description instead of a generic "Unknown error".
    private func listFolder(path: String) async throws -> [FileItem] {
        do {
            return Self.items(from: try await listConnection.listDirectory(path: path), parent: path)
        } catch {
            if smbErrorIsObjectNotFound(error) { throw error }
            DiagnosticsLog.log("smb", "listing \(path.isEmpty ? "/" : path) failed, retrying on a new connection: \(smbDescribe(error))")
            await listConnection.invalidate()
            do {
                return Self.items(from: try await listConnection.listDirectory(path: path), parent: path)
            } catch {
                if smbErrorIsObjectNotFound(error) { throw error }
                throw FileSourceError.smbFailure(smbDescribe(error))
            }
        }
    }
    #endif

    /// Walks the whole tree once, caching every listing to disk, then persists.
    /// Reports the number of folders scanned. Used after the server is added/edited.
    func prewarm(progress: @MainActor @escaping (Int) -> Void) async {
        #if canImport(SMBClient)
        await listingCache.clear()
        var scanned = 0
        var stack = [""]
        while let path = stack.popLast() {
            do {
                let items: [FileItem]
                if SACDVirtualPath.isImage(path) {
                    items = try await imageTracks(path: path)
                } else {
                    let files = try await listConnection.listDirectory(path: path)
                    items = Self.items(from: files, parent: path)
                }
                await listingCache.store(path: path, items: items, persist: false)
                scanned += 1
                await progress(scanned)
                for item in items where item.kind == .directory {
                    stack.append(item.path)
                }
            } catch {
                // Cache an empty listing so later browsing doesn't retry paths that
                // don't exist on the server (symlinks, stale entries, etc.).
                await listingCache.store(path: path, items: [], persist: false)
                scanned += 1
                await progress(scanned)
            }
        }
        await listingCache.flush()
        await listingCache.computePlayabilityIndex()
        await listConnection.invalidate()
        #endif
    }

    /// Cache-only: does `path` or any descendant contain playable audio?
    func hasPlayableAudio(in path: String) async -> Bool {
        let cacheEmpty = await listingCache.isEmpty
        if !cacheEmpty { return await listingCache.hasPlayableAudio(in: path) }
        return ((try? await collectAudioItems(in: path, recursive: true))?.isEmpty == false)
    }

    /// Cache-only: does any subdirectory under `path` contain playable audio?
    func subfolderHasPlayableAudio(in path: String) async -> Bool {
        let cacheEmpty = await listingCache.isEmpty
        if !cacheEmpty { return await listingCache.subfolderHasPlayableAudio(in: path) }
        guard let entries = try? await list(path: path) else { return false }
        for item in entries where item.kind == .directory {
            if await hasPlayableAudio(in: item.path) { return true }
        }
        return false
    }

    func audioItems(in path: String, recursive: Bool = true) async throws -> [FileItem] {
        guard recursive else { return try await list(path: path).filter { $0.kind == .audio } }
        if let all = await listingCache.completeAudio(in: path) { return all }
        #if canImport(SMBClient)
        defer { Task { [listingCache] in await listingCache.flush() } }   // 읽은 목록은 폴더마다가 아니라 끝에 한 번 저장한다
        return try await FolderAudio.collect(in: path, cached: { await self.listingCache.listing(path: $0) }, read: { folder in
            let items: [FileItem]
            do {
                if SACDVirtualPath.isImage(folder) { items = try await self.imageTracks(path: folder) }
                else { items = try await self.listFolder(path: folder) }
            } catch {
                guard smbErrorIsObjectNotFound(error) else { throw error }
                items = []
            }
            await self.listingCache.store(path: folder, items: items, persist: false)
            return items
        })
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    #if canImport(SMBClient)
    /// Maps raw SMB entries to browsable `FileItem`s (folders + playable audio).
    private static func items(from files: [File], parent path: String) -> [FileItem] {
        var items: [FileItem] = []
        for file in files {
            let name = file.name
            if name == "." || name == ".." { continue }
            let kind = FileItem.kind(forName: name, isDirectory: file.isDirectory)
            guard kind != .other else { continue }
            let relativePath = path.isEmpty ? name : path + "/" + name
            items.append(FileItem(
                path: relativePath,
                name: name,
                kind: kind,
                size: Int64(exactly: file.size),
                modified: nil
            ))
        }
        return items.sortedForBrowsing()
    }
    #endif

    func fileURL(forPath path: String) async throws -> URL {
        try await fetch(path: path, pin: false)
    }

    /// '미리 받아 두기': 받아서 캐시에 고정한다(이미 받아 둔 곡이면 고정만).
    func pinTrack(path: String, auto: Bool = false, gate: (@Sendable () async throws -> Void)? = nil,
                  progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws {
        _ = try await fetch(path: path, pin: true, auto: auto, gate: gate, progress: progress)
    }

    /// 저장된 폴더 목록에서 아는 곡 크기(없으면 nil). 예상 용량 계산용.
    func knownSize(path: String) async -> Int64? {
        let parent = (path as NSString).deletingLastPathComponent
        return await listingCache.listing(path: parent)?.first { $0.path == path }?.size
    }

    private func fetch(path: String, pin: Bool, auto: Bool = false, gate: (@Sendable () async throws -> Void)? = nil,
                       progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> URL {
        #if canImport(SMBClient)
        if let virtual = SACDVirtualPath.split(path) {
            return try await extractTrack(image: virtual.image, track: virtual.track)
        }
        // 한 번 받아 둔 곡은 다시 받지 않는다(느린 와이파이·오프라인에서도 바로 재생)
        if let hit = TrackCache.shared.lookup(sourceID: id, path: path, expectedSize: await knownSize(path: path)) {
            if pin { TrackCache.shared.pin(hit, sourceID: id, path: path, auto: auto) }
            return hit
        }
        // 받는 대로 디스크에 쓴다(전체를 메모리에 모으지 않음). 도중에 끊기면 받은 데까지는 두고 이어받는다.
        // 캐시에 둘 곡이면 받다 만 파일을 남겨 두었다가 다음에 이어받는다(앱을 껐다 켜도).
        if pin || TrackCache.shared.requestedLimitBytes > 0,
           let part = TrackCache.shared.claimPartial(sourceID: id, path: path) {
            defer { TrackCache.shared.releasePartial(part) }
            do {
                try await downloadConnection.download(path: path, to: part, resume: true, gate: gate, progress: progress)
            } catch {
                // 파일이 없어진 경우만 버린다. 끊기거나 취소된 경우는 받은 데까지 남겨 이어받는다.
                if smbErrorIsObjectNotFound(error) { try? FileManager.default.removeItem(at: part) }
                throw error
            }
            return TrackCache.shared.adopt(part, sourceID: id, path: path, pin: pin, auto: auto)
        }
        let dest = try TemporaryDownloads.newFileURL(named: (path as NSString).lastPathComponent)
        do {
            try await downloadConnection.download(path: path, to: dest, gate: gate, progress: progress)
        } catch {
            TemporaryDownloads.remove(dest)
            throw error
        }
        return TrackCache.shared.adopt(dest, sourceID: id, path: path, pin: pin, auto: auto)
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    /// Serves the file's bytes through ranged reads (no download first).
    func openByteStream(forPath path: String) async throws -> ByteSource {
        #if canImport(SMBClient)
        let size = try await downloadConnection.fileSize(path: path)
        return SMBRangeSource(path: path, size: size, connection: downloadConnection)
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    /// Reads `length` bytes at `offset` (no full download): for embedded cover art in list rows.
    func readArtworkBytes(path: String, offset: UInt64, length: Int) async throws -> Data {
        #if canImport(SMBClient)
        try await downloadConnection.readRange(path: path, offset: offset, length: UInt32(length))
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    /// Image files (name, size) directly inside `folder`, for the cover-image lookup.
    func folderImages(path folder: String) async throws -> [(path: String, name: String, size: Int64)] {
        #if canImport(SMBClient)
        let files = try await downloadConnection.listDirectory(path: folder)
        let exts: Set<String> = ["jpg", "jpeg", "png"]
        return files.compactMap { file in
            guard !file.isDirectory, !file.name.hasPrefix("."),
                  exts.contains((file.name as NSString).pathExtension.lowercased()) else { return nil }
            return (folder.isEmpty ? file.name : folder + "/" + file.name, file.name, Int64(exactly: file.size) ?? 0)
        }
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    /// Saves `data` as `cover.jpg` in `folder` when the folder has no image yet, or when its only
    /// image is a `cover.jpg` this app wrote earlier (recognised by the marker inside the JPEG),
    /// which is then replaced. Returns false when nothing was written (someone else's image is
    /// there, or the share is read-only).
    @discardableResult
    func saveFolderCover(folder: String, data: Data) async -> Bool {
        #if canImport(SMBClient)
        guard let files = try? await downloadConnection.listDirectory(path: folder) else { return false }
        let images = files.filter {
            !$0.isDirectory && ["jpg", "jpeg", "png"].contains(($0.name as NSString).pathExtension.lowercased())
        }
        let target = folder.isEmpty ? "cover.jpg" : folder + "/cover.jpg"
        if !images.isEmpty {
            guard images.count == 1, images[0].name == "cover.jpg",
                  let existing = try? await downloadConnection.download(path: target),
                  existing.range(of: AppCoverMarker.bytes) != nil else { return false }
            guard (try? await downloadConnection.deleteFile(path: target)) != nil else { return false }
        }
        do { try await downloadConnection.upload(path: target, data: data); return true } catch { return false }
        #else
        return false
        #endif
    }

    @discardableResult
    func removeAppFolderCover(folder: String) async -> Bool {
        #if canImport(SMBClient)
        let target = folder.isEmpty ? "cover.jpg" : folder + "/cover.jpg"
        guard let existing = try? await downloadConnection.download(path: target),
              existing.range(of: AppCoverMarker.bytes) != nil else { return false }
        return (try? await downloadConnection.deleteFile(path: target)) != nil
        #else
        return false
        #endif
    }

    func folderSubdirs(path folder: String) async throws -> [String] {
        #if canImport(SMBClient)
        try await downloadConnection.listDirectory(path: folder)
            .filter { $0.isDirectory && !$0.name.hasPrefix(".") && $0.name != "." && $0.name != ".." }
            .map(\.name)
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    /// The whole (small) file, for a cover image.
    func readSmallFile(path: String) async throws -> Data {
        #if canImport(SMBClient)
        try await downloadConnection.download(path: path)
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    func releaseTemporaryURL(_ url: URL) {
        // Only files inside our download directory are ever removed.
        TemporaryDownloads.remove(url)
    }

    #if canImport(SMBClient)
    // MARK: SACD images (ranged reads: no need to download the whole image)

    private func readSectors(_ connection: SMBConnection, path: String, lsn: Int, count: Int) async throws -> [UInt8] {
        [UInt8](try await connection.readRange(path: path,
                                               offset: UInt64(lsn) * UInt64(SACDISO.sectorSize),
                                               length: UInt32(count * SACDISO.sectorSize)))
    }

    /// The tracks of an image, from a few ranged reads of its table of contents.
    private func imageTracks(path: String) async throws -> [FileItem] {
        let toc = try await SACDTOCPrefetch.load { lsn, count in
            try await self.readSectors(self.listConnection, path: path, lsn: lsn, count: count)
        }
        return SACDLibrary.trackItems(disc: try SACDISO.open(toc), imagePath: path)
    }

    /// Writes the TOC and one track's sectors into a sparse local copy of the image
    /// (at their original positions) and returns a URL addressing that track.
    private func extractTrack(image: String, track number: Int) async throws -> URL {
        let toc = try await SACDTOCPrefetch.load { lsn, count in
            try await self.readSectors(self.downloadConnection, path: image, lsn: lsn, count: count)
        }
        let disc = try SACDISO.open(toc)
        guard let area = disc.stereo else {
            throw SACDError.unsupported("이 SACD 에는 스테레오 영역이 없습니다(멀티채널은 지원하지 않음).")
        }
        guard let track = area.tracks.first(where: { $0.number == number }) else {
            throw SACDError.noSuchTrack(number)
        }

        let dest = try TemporaryDownloads.newFileURL(named: "track.iso")
        guard FileManager.default.createFile(atPath: dest.path, contents: nil) else { throw SACDError.readFailed }
        let handle = try FileHandle(forWritingTo: dest)
        do {
            for segment in toc.segments {
                try handle.seek(toOffset: UInt64(segment.lsn) * UInt64(SACDISO.sectorSize))
                try handle.write(contentsOf: Data(segment.bytes))
            }
            var lsn = track.startLSN
            let end = track.startLSN + track.lengthLSN
            while lsn < end {
                try Task.checkCancellation()
                let count = min(2048, end - lsn)                    // 4 MB per read
                let bytes = try await readSectors(downloadConnection, path: image, lsn: lsn, count: count)
                guard !bytes.isEmpty else { break }
                try handle.seek(toOffset: UInt64(lsn) * UInt64(SACDISO.sectorSize))
                try handle.write(contentsOf: Data(bytes))
                lsn += bytes.count / SACDISO.sectorSize
                if bytes.count < count * SACDISO.sectorSize { break }
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        return SACDISOTrackURL.make(dest, track: number)
    }
    #endif

    /// Verifies that the configured credentials and share are reachable.
    func testConnection() async throws {
        #if canImport(SMBClient)
        // 들고 있던 연결이 네트워크가 끊겼을 때 죽었으면 계속 실패한다 — 한 번 버리고 새 연결로 다시 해 본다.
        // (Mac 앱이 설정의 Test Connection 은 성공하는데 20초마다 하는 서버 점검은 계속 '닿지 않음'이었다)
        do {
            _ = try await listConnection.listDirectory(path: "")
            return
        } catch {
            DiagnosticsLog.log("smb", "connection test to \(config.host) failed, retrying on a new connection: \(smbDescribe(error))")
            await listConnection.invalidate()
        }
        _ = try await listConnection.listDirectory(path: "")
        #else
        throw FileSourceError.smbUnavailable
        #endif
    }

    /// 'Network is down'(50)·'No route to host'(65) 처럼 서버까지 나가지도 못한 실패인지.
    /// 같은 Wi-Fi 인데 이렇게 나오면 대개 로컬 네트워크 권한이 막힌 것이다(Mac 앱이 집 서버를 '닿지 않음'으로 보이던 때 50 이 났다).
    static func isLocalPathFailure(_ error: Error) -> Bool {
        if case .posix(let code)? = error as? NWError { return code == .ENETDOWN || code == .EHOSTUNREACH }
        return false
    }

    /// 서버가 SMB 로 답은 했는지(로그인 실패·공유 없음 등). 이런 실패는 서버에 닿은 것이지만 '쓸 수 없음'이다.
    static func isServerAnswer(_ error: Error) -> Bool {
        #if canImport(SMBClient)
        return error is ErrorResponse
        #else
        return false
        #endif
    }

    enum PathProbe: Equatable { case reachable, localNetworkDenied, unreachable }

    /// 서버의 SMB 포트에 TCP 로 닿는지 시스템에 물어본다(최대 3초). 막혔으면 그 까닭이 로컬 네트워크 권한 거부인지도 알려 준다.
    static func probe(host: String, port: Int) async -> PathProbe {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return .unreachable }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        final class Once: @unchecked Sendable {
            private let lock = NSLock(); private var done = false
            func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        return await withCheckedContinuation { (cont: CheckedContinuation<PathProbe, Never>) in
            let finish: @Sendable (PathProbe) -> Void = { v in if once.take() { conn.cancel(); cont.resume(returning: v) } }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.reachable)
                case .waiting, .failed:
                    finish(conn.currentPath?.unsatisfiedReason == .localNetworkDenied ? .localNetworkDenied : .unreachable)
                default: break
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(.unreachable) }
        }
    }

    /// 이 서버로 가는 길이 '로컬 네트워크 권한 거부'로 막혔는지(최대 3초). 모르면 false.
    static func localNetworkDenied(host: String, port: Int) async -> Bool {
        await probe(host: host, port: port) == .localNetworkDenied
    }

    static let localNetworkDeniedMessage = "로컬 네트워크 권한이 막혀 서버에 닿지 못합니다. 시스템 설정 › 개인정보 보호 및 보안 › 로컬 네트워크에서 AllPlayer(AP-Phone)를 껐다가 다시 켠 뒤 앱을 다시 실행하세요. 켜져 있어도 앱을 새로 빌드하면 막힐 수 있습니다."

    /// Maps SMB protocol errors to clearer guidance in the add-server form.
    static func userFacingMessage(for error: Error) -> String {
        #if canImport(SMBClient)
        return smbClientUserFacingMessage(for: error)
        #else
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        #endif
    }
}

#if canImport(SMBClient)
private func smbErrorIsObjectNotFound(_ error: Error) -> Bool {
    guard let err = error as? ErrorResponse else { return false }
    return NTStatus(err.header.status) == .objectNameNotFound
}

/// Maps SMBClient `ErrorResponse` statuses to user-facing text.
private func smbClientUserFacingMessage(for error: Error) -> String {
    if let err = error as? ErrorResponse {
        switch NTStatus(err.header.status) {
        case .logonFailure:
            return "로그인하지 못했습니다. 사용자 이름과 비밀번호를 확인하세요. 게스트로 쓰려면 서버에서 게스트 접속을 켜고, Windows·Synology 계정은 도메인\\사용자 이름으로도 해 보세요."
        case .badNetworkName:
            return "공유 폴더를 찾지 못했습니다. 경로가 아니라 공유 이름만 넣으세요(예: Music)."
        case .accessDenied:
            return "접근이 거부됐습니다. 이 계정에 공유 폴더 권한이 없을 수 있습니다."
        case .objectNameNotFound:
            return "서버에서 찾지 못했습니다. 옮겼거나 지웠을 수 있습니다."
        default:
            break
        }
    }
    if SMBFileSource.isLocalPathFailure(error) {
        return "서버까지 가는 길이 없습니다(\(error.localizedDescription)). 같은 Wi-Fi 인지 확인하세요. 같은 Wi-Fi 인데도 이러면 로컬 네트워크 권한이 막힌 것일 수 있습니다(설정 › 개인정보 보호 › 로컬 네트워크)."
    }
    return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
}

/// Splits `DOMAIN\username` entered in the username field for NTLM login.
private func parseSMBLogin(username: String, password: String, isGuest: Bool)
    -> (username: String?, password: String?, domain: String?) {
    if isGuest { return (nil, nil, nil) }
    if let slash = username.firstIndex(of: "\\") {
        let domain = String(username[..<slash])
        let account = String(username[username.index(after: slash)...])
        return (account, password, domain.isEmpty ? nil : domain)
    }
    return (username, password, nil)
}

/// Runs `operation`, throwing `FileSourceError.timedOut` if it doesn't finish
/// within `seconds`. Prevents a stalled SMB call from hanging the UI forever
/// (the browser would otherwise spin on "Loading…" with no error). Real errors
/// thrown by `operation` propagate unchanged.
///
/// The operation runs in an *unstructured* task that is abandoned on timeout, so
/// the caller is freed even if the underlying SMB call doesn't observe
/// cancellation — exactly the case that caused the endless spinner.
func withTimeout<T>(_ seconds: TimeInterval,
                    _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try await operation()
        }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw FileSourceError.timedOut
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else {
            throw FileSourceError.timedOut
        }
        return result
    }
}

/// Owns a single `SMBClient`, connecting lazily on first use and serializing
/// every call so the underlying session is never used concurrently.
private actor SMBConnection {
    /// Timeouts (seconds). Connecting and listing must respond promptly; a file
    /// download may legitimately take longer.
    private let connectTimeout: TimeInterval = 20
    private let listTimeout: TimeInterval = 30
    private let downloadTimeout: TimeInterval = 300
    /// 파일을 이어서 받을 때 한 조각(4 MB)에 허용하는 시간. 느린 와이파이에서도 전체 시간 제한에 걸리지 않게 조각마다 센다.
    private let chunkTimeout: TimeInterval = 90

    private let config: SMBServerConfig
    private let password: String
    private var client: SMBClient?

    init(config: SMBServerConfig, password: String) {
        self.config = config
        self.password = password
    }

    func invalidate() {
        dropClient()
    }

    /// Forgets the current connection and closes it properly: a client that is simply
    /// dropped leaves its SMB session open on the server, and enough of those make the
    /// server refuse new ones.
    private func dropClient() {
        guard let old = client else { return }
        DiagnosticsLog.log("smb", "connection to \(config.host) dropped; it will be rebuilt")
        client = nil
        Task.detached {
            _ = try? await old.disconnectShare()
            _ = try? await old.logoff()
        }
    }

    private func connectedClient() async throws -> SMBClient {
        if let client { return client }
        let host = config.host, port = config.port
        let share = config.share
        let login = parseSMBLogin(
            username: config.username,
            password: password,
            isGuest: config.isGuest
        )

        let client = SMBClient(host: host, port: port)
        try await withTimeout(connectTimeout) {
            try await client.login(
                username: login.username,
                password: login.password,
                domain: login.domain
            )
            try await client.connectShare(share)
        }
        self.client = client
        return client
    }

    func listDirectory(path: String) async throws -> [File] {
        do {
            return try await performListDirectory(path: path)
        } catch {
            // A missing file says nothing about the connection (probing for a cover that
            // isn't there is routine): don't tear the session down for it.
            if smbErrorIsObjectNotFound(error) { throw error }
            dropClient()
            if smbShouldReconnect(error) {
                return try await performListDirectory(path: path)
            }
            throw error
        }
    }

    /// The size of a remote file.
    func fileSize(path: String) async throws -> UInt64 {
        do {
            return try await performFileSize(path: path)
        } catch {
            // A missing file says nothing about the connection (probing for a cover that
            // isn't there is routine): don't tear the session down for it.
            if smbErrorIsObjectNotFound(error) { throw error }
            dropClient()
            if smbShouldReconnect(error) {
                return try await performFileSize(path: path)
            }
            throw error
        }
    }

    private func performFileSize(path: String) async throws -> UInt64 {
        let client = try await connectedClient()
        return try await withTimeout(listTimeout) {
            try await client.fileStat(path: path).size
        }
    }

    /// Reads `length` bytes at `offset` of a remote file.
    func readRange(path: String, offset: UInt64, length: UInt32) async throws -> Data {
        do {
            return try await performReadRange(path: path, offset: offset, length: length)
        } catch {
            // A missing file says nothing about the connection (probing for a cover that
            // isn't there is routine): don't tear the session down for it.
            if smbErrorIsObjectNotFound(error) { throw error }
            dropClient()
            if smbShouldReconnect(error) {
                return try await performReadRange(path: path, offset: offset, length: length)
            }
            throw error
        }
    }

    private func performReadRange(path: String, offset: UInt64, length: UInt32) async throws -> Data {
        let client = try await connectedClient()
        return try await withTimeout(downloadTimeout) {
            let reader = client.fileReader(path: path)
            do {
                let started = ProcessInfo.processInfo.systemUptime
                let data = try await reader.read(offset: offset, length: length)
                NetworkQuality.shared.record(bytes: data.count, seconds: ProcessInfo.processInfo.systemUptime - started)
                try? await reader.close()
                return data
            } catch {
                try? await reader.close()
                throw error
            }
        }
    }

    func download(path: String) async throws -> Data {
        do {
            return try await performDownload(path: path)
        } catch {
            // A missing file says nothing about the connection (probing for a cover that
            // isn't there is routine): don't tear the session down for it.
            if smbErrorIsObjectNotFound(error) { throw error }
            dropClient()
            if smbShouldReconnect(error) {
                return try await performDownload(path: path)
            }
            throw error
        }
    }

    /// 파일을 4 MB 씩 읽어 `dest` 에 바로 쓴다. 느린 와이파이를 위해
    /// - 전체 시간이 아니라 조각마다 제한 시간을 둔다(큰 파일이 천천히 받아져도 실패하지 않음).
    /// - 연결이 끊기면 다시 접속해서 받은 위치부터 이어받는다(최대 3번).
    /// - 받는 동안 메모리에는 한 조각만 둔다.
    /// - resume: `dest` 에 이전에 받다 만 앞부분이 있으면 그 뒤부터 이어받는다(앱을 껐다 켜도).
    /// - gate: 조각을 읽기 전마다 부른다. 안에서 기다리면 받기가 잠시 멈춘다(재생 우선 등).
    /// - progress: 조각을 쓸 때마다 (받은 바이트, 전체 바이트).
    func download(path: String, to dest: URL, resume: Bool = false,
                  gate: (@Sendable () async throws -> Void)? = nil,
                  progress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws {
        let chunk: UInt64 = 4 * 1024 * 1024
        var offset: UInt64 = 0
        if resume, let size = (try? FileManager.default.attributesOfItem(atPath: dest.path))?[.size] as? UInt64 {
            offset = size
        } else {
            guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
                throw FileSourceError.smbFailure("임시 파일을 만들지 못했습니다.")
            }
        }
        let handle = try FileHandle(forUpdating: dest)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        var headVerified = offset == 0
        var total: UInt64?
        var retries = 0
        while true {
            try Task.checkCancellation()
            var closeReader: (() async -> Void)?
            do {
                let client = try await connectedClient()
                if total == nil {
                    total = try await withTimeout(listTimeout) { try await client.fileStat(path: path).size }
                }
                let size = total ?? 0
                if offset > size {            // 서버의 파일이 바뀌어 더 짧아졌다: 처음부터 다시
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    offset = 0
                }
                progress?(Int64(offset), Int64(size))
                let r = client.fileReader(path: path)
                closeReader = { _ = try? await r.close() }
                // 이어받기: 서버의 파일이 그 사이 바뀌지 않았는지 앞부분을 비교한다(다르면 처음부터)
                if !headVerified, offset > 0 {
                    let n = UInt32(min(65_536, offset))
                    let remote = try await withTimeout(chunkTimeout) { try await r.read(offset: 0, length: n) }
                    try handle.seek(toOffset: 0)
                    let local = try handle.read(upToCount: Int(n)) ?? Data()
                    if remote != local {
                        DiagnosticsLog.log("smb", "resume of \(path) discarded: file changed on the server")
                        try handle.truncate(atOffset: 0)
                        offset = 0
                    }
                    try handle.seek(toOffset: offset)
                    headVerified = true
                    progress?(Int64(offset), Int64(size))
                }
                while offset < size {
                    try Task.checkCancellation()
                    try await gate?()
                    let want = UInt32(min(chunk, size - offset))
                    let readStart = ProcessInfo.processInfo.systemUptime
                    let data = try await withTimeout(chunkTimeout) { try await r.read(offset: offset, length: want) }
                    NetworkQuality.shared.record(bytes: data.count, seconds: ProcessInfo.processInfo.systemUptime - readStart)
                    if data.isEmpty { throw FileSourceError.timedOut }
                    try handle.write(contentsOf: data)
                    offset += UInt64(data.count)
                    progress?(Int64(offset), Int64(size))
                }
                await closeReader?()
                return
            } catch {
                await closeReader?()
                if error is CancellationError { throw error }
                if smbErrorIsObjectNotFound(error) { throw error }
                dropClient()
                retries += 1
                DiagnosticsLog.log("smb", "download of \(path) interrupted at \(offset) bytes (retry \(retries)): \(smbDescribe(error))")
                guard retries <= 3, smbShouldReconnect(error) else { throw error }
                // 같은 위치에서 다시 시작한다
            }
        }
    }

    func deleteFile(path: String) async throws {
        let client = try await connectedClient()
        try await withTimeout(downloadTimeout) {
            try await client.deleteFile(path: path)
        }
    }

    /// Writes a new file (used for a cover image). Never replaces an existing one.
    func upload(path: String, data: Data) async throws {
        let client = try await connectedClient()
        try await withTimeout(downloadTimeout) {
            try await client.upload(content: data, path: path)
        }
    }

    private func performListDirectory(path: String) async throws -> [File] {
        let client = try await connectedClient()
        return try await withTimeout(listTimeout) {
            try await client.listDirectory(path: path)
        }
    }

    private func performDownload(path: String) async throws -> Data {
        let client = try await connectedClient()
        return try await withTimeout(downloadTimeout) {
            try await client.download(path: path)
        }
    }
}

/// A readable description of an SMB error (the generic localized text is often just
/// "Unknown error").
private func smbDescribe(_ error: Error) -> String {
    if let text = (error as? LocalizedError)?.errorDescription, !text.isEmpty { return text }
    if let response = error as? ErrorResponse { return "SMB status \(NTStatus(response.header.status))" }
    let ns = error as NSError
    return "\(type(of: error)) (\(ns.domain) \(ns.code)): \(error)"
}

/// 미리 받기에 실패한 이유를 한 줄로(상태 화면에 보여 준다)
func predownloadFailureReason(_ error: Error) -> String {
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return "저장 공간 부족" }
    if smbErrorIsObjectNotFound(error) { return "서버에서 파일을 찾지 못함(이동·삭제됐을 수 있음)" }
    if let e = error as? FileSourceError, case .timedOut = e { return "시간 초과(와이파이가 느리거나 서버가 응답하지 않음)" }
    if smbIsConnectionError(error) { return "서버 연결이 끊김" }
    if let err = error as? ErrorResponse {
        switch NTStatus(err.header.status) {
        case .logonFailure: return "서버 로그인 실패(사용자·비밀번호 확인)"
        case .accessDenied: return "서버에서 읽기 권한이 없음"
        case .badNetworkName: return "서버의 공유 이름을 찾지 못함"
        default: break
        }
    }
    let text = smbDescribe(error)
    return text.count > 80 ? String(text.prefix(80)) + "…" : text
}

private func smbShouldReconnect(_ error: Error) -> Bool {
    if error is FileSourceError { return true }
    // A socket-level failure (e.g. NWError 54 "Connection reset by peer" when the
    // server has dropped an idle SMB session) means the cached connection is dead
    // — a fresh login recovers, so treat it as reconnectable.
    if smbIsConnectionError(error) { return true }
    guard let err = error as? ErrorResponse else { return false }
    switch NTStatus(err.header.status) {
    case .objectNameNotFound, .userSessionDeleted, .networkNameDeleted, .connectionRefused,
         .networkSessionExpired, .fileClosed:
        return true
    default:
        return false
    }
}

/// Whether `error` is a network-transport failure (the socket died), as opposed
/// to an SMB-protocol status. Such errors mean the connection must be rebuilt.
private func smbIsConnectionError(_ error: Error) -> Bool {
    if error is NWError { return true }
    let ns = error as NSError
    if ns.domain == NSPOSIXErrorDomain {
        switch Int32(ns.code) {
        case ECONNRESET, EPIPE, ENOTCONN, ETIMEDOUT, ECONNABORTED,
             ENETDOWN, ENETRESET, ECONNREFUSED, EHOSTUNREACH, EHOSTDOWN, ENETUNREACH:
            return true
        default:
            return false
        }
    }
    // Fallback for errors that only stringify their cause (keeps us resilient to
    // however the SMB library surfaces a dropped socket).
    let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    let lowered = text.lowercased()
    return lowered.contains("reset by peer")
        || lowered.contains("not connected")
        || lowered.contains("broken pipe")
        || lowered.contains("connection abort")
        || lowered.contains("network is down")
        || lowered.contains("software caused connection")
}
#endif

extension SMBFileSource: ByteStreamingSource {}
extension SMBFileSource: ArtworkReadingSource {}

#if canImport(SMBClient)
private final class ResultBox<T>: @unchecked Sendable {
    var value: Result<T, Error>?
}

/// A remote file read in 4 MB ranged chunks as the player asks for bytes. The player's
/// producer thread blocks here while a chunk arrives; the rest of playback is buffered.
private final class SMBRangeSource: ByteSource, @unchecked Sendable {
    let size: UInt64
    private let path: String
    private let connection: SMBConnection
    private let lock = NSLock()
    private var chunkOffset: UInt64 = 0
    private var chunk = Data()
    private static let chunkSize = 4 * 1024 * 1024

    init(path: String, size: UInt64, connection: SMBConnection) {
        self.path = path
        self.size = size
        self.connection = connection
    }

    func read(at offset: UInt64, length: Int) throws -> Data {
        guard length > 0, offset < size else { return Data() }
        lock.lock(); defer { lock.unlock() }
        var result = Data()
        var position = offset
        let end = min(size, offset + UInt64(length))
        while position < end {
            if position < chunkOffset || position >= chunkOffset + UInt64(chunk.count) {
                let want = Int(min(UInt64(Self.chunkSize), size - position))
                chunk = try fetch(offset: position, length: want)
                chunkOffset = position
                if chunk.isEmpty { break }
            }
            let start = chunk.startIndex + Int(position - chunkOffset)
            let take = Int(min(UInt64(chunk.count) - (position - chunkOffset), end - position))
            result.append(chunk[start..<(start + take)])
            position += UInt64(take)
        }
        return result
    }

    /// Blocks the calling (non-async) thread until the ranged read completes.
    private func fetch(offset: UInt64, length: Int) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<Data>()
        let connection = self.connection, path = self.path
        // Same priority as the thread that waits below, so the read isn't queued behind lower
        // priority work (the system flags a user-initiated thread waiting on a default one).
        Task.detached(priority: .userInitiated) {
            do {
                box.value = .success(try await connection.readRange(path: path, offset: offset, length: UInt32(length)))
            } catch {
                box.value = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return try (box.value ?? .failure(FileSourceError.timedOut)).get()
    }
}
#endif


/// The mark this app puts inside a `cover.jpg` it wrote (a JPEG comment segment), so a later
/// "find the cover again" can tell it from the user's own image and replace only its own.
enum AppCoverMarker {
    static let text = "AP-Phone:auto-cover"
    static let bytes = Data(text.utf8)

    /// `jpeg` with the marker comment right after the start-of-image bytes.
    static func marked(_ jpeg: Data) -> Data {
        guard jpeg.count > 2, jpeg[jpeg.startIndex] == 0xFF, jpeg[jpeg.startIndex + 1] == 0xD8 else { return jpeg }
        let length = UInt16(bytes.count + 2)
        var out = Data([0xFF, 0xD8, 0xFF, 0xFE, UInt8(length >> 8), UInt8(length & 0xFF)])
        out.append(bytes)
        out.append(jpeg.dropFirst(2))
        return out
    }
}

#if !canImport(SMBClient)
func predownloadFailureReason(_ error: Error) -> String { "SMB 를 쓸 수 없음" }
#endif
