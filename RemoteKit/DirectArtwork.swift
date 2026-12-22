import UIKit

/// 리모트가 지금 곡의 앨범아트를 Apple 서버에서 직접 받는다.
/// 본체의 무선이 느리면 큰 그림이 몇 초씩 걸리고 그동안 곡 정보까지 막히므로, 본체에는 여기서 못 구했을 때만 요청한다.
/// 메인 스레드에서만 부른다.
final class DirectArtwork {
    private let cache = BoundedCache<String, Data>(capacity: 40)
    private var inFlight: Set<String> = []
    private var failedAt: [String: Date] = [:]
    private static let pixel = 600

    /// 곡을 가리키는 이름들: 곡 ID 가 있으면 그것, 그리고 제목+아티스트
    static func keys(storeID: String?, title: String, artist: String) -> [String] {
        var out: [String] = []
        if let s = storeID, !s.isEmpty, s != "0" { out.append("id:" + s) }
        if !title.isEmpty { out.append("t:\(title)|\(artist)".lowercased()) }
        return out
    }

    /// 두 앨범 이름이 같은 앨범으로 볼 만한지(판·싱글 표기 차이는 넘어간다). 제목으로 찾은 결과가 엉뚱한 앨범이면 쓰지 않는다.
    static func sameAlbum(_ a: String?, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            var t = s.lowercased()
            for mark in [" - single", " - ep", " (", " ["] {
                if let r = t.range(of: mark), r.lowerBound > t.startIndex { t = String(t[..<r.lowerBound]) }
            }
            return t.trimmingCharacters(in: .whitespaces)
        }
        guard let a, !a.isEmpty, !b.isEmpty else { return false }
        return norm(a) == norm(b)
    }

    func value(storeID: String?, title: String, artist: String) -> Data? {
        for k in Self.keys(storeID: storeID, title: title, artist: artist) {
            if let d = cache.value(for: k) { return d }
        }
        return nil
    }

    enum Start { case started, running, recentlyFailed }

    /// 받기 시작한다. 끝나면(실패면 nil) 메인에서 completion 을 부른다. 이미 받는 중이거나 방금 실패했으면 부르지 않는다.
    @discardableResult
    func fetch(storeID: String?, title: String, artist: String, album: String, knownURL: URL?,
               completion: @escaping (Data?) -> Void) -> Start {
        let keys = Self.keys(storeID: storeID, title: title, artist: artist)
        guard let main = keys.first else { return .recentlyFailed }
        if inFlight.contains(main) { return .running }
        if let at = failedAt[main], Date().timeIntervalSince(at) < 60 { return .recentlyFailed }
        inFlight.insert(main)
        let finish: (Data?) -> Void = { [weak self] data in
            guard let self else { return }
            self.inFlight.remove(main)
            if let data { for k in keys { self.cache.set(data, for: k) }; self.failedAt[main] = nil }
            else { self.failedAt[main] = Date() }
            completion(data)
        }
        let id = storeID.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
        Task {
            var data: Data?
            if let id, let url = await CatalogArtStore.artworkURL(storeID: id, known: knownURL, pixel: Self.pixel) {
                data = await Self.download(url)
            }
            let found = data
            await MainActor.run {
                if let found { finish(found); return }
                // 곡 ID 로 못 찾으면 제목으로 찾되, 앨범까지 같을 때만 쓴다
                guard !album.isEmpty else { finish(nil); return }
                CatalogArtworkFetcher.shared.lookup(title: title, artist: artist, album: album) { r in
                    finish(Self.sameAlbum(r.info?.albumTitle, album) ? r.artwork : nil)
                }
            }
        }
        return .started
    }

    private static func download(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, UIImage(data: data) != nil else { return nil }
        return data
    }
}
