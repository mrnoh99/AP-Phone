import Foundation

/// Share-wide cover finder: lists the music folders of one SMB source that have no image,
/// looks each folder's cover up online (by folder name) and keeps the candidates in memory.
/// Only `apply` writes (`cover.jpg`, folder without image only). Runs while nothing is playing.
@MainActor
final class CoverScanner {
    private unowned let registry: SourceRegistry
    private unowned let artwork: ArtworkStore
    private unowned let player: AudioPlayer
    private var task: Task<Void, Never>?
    private var candidates: [String: Data] = [:]      // folder → marked JPEG to write

    init(registry: SourceRegistry, artwork: ArtworkStore, player: AudioPlayer) {
        self.registry = registry
        self.artwork = artwork
        self.player = player
    }

    func cancel() { task?.cancel(); task = nil }

    func start(sourceID: String, send: @escaping (CoverScanUpdate) -> Void) {
        cancel()
        candidates = [:]
        func update(_ phase: String, _ checked: Int, _ total: Int, _ added: [CoverCandidate] = [],
                    _ written: Int = 0, _ failed: Int = 0, _ message: String? = nil) {
            send(CoverScanUpdate(sourceID: sourceID, phase: phase, checked: checked, total: total,
                                 added: added, written: written, failed: failed, message: message))
        }
        guard let source = registry.source(for: sourceID), let reader = source as? ArtworkReadingSource else {
            update("failed", 0, 0, [], 0, 0, "SMB 서버가 아닙니다.")
            return
        }
        update("scanning", 0, 0)
        task = Task { [weak self] in
            guard let self else { return }
            guard let items = try? await source.audioItems(in: "", recursive: true) else {
                update("failed", 0, 0, [], 0, 0, "서버의 폴더 목록을 읽지 못했습니다.")
                return
            }
            let folders = Set(items.compactMap { item -> String? in
                SACDVirtualPath.split(item.path) == nil ? (item.path as NSString).deletingLastPathComponent : nil
            }).filter { !$0.isEmpty }.sorted()
            var checked = 0
            var pending: [CoverCandidate] = []
            var lastSent = Date.distantPast
            for folder in folders {
                if Task.isCancelled { update("done", checked, folders.count, pending, 0, 0, "중지했습니다."); return }
                await self.waitUntilNotPlaying()
                checked += 1
                guard let images = try? await reader.folderImages(path: folder), images.isEmpty else { continue }
                let name = (folder as NSString).lastPathComponent
                // 같은 앨범의 다른 폴더(Scans, Artwork, CD 폴더의 위 폴더)에 그림 파일이 있으면 그것을 먼저 쓴다
                var found: (full: Data, preview: Data)?
                if let path = try? await AlbumArtwork.findCover(
                    in: folder,
                    images: { try await reader.folderImages(path: $0) },
                    subdirs: { try await reader.folderSubdirs(path: $0) }),
                   let data = try? await reader.readSmallFile(path: path) {
                    found = self.artwork.prepareCover(data: data)
                }
                var searchedOnline = false
                if found == nil { found = await self.artwork.onlineCover(folder: folder); searchedOnline = true }
                if let found {
                    self.candidates[folder] = found.full
                    pending.append(CoverCandidate(folder: folder, name: name,
                                                  jpegBase64: found.preview.base64EncodedString()))
                }
                if searchedOnline { try? await Task.sleep(nanoseconds: 2_500_000_000) }      // 온라인 검색 속도 제한(분당 약 20회)
                if Date().timeIntervalSince(lastSent) > 1.5 {
                    update("scanning", checked, folders.count, pending)
                    pending = []; lastSent = Date()
                }
            }
            update("ready", checked, folders.count, pending)
        }
    }

    func apply(sourceID: String, folders: [String], send: @escaping (CoverScanUpdate) -> Void) {
        cancel()
        guard let reader = registry.source(for: sourceID) as? ArtworkReadingSource else { return }
        let total = folders.count
        func update(_ phase: String, _ written: Int, _ failed: Int) {
            send(CoverScanUpdate(sourceID: sourceID, phase: phase, checked: written + failed, total: total,
                                 added: [], written: written, failed: failed, message: nil))
        }
        update("writing", 0, 0)
        task = Task { [weak self] in
            guard let self else { return }
            var written = 0, failed = 0
            for folder in folders {
                if Task.isCancelled { break }
                await self.waitUntilNotPlaying()
                if let jpeg = self.candidates[folder], await reader.saveFolderCover(folder: folder, data: jpeg) {
                    written += 1
                    self.artwork.didSaveFolderCover(sourceID: sourceID, folder: folder, jpeg: jpeg)
                    self.candidates[folder] = nil
                } else {
                    failed += 1
                }
                update("writing", written, failed)
            }
            update("done", written, failed)
        }
    }

    private func waitUntilNotPlaying() async {
        while player.isPlaying, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
}
