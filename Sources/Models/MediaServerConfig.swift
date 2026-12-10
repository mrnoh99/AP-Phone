import Foundation
import CryptoKit

/// A music server reached over HTTP: a Jellyfin server (its own API) or any DLNA/UPnP media
/// server (ContentDirectory). The password, if any, lives in the Keychain, never here.
struct MediaServerConfig: Identifiable, Codable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        case jellyfin
        case dlna
    }

    let id: UUID
    var kind: Kind
    var displayName: String
    /// Jellyfin: the server address (e.g. http://192.168.0.10:8096). DLNA: the device description URL
    /// (e.g. http://192.168.0.10:8200/rootDesc.xml).
    var address: String
    /// Jellyfin only.
    var username: String

    init(id: UUID = UUID(), kind: Kind, displayName: String, address: String, username: String = "") {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.address = address
        self.username = username
    }

    /// The same server (kind, address, user) always gets the same id, so playlists that hold its tracks
    /// keep working after the server is removed and added again.
    static func stableID(kind: Kind, address: String, username: String) -> UUID {
        var a = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while a.hasSuffix("/") { a.removeLast() }
        let digest = SHA256.hash(data: Data("\(kind.rawValue)|\(a)|\(username.lowercased())".utf8))
        let b = Array(digest.prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// Stable identifier used as the `FileSource.id` for this server.
    var sourceID: String { "media:" + id.uuidString }

    /// The keychain account holding this server's password.
    var passwordAccount: String { "media-" + id.uuidString }
}
