import XCTest
@testable import AP_Phone

final class MediaServerTests: XCTestCase {
    func testDIDLParsing() {
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <container id="64$1" parentID="64" childCount="3"><dc:title>Eagles</dc:title><upnp:class>object.container.person.musicArtist</upnp:class></container>
        <item id="64$1$2" parentID="64$1"><dc:title>Take It Easy</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class>
        <res size="31457280" protocolInfo="http-get:*:audio/flac:*">http://192.168.0.5:8200/MediaItems/12.flac</res></item>
        <item id="x"><dc:title>Cover</dc:title><upnp:class>object.item.imageItem.photo</upnp:class>
        <res protocolInfo="http-get:*:image/jpeg:*">http://192.168.0.5:8200/MediaItems/13.jpg</res></item>
        </DIDL-Lite>
        """
        let entries = DLNAParser.parseDIDL(Data(didl.utf8))
        XCTAssertEqual(entries.count, 3)
        XCTAssertTrue(entries[0].isContainer)
        XCTAssertEqual(entries[0].id, "64$1")
        XCTAssertEqual(entries[0].title, "Eagles")
        XCTAssertTrue(entries[1].isAudio)
        XCTAssertEqual(entries[1].audioResource?.fileExtension, "flac")
        XCTAssertEqual(entries[1].audioResource?.size, 31457280)
        XCTAssertFalse(entries[2].isAudio)
    }

    func testMimeTypeGivesExtensionWhenURLHasNone() {
        let didl = """
        <DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="1"><dc:title>T</dc:title><upnp:class>object.item.audioItem</upnp:class>
        <res protocolInfo="http-get:*:audio/mpeg:*">http://h/stream?id=1</res></item></DIDL-Lite>
        """
        let entries = DLNAParser.parseDIDL(Data(didl.utf8))
        XCTAssertEqual(entries.first?.audioResource?.fileExtension, "mp3")
    }

    func testBrowseReplyIsUnescaped() {
        let soap = """
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
        <Result>&lt;DIDL-Lite&gt;&lt;container id="1"&gt;&lt;dc:title&gt;A&lt;/dc:title&gt;&lt;/container&gt;&lt;/DIDL-Lite&gt;</Result>
        <NumberReturned>1</NumberReturned><TotalMatches>7</TotalMatches></u:BrowseResponse></s:Body></s:Envelope>
        """
        let reply = DLNAParser.parseBrowseReply(Data(soap.utf8))
        XCTAssertEqual(reply.numberReturned, 1)
        XCTAssertEqual(reply.totalMatches, 7)
        XCTAssertTrue(reply.result?.hasPrefix("<DIDL-Lite>") == true)
    }

    func testDescriptionFindsContentDirectory() {
        let xml = """
        <root><URLBase>http://10.0.0.2:8200/</URLBase><device><friendlyName>Home Server</friendlyName>
        <serviceList><service><serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType><controlURL>/ctl/CM</controlURL></service>
        <service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><controlURL>/ctl/ContentDir</controlURL></service></serviceList></device></root>
        """
        let d = DLNAParser.parseDescription(Data(xml.utf8))
        XCTAssertEqual(d.friendlyName, "Home Server")
        XCTAssertEqual(d.contentDirectoryControlURL, "/ctl/ContentDir")
        XCTAssertEqual(d.urlBase, "http://10.0.0.2:8200/")
    }

    func testObjectIDsSurvivePathEncoding() {
        for id in ["0", "64$1$2", "a/b c&d", "한글.id"] {
            let encoded = DLNASource.encode(id)
            XCTAssertFalse(encoded.contains("/"))
            XCTAssertEqual(DLNASource.objectID(encoded), id)
            XCTAssertEqual(DLNASource.objectID("0/" + encoded + ".flac"), id)
        }
        XCTAssertEqual(DLNASource.objectID(""), "0")
    }

    func testStableServerID() {
        let a = MediaServerConfig.stableID(kind: .jellyfin, address: "http://10.0.0.2:8096/", username: "Kim")
        let b = MediaServerConfig.stableID(kind: .jellyfin, address: " http://10.0.0.2:8096 ", username: "kim")
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, MediaServerConfig.stableID(kind: .dlna, address: "http://10.0.0.2:8096", username: "kim"))
        XCTAssertNotEqual(a, MediaServerConfig.stableID(kind: .jellyfin, address: "http://10.0.0.3:8096", username: "kim"))
    }

    func testJellyfinItemIDFromPath() {
        XCTAssertEqual(JellyfinSource.itemID("lib/folder/0123abcd.flac"), "0123abcd")
        XCTAssertEqual(JellyfinSource.itemID("lib"), "lib")
    }

    func testCoverPickingPrefersCoverNames() {
        let images: [(name: String, size: Int64)] = [("back.jpg", 900), ("scan01.jpg", 800), ("front.jpg", 100)]
        XCTAssertEqual(ArtworkCoverPick.index(images), 2)
    }
}

/// `AlbumArtwork.pickCover` through a name that is easy to find from the tests.
enum ArtworkCoverPick {
    static func index(_ images: [(name: String, size: Int64)]) -> Int? { AlbumArtwork.pickCover(images) }
}
