import Foundation
import RemoteKit

/// 리모트 역할에서 본체를 거치지 않고 같은 NAS(SMB) 서버를 이 기기가 직접 읽게 하는 어댑터.
/// 서버 정보는 iCloud 로 맞춰지므로 sourceID 와 경로가 본체와 같다. 재생은 여전히 본체가 한다.
@MainActor
final class DirectBrowseAdapter: DirectBrowsing {
    private let registry: SourceRegistry
    private let artwork: ArtworkStore

    init(registry: SourceRegistry, artwork: ArtworkStore) {
        self.registry = registry
        self.artwork = artwork
    }

    func canBrowse(sourceID: String) -> Bool {
        registry.source(for: sourceID)?.kind == .smb
    }

    func cachedEntries(sourceID: String, path: String) async -> [DirectEntry]? {
        guard let source = registry.source(for: sourceID) as? SMBFileSource,
              let items = await source.cachedItems(path: path) else { return nil }
        return Self.entries(items)
    }

    func freshEntries(sourceID: String, path: String) async -> [DirectEntry]? {
        guard let source = registry.source(for: sourceID),
              let items = try? await source.refresh(path: path) else { return nil }
        return Self.entries(items)
    }

    func wantsListingBundle(sourceID: String) async -> Bool {
        guard let source = registry.source(for: sourceID) as? SMBFileSource else { return false }
        let key = "apphone.listingBundleAt." + sourceID
        let last = UserDefaults.standard.double(forKey: key)
        let fresh = Date().timeIntervalSince1970 - last < 24 * 3600
        return await source.cachedFolderCount() < 30 || !fresh
    }

    func importListings(sourceID: String, folders: [String: [DirectEntry]], isLast: Bool) async {
        guard let source = registry.source(for: sourceID) as? SMBFileSource else { return }
        var mapped: [String: [FileItem]] = [:]
        for (path, entries) in folders {
            mapped[path] = entries.map {
                FileItem(path: $0.path, name: $0.name, kind: $0.isDirectory ? .directory : .audio, size: $0.size, modified: nil)
            }
        }
        await source.mergeCachedListings(mapped, persist: isLast)
        if isLast { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "apphone.listingBundleAt." + sourceID) }
    }

    func thumbnails(for tracks: [DirectTrackRef]) async -> [String: Data] {
        var out: [String: Data] = [:]
        for ref in tracks {
            if Task.isCancelled { break }
            guard let source = registry.source(for: ref.sourceID, path: ref.path) else { continue }
            let track = Track(sourceID: ref.sourceID, path: ref.path, title: ref.title)
            let direct = source.directURL(forPath: ref.path)
            let share = direct == nil ? source as? ArtworkReadingSource : nil
            guard let jpeg = await artwork.thumbnailJPEG(track: track, directURL: direct, remote: share) else { continue }
            out[ref.sourceID + "::" + ref.path] = jpeg
        }
        return out
    }

    private static func entries(_ items: [FileItem]) -> [DirectEntry] {
        items.compactMap { item in
            switch item.kind {
            case .directory: return DirectEntry(path: item.path, name: item.name, isDirectory: true, size: item.size)
            case .audio: return DirectEntry(path: item.path, name: item.name, isDirectory: false, size: item.size)
            case .other: return nil
            }
        }
    }
}

/// 리모트 역할의 가벼운 소스 보관함: 엔진(재생기) 없이 서버 목록만 갖는다.
/// iCloud 에서는 서버 정보만 맞추고 플레이리스트는 건드리지 않는다.
@MainActor
final class RemoteLite {
    static var shared: RemoteLite?
    let registry = SourceRegistry()
    let artwork = ArtworkStore()
    let cloud: CloudSync
    let adapter: DirectBrowseAdapter
    private var timer: Timer?

    private init() {
        cloud = CloudSync(registry: registry)
        adapter = DirectBrowseAdapter(registry: registry, artwork: artwork)
    }

    static func start() {
        guard shared == nil else { return }
        let lite = RemoteLite()
        shared = lite
        lite.registry.loadPersisted()
        lite.cloud.start()
        RemoteKitHooks.directBrowser = lite.adapter
        // iCloud 키체인 비밀번호가 뒤늦게 도착하면 다시 연결한다
        lite.timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in lite.registry.refreshSMBPasswords() }
        }
    }
}
