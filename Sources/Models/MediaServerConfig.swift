import Foundation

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

    /// Stable identifier used as the `FileSource.id` for this server.
    var sourceID: String { "media:" + id.uuidString }

    /// The keychain account holding this server's password.
    var passwordAccount: String { "media-" + id.uuidString }
}
