import Foundation
import SwiftUI

/// Owns the user's playlists and their persistence. All mutations write through
/// to `PlaylistStore` so changes survive relaunches.
@MainActor
final class PlaylistManager: ObservableObject {
    @Published private(set) var playlists: [Playlist] = []

    /// 최근에 지운 플레이리스트(복구용). 지운 날로부터 30일 뒤 저절로 사라진다.
    struct Trashed: Codable, Hashable, Identifiable {
        var playlist: Playlist
        var deletedAt: Date
        var id: UUID { playlist.id }
    }
    @Published private(set) var trash: [Trashed] = []
    static let trashDays = 30
    private let trashKey = "fwplayer.playlistTrash"

    private let store: PlaylistStore

    /// `defaults` is where playlists are saved (tests pass their own).
    init(defaults: UserDefaults = .standard) {
        store = PlaylistStore(defaults: defaults)
    }

    /// The built-in Favorites playlist: always kept first and never deletable.
    static let favoritesID = UUID(uuidString: "FA000000-0000-0000-0000-000000000001")!
    static let favoritesName = "Favorites"

    /// The built-in Played playlist: every track you've played, oldest first
    /// (most recent last). Always kept second and never deletable or renamable.
    static let playedID = UUID(uuidString: "FA000000-0000-0000-0000-000000000002")!
    static let playedName = "Played"
    /// Most entries kept in Played; the oldest are dropped beyond this.
    static let playedLimit = 1000

    static func isBuiltIn(_ id: UUID) -> Bool { id == favoritesID || id == playedID }

    func load() {
        loadTrash()
        playlists = store.load()
        ensureFavoritesFirst()
        ensurePlayedSecond()
        migratePlayedToNewestFirst()
    }

    private static let playedNewestFirstKey = "playedNewestFirst"

    /// Played used to be stored oldest first; it is now newest first. Flip a list saved the
    /// old way, once.
    private func migratePlayedToNewestFirst() {
        guard !store.defaults.bool(forKey: Self.playedNewestFirstKey) else { return }
        store.defaults.set(true, forKey: Self.playedNewestFirstKey)
        guard let index = playlists.firstIndex(where: { $0.id == Self.playedID }),
              playlists[index].entries.count > 1 else { return }
        playlists[index].entries.reverse()
        persist()
    }

    /// Guarantees a Played playlist exists and sits right after Favorites.
    private func ensurePlayedSecond() {
        let target = min(1, playlists.count)
        if let index = playlists.firstIndex(where: { $0.id == Self.playedID }) {
            if index != target {
                let played = playlists.remove(at: index)
                playlists.insert(played, at: min(1, playlists.count))
                persist()
            }
        } else {
            playlists.insert(Playlist(id: Self.playedID, name: Self.playedName), at: target)
            persist()
        }
    }

    /// Records a track in Played, newest first: moved to the top if it was already there.
    func recordPlayed(_ track: Track) {
        guard let index = playlists.firstIndex(where: { $0.id == Self.playedID }) else { return }
        let entry = PlaylistEntry(track: track)
        playlists[index].entries.removeAll { $0.id == entry.id }
        playlists[index].entries.insert(entry, at: 0)
        let excess = playlists[index].entries.count - Self.playedLimit
        if excess > 0 { playlists[index].entries.removeLast(excess) }
        persist()
    }

    /// Guarantees a Favorites playlist exists and is the first entry.
    private func ensureFavoritesFirst() {
        if let index = playlists.firstIndex(where: { $0.id == Self.favoritesID }) {
            if index != 0 {
                let favorites = playlists.remove(at: index)
                playlists.insert(favorites, at: 0)
                persist()
            }
        } else {
            playlists.insert(Playlist(id: Self.favoritesID, name: Self.favoritesName), at: 0)
            persist()
        }
    }

    var favorites: Playlist? { playlist(for: Self.favoritesID) }

    func isFavorite(_ track: Track) -> Bool { contains(track, in: Self.favoritesID) }

    /// Adds/removes the track from Favorites. Returns whether it's now a favorite.
    @discardableResult
    func toggleFavorite(_ track: Track) -> Bool {
        if isFavorite(track) {
            remove(track, from: Self.favoritesID)
            return false
        }
        add(track, to: Self.favoritesID)
        return true
    }

    func playlist(for id: UUID) -> Playlist? {
        playlists.first { $0.id == id }
    }

    @discardableResult
    func create(name: String) -> Playlist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlist = Playlist(name: trimmed.isEmpty ? "New Playlist" : trimmed)
        playlists.append(playlist)
        persist()
        return playlist
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, id != Self.playedID else { return }
        playlists[index].name = trimmed
        persist()
    }

    func delete(_ id: UUID) {
        guard !Self.isBuiltIn(id) else { return }   // Favorites and Played can't be deleted
        if let p = playlists.first(where: { $0.id == id }) { moveToTrash(p) }
        playlists.removeAll { $0.id == id }
        persist()
    }

    // MARK: 최근 삭제

    private func loadTrash() {
        let all = (store.defaults.data(forKey: trashKey).flatMap { try? JSONDecoder().decode([Trashed].self, from: $0) }) ?? []
        trash = Self.pruned(all, now: Date())
    }

    private func saveTrash() {
        if let data = try? JSONEncoder().encode(trash) { store.defaults.set(data, forKey: trashKey) }
    }

    /// 보관 기간(30일)이 지난 것을 뺀다
    static func pruned(_ items: [Trashed], now: Date) -> [Trashed] {
        let limit = TimeInterval(trashDays * 24 * 3600)
        return items.filter { now.timeIntervalSince($0.deletedAt) < limit }
    }

    /// 곡이 하나라도 있는 플레이리스트만 보관한다(빈 것은 복구할 가치가 없다)
    private func moveToTrash(_ playlist: Playlist) {
        guard !playlist.entries.isEmpty else { return }
        trash.removeAll { $0.id == playlist.id }
        trash.insert(Trashed(playlist: playlist, deletedAt: Date()), at: 0)
        trash = Self.pruned(trash, now: Date())
        saveTrash()
    }

    /// 최근 삭제에서 되살린다(같은 id 가 이미 있으면 새 id 로)
    @discardableResult
    func restore(_ id: UUID) -> Bool {
        guard let item = trash.first(where: { $0.id == id }) else { return false }
        var p = item.playlist
        if playlists.contains(where: { $0.id == p.id }) { p = Playlist(name: p.name, entries: p.entries) }
        playlists.append(p)
        trash.removeAll { $0.id == id }
        persist()
        saveTrash()
        return true
    }

    func purgeTrash(_ id: UUID) {
        trash.removeAll { $0.id == id }
        saveTrash()
    }

    /// Appends a track, skipping it if the same file is already in the playlist.
    /// Returns whether the track was added.
    @discardableResult
    func add(_ track: Track, to id: UUID) -> Bool {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return false }
        let entry = PlaylistEntry(track: track)
        guard !playlists[index].entries.contains(where: { $0.id == entry.id }) else { return false }
        playlists[index].entries.append(entry)
        persist()
        return true
    }

    func remove(_ track: Track, from id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        let entryID = PlaylistEntry(track: track).id
        playlists[index].entries.removeAll { $0.id == entryID }
        persist()
    }

    func contains(_ track: Track, in id: UUID) -> Bool {
        guard let playlist = playlist(for: id) else { return false }
        let entryID = PlaylistEntry(track: track).id
        return playlist.entries.contains { $0.id == entryID }
    }

    func removeEntries(at offsets: IndexSet, from id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }),
              !offsets.isEmpty, offsets.allSatisfy({ playlists[index].entries.indices.contains($0) })
        else { return }
        playlists[index].entries.remove(atOffsets: offsets)
        persist()
    }

    /// Empties a playlist (the playlist itself, and the audio files, stay).
    func removeAll(from id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }),
              !playlists[index].entries.isEmpty else { return }
        playlists[index].entries.removeAll()
        persist()
    }

    func moveEntries(from offsets: IndexSet, to destination: Int, in id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }),
              QueueIndex.canMove(offsets, to: destination, count: playlists[index].entries.count)
        else { return }
        playlists[index].entries.move(fromOffsets: offsets, toOffset: destination)
        persist()
    }

    /// iCloud 에서 온 변경을 반영한다(없으면 추가, 있으면 교체, playlist 가 nil 이면 삭제). 기본 플레이리스트는 지우지 않는다.
    func applyCloud(id: UUID, playlist: Playlist?) {
        if let playlist {
            if let i = playlists.firstIndex(where: { $0.id == id }) { playlists[i] = playlist }
            else { playlists.append(playlist) }
        } else {
            guard !Self.isBuiltIn(id) else { return }
            if let p = playlists.first(where: { $0.id == id }) { moveToTrash(p) }   // 다른 기기에서 지워도 여기서 복구할 수 있다
            playlists.removeAll { $0.id == id }
        }
        persist()
    }

    /// 백업을 되돌린 결과를 한 번에 반영한다(`PlaylistBackup.swift`).
    func replaceAll(_ lists: [Playlist]) {
        guard lists != playlists else { return }
        playlists = lists
        persist()
    }

    private func persist() {
        store.save(playlists)
    }
}
