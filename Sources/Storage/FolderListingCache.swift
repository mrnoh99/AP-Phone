import Foundation

/// 폴더(하위 포함)의 곡 모으기.
enum FolderAudio {
    /// 저장된 목록이 있는 폴더는 그대로 쓰고, 아직 열어 보지 않은 폴더는 읽어서 채운다.
    /// (저장된 목록만 쓰면 열어 보지 않은 하위 폴더의 곡이 말없이 빠진다.)
    /// 못 읽는 하위 폴더는 건너뛴다. 잇달아 두 번 못 읽으면 끊긴 것으로 보고 나머지는 저장된 목록만 쓴다.
    static func collect(in path: String, cached: (String) async -> [FileItem]?,
                        read: (String) async throws -> [FileItem]) async throws -> [FileItem] {
        var audio: [FileItem] = []
        var stack = [path]
        var failures = 0
        while let folder = stack.popLast() {
            let items: [FileItem]
            if let known = await cached(folder) {
                items = known
            } else {
                if failures >= 2 || Task.isCancelled { continue }
                do {
                    items = try await read(folder)
                    failures = 0
                } catch {
                    if folder == path { throw error }
                    failures += 1
                    DiagnosticsLog.log("source", "하위 폴더를 읽지 못해 건너뜀: \(folder)")
                    continue
                }
            }
            for item in items {
                if item.kind == .audio { audio.append(item) } else if item.kind == .directory { stack.append(item.path) }
            }
        }
        return audio.sorted { $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending }
    }
}

/// On-disk cache of folder listings for SMB servers and local library folders.
/// Browsing stays instant after a one-time pre-scan across app restarts.
actor FolderListingCache {
    private let fileURL: URL
    /// 읽은 목록(아직 안 읽었으면 nil). 목록이 크면 해석에 시간이 걸리므로, 앱을 켜는 화면에서가 아니라 처음 쓸 때 읽는다.
    private var loaded: [String: [FileItem]]?
    private var entries: [String: [FileItem]] {
        if let loaded { return loaded }
        let read = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: [FileItem]].self, from: $0) } ?? [:]
        loaded = read
        return read
    }

    /// 목록을 제자리에서 바꾼다(먼저 저장된 것을 읽는다).
    private func update(_ change: (inout [String: [FileItem]]) -> Void) {
        if loaded == nil { _ = entries }
        change(&loaded!)
    }

    init(subdirectory: String, sourceID: String) {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(subdirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The cache only holds entries FWPlayer recognised as audio when it was built, so
        // it is keyed by the set of playable formats: adding a format (DSF/DFF, SACD
        // images, …) discards old caches and the library is scanned again — otherwise
        // files of the new format would never show up in already-cached folders.
        // (v3 → v4: also filtered hidden/AppleDouble files before; kept for history.)
        var fingerprint: UInt64 = 5381
        for byte in FileItem.audioExtensions.sorted().joined(separator: ",").utf8 {
            fingerprint = fingerprint &* 33 &+ UInt64(byte)
        }
        self.fileURL = dir.appendingPathComponent("\(sourceID)-v4-\(String(fingerprint, radix: 16)).json")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(sourceID)-v3.json"))
    }

    func listing(path: String) -> [FileItem]? { entries[path] }

    /// 저장된 모든 폴더 목록(리모트에 보낼 때 쓴다)
    func allEntries() -> [String: [FileItem]] { entries }

    var folderCount: Int { entries.count }

    /// 다른 기기에서 받은 목록을 합친다. 이미 있는 폴더는 이 기기가 직접 읽은 것이므로 덮어쓰지 않는다.
    func merge(_ incoming: [String: [FileItem]], persist: Bool) {
        update { for (path, items) in incoming where $0[path] == nil { $0[path] = items } }
        if persist { flush() }
    }

    var isEmpty: Bool { entries.isEmpty }

    func hasPlayableAudio(in path: String) -> Bool {
        ensurePlayabilityIndex()
        return subtreeHasAudio[path] ?? false
    }

    func subfolderHasPlayableAudio(in path: String) -> Bool {
        guard let listing = entries[path] else { return false }
        ensurePlayabilityIndex()
        for item in listing where item.kind == .directory {
            if subtreeHasAudio[item.path] == true { return true }
        }
        return false
    }

    /// Folders and audio files whose names match `terms` (see `LibrarySearch`), best first.
    func search(terms: [String], limit: Int) -> [FileItem] {
        guard !terms.isEmpty else { return [] }
        var scored: [(score: Int, item: FileItem)] = []
        for listing in entries.values {
            for item in listing where item.kind != .other {
                if let score = LibrarySearch.score(name: item.name, path: item.path,
                                                   isFolder: item.kind == .directory, terms: terms) {
                    scored.append((score, item))
                }
            }
        }
        scored.sort {
            $0.score != $1.score
                ? $0.score > $1.score
                : $0.item.path.localizedStandardCompare($1.item.path) == .orderedAscending
        }
        return scored.prefix(limit).map { $0.item }
    }

    func recursiveAudio(in path: String) -> [FileItem] {
        guard let listing = entries[path] else { return [] }
        var audio = listing.filter { $0.kind == .audio }
        for item in listing where item.kind == .directory {
            audio.append(contentsOf: recursiveAudio(in: item.path))
        }
        return audio.sorted {
            $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending
        }
    }

    /// 이 폴더와 모든 하위 폴더의 목록이 저장돼 있으면 그 곡들, 하나라도 없으면 nil
    func completeAudio(in path: String) -> [FileItem]? {
        var stack = [path]
        while let folder = stack.popLast() {
            guard let listing = entries[folder] else { return nil }
            for item in listing where item.kind == .directory { stack.append(item.path) }
        }
        return recursiveAudio(in: path)
    }

    private var subtreeHasAudio: [String: Bool] = [:]
    private var playabilityIndexed = false

    func computePlayabilityIndex() {
        subtreeHasAudio.removeAll()
        playabilityIndexed = false
        ensurePlayabilityIndex()
    }

    private func ensurePlayabilityIndex() {
        guard !playabilityIndexed else { return }
        let paths = entries.keys.sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        for path in paths {
            let listing = entries[path] ?? []
            let hasDirect = listing.contains(where: { $0.kind == .audio })
            let hasInSubfolder = listing.contains(where: { item in
                item.kind == .directory && subtreeHasAudio[item.path] == true
            })
            subtreeHasAudio[path] = hasDirect || hasInSubfolder
        }
        playabilityIndexed = true
    }

    func store(path: String, items: [FileItem], persist: Bool = true) {
        update { $0[path] = items }
        if persist { flush() }
    }

    func clear() {
        loaded = [:]
        subtreeHasAudio.removeAll()
        playabilityIndexed = false
        try? FileManager.default.removeItem(at: fileURL)
    }

    func flush() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
