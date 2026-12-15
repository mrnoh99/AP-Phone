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
    /// '늘 받아 두기' 플레이리스트가 고정한 곡의 표시(직접 고정한 곡과 구분해, 목록에서 빠지면 고정을 푼다)
    private static let autoName = ".auto"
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
    /// 설정한 값이 남은 저장 공간을 넘으면 남은 공간(지금 보관 중인 곡 포함)의 80% 로 줄인다.
    var limitBytes: Int64 {
        let want = requestedLimitBytes
        guard want > 0 else { return 0 }
        lock.lock(); defer { lock.unlock() }
        return clamp(want, held: entries().filter { !$0.pinned }.reduce(Int64(0)) { $0 + $1.size })
    }

    /// 설정값을 남은 공간(이미 보관 중인 곡 `held` 포함)의 80% 로 제한한다.
    private func clamp(_ want: Int64, held: Int64) -> Int64 {
        guard let free = Self.freeBytes() else { return want }
        return min(want, Int64(Double(free + held) * 0.8))
    }

    /// 사용자가 설정한 값(바이트). 남은 공간은 고려하지 않는다.
    var requestedLimitBytes: Int64 {
        let mb = (UserDefaults.standard.object(forKey: Self.limitKey) as? Int) ?? Self.defaultLimitMB
        return Int64(max(0, mb)) * 1_048_576
    }

    /// 이 기기의 남은 저장 공간(바이트). 알 수 없으면 nil
    static func freeBytes() -> Int64? {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }

    private func folder(sourceID: String, path: String) -> URL {
        let digest = SHA256.hash(data: Data((sourceID + "\n" + path).utf8))
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(name, isDirectory: true)
    }

    // MARK: 이어받기용 부분 파일

    private var activePartials = Set<String>()

    private func partialFile(sourceID: String, path: String) -> URL {
        // 폴더가 아니라 파일로 둔다(목록·용량 계산은 폴더만 센다)
        root.appendingPathComponent(folder(sourceID: sourceID, path: path).lastPathComponent + ".part")
    }

    /// 이 곡을 받던 부분 파일을 쓰겠다고 잡는다(같은 곡을 동시에 두 곳에서 받지 않게). 이미 쓰는 중이면 nil.
    func claimPartial(sourceID: String, path: String) -> URL? {
        lock.lock(); defer { lock.unlock() }
        let url = partialFile(sourceID: sourceID, path: path)
        guard activePartials.insert(url.lastPathComponent).inserted else { return nil }
        return url
    }

    func releasePartial(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        activePartials.remove(url.lastPathComponent)
    }

    /// 7일 넘게 이어받지 않은 부분 파일을 지운다
    func trimPartials(olderThan days: Double = 7) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        for f in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where f.pathExtension == "part" && !activePartials.contains(f.lastPathComponent) {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if d < cutoff { try? fm.removeItem(at: f) }
        }
    }

    /// 이 곡의 받은 복사본이 있는가(거울 서버의 같은 곡 포함). 사용 시각을 건드리지 않는다.
    func hasCopy(sourceID: String, path: String) -> Bool {
        let url = folder(sourceID: sourceID, path: path).appendingPathComponent(fileName(path))
        if FileManager.default.fileExists(atPath: url.path) { return true }
        lock.lock(); defer { lock.unlock() }
        return mirrorEntry(sourceID: sourceID, path: path, expectedSize: nil) != nil
    }

    /// 이 곡의 받다 만 부분 파일 크기(없으면 0)
    func partialSize(sourceID: String, path: String) -> Int64 {
        let url = partialFile(sourceID: sourceID, path: path)
        return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    /// 받다 만 부분 파일이 차지하는 용량
    func partialBytes() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { $0.pathExtension == "part" }
            .reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    private func fileName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "track" : name
    }

    /// 곡의 보관 폴더 이름(받아 둔 곡 목록의 id 와 같다)
    func entryID(sourceID: String, path: String) -> String {
        folder(sourceID: sourceID, path: path).lastPathComponent
    }

    /// '늘 받아 두기' 로 고정했던 곡 가운데 `keeping`(보관 폴더 이름)에 없는 곡의 고정을 푼다. 푼 곡 수를 돌려준다.
    @discardableResult
    func releaseAutoPins(keeping: Set<String>) -> Int {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        var n = 0
        for e in entries() where e.pinned && !keeping.contains(e.dir.lastPathComponent) {
            let auto = e.dir.appendingPathComponent(Self.autoName)
            guard fm.fileExists(atPath: auto.path) else { continue }
            try? fm.removeItem(at: e.dir.appendingPathComponent(Self.pinName))
            try? fm.removeItem(at: auto)
            n += 1
        }
        if n > 0 { invalidateLocked(); trimLocked() }
        return n
    }

    /// 이미 고정해 둔 곡인가(파일 시각을 건드리지 않음). 다른 서버에 같은 곡(거울)으로 받아 둔 것도 센다.
    func isPinned(sourceID: String, path: String) -> Bool {
        if FileManager.default.fileExists(atPath: folder(sourceID: sourceID, path: path).appendingPathComponent(Self.pinName).path) {
            return true
        }
        lock.lock(); defer { lock.unlock() }
        return mirrorEntry(sourceID: sourceID, path: path, expectedSize: nil)?.pinned == true
    }

    /// 두 서버가 같은 내용의 거울일 때, 최상위 폴더만 다른 같은 경로를 같은 곡으로 보는 열쇠.
    /// 최상위 폴더를 뺀 나머지가 '폴더 + 파일' 이상이어야 한다(너무 짧은 경로는 우연히 겹칠 수 있어 제외).
    static func mirrorKey(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 3 else { return nil }
        return parts.dropFirst().joined(separator: "/")
    }

    /// 다른 서버(`sourceID` 가 아닌)에 받아 둔 같은 곡. 크기를 알면 같은 크기만 인정한다. (잠금을 잡은 상태에서 부른다)
    private func mirrorEntry(sourceID: String, path: String, expectedSize: Int64?) -> Entry? {
        guard let key = Self.mirrorKey(path) else { return nil }
        let name = fileName(path)
        return entries().first { e in
            guard let m = e.meta, m.sourceID != sourceID, e.name == name, Self.mirrorKey(m.path) == key else { return false }
            if let s = expectedSize, e.size != s { return false }
            return true
        }
    }

    /// 이미 받아 둔 곡이면 그 파일(쓴 시각을 갱신), 없으면 nil
    func lookup(sourceID: String, path: String, expectedSize: Int64? = nil) -> URL? {
        let dir = folder(sourceID: sourceID, path: path)
        let url = dir.appendingPathComponent(fileName(path))
        guard FileManager.default.fileExists(atPath: url.path) else {
            // 거울 서버에 받아 둔 같은 곡이면 그 파일을 쓴다(집↔학교 어느 쪽에서 받았든 재생된다)
            lock.lock(); defer { lock.unlock() }
            guard let e = mirrorEntry(sourceID: sourceID, path: path, expectedSize: expectedSize), let n = e.name else { return nil }
            let hit = e.dir.appendingPathComponent(n)
            guard FileManager.default.fileExists(atPath: hit.path) else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: e.dir.path)
            if let i = entriesCache?.firstIndex(where: { $0.dir == e.dir }) { entriesCache?[i].date = Date() }
            return hit
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.path)
        lock.lock()
        if writeMetaIfMissing(dir: dir, sourceID: sourceID, path: path) {
            invalidateLocked()
        } else if let i = entriesCache?.firstIndex(where: { $0.dir == dir }) {
            entriesCache?[i].date = Date()           // 목록의 사용 시각만 맞춘다
        }
        lock.unlock()
        return url
    }

    /// 다 받은 임시 파일을 캐시로 옮기고 새 위치를 돌려 준다(실패하거나 캐시를 안 쓰면 원래 파일 그대로).
    @discardableResult
    func adopt(_ file: URL, sourceID: String, path: String, pin: Bool, auto: Bool = false) -> URL {
        guard requestedLimitBytes > 0 || pin else { return file }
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
        if pin {
            fm.createFile(atPath: dir.appendingPathComponent(Self.pinName).path, contents: Data())
            if auto { fm.createFile(atPath: dir.appendingPathComponent(Self.autoName).path, contents: Data()) }
        }
        writeMetaIfMissing(dir: dir, sourceID: sourceID, path: path)
        TemporaryDownloads.remove(file)          // 비어 버린 임시 폴더 정리
        if entriesCache != nil {                 // 목록 색인에 새 곡만 더한다(전체를 다시 읽지 않는다)
            let size = Int64((try? dest.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            entriesCache?.removeAll { $0.dir == dir }
            entriesCache?.append(Entry(dir: dir, size: size, date: Date(), pinned: pin,
                                       name: dest.lastPathComponent, meta: Meta(sourceID: sourceID, path: path)))
        }
        trimLocked()
        return dest
    }

    /// 이 캐시 안의 곡을 고정한다(한도로 지워지지 않게)
    func pin(_ url: URL, sourceID: String, path: String, auto: Bool = false) {
        let dir = url.deletingLastPathComponent()
        guard dir.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else { return }
        let fm = FileManager.default
        let alreadyPinned = fm.fileExists(atPath: dir.appendingPathComponent(Self.pinName).path)
        if auto {
            if !alreadyPinned {
                fm.createFile(atPath: dir.appendingPathComponent(Self.pinName).path, contents: Data())
                fm.createFile(atPath: dir.appendingPathComponent(Self.autoName).path, contents: Data())
            }
        } else {
            fm.createFile(atPath: dir.appendingPathComponent(Self.pinName).path, contents: Data())
            try? fm.removeItem(at: dir.appendingPathComponent(Self.autoName))     // 직접 고정하면 자동 정리 대상에서 뺀다
        }
        writeMetaIfMissing(dir: dir, sourceID: sourceID, path: path)
        lock.lock(); invalidateLocked(); lock.unlock()
    }

    /// 목록에서 어떤 곡인지 알아볼 수 있게 서버와 경로를 곁에 적어 둔다.
    private struct Meta: Codable { var sourceID: String; var path: String }

    /// 서버·경로 정보(meta.json)가 없는 옛 곡에, 알려진 곡 경로 후보 중 보관 폴더 이름이 같은 것을 찾아 채운다. 채운 곡 수를 돌려준다.
    @discardableResult
    func fillMissingMeta(candidates: [(sourceID: String, path: String, size: Int64?)]) -> Int {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        var missing = Set(entries().map(\.dir).filter { !fm.fileExists(atPath: $0.appendingPathComponent(Self.metaName).path) }
            .map(\.lastPathComponent))
        guard !missing.isEmpty else { return 0 }
        var n = 0
        // 1) 보관 폴더 이름(해시)이 같은 후보
        for c in candidates {
            let dir = folder(sourceID: c.sourceID, path: c.path)
            guard missing.contains(dir.lastPathComponent) else { continue }
            writeMetaIfMissing(dir: dir, sourceID: c.sourceID, path: c.path)
            missing.remove(dir.lastPathComponent)
            n += 1
        }
        // 2) 그래도 남은 곡: 파일 이름과 크기가 같은 후보가 하나뿐이면 그 곡으로 보고, 보관 폴더를 그 곡의 이름으로 옮긴다
        //    (옛 방식으로 저장돼 이름이 달라진 경우에도 재생 때 캐시를 찾게 하려는 것)
        for name in missing {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            guard let file = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .first(where: { ![Self.pinName, Self.metaName, Self.autoName].contains($0.lastPathComponent) }),
                  let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { continue }
            let matches = candidates.filter { ($0.path as NSString).lastPathComponent == file.lastPathComponent && $0.size == Int64(size) }
            guard matches.count == 1, let c = matches.first else { continue }
            let target = folder(sourceID: c.sourceID, path: c.path)
            if target != dir {
                guard !fm.fileExists(atPath: target.path), (try? fm.moveItem(at: dir, to: target)) != nil else { continue }
            }
            writeMetaIfMissing(dir: target, sourceID: c.sourceID, path: c.path)
            n += 1
        }
        if n > 0 { invalidateLocked() }
        return n
    }

    /// 정보 파일이 없어 새로 썼으면 true
    @discardableResult
    private func writeMetaIfMissing(dir: URL, sourceID: String, path: String) -> Bool {
        let url = dir.appendingPathComponent(Self.metaName)
        guard !FileManager.default.fileExists(atPath: url.path),
              let data = try? JSONEncoder().encode(Meta(sourceID: sourceID, path: path)) else { return false }
        return (try? data.write(to: url)) != nil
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
        return entries().compactMap { e in
            guard let name = e.name else { return nil }
            return CachedItem(id: e.dir.lastPathComponent, sourceID: e.meta?.sourceID, path: e.meta?.path,
                              name: name, size: e.size, date: e.date, pinned: e.pinned)
        }
    }

    /// 목록의 id(폴더 이름)로 곡을 지운다
    func remove(ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        for id in ids where !id.isEmpty && !id.contains("/") && !id.contains("..") {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
        }
        invalidateLocked()
    }

    private struct Entry {
        var dir: URL; var size: Int64; var date: Date; var pinned: Bool
        var name: String?       // 곡 파일 이름
        var meta: Meta?         // 서버·경로(옛 곡은 nil)
    }

    /// 목록 색인: 곡이 수천 개여도 매번 폴더를 전부 읽지 않게 메모리에 두고, 바뀔 때만 다시 만든다.
    private var entriesCache: [Entry]?
    private var entriesCacheAt = Date.distantPast
    private func invalidateLocked() { entriesCache = nil }

    /// (잠금을 잡은 상태에서 부른다)
    private func entries() -> [Entry] {
        // 시스템이 캐시 폴더를 비웠을 수도 있어 2분이 지나면 다시 읽는다
        if let c = entriesCache, Date().timeIntervalSince(entriesCacheAt) < 120 { return c }
        let fresh = scanEntries()
        entriesCache = fresh
        entriesCacheAt = Date()
        return fresh
    }

    private func scanEntries() -> [Entry] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) else { return [] }
        return dirs.compactMap { dir in
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
            var size: Int64 = 0
            var pinned = false
            var name: String?
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
                if f.lastPathComponent == Self.pinName { pinned = true; continue }
                if f.lastPathComponent == Self.metaName || f.lastPathComponent == Self.autoName { continue }
                if name == nil { name = f.lastPathComponent }
                size += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            let date = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let meta = (try? Data(contentsOf: dir.appendingPathComponent(Self.metaName)))
                .flatMap { try? JSONDecoder().decode(Meta.self, from: $0) }
            return Entry(dir: dir, size: size, date: date, pinned: pinned, name: name, meta: meta)
        }
    }

    private func trimLocked() {
        let unpinned = entries().filter { !$0.pinned }.sorted { $0.date > $1.date }   // 최근 것이 앞
        var total = unpinned.reduce(Int64(0)) { $0 + $1.size }
        let want = requestedLimitBytes
        let limit = want > 0 ? clamp(want, held: total) : 0
        var i = unpinned.count - 1
        while total > limit, i >= Self.keepNewest {
            try? FileManager.default.removeItem(at: unpinned[i].dir)
            entriesCache?.removeAll { $0.dir == unpinned[i].dir }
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
        invalidateLocked()
        if includePinned {
            for f in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            where f.pathExtension == "part" && !activePartials.contains(f.lastPathComponent) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }
}
