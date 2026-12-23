import Foundation

/// 파일 플레이리스트를 파일 하나로 내보내고 되돌린다. 음악 파일과 비밀번호는 들어가지 않는다.
struct PlaylistBackup: Codable, Equatable {
    static let kindName = "allplayer.playlists"
    static let currentVersion = 1

    var kind = PlaylistBackup.kindName
    var version = PlaylistBackup.currentVersion
    var created: Date
    var playlists: [Playlist]
    /// 소스 번호 → 이름. 외장하드를 다시 등록하면 번호가 바뀌므로, 되돌릴 때 이름으로 새 번호를 찾는다.
    var sourceNames: [String: String]

    enum ReadError: LocalizedError {
        case notABackup, newerVersion
        var errorDescription: String? {
            switch self {
            case .notABackup: return "AllPlayer 플레이리스트 백업 파일이 아닙니다."
            case .newerVersion: return "더 새로운 버전의 앱에서 만든 백업입니다. 앱을 업데이트한 뒤 다시 하세요."
            }
        }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    static func read(_ data: Data) throws -> PlaylistBackup {
        struct Header: Decodable { let kind: String; let version: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data), header.kind == kindName else { throw ReadError.notABackup }
        guard header.version <= currentVersion else { throw ReadError.newerVersion }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let backup = try? decoder.decode(PlaylistBackup.self, from: data) else { throw ReadError.notABackup }
        return backup
    }

    /// 지금 등록된 소스(번호 → 이름)에 맞춘 플레이리스트. 번호가 없어졌고 같은 이름의 소스가 하나뿐이면 그 소스로 잇는다.
    func resolved(for current: [String: String]) -> [Playlist] {
        func resolve(_ id: String) -> String {
            guard current[id] == nil, let name = sourceNames[id] else { return id }
            let same = current.filter { $0.value == name }
            return same.count == 1 ? same.first!.key : id
        }
        return playlists.map { list in
            var out = list
            out.entries = list.entries.map { PlaylistEntry(sourceID: resolve($0.sourceID), path: $0.path, title: $0.title) }
            return out
        }
    }
}

extension PlaylistManager {
    struct RestoreResult: Equatable {
        var added = 0
        var favorites = 0
        var unchanged = 0
    }

    /// 백업할 내용. 'Played'(재생 기록)는 뺀다.
    func makeBackup(sourceNames: [String: String], now: Date = Date()) -> PlaylistBackup {
        PlaylistBackup(created: now, playlists: playlists.filter { $0.id != Self.playedID }, sourceNames: sourceNames)
    }

    /// 백업을 되돌린다. 지금 있는 플레이리스트는 지우거나 바꾸지 않는다:
    /// 없어진 것은 다시 넣고, 내용이 달라진 것은 "이름 (백업)" 으로 따로 넣고, 즐겨찾기는 빠진 곡만 더한다.
    func restore(_ backup: PlaylistBackup, sourceNames: [String: String]) -> RestoreResult {
        var result = RestoreResult()
        var next = playlists
        for var list in backup.resolved(for: sourceNames) where list.id != Self.playedID {
            if list.id == Self.favoritesID {
                guard let i = next.firstIndex(where: { $0.id == Self.favoritesID }) else { continue }
                var known = Set(next[i].entries.map(\.id))
                for entry in list.entries where known.insert(entry.id).inserted {
                    next[i].entries.append(entry)
                    result.favorites += 1
                }
                continue
            }
            let copyName = list.name + " (백업)"
            if let mine = next.first(where: { $0.id == list.id }) {
                let same = mine.entries == list.entries || list.entries.isEmpty
                    || next.contains { $0.name == copyName && $0.entries == list.entries }
                if same { result.unchanged += 1; continue }
                list = Playlist(name: copyName, entries: list.entries)
            } else if next.contains(where: { $0.name == list.name && $0.entries == list.entries }) {
                result.unchanged += 1   // 최근 삭제에서 이미 되살려 번호만 다른 것
                continue
            }
            next.append(list)
            result.added += 1
        }
        replaceAll(next)
        return result
    }
}
