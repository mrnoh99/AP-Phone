import AVFoundation
import CryptoKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Resolves and caches album artwork through three layers, in order:
/// 1. artwork embedded in the audio file's metadata,
/// 2. a cover image sitting next to the file (cover.jpg / folder.jpg / …),
/// 3. an online lookup against the iTunes Search API.
///
/// Images are cached in memory and on disk (keyed by album, or by file when the
/// album is unknown) so each cover is fetched at most once.
/// What happened to the folder's `cover.jpg` when a cover was set.
enum FolderWrite { case notShare, saved, notSaved }

@MainActor
final class ArtworkStore: ObservableObject {
    /// Bumped whenever a new image lands in the cache, so observing views re-read.
    @Published private(set) var generation = 0

    /// Decoded covers, within `memoryLimit` bytes; the least recently shown go first and
    /// are read back from disk when shown again.
    private var memory = LRUCache<String, UIImage>(costLimit: ArtworkStore.memoryLimit)
    private static let memoryLimit = 64 << 20
    /// Covers dropped from memory that are still on disk.
    private var evicted: Set<String> = []
    private var memoryWarning: NSObjectProtocol?
    private var inFlight: Set<String> = []
    /// Keys with no cover found, and until when not to look again: a genuine "no art" is
    /// retried after an hour, a network failure after a minute (so it isn't stuck until restart).
    private var missing: [String: Date] = [:]
    private static let missingTTL: TimeInterval = 3600
    private static let transientTTL: TimeInterval = 60
    /// Cover image per share folder (nil = no image there), shared by every track in it.
    private var folderCovers: [String: (data: Data?, expires: Date)] = [:]

    private func isMissing(_ key: String) -> Bool {
        guard let until = missing[key] else { return false }
        if until > Date() { return true }
        missing[key] = nil
        return false
    }
    private let diskDir: URL
    private let session = URLSession(configuration: .default)

    init() {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        diskDir = base.appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
        #if canImport(UIKit)
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropMemoryCache() }
        }
        #endif
    }

    /// Frees the decoded covers when the system is short of memory; they come back from disk.
    private func dropMemoryCache() {
        DiagnosticsLog.log("artwork", "memory warning: dropping \(memory.count) cached covers")
        evicted.formUnion(memoryKeys)
        memoryKeys.removeAll()
        memory.removeAll()
        generation &+= 1
    }
    /// The keys in `memory`, so a memory warning knows which covers are still on disk.
    private var memoryKeys: Set<String> = []

    // MARK: - Keys

    /// Album-based key (shared by every track on the album), falling back to the
    /// track's own id when no album tag is present.
    static func key(for track: Track) -> String {
        if let album = track.album, !album.isEmpty {
            return "alb:\((track.artist ?? "").lowercased())\u{1}\(album.lowercased())"
        }
        return "file:\(track.id)"
    }

    // MARK: - Read (only the cache itself changes)

    func image(for track: Track) -> UIImage? { cachedImage(Self.key(for: track)) }

    /// The cover for `key` from memory, or from disk when it was dropped from memory.
    /// (A disk read here doesn't announce a change: the caller is already showing it.)
    private func cachedImage(_ key: String) -> UIImage? {
        if let image = memory.value(for: key) { return image }
        guard evicted.contains(key), let disk = loadDisk(key) else { return nil }
        store(key, disk)
        return disk
    }

    /// A downscaled JPEG of the track's artwork, for sending to remotes.
    func jpeg(for track: Track, maxDimension: CGFloat = 256, quality: CGFloat = 0.7) -> Data? {
        guard let image = cachedImage(Self.key(for: track)) else { return nil }
        return image.fwDownscaled(to: maxDimension).jpegData(compressionQuality: quality)
    }

    // MARK: - Resolve for the playing track (we hold a real local file URL)

    func resolve(track: Track, fileURL: URL, folderURL: URL?) {
        let key = Self.key(for: track)
        if let forced = forcedImage(for: track) { if cachedImage(key) !== forced { cache(key, forced) }; return }
        guard !memory.contains(key), !inFlight.contains(key) else { return }
        if let disk = loadDisk(key) { cache(key, disk); return }
        inFlight.insert(key)
        let allowOnline = true
        Task { [session] in
            var data = await AlbumArtwork.embedded(from: fileURL)
            if data == nil, let folderURL { data = await AlbumArtwork.sidecarDeep(in: folderURL) }
            if data == nil, allowOnline {
                // Primary online source: Apple Music Catalog (MusicKit)…
                data = await MusicKitCatalog.artwork(
                    artist: track.artist, album: track.album, maxDimension: 600, session: session)
                // …with iTunes Search as the backup when MusicKit has nothing.
                if data == nil {
                    data = await AlbumArtwork.online(artist: track.artist, album: track.album, session: session)
                }
            }
            self.finish(key: key, data: data, maxDimension: 600)
        }
    }

    /// Best-effort artwork for a list row: embedded or sidecar from a directly
    /// readable (local) file. Skips the network to keep browsing cheap.
    func resolveLocalThumbnail(track: Track, directURL: URL?) {
        let key = Self.key(for: track)
        guard !memory.contains(key), !inFlight.contains(key), !isMissing(key) else { return }
        if let disk = loadDisk(key) { cache(key, disk); return }
        guard let directURL else { return }
        inFlight.insert(key)
        Task {
            var data = await AlbumArtwork.embedded(from: directURL)
            if data == nil { data = await AlbumArtwork.sidecarDeep(in: directURL.deletingLastPathComponent()) }
            self.finish(key: key, data: data, maxDimension: 300)
        }
    }

    /// A small JPEG cover for a list row, for sending to a remote: from the cache, else the
    /// file's embedded picture or a cover image beside it. A local file is read directly; a
    /// file on a share (`remote`) is read with a few ranged reads and one cover image per
    /// folder. No online lookup here, to keep browsing cheap.
    func thumbnailJPEG(track: Track, directURL: URL?, remote: ArtworkReadingSource? = nil,
                       maxDimension: CGFloat = 96) async -> Data? {
        let key = Self.key(for: track)
        if let forced = forcedImage(for: track) {
            if cachedImage(key) !== forced { cache(key, forced) }
            return forced.fwDownscaled(to: maxDimension).jpegData(compressionQuality: 0.6)
        }
        if cachedImage(key) == nil, let disk = loadDisk(key) { cache(key, disk) }
        if cachedImage(key) == nil {
            guard !isMissing(key), !inFlight.contains(key) else { return nil }
            if let directURL {
                inFlight.insert(key)
                var data = await AlbumArtwork.embedded(from: directURL)
                if data == nil { data = await AlbumArtwork.sidecarDeep(in: directURL.deletingLastPathComponent()) }
                finish(key: key, data: data, maxDimension: 300)
            } else if let remote {
                inFlight.insert(key)
                do {
                    var data = try await AlbumArtwork.embeddedRemote(path: track.path, source: remote)
                    if data == nil {
                        data = try await folderCover(source: remote, sourceID: track.sourceID,
                                                     folder: (track.path as NSString).deletingLastPathComponent)
                    }
                    finish(key: key, data: data, maxDimension: 300)
                } catch {
                    finish(key: key, data: nil, maxDimension: 300, transientFailure: true)
                }
            } else {
                return nil
            }
        }
        return cachedImage(key)?.fwDownscaled(to: maxDimension).jpegData(compressionQuality: 0.6)
    }

    /// The best cover image in a share folder, looked up once and remembered. Throws on a
    /// network error (nothing is remembered then); nil means the folder has no cover image.
    private func folderCover(source: ArtworkReadingSource, sourceID: String, folder: String) async throws -> Data? {
        let cacheKey = sourceID + "::" + folder
        if let hit = folderCovers[cacheKey], hit.expires > Date() { return hit.data }
        var data: Data?
        if let path = try await AlbumArtwork.findCover(
            in: folder,
            images: { try await source.folderImages(path: $0) },
            subdirs: { try await source.folderSubdirs(path: $0) }) {
            data = try await source.readSmallFile(path: path)
        }
        if folderCovers.count > 40 { folderCovers.removeAll() }
        folderCovers[cacheKey] = (data, Date().addingTimeInterval(Self.missingTTL))
        return data
    }

    /// Folders where this app saved a `cover.jpg` (kept so they can be told apart later).
    static let autoCoverKey = "apphone.autoCoverFolders"
    static func recordAutoCover(_ folderKey: String) {
        var list = UserDefaults.standard.stringArray(forKey: autoCoverKey) ?? []
        if !list.contains(folderKey) { list.append(folderKey) }
        UserDefaults.standard.set(list, forKey: autoCoverKey)
    }

    /// A 600 px cover from the online sources by album name (marked JPEG for writing to a share,
    /// plus a small preview), or nil when nothing matches.
    /// 폴더 이름으로 찾는다: "CD1" 같은 폴더는 위 폴더 이름을, "아티스트 - 앨범" 은 둘로 나눠 쓴다(`AlbumMatch.query`).
    func onlineCover(folder: String) async -> (full: Data, preview: Data)? {
        let q = AlbumMatch.query(forFolder: folder)
        var data = await MusicKitCatalog.artwork(artist: q.artist, album: q.album, maxDimension: 600, session: session)
        if data == nil { data = await AlbumArtwork.online(artist: q.artist, album: q.album, session: session) }
        guard let data, let image = UIImage(data: data) else { return nil }
        let scaled = image.fwDownscaled(to: 600)
        guard let full = scaled.jpegData(compressionQuality: 0.9),
              let preview = image.fwDownscaled(to: 96).jpegData(compressionQuality: 0.6) else { return nil }
        return (AppCoverMarker.marked(full), preview)
    }

    /// Uses a chosen image as the file's cover. On a share it is also written as the folder's
    /// `cover.jpg` when the folder has no image of the user's own. Returns the preview JPEG.
    func setCover(track: Track, jpeg: Data, remote: ArtworkReadingSource?, writeFolder: Bool = true) async -> (preview: Data, write: FolderWrite)? {
        guard let image = UIImage(data: jpeg) else { return nil }
        forget(track: track)
        let key = Self.key(for: track)
        let scaled = image.fwDownscaled(to: 600)
        cache(key, scaled)
        storeDisk(key, scaled)
        var write = FolderWrite.notShare
        if writeFolder, let remote, let full = scaled.jpegData(compressionQuality: 0.9).map(AppCoverMarker.marked) {
            let folder = (track.path as NSString).deletingLastPathComponent
            if await remote.saveFolderCover(folder: folder, data: full) {
                didSaveFolderCover(sourceID: track.sourceID, folder: folder, jpeg: full)
                write = .saved
            } else {
                write = .notSaved
            }
        }
        guard let preview = scaled.fwDownscaled(to: 96).jpegData(compressionQuality: 0.6) else { return nil }
        return (preview, write)
    }

    // MARK: Folder cover forced onto every file under a folder

    private static let forcedListKey = "apphone.forcedCoverFolders"
    private var forcedKeys: Set<String> = Set(UserDefaults.standard.stringArray(forKey: ArtworkStore.forcedListKey) ?? [])
    private var forcedImages: [String: UIImage] = [:]

    private func forcedFileURL(_ folderKey: String) -> URL {
        let digest = SHA256.hash(data: Data(folderKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return diskDir.appendingPathComponent("forced-\(digest).jpg")
    }

    /// The cover forced on this folder (and everything under it), from the nearest folder that has one.
    func forcedImage(for track: Track) -> UIImage? {
        guard !forcedKeys.isEmpty else { return nil }
        var folder = (track.path as NSString).deletingLastPathComponent
        while true {
            let key = track.sourceID + "::" + folder
            if forcedKeys.contains(key) {
                if let image = forcedImages[key] { return image }
                if let data = try? Data(contentsOf: forcedFileURL(key)), let image = UIImage(data: data) {
                    forcedImages[key] = image
                    return image
                }
            }
            if folder.isEmpty { return nil }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    /// Forces `data` as the cover of every file under `folder`; shown instead of a file's own art.
    func setForcedFolderCover(sourceID: String, folder: String, data: Data) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        let scaled = image.fwDownscaled(to: 600)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.9) else { return false }
        let key = sourceID + "::" + folder
        guard (try? jpeg.write(to: forcedFileURL(key), options: .atomic)) != nil else { return false }
        forcedKeys.insert(key)
        forcedImages[key] = scaled
        UserDefaults.standard.set(Array(forcedKeys), forKey: Self.forcedListKey)
        generation &+= 1
        return true
    }

    func removeForcedFolderCover(sourceID: String, folder: String) {
        let key = sourceID + "::" + folder
        guard forcedKeys.remove(key) != nil else { return }
        forcedImages[key] = nil
        try? FileManager.default.removeItem(at: forcedFileURL(key))
        UserDefaults.standard.set(Array(forcedKeys), forKey: Self.forcedListKey)
        generation &+= 1
    }

    /// A small JPEG of the forced cover for this track (nil when none is forced).
    func forcedPreviewJPEG(for track: Track) -> Data? {
        forcedImage(for: track)?.fwDownscaled(to: 96).jpegData(compressionQuality: 0.6)
    }

    /// Removes a file's cover: the cached image, and the folder's `cover.jpg` when this app wrote it
    /// (a user's own image is never deleted). The track is left without a cover for an hour.
    /// Returns whether a `cover.jpg` was deleted from the share.
    @discardableResult
    func removeCover(track: Track, remote: ArtworkReadingSource?) async -> Bool {
        let folder = (track.path as NSString).deletingLastPathComponent
        var deleted = false
        if let remote { deleted = await remote.removeAppFolderCover(folder: folder) }
        forget(track: track)
        missing[Self.key(for: track)] = Date().addingTimeInterval(Self.missingTTL)
        if deleted {
            let id = track.sourceID + "::" + folder
            let list = (UserDefaults.standard.stringArray(forKey: Self.autoCoverKey) ?? []).filter { $0 != id }
            UserDefaults.standard.set(list, forKey: Self.autoCoverKey)
        }
        return deleted
    }

    /// A found image as a 600 px marked JPEG for writing to a share, plus a small preview.
    func prepareCover(data: Data) -> (full: Data, preview: Data)? {
        guard let image = UIImage(data: data),
              let full = image.fwDownscaled(to: 600).jpegData(compressionQuality: 0.9),
              let preview = image.fwDownscaled(to: 96).jpegData(compressionQuality: 0.6) else { return nil }
        return (AppCoverMarker.marked(full), preview)
    }

    /// Remembers that `jpeg` was written as the folder's cover (so its tracks show it at once).
    func didSaveFolderCover(sourceID: String, folder: String, jpeg: Data) {
        folderCovers[sourceID + "::" + folder] = (jpeg, Date().addingTimeInterval(Self.missingTTL))
        Self.recordAutoCover(sourceID + "::" + folder)
    }

    /// Forgets what is cached or remembered as missing for this track's cover (and its folder's),
    /// so the next lookup starts over — the manual "find the cover again".
    func forget(track: Track) {
        let key = Self.key(for: track)
        missing[key] = nil
        inFlight.remove(key)
        memory.remove(key)
        memoryKeys.remove(key)
        evicted.remove(key)
        try? FileManager.default.removeItem(at: diskURL(key))
        folderCovers[track.sourceID + "::" + (track.path as NSString).deletingLastPathComponent] = nil
        generation &+= 1
    }

    /// Looks the cover up again including the online sources, for a manual refresh. A cover
    /// found online for a file on a share is also saved there as `cover.jpg` (only when the
    /// folder has no image yet), so it shows up on every device and player.
    func refreshJPEG(track: Track, directURL: URL?, remote: ArtworkReadingSource?,
                     maxDimension: CGFloat = 96) async -> (jpeg: Data, write: FolderWrite)? {
        forget(track: track)
        if let jpeg = await thumbnailJPEG(track: track, directURL: directURL, remote: remote, maxDimension: maxDimension) {
            return (jpeg, .notShare)
        }
        // Remote tracks carry no tags: search by the folder name ("Artist - Album", "CD1" → 위 폴더) instead.
        let folder = (track.path as NSString).deletingLastPathComponent
        let folderName = (folder as NSString).lastPathComponent
        let fromFolder = AlbumMatch.query(forFolder: folder)
        let album = track.album ?? (folderName.isEmpty ? track.title : fromFolder.album)
        let artist = track.artist ?? (track.album == nil ? fromFolder.artist : nil)
        let key = Self.key(for: track)
        inFlight.insert(key)
        var data = await MusicKitCatalog.artwork(artist: artist, album: album, maxDimension: 600, session: session)
        if data == nil { data = await AlbumArtwork.online(artist: artist, album: album, session: session) }
        finish(key: key, data: data, maxDimension: 600)
        guard let image = cachedImage(key) else { return nil }
        var write = FolderWrite.notShare
        if let remote, directURL == nil, !folderName.isEmpty,
           let jpeg = image.jpegData(compressionQuality: 0.9).map(AppCoverMarker.marked) {
            if await remote.saveFolderCover(folder: folder, data: jpeg) {
                folderCovers[track.sourceID + "::" + folder] = (jpeg, Date().addingTimeInterval(Self.missingTTL))
                Self.recordAutoCover(track.sourceID + "::" + folder)
                write = .saved
            } else {
                write = .notSaved
            }
        }
        guard let out = image.fwDownscaled(to: maxDimension).jpegData(compressionQuality: 0.6) else { return nil }
        return (out, write)
    }

    /// Online-only artwork (MusicKit → iTunes) from the track's artist/album,
    /// for sources whose file must not be read here — e.g. an audio CD that's
    /// streaming, where a second reader on the disc would disturb playback.
    func resolveOnline(track: Track) {
        let key = Self.key(for: track)
        guard !memory.contains(key), !inFlight.contains(key) else { return }
        if let disk = loadDisk(key) { cache(key, disk); return }
        guard track.artist != nil || track.album != nil else { return }
        inFlight.insert(key)
        Task { [session] in
            var data = await MusicKitCatalog.artwork(
                artist: track.artist, album: track.album, maxDimension: 600, session: session)
            if data == nil {
                data = await AlbumArtwork.online(artist: track.artist, album: track.album, session: session)
            }
            self.finish(key: key, data: data, maxDimension: 600)
        }
    }

    /// Whether this track's cover is already in memory or on disk (so no lookup is needed).
    func hasCachedImage(for track: Track) -> Bool {
        let key = Self.key(for: track)
        return memory.contains(key) || FileManager.default.fileExists(atPath: diskURL(key).path)
    }

    /// Artwork for a track streamed from a share (no local file to read): the cover
    /// embedded in the file when the stream gave one, otherwise the online lookup.
    func resolveStreamed(track: Track, embedded: Data?) {
        let key = Self.key(for: track)
        if let forced = forcedImage(for: track) { if cachedImage(key) !== forced { cache(key, forced) }; return }
        guard !memory.contains(key), !inFlight.contains(key) else { return }
        if let disk = loadDisk(key) { cache(key, disk); return }
        if let embedded {
            inFlight.insert(key)
            finish(key: key, data: embedded, maxDimension: 600)
            if memory.contains(key) { return }
        }
        resolveOnline(track: track)
    }

    private func finish(key: String, data: Data?, maxDimension: CGFloat, transientFailure: Bool = false) {
        inFlight.remove(key)
        guard let data, let image = UIImage(data: data) else {
            missing[key] = Date().addingTimeInterval(transientFailure ? Self.transientTTL : Self.missingTTL)
            return
        }
        missing[key] = nil
        let scaled = image.fwDownscaled(to: maxDimension)
        cache(key, scaled)
        storeDisk(key, scaled)
    }

    private func cache(_ key: String, _ image: UIImage) {
        store(key, image)
        generation &+= 1
    }

    private func store(_ key: String, _ image: UIImage) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        let dropped = memory.set(image, cost: Int(pixels) * 4, for: key)
        memoryKeys.insert(key)
        evicted.remove(key)
        for old in dropped {
            memoryKeys.remove(old)
            evicted.insert(old)
        }
    }

    // MARK: - Disk cache

    private func diskURL(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return diskDir.appendingPathComponent("\(digest).jpg")
    }

    private func loadDisk(_ key: String) -> UIImage? {
        guard let data = try? Data(contentsOf: diskURL(key)) else { return nil }
        return UIImage(data: data)
    }

    private func storeDisk(_ key: String, _ image: UIImage) {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return }
        try? data.write(to: diskURL(key), options: .atomic)
    }
}

// MARK: - Layered resolver

enum AlbumArtwork {
    /// Artwork embedded in the file's common metadata (ID3 APIC, MP4 covr,
    /// FLAC/Vorbis picture). Read via AVFoundation.
    static func embedded(from url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        if let items = try? await asset.load(.commonMetadata) {
            for item in items where item.commonKey == .commonKeyArtwork {
                if let data = try? await item.load(.dataValue) { return data }
            }
        }
        // AVFoundation doesn't surface FLAC's embedded picture, so parse it directly.
        if url.pathExtension.lowercased() == "flac" {
            return flacPicture(from: url)
        }
        return nil
    }

    /// Extracts the image from a FLAC `METADATA_BLOCK_PICTURE`. Reads only the
    /// metadata header region (the picture block sits before the audio frames).
    static func flacPicture(from url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic == Data("fLaC".utf8) else { return nil }
        while true {
            guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return nil }
            let h = [UInt8](header)
            let isLast = (h[0] & 0x80) != 0
            let type = h[0] & 0x7F
            let length = (Int(h[1]) << 16) | (Int(h[2]) << 8) | Int(h[3])
            if type == 6 {   // PICTURE
                guard let block = try? handle.read(upToCount: length), block.count == length else { return nil }
                return parseFlacPicture(block)
            }
            guard (try? handle.seek(toOffset: handle.offsetInFile + UInt64(length))) != nil else { return nil }
            if isLast { break }
        }
        return nil
    }

    static func parseFlacPicture(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        var i = 0
        func u32() -> Int? {
            guard i + 4 <= bytes.count else { return nil }
            let v = (Int(bytes[i]) << 24) | (Int(bytes[i + 1]) << 16) | (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
            i += 4
            return v
        }
        guard u32() != nil,                       // picture type
              let mimeLen = u32() else { return nil }
        i += mimeLen
        guard let descLen = u32() else { return nil }
        i += descLen
        guard u32() != nil, u32() != nil, u32() != nil, u32() != nil,   // width, height, depth, colors
              let dataLen = u32(), i + dataLen <= bytes.count else { return nil }
        return Data(bytes[i..<(i + dataLen)])
    }

    private static let coverWords = ["cover", "folder", "front", "album"]
    private static let skipWords = ["back", "booklet", "inlay", "disc", "cd"]

    /// Which image to use as the album cover among a folder's images (name, size): the largest
    /// one whose name looks like a cover (cover/folder/front/album), else the largest of the
    /// rest. Back covers, booklets and disc scans only count when nothing else is there.
    static func pickCover(_ images: [(name: String, size: Int64)]) -> Int? {
        let usable = images.indices.filter { images[$0].size <= 20 << 20 }
        func lower(_ i: Int) -> String { images[i].name.lowercased() }
        func largest(_ list: [Int]) -> Int? { list.max { images[$0].size < images[$1].size } }
        let named = usable.filter { i in coverWords.contains { lower(i).contains($0) } }
        if let best = largest(named.filter { i in !skipWords.contains { lower(i).contains($0) } }) { return best }
        let plain = usable.filter { i in !skipWords.contains { lower(i).contains($0) } }
        return largest(plain) ?? largest(named) ?? largest(usable)
    }

    private static let artFolderWords = ["scan", "artwork", "art", "cover", "image", "booklet", "jacket", "picture", "photo",
                                         "스캔", "표지", "커버", "앨범아트", "이미지", "사진", "자켓", "북클릿"]
    private static let discPrefixes = ["cd", "disc", "disk", "dvd", "sacd", "디스크", "디스"]

    /// "CD1", "Disc 2", "Disk-3 …": a folder that only holds one disc of an album.
    static func isDiscFolder(_ name: String) -> Bool {
        let n = name.lowercased()
        for p in discPrefixes where n.hasPrefix(p) {
            guard let next = n.dropFirst(p.count).first else { return true }
            if next.isNumber || " -_.".contains(next) { return true }
        }
        return false
    }

    /// "Scans", "Artwork", "Covers"…: a folder that likely holds the album's pictures.
    static func isArtFolder(_ name: String) -> Bool {
        let n = name.lowercased()
        return artFolderWords.contains { n.contains($0) }
    }

    /// Finds the cover image for the music in `folder`, in this order: images in the folder; images in
    /// its picture folders (Scans, Artwork…); for a disc folder (CD1, Disc 2…) the same two places in
    /// the album folder above it. Returns the image's path, or nil. `images` lists a folder's image
    /// files, `subdirs` its folder names.
    static func findCover(
        in folder: String,
        images: (String) async throws -> [(path: String, name: String, size: Int64)],
        subdirs: (String) async throws -> [String]
    ) async throws -> String? {
        func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : a + "/" + b }
        func best(_ list: [(path: String, name: String, size: Int64)]) -> String? {
            pickCover(list.map { ($0.name, $0.size) }).map { list[$0].path }
        }
        func isBooklet(_ name: String) -> Bool {
            let n = name.lowercased()
            return n.contains("booklet") || n.contains("북클릿")
        }
        /// In a booklet folder the cover is the first page: a cover-like name if any, else the first by name.
        func bookletCover(_ list: [(path: String, name: String, size: Int64)]) -> String? {
            let named = list.filter { f in coverWords.contains { f.name.lowercased().contains($0) } }
            if let p = best(named) { return p }
            return list.min { $0.name.localizedStandardCompare($1.name) == .orderedAscending }?.path
        }
        func lookIn(_ dir: String) async throws -> String? {
            if let p = best(try await images(dir)) { return p }
            // 그림 폴더(Scans, Artwork…)를 먼저, 그래도 없으면 booklet 폴더
            let subs = try await subdirs(dir).filter { isArtFolder($0) }
            for sub in subs where !isBooklet(sub) {
                if let p = best(try await images(join(dir, sub))) { return p }
            }
            for sub in subs where isBooklet(sub) {
                if let p = bookletCover(try await images(join(dir, sub))) { return p }
            }
            return nil
        }
        if let p = try await lookIn(folder) { return p }
        let parent = (folder as NSString).deletingLastPathComponent
        if !parent.isEmpty, isDiscFolder((folder as NSString).lastPathComponent) {
            return try await lookIn(parent)
        }
        return nil
    }

    /// `sidecar(in:)`, then the nested places `findCover` knows (picture folders, the album folder of a disc folder).
    static func sidecarDeep(in folder: URL) async -> Data? {
        if let data = sidecar(in: folder) { return data }
        let exts: Set<String> = ["jpg", "jpeg", "png"]
        let found = try? await findCover(
            in: folder.path,
            images: { dir in
                let urls = (try? FileManager.default.contentsOfDirectory(
                    at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.fileSizeKey],
                    options: [.skipsHiddenFiles])) ?? []
                return urls.filter { exts.contains($0.pathExtension.lowercased()) }.map {
                    ($0.path, $0.lastPathComponent,
                     Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0))
                }
            },
            subdirs: { dir in
                let urls = (try? FileManager.default.contentsOfDirectory(
                    at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles])) ?? []
                return urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
                    .map(\.lastPathComponent)
            })
        guard let path = found else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// A cover image file living in the same folder as the track: the usual names first,
    /// otherwise the best-looking image in the folder.
    static func sidecar(in folder: URL) -> Data? {
        let names = ["cover", "folder", "front", "album", "Cover", "Folder", "AlbumArt", "albumart"]
        let exts = ["jpg", "jpeg", "png"]
        for name in names {
            for ext in exts {
                let url = folder.appendingPathComponent("\(name).\(ext)")
                if let data = try? Data(contentsOf: url) { return data }
            }
        }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return nil }
        let images = urls.filter { exts.contains($0.pathExtension.lowercased()) }
        let sized = images.map { ($0.lastPathComponent, Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)) }
        guard let index = pickCover(sized) else { return nil }
        return try? Data(contentsOf: images[index])
    }

    // MARK: Embedded art of a file on a share (ranged reads, no download)

    private static func readFully(_ source: ArtworkReadingSource, path: String, offset: UInt64, length: Int) async throws -> Data {
        var out = Data()
        while out.count < length {
            let part = try await source.readArtworkBytes(path: path, offset: offset + UInt64(out.count), length: length - out.count)
            if part.isEmpty { break }
            out.append(part)
        }
        return out
    }

    /// The picture embedded in a file on a share: ID3 (mp3), FLAC, others via a header copy.
    /// nil = the file has none; throws when the share can't be read.
    static func embeddedRemote(path: String, source: ArtworkReadingSource) async throws -> Data? {
        if SACDVirtualPath.split(path) != nil { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        let head = try await readFully(source, path: path, offset: 0, length: 10)
        let h = [UInt8](head)
        if h.count == 10, Array(h[0..<3]) == [0x49, 0x44, 0x33] {                 // "ID3"
            let size = (Int(h[6]) << 21) | (Int(h[7]) << 14) | (Int(h[8]) << 7) | Int(h[9])
            guard size > 0, size <= 12 << 20 else { return nil }
            let tag = try await readFully(source, path: path, offset: 0, length: size + 10)
            return id3Picture(tag)
        }
        if h.count >= 4, Array(h[0..<4]) == Array("fLaC".utf8) {
            var offset: UInt64 = 4
            for _ in 0..<64 {
                let bh = [UInt8](try await readFully(source, path: path, offset: offset, length: 4))
                guard bh.count == 4 else { return nil }
                let isLast = (bh[0] & 0x80) != 0
                let type = bh[0] & 0x7F
                let length = (Int(bh[1]) << 16) | (Int(bh[2]) << 8) | Int(bh[3])
                if type == 6 {
                    guard length <= 12 << 20 else { return nil }
                    let block = try await readFully(source, path: path, offset: offset + 4, length: length)
                    return block.count == length ? parseFlacPicture(block) : nil
                }
                if isLast { return nil }
                offset += 4 + UInt64(length)
            }
            return nil
        }
        // Other containers (m4a …): AVFoundation on a copy of the start of the file.
        guard ["m4a", "m4b", "mp4", "aac", "alac"].contains(ext) else { return nil }
        let chunk = try await readFully(source, path: path, offset: 0, length: 4 << 20)
        guard !chunk.isEmpty else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("art-\(UUID().uuidString).\(ext)")
        guard (try? chunk.write(to: tmp)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: tmp) }
        return await embedded(from: tmp)
    }

    /// The first attached picture (APIC) of an ID3v2.3/2.4 tag.
    static func id3Picture(_ tag: Data) -> Data? {
        let b = [UInt8](tag)
        guard b.count > 10, Array(b[0..<3]) == [0x49, 0x44, 0x33], b[3] == 3 || b[3] == 4 else { return nil }
        let v4 = b[3] == 4
        var pos = 10
        if b[5] & 0x40 != 0, b.count >= 14 {                                   // extended header
            let n = (Int(b[10]) << 24) | (Int(b[11]) << 16) | (Int(b[12]) << 8) | Int(b[13])
            let synch = (Int(b[10]) << 21) | (Int(b[11]) << 14) | (Int(b[12]) << 7) | Int(b[13])
            pos += v4 ? synch : n + 4
        }
        while pos + 10 <= b.count, b[pos] != 0 {
            let id = String(decoding: b[pos..<pos + 4], as: UTF8.self)
            let size = v4
                ? (Int(b[pos + 4]) << 21) | (Int(b[pos + 5]) << 14) | (Int(b[pos + 6]) << 7) | Int(b[pos + 7])
                : (Int(b[pos + 4]) << 24) | (Int(b[pos + 5]) << 16) | (Int(b[pos + 6]) << 8) | Int(b[pos + 7])
            guard size > 0, pos + 10 + size <= b.count else { return nil }
            if id == "APIC" {
                let body = Array(b[(pos + 10)..<(pos + 10 + size)])
                guard body.count > 4 else { return nil }
                let enc = body[0]
                var i = 1
                while i < body.count, body[i] != 0 { i += 1 }                   // MIME
                i += 2                                                          // NUL + picture type
                if enc == 1 || enc == 2 {                                       // UTF-16 description
                    while i + 1 < body.count, !(body[i] == 0 && body[i + 1] == 0) { i += 2 }
                    i += 2
                } else {
                    while i < body.count, body[i] != 0 { i += 1 }
                    i += 1
                }
                return i < body.count ? Data(body[i...]) : nil
            }
            pos += 10 + size
        }
        return nil
    }

    /// iTunes Search API lookup by album (+ artist). Free, no key required.
    static func online(artist: String?, album: String?, session: URLSession) async -> Data? {
        guard let album, !album.isEmpty else { return nil }
        var term = album
        if let artist, !artist.isEmpty { term += " " + artist }
        guard let url = ITunesSearch.albumSearchURL(term: term, limit: 10) else { return nil }
        guard let (data, _) = try? await session.data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]]
        else { return nil }
        // 첫 결과를 그대로 쓰지 않는다: 제목·아티스트가 맞는 앨범만(없으면 틀린 그림 대신 그림 없이 둔다)
        guard let match = ITunesSearch.bestAlbum(results, album: album, artist: artist),
              var artStr = match["artworkUrl100"] as? String else {
            DiagnosticsLog.log("catalog", "iTunes cover: no matching album for \"\(term)\" (\(results.count) results)")
            return nil
        }
        // Ask iTunes for a larger render than the 100×100 thumbnail it returns.
        artStr = artStr.replacingOccurrences(of: "100x100bb", with: "600x600bb")
        guard let artURL = URL(string: artStr),
              let (imageData, _) = try? await session.data(from: artURL) else { return nil }
        return imageData
    }
}

/// A small album-art thumbnail for list rows. Falls back to a music-note glyph,
/// and shows a now-playing badge for the current track. Triggers a best-effort
/// local artwork fetch when it appears.
struct ArtworkThumbnail: View {
    @EnvironmentObject private var artwork: ArtworkStore
    let track: Track
    let directURL: URL?
    var isCurrent: Bool = false
    var size: CGFloat = 38

    var body: some View {
        ZStack {
            if let image = artwork.image(for: track) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.12))
            }
            if isCurrent {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(.black.opacity(0.45), in: Circle())
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .task(id: directURL?.path) {
            artwork.resolveLocalThumbnail(track: track, directURL: directURL)
        }
    }
}

extension UIImage {
    /// Returns a copy whose longest side is at most `maxDimension` points.
    func fwDownscaled(to maxDimension: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return self }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in draw(in: CGRect(origin: .zero, size: newSize)) }
    }
}
