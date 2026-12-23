import Foundation

/// A `FileSource` backed by a directory on the local file system.
///
/// Two flavours are supported:
///  * the app's own Documents directory (files added via Finder/iTunes file
///    sharing, AirDrop, or "Save to Files"), which needs no security scope, and
///  * a user-selected folder picked through the document picker, which is
///    reached via a persisted security-scoped bookmark. Folders the user has
///    connected in the Files app (including SMB shares mounted there) can be
///    selected this way too.
///
/// On Mac Catalyst, connected folders are pre-scanned into a listing cache so
/// browsing large libraries stays responsive.
final class LocalFileSource: FileSource, PrewarmableFileSource {
    let id: String
    private(set) var displayName: String
    let kind: SourceKind
    let symbolName: String

    private let rootURL: URL
    private let isSecurityScoped: Bool
    private var didStartAccessing = false
    private let listingCache: FolderListingCache
    private let matchStore: AudioIndexStore

    init(id: String,
         displayName: String,
         rootURL: URL,
         kind: SourceKind,
         isSecurityScoped: Bool) {
        self.id = id
        self.displayName = displayName
        self.rootURL = rootURL
        self.kind = kind
        self.isSecurityScoped = isSecurityScoped
        self.symbolName = kind == .localDocuments ? "folder.fill" : "externaldrive.fill"
        self.listingCache = FolderListingCache(subdirectory: "LocalCache", sourceID: id)
        self.matchStore = AudioIndexStore(sourceID: id)
        if isSecurityScoped {
            didStartAccessing = rootURL.startAccessingSecurityScopedResource()
        }
        Task { [listingCache] in
            let cacheEmpty = await listingCache.isEmpty
            if !cacheEmpty {
                await listingCache.computePlayabilityIndex()
            }
        }
    }

    /// 폴더가 지금 읽을 수 있는 상태인가(외장하드가 뽑혀 있으면 false).
    var isReachable: Bool { FileManager.default.fileExists(atPath: rootURL.path) }

    /// 이 폴더가 있는 볼륨의 남은/전체 용량과 외장(뽑을 수 있는) 여부. 뽑혀 있으면 모두 nil.
    var volumeInfo: (free: Int64?, total: Int64?, removable: Bool?) {
        guard isReachable,
              let v = try? rootURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
                                                           .volumeIsInternalKey, .volumeIsRemovableKey]) else { return (nil, nil, nil) }
        let removable: Bool? = v.volumeIsRemovable ?? v.volumeIsInternal.map { !$0 }
        return (v.volumeAvailableCapacityForImportantUsage, v.volumeTotalCapacity.map(Int64.init), removable)
    }

    func rename(_ name: String) { displayName = name }

    /// 이 폴더 안에 같은 경로의 파일이 있는가(다른 드라이브의 같은 곡을 찾을 때 쓴다).
    func hasFile(atPath path: String) -> Bool {
        guard (try? ensureSecurityScopedAccess()) != nil else { return false }
        if SACDVirtualPath.split(path) != nil { return false }
        return FileManager.default.fileExists(atPath: url(forPath: path).path)
    }

    deinit {
        if isSecurityScoped && didStartAccessing {
            rootURL.stopAccessingSecurityScopedResource()
        }
    }

    func needsPrewarm() async -> Bool {
        await listingCache.isEmpty
    }

    func prewarm(progress: @MainActor @escaping (Int) -> Void) async {
        await listingCache.clear()
        var scanned = 0
        var stack = [""]
        while let path = stack.popLast() {
            do {
                let items = try await listFromDisk(path: path)
                await listingCache.store(path: path, items: items, persist: false)
                scanned += 1
                await progress(scanned)
                for item in items where item.kind == .directory {
                    stack.append(item.path)
                }
            } catch {
                // Don't cache failed reads — list() will retry from disk later.
                scanned += 1
                await progress(scanned)
            }
        }
        await listingCache.flush()
        await listingCache.computePlayabilityIndex()
    }

    // MARK: 같은 곡 파일 찾기(음질 우선)용 목록

    func matchFolderCount() async -> Int { await matchStore.entries().count }
    func matchEntries() async -> [String: [FileItem]] { await matchStore.entries() }

    /// 폴더 전체를 훑어 곡 목록을 따로 저장한다. 둘러보기용 목록(`listingCache`)은 건드리지 않는다 —
    /// 거기에 넣으면 나중에 외장하드에 넣은 새 앨범이 당겨서 새로고침할 때까지 보이지 않는다.
    /// 도중에 드라이브가 뽑히면 저장하지 않고 false(전에 저장한 목록이 남는다).
    func scanForMatching(progress: @MainActor @escaping (Int) -> Void) async -> Bool {
        var found: [String: [FileItem]] = [:]
        var stack = [""]
        var scanned = 0
        while let path = stack.popLast() {
            guard let items = try? await listFromDisk(path: path) else {
                if path.isEmpty || !isReachable { return false }
                continue   // 읽을 수 없는 폴더 하나는 건너뛴다
            }
            let audio = items.filter { $0.kind == .audio }
            if !audio.isEmpty { found[path] = audio }
            for item in items where item.kind == .directory && !SACDVirtualPath.isImage(item.path) { stack.append(item.path) }
            scanned += 1
            if scanned % 20 == 0 { await progress(scanned) }
        }
        guard isReachable else { return false }
        await matchStore.replace(found)
        return true
    }

    private func url(forPath path: String) -> URL {
        path.isEmpty ? rootURL : rootURL.appendingPathComponent(path)
    }

    func search(terms: [String], limit: Int) async -> [FileItem] {
        await listingCache.search(terms: terms, limit: limit)
    }

    func list(path: String) async throws -> [FileItem] {
        if let cached = await listingCache.listing(path: path) { return cached }
        let items = try await listFromDisk(path: path)
        await listingCache.store(path: path, items: items)
        return items
    }

    func refresh(path: String) async throws -> [FileItem] {
        let items = try await listFromDisk(path: path)
        await listingCache.store(path: path, items: items)
        return items
    }

    func audioItems(in path: String, recursive: Bool = true) async throws -> [FileItem] {
        guard recursive else { return try await list(path: path).filter { $0.kind == .audio } }
        if let all = await listingCache.completeAudio(in: path) { return all }
        // 새로 읽은 목록은 저장하지 않는다(저장하면 나중에 넣은 앨범이 새로고침 전까지 안 보인다)
        return try await FolderAudio.collect(in: path, cached: { await self.listingCache.listing(path: $0) },
                                             read: { try await self.listFromDisk(path: $0) })
    }

    func subfolderHasPlayableAudio(in path: String) async -> Bool {
        let cacheEmpty = await listingCache.isEmpty
        if !cacheEmpty { return await listingCache.subfolderHasPlayableAudio(in: path) }
        // No cache (e.g. Catalyst local, which we don't pre-scan): walk the tree
        // live, but bail the moment the caller cancels (the user navigated away)
        // so this scan stops hogging the listing cache and slowing the next open.
        guard !Task.isCancelled, let entries = try? await list(path: path) else { return false }
        for item in entries where item.kind == .directory {
            if Task.isCancelled { return false }
            if await hasPlayableAudio(in: item.path) { return true }
        }
        return false
    }

    private func hasPlayableAudio(in path: String) async -> Bool {
        guard !Task.isCancelled, let entries = try? await list(path: path) else { return false }
        if entries.contains(where: { $0.kind == .audio }) { return true }
        for item in entries where item.kind == .directory {
            if Task.isCancelled { return false }
            if await hasPlayableAudio(in: item.path) { return true }
        }
        return false
    }

    private func ensureSecurityScopedAccess() throws {
        guard isSecurityScoped else { return }
        if !didStartAccessing {
            didStartAccessing = rootURL.startAccessingSecurityScopedResource()
        }
        guard didStartAccessing else {
            throw FileSourceError.accessDenied
        }
    }

    /// Reads a directory from disk **off the main thread**.
    ///
    /// `contentsOfDirectory` can be slow for network-mounted folders — e.g. an
    /// SMB share the user connected in the Files app and added here as a "local"
    /// folder — because each call is a round-trip to the server. On the Mac this
    /// is the common case, so running it on the main actor would freeze the UI
    /// and make opening a folder feel like a hang (the Finder stays quick because
    /// it enumerates directories on background threads). Hopping to a detached
    /// task keeps browsing responsive regardless of where the folder lives.
    private func listFromDisk(path: String) async throws -> [FileItem] {
        try ensureSecurityScopedAccess()
        let dir = url(forPath: path)
        if SACDVirtualPath.isImage(path) {                         // an SACD image: list its tracks
            return try await Task.detached(priority: .userInitiated) {
                let disc = try SACDISO.open(try SACDFileSectorSource(url: dir))
                return SACDLibrary.trackItems(disc: disc, imagePath: path)
            }.value
        }
        return try await Task.detached(priority: .userInitiated) {
            try Self.readDirectory(at: dir, parentPath: path)
        }.value
    }

    private static func readDirectory(at dir: URL, parentPath path: String) throws -> [FileItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .nameKey]
        let contents = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )

        var items: [FileItem] = []
        for url in contents {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isDir = values?.isDirectory ?? false
            let name = url.lastPathComponent
            let kind = FileItem.kind(forName: name, isDirectory: isDir)
            guard kind != .other else { continue }
            let relativePath = path.isEmpty ? name : path + "/" + name
            items.append(FileItem(
                path: relativePath,
                name: name,
                kind: kind,
                size: values?.fileSize.map(Int64.init),
                modified: values?.contentModificationDate
            ))
        }
        return items.sortedForBrowsing()
    }

    func fileURL(forPath path: String) async throws -> URL {
        try ensureSecurityScopedAccess()
        if let virtual = SACDVirtualPath.split(path) {             // one track of an SACD image
            let image = url(forPath: virtual.image)
            guard FileManager.default.fileExists(atPath: image.path) else {
                throw FileSourceError.fileNotFound(virtual.image)
            }
            return SACDISOTrackURL.make(image, track: virtual.track)
        }
        let url = url(forPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FileSourceError.fileNotFound(path)
        }
        return url
    }

    func directURL(forPath path: String) -> URL? {
        guard (try? ensureSecurityScopedAccess()) != nil else { return nil }
        if SACDVirtualPath.split(path) != nil { return nil }       // a virtual track has no file of its own
        // Return the URL without a `fileExists` check: this is called
        // synchronously for every visible row on the main thread, and for a
        // network-mounted folder that stat is a per-row round-trip to the server
        // that stalls scrolling. Callers that actually open the file handle a
        // missing path gracefully (artwork/metadata simply don't load).
        return url(forPath: path)
    }
}

/// 외장하드·폴더의 곡 목록(폴더 → 곡). 처음 쓸 때 디스크에서 읽는다.
actor AudioIndexStore {
    private let fileURL: URL
    private var loaded: [String: [FileItem]]?

    init(sourceID: String) {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        fileURL = base.appendingPathComponent("LocalIndex", isDirectory: true).appendingPathComponent("\(sourceID).json")
    }

    func entries() -> [String: [FileItem]] {
        if let loaded { return loaded }
        let read = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: [FileItem]].self, from: $0) } ?? [:]
        loaded = read
        return read
    }

    func replace(_ entries: [String: [FileItem]]) {
        loaded = entries
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

extension Array where Element == FileItem {
    /// Directories first, then files, each alphabetically (case-insensitive).
    func sortedForBrowsing() -> [FileItem] {
        sorted { lhs, rhs in
            if (lhs.kind == .directory) != (rhs.kind == .directory) {
                return lhs.kind == .directory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}
