import Foundation

/// A source backed by a DLNA / UPnP media server (ContentDirectory service): browsing with SOAP
/// `Browse`, playing the HTTP resource of each item with ranged reads.
///
/// A path is the chain of object ids ("<container>/<container>/<item>.<ext>"), each id percent-encoded;
/// only the last one matters when a path is resolved. The extension tells the player the format.
final class DLNASource: FileSource, ByteStreamingSource, MediaServerBacked {
    let id: String
    let displayName: String
    let kind: SourceKind = .mediaServer
    let symbolName = "server.rack"
    let mediaConfig: MediaServerConfig
    private let control: DLNAControl

    init(config: MediaServerConfig) {
        self.id = config.sourceID
        self.displayName = config.displayName
        self.mediaConfig = config
        self.control = DLNAControl(descriptionAddress: config.address)
    }

    // MARK: Paths

    static func encode(_ objectID: String) -> String {
        objectID.addingPercentEncoding(withAllowedCharacters: DLNAPath.allowed) ?? objectID
    }

    static func decode(_ component: String) -> String {
        component.removingPercentEncoding ?? component
    }

    /// The object id a path ends with (an item's file extension is dropped).
    static func objectID(_ path: String) -> String {
        if path.isEmpty { return "0" }
        let last = (path as NSString).lastPathComponent
        let ext = (last as NSString).pathExtension
        let stem = FileItem.audioExtensions.contains(ext.lowercased()) ? (last as NSString).deletingPathExtension : last
        return decode(stem)
    }

    // MARK: FileSource

    func list(path: String) async throws -> [FileItem] {
        let parentID = Self.objectID(path)
        var items: [FileItem] = []
        var start = 0
        while true {
            let page = try await control.browse(objectID: parentID, children: true, start: start, count: 500)
            for entry in page.entries {
                if let item = fileItem(entry, parentPath: path) { items.append(item) }
            }
            start += max(page.numberReturned, page.entries.count)
            if page.entries.isEmpty || page.numberReturned == 0 { break }
            if page.total > 0 ? start >= page.total : page.numberReturned < 500 { break }
        }
        return items.filter { $0.kind == .directory } + items.filter { $0.kind != .directory }
    }

    private func fileItem(_ entry: DLNAEntry, parentPath: String) -> FileItem? {
        let child = Self.encode(entry.id)
        if entry.isContainer {
            return FileItem(path: parentPath.isEmpty ? child : parentPath + "/" + child,
                            name: entry.title, kind: .directory, size: nil, modified: nil)
        }
        guard entry.isAudio, let resource = entry.audioResource, let ext = resource.fileExtension else { return nil }
        let name = entry.title + "." + ext
        guard FileItem.kind(forName: name, isDirectory: false) == .audio else { return nil }
        let path = (parentPath.isEmpty ? child : parentPath + "/" + child) + "." + ext
        return FileItem(path: path, name: name, kind: .audio, size: resource.size, modified: nil)
    }

    func fileURL(forPath path: String) async throws -> URL {
        let url = try await resourceURL(path)
        return try await HTTPSupport.download(URLRequest(url: url), named: (path as NSString).lastPathComponent)
    }

    func openByteStream(forPath path: String) async throws -> ByteSource {
        let request = URLRequest(url: try await resourceURL(path))
        let size = try await HTTPSupport.probeSize(request)
        return HTTPByteSource(request: request, size: size)
    }

    private func resourceURL(_ path: String) async throws -> URL {
        let objectID = Self.objectID(path)
        let page = try await control.browse(objectID: objectID, children: false, start: 0, count: 1)
        guard let url = page.entries.first?.audioResource?.url else {
            throw FileSourceError.serverFailure("재생할 주소를 찾지 못했습니다")
        }
        return url
    }

    /// Verifies the address by reading the top level.
    func testConnection() async throws {
        _ = try await control.browse(objectID: "0", children: true, start: 0, count: 1)
    }
}

extension DLNASource: ArtworkReadingSource {
    func readArtworkBytes(path: String, offset: UInt64, length: Int) async throws -> Data {
        var req = URLRequest(url: try await resourceURL(path))
        req.setValue("bytes=\(offset)-\(offset + UInt64(length) - 1)", forHTTPHeaderField: "Range")
        let (data, http) = try await HTTPSupport.data(req)
        if http.statusCode == 206 { return data }
        guard http.statusCode == 200 else { throw FileSourceError.serverFailure("HTTP \(http.statusCode)") }
        return Data(data.dropFirst(Int(min(UInt64(data.count), offset))).prefix(length))
    }

    func folderImages(path folder: String) async throws -> [(path: String, name: String, size: Int64)] { [] }
    func readSmallFile(path: String) async throws -> Data { throw FileSourceError.serverFailure("지원하지 않습니다") }
    func folderSubdirs(path: String) async throws -> [String] { [] }
    func saveFolderCover(folder: String, data: Data) async -> Bool { false }
    func removeAppFolderCover(folder: String) async -> Bool { false }
}

enum DLNAPath {
    static let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
}

// MARK: - SOAP

/// Talks to the server's ContentDirectory service.
actor DLNAControl {
    private let descriptionAddress: String
    private var controlURL: URL?

    init(descriptionAddress: String) {
        self.descriptionAddress = descriptionAddress
    }

    struct Page {
        var entries: [DLNAEntry]
        var numberReturned: Int
        var total: Int
    }

    func browse(objectID: String, children: Bool, start: Int, count: Int) async throws -> Page {
        let url = try await resolveControlURL()
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"", forHTTPHeaderField: "SOAPACTION")
        req.httpBody = Data(Self.browseEnvelope(objectID: objectID, children: children, start: start, count: count).utf8)
        let data = try await HTTPSupport.okData(req)
        let reply = DLNAParser.parseBrowseReply(data)
        guard let didl = reply.result else { throw FileSourceError.serverFailure("서버의 응답을 해석하지 못했습니다") }
        return Page(entries: DLNAParser.parseDIDL(Data(didl.utf8)),
                    numberReturned: reply.numberReturned, total: reply.totalMatches)
    }

    static func browseEnvelope(objectID: String, children: Bool, start: Int, count: Int) -> String {
        let escaped = objectID
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1"><ObjectID>\(escaped)</ObjectID><BrowseFlag>\(children ? "BrowseDirectChildren" : "BrowseMetadata")</BrowseFlag><Filter>*</Filter><StartingIndex>\(start)</StartingIndex><RequestedCount>\(count)</RequestedCount><SortCriteria></SortCriteria></u:Browse></s:Body></s:Envelope>
        """
    }

    private func resolveControlURL() async throws -> URL {
        if let controlURL { return controlURL }
        var text = descriptionAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.lowercased().hasPrefix("http") { text = "http://" + text }
        guard let descriptionURL = URL(string: text) else { throw FileSourceError.serverFailure("서버 주소가 올바르지 않습니다") }
        let data = try await HTTPSupport.okData(URLRequest(url: descriptionURL))
        let description = DLNAParser.parseDescription(data)
        guard let path = description.contentDirectoryControlURL else {
            throw FileSourceError.serverFailure("음악 서버(ContentDirectory)가 아닙니다")
        }
        let base = description.urlBase.flatMap(URL.init(string:)) ?? descriptionURL
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else {
            throw FileSourceError.serverFailure("서버 설명을 해석하지 못했습니다")
        }
        controlURL = url
        return url
    }
}

// MARK: - XML

struct DLNAEntry {
    struct Resource {
        var url: URL
        var protocolInfo: String
        var size: Int64?

        /// The audio format, from the URL's extension or else the MIME type in protocolInfo.
        var fileExtension: String? {
            let fromURL = url.pathExtension.lowercased()
            if FileItem.audioExtensions.contains(fromURL) { return fromURL }
            let parts = protocolInfo.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { return nil }
            return Self.mimeExtensions[parts[2].lowercased().split(separator: ";").first.map(String.init) ?? ""]
        }

        var isAudio: Bool {
            let parts = protocolInfo.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 3 { return parts[2].lowercased().hasPrefix("audio/") || fileExtension != nil }
            return fileExtension != nil
        }

        static let mimeExtensions: [String: String] = [
            "audio/flac": "flac", "audio/x-flac": "flac",
            "audio/mpeg": "mp3", "audio/mp3": "mp3",
            "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/m4a": "m4a",
            "audio/aac": "aac", "audio/x-aac": "aac",
            "audio/wav": "wav", "audio/x-wav": "wav", "audio/wave": "wav", "audio/l16": "wav",
            "audio/aiff": "aiff", "audio/x-aiff": "aiff",
            "audio/ogg": "ogg", "application/ogg": "ogg", "audio/x-ogg": "ogg", "audio/opus": "opus",
            "audio/x-dsf": "dsf", "audio/dsf": "dsf", "audio/x-dff": "dff", "audio/dff": "dff",
        ]
    }

    var id: String
    var title: String
    var isContainer: Bool
    var upnpClass: String
    var resources: [Resource] = []

    var isAudio: Bool {
        if isContainer { return false }
        if upnpClass.hasPrefix("object.item.audioItem") { return true }
        return upnpClass.isEmpty && resources.contains { $0.isAudio }
    }

    /// The first resource that is audio in a format we can play.
    var audioResource: Resource? { resources.first { $0.isAudio && $0.fileExtension != nil } }
}

enum DLNAParser {
    struct BrowseReply {
        var result: String?
        var numberReturned = 0
        var totalMatches = 0
    }

    /// The `Result` (escaped DIDL-Lite), `NumberReturned` and `TotalMatches` of a Browse response.
    static func parseBrowseReply(_ data: Data) -> BrowseReply {
        final class Delegate: NSObject, XMLParserDelegate {
            var reply = DLNAParser.BrowseReply()
            var current: String?
            var text = ""
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                current = elementName.components(separatedBy: ":").last
                text = ""
            }
            func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
            func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }
            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                switch elementName.components(separatedBy: ":").last {
                case "Result": reply.result = text
                case "NumberReturned": reply.numberReturned = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                case "TotalMatches": reply.totalMatches = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                default: break
                }
                text = ""
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.reply
    }

    /// The containers and items of a DIDL-Lite document.
    static func parseDIDL(_ data: Data) -> [DLNAEntry] {
        final class Delegate: NSObject, XMLParserDelegate {
            var entries: [DLNAEntry] = []
            var entry: DLNAEntry?
            var element = ""
            var text = ""
            var resourceAttributes: [String: String] = [:]

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                let name = elementName.components(separatedBy: ":").last ?? elementName
                text = ""
                element = name
                switch name {
                case "container", "item":
                    entry = DLNAEntry(id: attributeDict["id"] ?? "", title: "", isContainer: name == "container", upnpClass: "")
                case "res":
                    resourceAttributes = attributeDict
                default: break
                }
            }
            func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let name = elementName.components(separatedBy: ":").last ?? elementName
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                switch name {
                case "title": if entry != nil, entry?.title.isEmpty == true { entry?.title = value }
                case "class": if entry != nil, entry?.upnpClass.isEmpty == true { entry?.upnpClass = value }
                case "res":
                    if entry != nil, let url = URL(string: value) {
                        entry?.resources.append(.init(url: url, protocolInfo: resourceAttributes["protocolInfo"] ?? "",
                                                      size: resourceAttributes["size"].flatMap { Int64($0) }))
                    }
                    resourceAttributes = [:]
                case "container", "item":
                    if let finished = entry { entries.append(finished) }
                    entry = nil
                default: break
                }
                text = ""
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.entries
    }

    struct Description {
        var friendlyName: String?
        var urlBase: String?
        var contentDirectoryControlURL: String?
    }

    /// The device description: its name and the ContentDirectory service's control URL.
    static func parseDescription(_ data: Data) -> Description {
        final class Delegate: NSObject, XMLParserDelegate {
            var description = DLNAParser.Description()
            var text = ""
            var inService = false
            var serviceType = ""
            var controlURL = ""
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                if elementName == "service" { inService = true; serviceType = ""; controlURL = "" }
                text = ""
            }
            func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                switch elementName {
                case "friendlyName": if description.friendlyName == nil { description.friendlyName = value }
                case "URLBase": description.urlBase = value
                case "serviceType": if inService { serviceType = value }
                case "controlURL": if inService { controlURL = value }
                case "service":
                    if serviceType.contains("ContentDirectory"), description.contentDirectoryControlURL == nil {
                        description.contentDirectoryControlURL = controlURL
                    }
                    inService = false
                default: break
                }
                text = ""
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.description
    }
}
