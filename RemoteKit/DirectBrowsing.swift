import Foundation

/// 직접 읽은 폴더의 한 항목(본체를 거치지 않고 이 기기의 소스에서 읽은 것).
public struct DirectEntry: Hashable {
    public var path: String
    public var name: String
    public var isDirectory: Bool
    public var size: Int64?
    public init(path: String, name: String, isDirectory: Bool, size: Int64?) {
        self.path = path; self.name = name; self.isDirectory = isDirectory; self.size = size
    }
}

public struct DirectTrackRef: Hashable, Codable {
    public var sourceID: String
    public var path: String
    public var title: String
    public init(sourceID: String, path: String, title: String) {
        self.sourceID = sourceID; self.path = path; self.title = title
    }
}

/// 리모트 기기가 본체와 같은 NAS 서버를 직접 읽을 수 있을 때 쓰는 통로.
/// 목록·표지는 이쪽에서 읽고, 본체에는 재생에 필요한 것(경로)만 보낸다.
/// 읽지 못하면(서버 미등록·접속 실패) 호출한 쪽이 지금까지처럼 본체에 물어본다.
@MainActor
public protocol DirectBrowsing: AnyObject {
    /// 이 소스를 직접 읽을 수 있는가(이 기기에 같은 서버가 등록돼 있는가)
    func canBrowse(sourceID: String) -> Bool
    /// 저장해 둔(오래됐을 수 있는) 목록. 없으면 nil
    func cachedEntries(sourceID: String, path: String) async -> [DirectEntry]?
    /// 서버에서 지금 읽은 목록. 실패하면 nil
    func freshEntries(sourceID: String, path: String) async -> [DirectEntry]?
    /// 이 서버의 저장된 목록이 적어서 본체의 목록을 받아 둘 만한가
    func wantsListingBundle(sourceID: String) async -> Bool
    /// 본체에서 받은 폴더 목록을 저장한다(이미 이 기기가 읽어 둔 폴더는 덮어쓰지 않는다). 마지막 조각이면 디스크에 저장한다.
    func importListings(sourceID: String, folders: [String: [DirectEntry]], isLast: Bool) async
    /// 곡들의 작은 표지. 키는 `sourceID + "::" + path`, 못 읽은 곡은 빠진다
    func thumbnails(for tracks: [DirectTrackRef]) async -> [String: Data]
}
