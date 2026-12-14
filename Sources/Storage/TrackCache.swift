import Foundation
import CryptoKit

/// 네트워크(SMB)에서 받은 곡을 보관하는 디스크 캐시. 한 번 받은 곡은 다시 받지 않는다(느린 와이파이용).
/// - 용량 한도를 넘으면 가장 오래 쓰지 않은 곡부터 지운다(최근 몇 곡은 재생 중일 수 있어 남긴다).
/// - '미리 받아 두기'로 고정한 곡은 한도와 상관없이 남고, 직접 지울 때만 사라진다.
final class TrackCache: @unchecked Sendable {
    static let shared = TrackCache()
    static let limitKey = "apphone.trackCacheLimitMB"
    static let defaultLimitMB = 2048
    private static let pinName = ".pinned"
    private static let metaName = "meta.json"
    private static let keepNewest = 4

    private let root: URL
    private let lock = NSLock()

    init(root: URL? = nil) {
        let base = root ?? ((try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true))
                            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("TrackCache", isDirectory: true)
        self.root = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    /// 한도(바이트). 0 이면 캐시를 쓰지 않는다(고정한 곡은 예외).
    var limitBytes: Int64 {
        let mb = (UserDefaults.standard.object(forKey: Self.limitKey) as? Int) ?? Self.defaultLimitMB
        return Int64(max(0, mb)) * 1_048_576
    }

    private func folder(sourceID: String, path: String) -> URL {
        let digest = SHA256.hash(data: Data((sourceID + "\n" + path).utf8))
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(name, isDirectory: true)
    }

    private func fileName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "track" : name
    }

    /// 이미 받아 둔 곡이면 그 파일(쓴 시각을 갱신), 없으면 nil
    func lookup(sourceID: String, path: String) -> URL? {
        let dir = folder(sourceID: sourceID, path: path)
        let url = dir.appendingPathComponent(fileName(path))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        writeMetaIfMissing(dir: dir, sourceID: sourceID, path: path)
        return url
    }

    /// 다 받은 임시 파일을 캐시로 옮기고 새 위치를 돌려 준다(실패하거나 캐시를 안 쓰면 원래 파일 그대로).
    @discardableResult
    func adopt(_ file: URL, sourceID: String, path: String, pin: Bool) -> URL {
        guard limitBytes > 0 || pin else { return file }
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        let dir = folder(sourceID: sourceID, path: path)
        let dest = dir.appendingPathComponent(fileName(path))
        do {
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.moveItem(at: file, to: dest)
        } catch {
            return file
        }
        if pin { fm.createFile(atPath: dir.appendingPathComponent(Self.pinName).path, contents: Data()) }
        writeMetaIfMissing(dir: dir, sourceID: sourceID, path: path)
        TemporaryDownloads.remove(file)          // 비어 버린 임시 폴더 정리
        trimLocked()
        return dest
    }

    /// 이 캐시 안의 곡을 고정한다(한도로 지워지지 않게)
    func pin(_ url: URL, sourceID: String, path: String) {
        let dir = url.deletingLastPathComponent()
        guard dir.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        FileManager.default.createFile(atPath: dir.appendingPathComponent(Self.pinName).path, contents: Data())
        writeMetaIfMissing(dir: dir, sourceID: sourceID, path: path)
    }

    /// 목록에서 어떤 곡인지 알아볼 수 있게 서버와 경로를 곁에 적어 둔다.
    private struct Meta: Codable { var sourceID: String; var path: String }

    private func writeMetaIfMissing(dir: URL, sourceID: String, path: String) {
        let url = dir.appendingPathComponent(Self.metaName)
        guard !FileManager.default.fileExists(atPath: url.path),
              let data = try? JSONEncoder().encode(Meta(sourceID: sourceID, path: path)) else { return }
        try? data.write(to: url)
    }

    struct CachedItem {
        var id: String
        var sourceID: String?
        var path: String?
        var name: String
        var size: Int64
        var date: Date
        var pinned: Bool
    }

    /// 받아 둔 곡 전체(고정한 곡 포함). 이 기능이 생기기 전에 받은 곡은 서버·경로를 모르고 파일 이름만 나온다.
    func list() -> [CachedItem] {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        return entries().compactMap { e in
            let files = ((try? fm.contentsOfDirectory(at: e.dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent != Self.pinName && $0.lastPathComponent != Self.metaName }
            guard let file = files.first else { return nil }
            let meta = (try? Data(contentsOf: e.dir.appendingPathComponent(Self.metaName)))
                .flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
            return CachedItem(id: e.dir.lastPathComponent, sourceID: meta?.sourceID, path: meta?.path,
                              name: file.lastPathComponent, size: e.size, date: e.date, pinned: e.pinned)
        }
    }

    /// 목록의 id(폴더 이름)로 곡을 지운다
    func remove(ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        for id in ids where !id.isEmpty && !id.contains("/") && !id.contains("..") {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
        }
    }

    private struct Entry { var dir: URL; var size: Int64; var date: Date; var pinned: Bool }

    private func entries() -> [Entry] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) else { return [] }
        return dirs.compactMap { dir in
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
            var size: Int64 = 0
            var pinned = false
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
                if f.lastPathComponent == Self.pinName { pinned = true; continue }
                if f.lastPathComponent == Self.metaName { continue }
                size += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            let date = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return Entry(dir: dir, size: size, date: date, pinned: pinned)
        }
    }

    private func trimLocked() {
        let limit = limitBytes
        let unpinned = entries().filter { !$0.pinned }.sorted { $0.date > $1.date }   // 최근 것이 앞
        var total = unpinned.reduce(Int64(0)) { $0 + $1.size }
        var i = unpinned.count - 1
        while total > limit, i >= Self.keepNewest {
            try? FileManager.default.removeItem(at: unpinned[i].dir)
            total -= unpinned[i].size
            i -= 1
        }
    }

    /// 지금 쓰는 용량: 고정하지 않은 곡 / 고정한 곡
    func usage() -> (cached: Int64, pinned: Int64) {
        lock.lock(); defer { lock.unlock() }
        let all = entries()
        return (all.filter { !$0.pinned }.reduce(Int64(0)) { $0 + $1.size },
                all.filter { $0.pinned }.reduce(Int64(0)) { $0 + $1.size })
    }

    func clear(includePinned: Bool) {
        lock.lock(); defer { lock.unlock() }
        for e in entries() where includePinned || !e.pinned { try? FileManager.default.removeItem(at: e.dir) }
    }
}
