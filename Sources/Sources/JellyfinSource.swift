import Foundation

/// A source backed by a Jellyfin server. Browsing follows the server's library folders; files are
/// played from their original bytes (`static=true`, no transcoding), streamed with HTTP ranges.
///
/// A path is the chain of item ids from the library to the item ("<library>/<folder>/<track>.<ext>");
/// only the last id matters when a path is resolved, and a track's file extension tells the player its format.
final class JellyfinSource: FileSource, ByteStreamingSource, MediaServerBacked {
    let id: String
    let displayName: String
    let kind: SourceKind = .mediaServer
    let symbolName = "server.rack"
    let mediaConfig: MediaServerConfig
    private let auth: JellyfinAuth

    init(config: MediaServerConfig, password: String) {
        self.id = config.sourceID
        self.displayName = config.displayName
        self.mediaConfig = config
        self.auth = JellyfinAuth(address: config.address, username: config.username, password: password)
    }

    // MARK: Paths

    /// The Jellyfin item id a path ends with (its extension, if any, is dropped).
    static func itemID(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    private static func child(_ parent: String, _ id: String) -> String { parent.isEmpty ? id : parent + "/" + id }

    // MARK: FileSource

    func list(path: String) async throws -> [FileItem] {
        if path.isEmpty {
            let uid = try await auth.session().userId
            let views: ItemsResponse = try await getJSON("/Users/\(uid)/Views", [])
            return views.items.compactMap { view in
                // Music libraries only (a library without a type is shown too: it may hold music).
                if let type = view.collectionType, type != "music" { return nil }
                return FileItem(path: view.id, name: view.name ?? view.id, kind: .directory, size: nil, modified: nil)
            }.sortedForBrowsing()
        }
        let uid = try await auth.session().userId
        let parentID = Self.itemID(path)
        var items: [FileItem] = []
        var start = 0
        while true {
            let page: ItemsResponse = try await getJSON("/Items", [
                URLQueryItem(name: "UserId", value: uid),
                URLQueryItem(name: "ParentId", value: parentID),
                URLQueryItem(name: "SortBy", value: "ParentIndexNumber,IndexNumber,SortName"),
                URLQueryItem(name: "SortOrder", value: "Ascending"),
                URLQueryItem(name: "Fields", value: "Path,MediaSources"),
                URLQueryItem(name: "StartIndex", value: String(start)),
                URLQueryItem(name: "Limit", value: "500"),
            ])
            for entry in page.items {
                if let item = fileItem(entry, parentPath: path) { items.append(item) }
            }
            start += page.items.count
            if page.items.isEmpty || start >= (page.total ?? 0) { break }
        }
        // folders first, each group in the server's order (disc, track number, name)
        return items.filter { $0.kind == .directory } + items.filter { $0.kind != .directory }
    }

    /// Albums, folders and tracks whose name matches, found by the server's own search.
    func search(terms: [String], limit: Int) async -> [FileItem] {
        let text = terms.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let uid = try? await auth.session().userId else { return [] }
        let page: ItemsResponse? = try? await getJSON("/Items", [
            URLQueryItem(name: "UserId", value: uid),
            URLQueryItem(name: "SearchTerm", value: text),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: "MusicAlbum,Audio,Folder"),
            URLQueryItem(name: "Fields", value: "Path,MediaSources"),
            URLQueryItem(name: "Limit", value: String(max(1, limit))),
        ])
        let found = (page?.items ?? []).compactMap { fileItem($0, parentPath: "") }
        return found.filter { $0.kind == .directory } + found.filter { $0.kind != .directory }
    }

    private func fileItem(_ entry: ItemDTO, parentPath: String) -> FileItem? {
        let name = entry.name ?? entry.id
        if entry.type == "Audio" {
            guard let ext = Self.audioExtension(entry) else { return nil }
            let prefix = entry.indexNumber.map { String(format: "%02d ", $0) } ?? ""
            let fileName = prefix + name + "." + ext
            guard FileItem.kind(forName: fileName, isDirectory: false) == .audio else { return nil }
            return FileItem(path: Self.child(parentPath, entry.id + "." + ext), name: fileName, kind: .audio,
                            size: entry.mediaSources?.first?.size, modified: nil)
        }
        guard entry.isFolder == true else { return nil }
        return FileItem(path: Self.child(parentPath, entry.id), name: name, kind: .directory, size: nil, modified: nil)
    }

    /// The format of a track: the extension of its file on the server, else the container name.
    private static func audioExtension(_ entry: ItemDTO) -> String? {
        let known = FileItem.audioExtensions
        if let path = entry.path {
            let ext = (path as NSString).pathExtension.lowercased()
            if known.contains(ext) { return ext }
        }
        let containers = (entry.container ?? entry.mediaSources?.first?.container ?? "")
            .lowercased().split(separator: ",").map(String.init)
        return containers.first { known.contains($0) }
    }

    func fileURL(forPath path: String) async throws -> URL {
        let request = try await streamRequest(path)
        return try await HTTPSupport.download(request, named: (path as NSString).lastPathComponent)
    }

    func openByteStream(forPath path: String) async throws -> ByteSource {
        let request = try await streamRequest(path)
        let size = try await HTTPSupport.probeSize(request)
        return HTTPByteSource(request: request, size: size)
    }

    private func streamRequest(_ path: String) async throws -> URLRequest {
        try await request("/Audio/\(Self.itemID(path))/stream", [URLQueryItem(name: "static", value: "true")])
    }

    /// Verifies the address and login by listing the libraries.
    func testConnection() async throws {
        _ = try await list(path: "")
    }

    // MARK: Requests

    private func request(_ path: String, _ query: [URLQueryItem]) async throws -> URLRequest {
        let session = try await auth.session()
        return await auth.makeRequest(path: path, query: query, token: session.token)
    }

    private func getJSON<T: Decodable>(_ path: String, _ query: [URLQueryItem]) async throws -> T {
        for attempt in 0..<2 {
            let req = try await request(path, query)
            let (data, http) = try await HTTPSupport.data(req)
            if http.statusCode == 401, attempt == 0 { await auth.invalidate(); continue }
            guard (200..<300).contains(http.statusCode) else {
                throw FileSourceError.serverFailure("HTTP \(http.statusCode)")
            }
            do { return try JSONDecoder().decode(T.self, from: data) }
            catch { throw FileSourceError.serverFailure("응답을 해석하지 못했습니다") }
        }
        throw FileSourceError.serverFailure("로그인할 수 없습니다")
    }
}

// MARK: - Cover art (list thumbnails): ranged reads of the file's own tags, else the folder's picture

extension JellyfinSource: ArtworkReadingSource {
    func readArtworkBytes(path: String, offset: UInt64, length: Int) async throws -> Data {
        var req = try await streamRequest(path)
        req.setValue("bytes=\(offset)-\(offset + UInt64(length) - 1)", forHTTPHeaderField: "Range")
        let (data, http) = try await HTTPSupport.data(req)
        if http.statusCode == 206 { return data }
        guard http.statusCode == 200 else { throw FileSourceError.serverFailure("HTTP \(http.statusCode)") }
        return Data(data.dropFirst(Int(min(UInt64(data.count), offset))).prefix(length))
    }

    /// The folder (album) picture the server holds, shown as a pseudo image file called cover.jpg.
    func folderImages(path folder: String) async throws -> [(path: String, name: String, size: Int64)] {
        guard !folder.isEmpty else { return [] }
        let uid = try await auth.session().userId
        let item: ItemDTO = try await getJSON("/Users/\(uid)/Items/\(Self.itemID(folder))", [])
        guard item.imageTags?["Primary"] != nil else { return [] }
        return [(folder + "/@cover", "cover.jpg", 1)]
    }

    func readSmallFile(path: String) async throws -> Data {
        let parent = (path as NSString).deletingLastPathComponent
        let req = try await request("/Items/\(Self.itemID(parent))/Images/Primary",
                                    [URLQueryItem(name: "maxWidth", value: "800")])
        return try await HTTPSupport.okData(req)
    }

    func folderSubdirs(path: String) async throws -> [String] { [] }
    func saveFolderCover(folder: String, data: Data) async -> Bool { false }
    func removeAppFolderCover(folder: String) async -> Bool { false }
}

// MARK: - Login and request building

actor JellyfinAuth {
    private let base: URL?
    private let username: String
    private let password: String
    private var token: String?
    private var userID: String?

    init(address: String, username: String, password: String) {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.lowercased().hasPrefix("http") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        // Jellyfin listens on 8096 by default: an address typed without a port means that, not port 80.
        if var parts = URLComponents(string: text), parts.port == nil, parts.scheme == "http", parts.path.isEmpty {
            parts.port = 8096
            text = parts.string ?? text
        }
        self.base = URL(string: text)
        self.username = username
        self.password = password
    }

    private static var deviceID: String {
        let key = "apphone.deviceId"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: key)
        return new
    }

    private func authorizationHeader(token: String? = nil) -> String {
        var value = "MediaBrowser Client=\"AP-Phone\", Device=\"iPhone\", DeviceId=\"\(Self.deviceID)\", Version=\"1.0\""
        if let token { value += ", Token=\"\(token)\"" }
        return value
    }

    func invalidate() { token = nil; userID = nil }

    func makeRequest(path: String, query: [URLQueryItem], token: String) -> URLRequest {
        var components = URLComponents(url: base ?? URL(fileURLWithPath: "/"), resolvingAgainstBaseURL: false) ?? URLComponents()
        let basePath = components.path
        components.path = basePath + path
        components.queryItems = query.isEmpty ? nil : query
        var req = URLRequest(url: components.url ?? URL(fileURLWithPath: "/"))
        // Newer servers read "Authorization"; older ones only the X-Emby-* headers. Send both.
        req.setValue(authorizationHeader(token: token), forHTTPHeaderField: "Authorization")
        req.setValue(authorizationHeader(token: token), forHTTPHeaderField: "X-Emby-Authorization")
        req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        return req
    }

    /// A valid login (signing in when needed).
    func session() async throws -> (token: String, userId: String) {
        if let token, let userID { return (token, userID) }
        guard let base else { throw FileSourceError.serverFailure("서버 주소가 올바르지 않습니다") }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
        let basePath = components.path
        components.path = basePath + "/Users/AuthenticateByName"
        guard let url = components.url else { throw FileSourceError.serverFailure("서버 주소가 올바르지 않습니다") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(authorizationHeader(), forHTTPHeaderField: "Authorization")
        req.setValue(authorizationHeader(), forHTTPHeaderField: "X-Emby-Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])
        let (data, http) = try await HTTPSupport.data(req)
        if http.statusCode == 401 {
            let detail = String(data: data.prefix(120), encoding: .utf8) ?? ""
            throw FileSourceError.serverFailure("로그인이 거절되었습니다(401). 사용자 이름·비밀번호를 확인하세요. \(detail)")
        }
        if http.statusCode == 400 {
            let detail = String(data: data.prefix(160), encoding: .utf8) ?? ""
            throw FileSourceError.serverFailure("로그인 요청이 거절되었습니다(400) \(detail)")
        }
        guard (200..<300).contains(http.statusCode) else { throw FileSourceError.serverFailure("HTTP \(http.statusCode)") }
        guard let reply = try? JSONDecoder().decode(AuthReply.self, from: data) else {
            throw FileSourceError.serverFailure("Jellyfin 서버가 아닙니다")
        }
        token = reply.accessToken
        userID = reply.user.id
        return (reply.accessToken, reply.user.id)
    }

    private struct AuthReply: Decodable {
        let accessToken: String
        let user: User
        struct User: Decodable { let id: String
            enum CodingKeys: String, CodingKey { case id = "Id" } }
        enum CodingKeys: String, CodingKey { case accessToken = "AccessToken", user = "User" }
    }
}

// MARK: - JSON

private struct ItemsResponse: Decodable {
    let items: [ItemDTO]
    let total: Int?
    enum CodingKeys: String, CodingKey { case items = "Items", total = "TotalRecordCount" }
}

private struct ItemDTO: Decodable {
    let id: String
    let name: String?
    let type: String?
    let isFolder: Bool?
    let container: String?
    let path: String?
    let indexNumber: Int?
    let collectionType: String?
    let imageTags: [String: String]?
    let mediaSources: [MediaSourceDTO]?

    struct MediaSourceDTO: Decodable {
        let size: Int64?
        let container: String?
        enum CodingKeys: String, CodingKey { case size = "Size", container = "Container" }
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", type = "Type", isFolder = "IsFolder", container = "Container",
             path = "Path", indexNumber = "IndexNumber", collectionType = "CollectionType",
             imageTags = "ImageTags", mediaSources = "MediaSources"
    }
}

/// A source created from a `MediaServerConfig` (so the registry can persist and remove it).
protocol MediaServerBacked: AnyObject {
    var mediaConfig: MediaServerConfig { get }
}
