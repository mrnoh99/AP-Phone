import Foundation
import SwiftUI

/// Background pre-scan progress for a library source (SMB or local folder).
struct LibraryScanProgress: Equatable {
    var isScanning: Bool
    var foldersScanned: Int
}

/// Holds every active `FileSource` (the built-in Documents folder on iOS,
/// user-added local folders, and SMB servers) and owns their persistence.
@MainActor
final class SourceRegistry: ObservableObject {
    @Published private(set) var sources: [any FileSource] = []
    /// 등록은 돼 있지만 지금 연결되지 않은 폴더(뽑아 둔 외장하드). id → 표시 이름
    struct MissingFolder: Hashable { let id: String; let name: String }
    @Published private(set) var missingFolders: [MissingFolder] = []
    /// Pre-scan progress, keyed by source id.
    @Published private(set) var libraryScans: [String: LibraryScanProgress] = [:]

    private let bookmarkStore = BookmarkStore()
    private let smbStore = SMBServerStore()
    private let mediaStore = MediaServerStore()

    private let documentsSourceID = "local:documents"

    #if targetEnvironment(macCatalyst)
    /// Polls for audio CD insertion/ejection (Mac Catalyst can't observe the
    /// AppKit volume-mount notifications).
    private var cdPollTimer: Timer?
    /// Consecutive polls a known CD volume was missing from the mount list. A
    /// disc busy being ripped can momentarily drop out of the listing, so we
    /// only remove a CD source after it's been absent a couple of times rather
    /// than yanking the disc the user is actively playing.
    private var cdMissCounts: [String: Int] = [:]
    /// While true, the poll doesn't touch the optical drive. Set while a CD track
    /// is playing: probing the drive (even just for volume info) concurrently
    /// with AVAudioPlayer streaming a track causes read errors that make macOS
    /// eject the disc mid-song.
    private var cdWatchSuspended = false
    #endif

    /// Pauses/resumes audio-CD detection. The audio player suspends it while a CD
    /// track is playing so the drive isn't probed underneath the playback stream.
    func setCDWatchSuspended(_ suspended: Bool) {
        #if targetEnvironment(macCatalyst)
        cdWatchSuspended = suspended
        #endif
    }

    /// The Files app only lists an app's folder ("On My iPad › AllPlayer") once it holds
    /// something, so an empty Documents folder is invisible and there's nowhere to drop music.
    /// A small note file makes the folder appear (it isn't a playable file, so it's never listed).
    private static func makeFolderVisibleInFiles(_ documents: URL) {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: documents.path)) ?? []
        guard contents.isEmpty else { return }
        let note = documents.appendingPathComponent("Put your music here.txt")
        try? "Copy music files or folders into this folder; they appear in AllPlayer under On This Device.\n"
            .write(to: note, atomically: true, encoding: .utf8)
    }

    /// Builds the source list from persisted bookmarks and SMB configs.
    func loadPersisted() {
        var loaded: [any FileSource] = []

        #if !targetEnvironment(macCatalyst)
        // iOS/iPadOS: expose the app's Documents directory for AirDrop / Files.
        if let documents = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            Self.makeFolderVisibleInFiles(documents)
            loaded.append(LocalFileSource(
                id: documentsSourceID,
                displayName: "On This Device",
                rootURL: documents,
                kind: .localDocuments,
                isSecurityScoped: false
            ))
        }
        #endif

        // User-selected folders (security-scoped bookmarks).
        for entry in bookmarkStore.load() {
            guard let resolved = try? BookmarkStore.resolve(entry.bookmark) else { continue }
            if resolved.isStale,
               let fresh = try? BookmarkStore.makeBookmark(for: resolved.url) {
                // Refresh a stale bookmark while it still resolves, so it keeps working.
                bookmarkStore.add(.init(id: entry.id, displayName: entry.displayName, bookmark: fresh))
            }
            loaded.append(LocalFileSource(
                id: entry.id,
                displayName: entry.displayName,
                rootURL: resolved.url,
                kind: .localFolder,
                isSecurityScoped: true
            ))
        }

        // SMB servers.
        for config in smbStore.load() {
            Keychain.migrateToSynchronizable(account: config.id.uuidString)   // 비밀번호를 iCloud 키체인으로
            let password = smbStore.password(for: config)
            noteSMBPassword(config, password)
            loaded.append(SMBFileSource(config: config, password: password))
        }

        // Jellyfin / DLNA media servers.
        for config in mediaStore.load() {
            loaded.append(Self.makeMediaSource(config, password: mediaStore.password(for: config)))
        }

        sources = loaded
        refreshLocalFolders()

        #if targetEnvironment(macCatalyst)
        // Mac: pre-scan SMB shares so browsing stays fast; local folders are read
        // on demand (prewarm itself skips non-SMB sources).
        for source in loaded { prewarm(source) }
        // Detect any audio CD already inserted, and keep watching for changes.
        refreshAudioCDs()
        startAudioCDWatch()
        #endif
    }

    // MARK: - Audio CD (Mac Catalyst)

    #if targetEnvironment(macCatalyst)
    private func startAudioCDWatch() {
        guard cdPollTimer == nil else { return }
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshAudioCDs() }
        }
        RunLoop.main.add(timer, forMode: .common)
        cdPollTimer = timer
    }

    /// Reconciles the source list with the audio CDs currently mounted: adds a
    /// source for a newly inserted disc and drops one that was ejected.
    func refreshAudioCDs() {
        // Don't probe the drive while a CD track is streaming — the concurrent
        // access ejects the disc.
        guard !cdWatchSuspended else { return }

        let mounted = CDAudioSource.mountedAudioCDVolumes()
        let mountedIDs = Set(mounted.map { "cd:" + $0.path })

        // Remove a CD source only after it's been missing from the mount list
        // for two consecutive polls, so a disc that briefly drops out while it's
        // being ripped isn't yanked mid-playback.
        var toRemove: Set<String> = []
        for source in sources where source.kind == .audioCD {
            if mountedIDs.contains(source.id) {
                cdMissCounts[source.id] = 0
            } else {
                let misses = (cdMissCounts[source.id] ?? 0) + 1
                cdMissCounts[source.id] = misses
                if misses >= 2 { toRemove.insert(source.id) }
            }
        }
        if !toRemove.isEmpty {
            sources.removeAll { toRemove.contains($0.id) }
            for id in toRemove { cdMissCounts[id] = nil }
        }

        // Add sources for newly mounted discs.
        let existingIDs = Set(sources.map { $0.id })
        for volume in mounted where !existingIDs.contains("cd:" + volume.path) {
            let cd = CDAudioSource(volumeURL: volume)
            // Republish when the MusicBrainz lookup fills in the album/track
            // titles so the sidebar name and browse listing update.
            cd.onInfoLoaded = { [weak self] in self?.objectWillChange.send() }
            sources.append(cd)
            cdMissCounts["cd:" + volume.path] = 0
        }
    }
    #endif

    #if DEBUG
    /// 단위 테스트용: 영속 저장소를 거치지 않고 상태를 직접 지정한다.
    func setStateForTesting(sources: [any FileSource], missing: [MissingFolder], unreachable: Set<String> = []) {
        self.unreachableSMB = unreachable
        self.sources = sources
        self.missingFolders = missing
    }
    #endif

    func source(for id: String) -> (any FileSource)? {
        sources.first { $0.id == id }
    }

    // MARK: - SMB 서버 도달 여부와 같은 구조의 다른 서버로 대체 (집/사무실 디스크)

    /// 지금 닿지 않는 것으로 확인된 SMB 서버(source id). 주기적 점검과 재생 실패로 갱신한다.
    @Published private(set) var unreachableSMB: Set<String> = []

    /// 모든 SMB 서버에 접속을 시도해(5초 제한) 닿는지 갱신한다. 서버가 하나뿐이어도 닿는지는 알아 두어 화면에 반영한다.
    func refreshSMBReachability() async {
        let smb = sources.compactMap { $0 as? SMBFileSource }
        guard !smb.isEmpty else {
            if !unreachableSMB.isEmpty { unreachableSMB = [] }
            return
        }
        var down: Set<String> = []
        await withTaskGroup(of: (String, Bool).self) { group in
            for server in smb {
                group.addTask {
                    // 응답 없는 서버의 접속 시도는 취소해도 바로 끝나지 않는다 — 5초가 지나면 기다리지 않고 '안 닿음'으로 본다.
                    final class Answered: @unchecked Sendable {
                        private let lock = NSLock(); private var on = false
                        func set() { lock.lock(); on = true; lock.unlock() }
                        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
                    }
                    let refused = Answered()
                    let ok = await Self.firstResult(timeout: 5) {
                        do { try await server.testConnection(); return true }
                        catch { if SMBFileSource.isServerAnswer(error) { refused.set() }; return false }
                    }
                    if ok { return (server.id, true) }
                    // 서버가 SMB 로 거절했으면(공유 없음·로그인 실패 — 외장 디스크가 빠진 경우 등) '닿지 않음'으로 두어 다른 서버의 같은 곡으로 대신한다
                    if refused.isSet { return (server.id, false) }
                    // 답이 없거나 연결 단계에서 실패했어도 서버의 포트에 닿으면 '닿음'으로 본다.
                    // (Mac 앱이 같은 Wi-Fi 의 Home 서버를 계속 '닿지 않음'으로 보였는데 설정의 Test Connection 은 성공했다)
                    let path = await SMBFileSource.probe(host: server.config.host, port: server.config.port)
                    if path == .reachable {
                        DiagnosticsLog.log("source", "SMB \(server.config.host): 연결 시험은 실패했지만 서버 포트에는 닿음")
                    }
                    return (server.id, path == .reachable)
                }
            }
            for await (id, ok) in group where !ok { down.insert(id) }
        }
        if down != unreachableSMB {
            DiagnosticsLog.log("source", "SMB 도달 불가: \(down.isEmpty ? "없음" : down.sorted().joined(separator: ", "))")
            // 닿지 않는 까닭이 로컬 네트워크 권한 거부인지 기록해 둔다(Mac 앱이 같은 Wi-Fi 의 서버를 못 찾던 때 원인을 몰랐다)
            for server in smb where down.contains(server.id) {
                if await SMBFileSource.localNetworkDenied(host: server.config.host, port: server.config.port) {
                    DiagnosticsLog.log("source", "SMB \(server.config.host): 로컬 네트워크 권한 거부로 막힘")
                    AppLog.shared.add("SMB", SMBFileSource.localNetworkDeniedMessage)
                }
            }
            unreachableSMB = down
        }
    }

    /// `operation` 의 결과와 제한 시간(초) 중 먼저 오는 쪽을 돌려준다. 시간이 먼저면 false.
    /// (구조화된 작업 묶음은 끝나지 않는 자식을 기다리므로, 먼저 온 쪽이 한 번만 이어 받도록 직접 만든다)
    nonisolated private static func firstResult(timeout: Double, _ operation: @escaping @Sendable () async -> Bool) async -> Bool {
        final class Once: @unchecked Sendable {
            private let lock = NSLock(); private var done = false
            func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            Task.detached { let ok = await operation(); if once.take() { cont.resume(returning: ok) } }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if once.take() { cont.resume(returning: false) }
            }
        }
    }

    /// 재생 중 SMB 읽기가 실패했을 때: 대체할 서버가 있으면 이 서버를 닿지 않는 것으로 표시하고 true.
    func markUnreachableIfAlternativeExists(_ id: String) -> Bool {
        guard source(for: id)?.kind == .smb, !unreachableSMB.contains(id),
              sources.contains(where: { $0.id != id && ($0.kind == .smb || $0.kind == .localFolder) }) else { return false }
        unreachableSMB.insert(id)
        DiagnosticsLog.log("source", "\(id) 읽기 실패 — 닿지 않는 것으로 표시하고 다른 서버를 시도")
        return true
    }

    /// 닿지 않는 SMB 서버의 곡을, 연결된 다른 폴더(같은 경로에 파일이 있는 로컬) 또는 다른 SMB 서버(같은 구조라고 가정)에서 찾는다.
    private func alternative(forUnreachable id: String, path: String) -> (any FileSource)? {
        for s in sources where s.kind == .localFolder {
            if let local = s as? LocalFileSource, local.hasFile(atPath: path) { return s }
        }
        return sources.first { $0.id != id && $0.kind == .smb && !unreachableSMB.contains($0.id) }
    }

    /// 닿지 않는 SMB 서버의 폴더를 둘러볼 때 대신 보여 줄 연결된 다른 SMB 서버(없으면 nil).
    func browsingAlternative(forUnreachable id: String) -> (any FileSource)? {
        guard source(for: id)?.kind == .smb, unreachableSMB.contains(id) else { return nil }
        return sources.first { $0.id != id && $0.kind == .smb && !unreachableSMB.contains($0.id) }
    }

    /// 곡이 있던 폴더(드라이브)가 연결돼 있지 않으면, 연결된 다른 폴더에서 같은 경로의 파일을 찾아 그 소스를 돌려준다.
    /// (사무실/집 드라이브에 같은 음악이 같은 구조로 들어 있는 경우를 위한 자동 연결)
    func source(for id: String, path: String) -> (any FileSource)? {
        if let s = source(for: id) {
            if s.kind == .smb, unreachableSMB.contains(id), let alt = alternative(forUnreachable: id, path: path) {
                DiagnosticsLog.log("source", "'\(path)' — '\(s.displayName)' 에 닿지 않아 '\(alt.displayName)' 에서 재생")
                return alt
            }
            return s
        }
        guard missingFolders.contains(where: { $0.id == id }) else { return nil }
        for s in sources where s.kind == .localFolder {
            if let local = s as? LocalFileSource, local.hasFile(atPath: path) {
                DiagnosticsLog.log("source", "'\(path)' — 원래 드라이브가 없어 '\(local.displayName)' 에서 같은 경로의 파일로 재생")
                return s
            }
        }
        return nil
    }

    /// 연결 안 된 폴더의 곡을 대신 찾아 볼 수 있는 상태인가(연결된 다른 폴더가 하나라도 있다).
    var canSubstituteMissingFolders: Bool {
        !missingFolders.isEmpty && sources.contains { $0.kind == .localFolder }
    }

    /// 등록된 소스의 번호 → 이름(지금 연결 안 된 폴더 포함, 음악 CD 제외)
    var sourceNames: [String: String] {
        var names: [String: String] = [:]
        for f in missingFolders { names[f.id] = f.name }
        for s in sources where s.kind != .audioCD { names[s.id] = s.displayName }
        return names
    }

    // MARK: - Library pre-scan

    /// Walks a source's folder tree once, caching listings for fast browsing.
    /// `force` clears and re-scans (used when SMB settings change).
    ///
    /// Policy: iOS / iPadOS never pre-scans (everything is read on demand). Mac
    /// Catalyst pre-scans SMB shares only, never local folders.
    private func prewarm(_ source: any FileSource, force: Bool = false) {
        #if targetEnvironment(macCatalyst)
        guard source.kind == .smb else { return }
        runScan(source, force: force)
        #endif
    }

    /// 사용자가 직접 누른 '다시 스캔': 플랫폼과 상관없이 캐시를 지우고 전체를 새로 훑는다.
    func rescan(_ source: any FileSource) {
        guard Self.canScan(source), libraryScans[source.id]?.isScanning != true else { return }
        if let local = source as? LocalFileSource { scanForMatching(local) } else { runScan(source, force: true) }
    }

    /// 폴더 목록을 저장해 둘 수 있는 소스인가(SMB 서버, 외장하드·이 기기의 폴더)
    nonisolated static func canScan(_ source: any FileSource) -> Bool { source is SMBFileSource || source is LocalFileSource }

    /// 외장하드·폴더의 곡 목록을 저장한다(음질 우선에서 같은 곡 파일을 찾는 데 쓴다).
    private func scanForMatching(_ source: LocalFileSource) {
        let id = source.id
        libraryScans[id] = LibraryScanProgress(isScanning: true, foldersScanned: 0)
        Task { [weak self] in
            let ok = await source.scanForMatching { count in self?.libraryScans[id]?.foldersScanned = count }
            guard let self else { return }
            if ok { self.markScanned(id) }
            DiagnosticsLog.log("scan", "'\(source.displayName)' 곡 목록 저장 " + (ok ? "완료" : "실패(드라이브를 읽을 수 없음)"))
            self.libraryScans[id]?.isScanning = false
        }
    }

    // MARK: 폴더 목록 자동 갱신 · 상태

    static let autoScanKey = "apphone.autoScan"
    static let autoScanInterval: TimeInterval = 24 * 3600
    private var lastAutoScanAttempt: [String: Date] = [:]
    private static func scanDateKey(_ id: String) -> String { "apphone.scanDate." + id }

    func lastScanDate(_ id: String) -> Date? {
        let t = UserDefaults.standard.double(forKey: Self.scanDateKey(id))
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }
    private func markScanned(_ id: String) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.scanDateKey(id))
    }

    /// 저장해 둔 폴더 수(설정 화면의 상태 표시용)
    func cachedFolderCount(_ id: String) async -> Int {
        switch source(for: id) {
        case let smb as SMBFileSource: return await smb.cachedFolderCount()
        case let local as LocalFileSource: return await local.matchFolderCount()
        default: return 0
        }
    }

    /// 충전 중이고 Wi-Fi 이며 재생 중이 아닐 때, 폴더 목록이 없으면 처음부터 읽고 하루가 지났으면 바뀐 부분을 다시 읽는다.
    /// (iOS 는 평소 스캔하지 않는다 — 이것이 켜져 있을 때만 이 조건에서 한다.)
    func autoScanIfNeeded(isPlaying: () -> Bool) {
        guard (UserDefaults.standard.object(forKey: Self.autoScanKey) as? Bool) ?? true,
              !isPlaying(), PredownloadPolicy.shared.canAutoScan() else { return }
        for s in sources.compactMap({ $0 as? LocalFileSource }) where libraryScans[s.id]?.isScanning != true {
            if let last = lastScanDate(s.id), Date().timeIntervalSince(last) < Self.autoScanInterval { continue }
            if let t = lastAutoScanAttempt[s.id], Date().timeIntervalSince(t) < 600 { continue }
            lastAutoScanAttempt[s.id] = Date()
            scanForMatching(s)
        }
        for s in sources.compactMap({ $0 as? SMBFileSource }) {
            guard !unreachableSMB.contains(s.id), libraryScans[s.id]?.isScanning != true else { continue }
            let id = s.id
            // 실패해도 서버를 계속 두드리지 않도록 같은 서버는 10분에 한 번만 시도한다
            if let t = lastAutoScanAttempt[id], Date().timeIntervalSince(t) < 600 { continue }
            lastAutoScanAttempt[id] = Date()
            Task { [weak self] in
                guard let self else { return }
                let has = await s.hasCachedListings()
                if !has {
                    DiagnosticsLog.log("scan", "폴더 목록이 없어 자동으로 읽기 시작")
                    self.runScan(s, force: false)
                    return
                }
                let last = self.lastScanDate(id)
                guard last == nil || Date().timeIntervalSince(last!) > Self.autoScanInterval else { return }
                DiagnosticsLog.log("scan", "폴더 목록 자동 갱신(바뀐 부분만 다시 읽기)")
                self.libraryScans[id] = LibraryScanProgress(isScanning: true, foldersScanned: 0)
                let ok = await s.rescanSubtree("") != nil
                if ok { self.markScanned(id) }
                self.libraryScans[id]?.isScanning = false
            }
        }
    }

    private func runScan(_ source: any FileSource, force: Bool) {
        guard let scannable = source as? any PrewarmableFileSource else { return }
        let id = source.id
        libraryScans[id] = LibraryScanProgress(isScanning: true, foldersScanned: 0)
        Task { [weak self] in
            let needsScan = await scannable.needsPrewarm()
            if !force && !needsScan {
                await MainActor.run { self?.libraryScans[id]?.isScanning = false }
                return
            }
            await scannable.prewarm { count in
                Task { @MainActor in
                    self?.libraryScans[id]?.foldersScanned = count
                }
            }
            await MainActor.run { self?.markScanned(id); self?.libraryScans[id]?.isScanning = false }
        }
    }

    // MARK: - Local folders

    /// 등록된 폴더를 다시 확인한다: 새로 연결된 외장하드는 소스로 올리고, 뽑힌 것은 '연결 안 됨'으로 내린다.
    /// 앱이 앞으로 올 때와 앞에 있는 동안 주기적으로 부른다(등록 정보는 지우지 않는다).
    func refreshLocalFolders() {
        let entries = bookmarkStore.load()
        var locals: [any FileSource] = []
        var missing: [MissingFolder] = []
        for entry in entries {
            if let existing = sources.first(where: { $0.id == entry.id }) as? LocalFileSource {
                if existing.isReachable { locals.append(existing) }
                else { missing.append(.init(id: entry.id, name: existing.displayName)) }
                continue
            }
            guard let resolved = try? BookmarkStore.resolve(entry.bookmark) else {
                missing.append(.init(id: entry.id, name: entry.displayName)); continue
            }
            if resolved.isStale, let fresh = try? BookmarkStore.makeBookmark(for: resolved.url) {
                bookmarkStore.add(.init(id: entry.id, displayName: entry.displayName, bookmark: fresh))
            }
            let source = LocalFileSource(id: entry.id, displayName: entry.displayName,
                                         rootURL: resolved.url, kind: .localFolder, isSecurityScoped: true)
            if source.isReachable { locals.append(source) }
            else { missing.append(.init(id: entry.id, name: entry.displayName)) }
        }
        let others = sources.filter { $0.kind != .localFolder }
        let docs = others.filter { $0.id == documentsSourceID }
        let rest = others.filter { $0.id != documentsSourceID }
        let next = docs + locals + rest
        if next.map(\.id) != sources.map(\.id) {
            let added = locals.filter { l in !sources.contains { $0.id == l.id } }
            sources = next
            for s in added { prewarm(s) }
        }
        if missing != missingFolders { missingFolders = missing }
    }

    /// 폴더 소스의 표시 이름을 바꾼다(사무실/집 드라이브를 구별하기 위해).
    func renameLocalFolder(id: String, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let entry = bookmarkStore.load().first(where: { $0.id == id }) {
            bookmarkStore.add(.init(id: id, displayName: name, bookmark: entry.bookmark))
        }
        if let local = sources.first(where: { $0.id == id }) as? LocalFileSource {
            local.rename(name)
            sources = sources   // 화면과 리모컨이 새 이름을 받도록 다시 알린다
        }
        if let i = missingFolders.firstIndex(where: { $0.id == id }) {
            missingFolders[i] = .init(id: id, name: name)
        }
    }

    /// 연결 안 된 폴더의 등록을 지운다.
    func forgetMissingFolder(id: String) {
        bookmarkStore.remove(id: id)
        missingFolders.removeAll { $0.id == id }
    }

    func addLocalFolder(url: URL) throws {
        let bookmark = try BookmarkStore.makeBookmark(for: url)
        let id = "local:" + UUID().uuidString
        let name = url.lastPathComponent
        bookmarkStore.add(.init(id: id, displayName: name, bookmark: bookmark))
        let source = LocalFileSource(
            id: id,
            displayName: name,
            rootURL: url,
            kind: .localFolder,
            isSecurityScoped: true
        )
        sources.append(source)
        prewarm(source)
    }

    // MARK: - Media servers (Jellyfin, DLNA)

    static func makeMediaSource(_ config: MediaServerConfig, password: String) -> any FileSource {
        switch config.kind {
        case .jellyfin: return JellyfinSource(config: config, password: password)
        case .dlna: return DLNASource(config: config)
        }
    }

    /// Adds a media server, or replaces the one with the same id (editing).
    func mediaPassword(for config: MediaServerConfig) -> String { mediaStore.password(for: config) }

    func addMediaServer(_ config: MediaServerConfig, password: String) {
        mediaStore.add(config, password: password)
        let source = Self.makeMediaSource(config, password: password)
        if let index = sources.firstIndex(where: { $0.id == config.sourceID }) {
            sources[index] = source
        } else {
            sources.append(source)
        }
    }

    // MARK: - SMB servers

    func addSMBServer(_ config: SMBServerConfig, password: String) {
        // 같은 서버가 이미 있으면 새로 늘리지 않고 갱신한다(중복 id 가 iCloud 동기화를 죽이던 문제)
        if sources.contains(where: { $0.id == config.sourceID }) {
            updateSMBServer(config, password: password)
            return
        }
        smbStore.add(config, password: password)
        noteSMBPassword(config, password)
        let source = SMBFileSource(config: config, password: password)
        sources.append(source)
        prewarm(source, force: true)
    }

    /// Updates an existing SMB server's settings and rebuilds its live source so
    /// the new host/share/credentials take effect (the old connection is dropped).
    func updateSMBServer(_ config: SMBServerConfig, password: String) {
        smbStore.add(config, password: password)   // upsert by id
        noteSMBPassword(config, password)
        let updated = SMBFileSource(config: config, password: password)
        if let index = sources.firstIndex(where: { $0.id == config.sourceID }) {
            sources[index] = updated
        } else {
            sources.append(updated)
        }
        prewarm(updated, force: true)
    }

    // MARK: - iCloud 동기화 지원 (서버 정보는 CloudSync, 비밀번호는 iCloud 키체인)

    /// 비밀번호 없이 만들어진 SMB 서버(다른 기기에서 서버 정보만 먼저 도착한 경우). 키체인에 비밀번호가 도착하면 다시 연결한다.
    private var smbMissingPassword: Set<String> = []
    private func noteSMBPassword(_ config: SMBServerConfig, _ password: String) {
        if !config.isGuest, password.isEmpty { smbMissingPassword.insert(config.sourceID) }
        else { smbMissingPassword.remove(config.sourceID) }
    }

    /// 등록된 SMB 서버 설정(비밀번호 제외)
    var smbConfigs: [SMBServerConfig] { sources.compactMap { ($0 as? SMBFileSource)?.config } }

    /// iCloud 에서 온 서버 정보를 반영한다. config 가 nil 이면 그 서버를 지운다.
    func applyCloudSMB(id: UUID, config: SMBServerConfig?) {
        let existing = sources.compactMap { $0 as? SMBFileSource }.first { $0.config.id == id }
        guard let config else {
            if let existing { remove(existing) }
            return
        }
        if let existing {
            guard existing.config != config else { return }
            updateSMBServer(config, password: smbStore.password(for: config))
        } else {
            Keychain.migrateToSynchronizable(account: config.id.uuidString)
            addSMBServer(config, password: smbStore.password(for: config))
        }
    }

    /// 키체인에 비밀번호가 뒤늦게 도착했으면 그 서버를 다시 연결한다(주기적으로 부른다).
    func refreshSMBPasswords() {
        for id in smbMissingPassword {
            guard let smb = sources.compactMap({ $0 as? SMBFileSource }).first(where: { $0.id == id }) else {
                smbMissingPassword.remove(id); continue
            }
            let password = smbStore.password(for: smb.config)
            if !password.isEmpty { updateSMBServer(smb.config, password: password) }
        }
    }

    /// The stored password for an SMB server, for pre-filling the edit form.
    func smbPassword(for config: SMBServerConfig) -> String {
        smbStore.password(for: config)
    }

    // MARK: - Removal

    func remove(_ source: any FileSource) {
        guard source.id != documentsSourceID else { return }
        if let smb = source as? SMBFileSource {
            smbStore.remove(id: smb.config.id)
        } else if let media = source as? MediaServerBacked {
            mediaStore.remove(id: media.mediaConfig.id)
        } else {
            bookmarkStore.remove(id: source.id)
        }
        sources.removeAll { $0.id == source.id }
        libraryScans[source.id] = nil
    }
}
