import Foundation
import CryptoKit
import Combine

/// iCloud(키-값 저장소)로 SMB 서버 정보와 파일 플레이리스트를 기기 사이에 맞춘다.
/// - SMB 비밀번호는 여기 올리지 않는다: iCloud 키체인 동기화 항목으로 따로 옮겨진다(Keychain).
/// - 항목마다 '마지막으로 바꾼 시각'이 새로운 쪽이 이긴다. 지운 것은 삭제 표시를 남겨 다른 기기에서도 지운다.
/// - 이 기기에만 있는 것(외장하드 폴더, 최근 재생 목록)은 올리지 않는다.
@MainActor
final class CloudSync: ObservableObject {
    private struct Item<T: Codable>: Codable {
        var value: T?          // nil 이면 삭제됨
        var modified: Date
    }
    private struct Doc: Codable {
        var playlists: [String: Item<Playlist>] = [:]
        var smb: [String: Item<SMBServerConfig>] = [:]
    }
    /// 이 기기가 마지막으로 맞춘 값의 지문과 시각(내 변경을 알아내는 기준)
    private struct Known: Codable { var hash: String; var modified: Date; var deleted: Bool }
    private struct State: Codable {
        var playlists: [String: Known] = [:]
        var smb: [String: Known] = [:]
    }

    private let docKey = "cloud.doc.v1"
    private let stateKey = "cloud.state.v1"
    private let maxBytes = 900_000
    private let store = NSUbiquitousKeyValueStore.default
    private let registry: SourceRegistry
    private let playlists: PlaylistManager
    private var syncing = false
    private var cancellables: Set<AnyCancellable> = []
    private var pendingWork: DispatchWorkItem?

    @Published private(set) var lastSync: Date?
    @Published private(set) var lastMessage = "아직 동기화하지 않았습니다"

    /// iCloud 에 로그인돼 있고 앱에 iCloud 권한이 있는가
    var isAvailable: Bool { FileManager.default.ubiquityIdentityToken != nil }

    nonisolated init(registry: SourceRegistry, playlists: PlaylistManager) {
        self.registry = registry
        self.playlists = playlists
    }

    func start() {
        NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)
            .sink { [weak self] _ in self?.sync(reason: "iCloud 변경") }
            .store(in: &cancellables)
        // 내 변경은 잠깐 모았다가 올린다
        playlists.$playlists.dropFirst().sink { [weak self] _ in self?.scheduleSync() }.store(in: &cancellables)
        registry.$sources.dropFirst().sink { [weak self] _ in self?.scheduleSync() }.store(in: &cancellables)
        store.synchronize()
        sync(reason: "시작")
    }

    private func scheduleSync() {
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.sync(reason: "변경") }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    // MARK: - 동기화

    func sync(reason: String) {
        guard !syncing else { return }
        guard isAvailable else { lastMessage = "iCloud 에 로그인되어 있지 않습니다"; return }
        syncing = true
        defer { syncing = false }

        var doc = (store.data(forKey: docKey).flatMap { try? JSONDecoder().decode(Doc.self, from: $0) }) ?? Doc()
        var state = (UserDefaults.standard.data(forKey: stateKey).flatMap { try? JSONDecoder().decode(State.self, from: $0) }) ?? State()

        let localPlaylists = Dictionary(uniqueKeysWithValues: playlists.playlists
            .filter { $0.id != PlaylistManager.playedID }.map { ($0.id.uuidString, $0) })
        let localSMB = Dictionary(uniqueKeysWithValues: registry.smbConfigs.map { ($0.id.uuidString, $0) })

        var cloudChanged = false
        var applied = 0
        cloudChanged = merge(local: localPlaylists, cloud: &doc.playlists, known: &state.playlists,
                             firstSightUnion: { id, l, c in
                                 // 기본 즐겨찾기는 처음 만났을 때 양쪽 곡을 합친다
                                 guard id == PlaylistManager.favoritesID.uuidString, var merged = c else { return nil }
                                 for e in l.entries where !merged.entries.contains(where: { $0.id == e.id }) { merged.entries.append(e) }
                                 return merged
                             },
                             apply: { id, value in
                                 guard let uuid = UUID(uuidString: id) else { return }
                                 self.playlists.applyCloud(id: uuid, playlist: value); applied += 1
                             }) || cloudChanged
        cloudChanged = merge(local: localSMB, cloud: &doc.smb, known: &state.smb,
                             firstSightUnion: { _, _, _ in nil },
                             apply: { id, value in
                                 guard let uuid = UUID(uuidString: id) else { return }
                                 self.registry.applyCloudSMB(id: uuid, config: value); applied += 1
                             }) || cloudChanged

        if let data = try? JSONEncoder().encode(state) { UserDefaults.standard.set(data, forKey: stateKey) }
        if cloudChanged {
            if let data = try? JSONEncoder().encode(doc), data.count <= maxBytes {
                store.set(data, forKey: docKey)
                store.synchronize()
            } else {
                DiagnosticsLog.log("icloud", "동기화 데이터가 너무 커서(900KB 초과) 올리지 못했습니다")
                lastMessage = "플레이리스트가 너무 커서 iCloud 에 올리지 못했습니다"
                return
            }
        }
        lastSync = Date()
        lastMessage = "동기화됨 (플레이리스트 \(localPlaylists.count) · SMB \(localSMB.count))"
        if cloudChanged || applied > 0 {
            DiagnosticsLog.log("icloud", "\(reason): 올림 \(cloudChanged ? "예" : "아니오"), 받아서 반영 \(applied)건")
        }
    }

    /// 한 종류(플레이리스트 또는 SMB)를 합친다. 클라우드에 올려야 할 변경이 있으면 true.
    private func merge<T: Codable & Equatable>(
        local: [String: T], cloud: inout [String: Item<T>], known: inout [String: Known],
        firstSightUnion: (String, T, T?) -> T?, apply: (String, T?) -> Void
    ) -> Bool {
        var changed = false
        let now = Date()
        for id in Set(local.keys).union(cloud.keys).union(known.keys) {
            let l = local[id], k = known[id], c = cloud[id]
            // 이 기기의 값과 마지막으로 바뀐 시각
            let localMod: Date
            if let l {
                let h = Self.hash(l)
                if let k, !k.deleted, k.hash == h { localMod = k.modified }
                else if k == nil, let c, c.value != nil {
                    // 이 기기가 처음 보는 항목인데 클라우드에 이미 있다 → 클라우드 쪽을 받는다(새 기기가 덮어쓰지 않게)
                    if let merged = firstSightUnion(id, l, c.value) {
                        apply(id, merged)
                        known[id] = Known(hash: Self.hash(merged), modified: now, deleted: false)
                        cloud[id] = Item(value: merged, modified: now); changed = true
                    } else {
                        apply(id, c.value)
                        known[id] = Known(hash: Self.hash(c.value!), modified: c.modified, deleted: false)
                    }
                    continue
                } else { localMod = now; known[id] = Known(hash: h, modified: now, deleted: false) }
            } else if let k {
                if k.deleted { localMod = k.modified }
                else { localMod = now; known[id] = Known(hash: "", modified: now, deleted: true) }
            } else {
                // 이 기기엔 없고 처음 보는 항목: 클라우드에 있으면 받는다
                if let c {
                    apply(id, c.value)
                    known[id] = Known(hash: c.value.map(Self.hash) ?? "", modified: c.modified, deleted: c.value == nil)
                }
                continue
            }
            guard let c else {
                cloud[id] = Item(value: l, modified: localMod); changed = true
                continue
            }
            if c.modified > localMod.addingTimeInterval(0.5) {
                apply(id, c.value)
                known[id] = Known(hash: c.value.map(Self.hash) ?? "", modified: c.modified, deleted: c.value == nil)
            } else if localMod > c.modified.addingTimeInterval(0.5) {
                cloud[id] = Item(value: l, modified: localMod); changed = true
            }
        }
        return changed
    }

    private static func hash<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let data = (try? enc.encode(value)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
