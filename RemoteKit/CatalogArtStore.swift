import SwiftUI
import MusicKit

/// 스트리밍(Apple Music 카탈로그) 곡의 앨범아트 저장소 — 곡 ID("store:ID" 의 ID)로 앨범아트 URL 을 받아 둔다.
/// 이 폰 보관함에 없는 곡은 이 폰가 이미지를 갖고 있지 않으므로, 이 기기(리모컨)가 Apple 서버에서 직접 받는다.
///
/// 순서: ① MusicKit 카탈로그 조회(한 번에 25곡) → ② 못 받은 곡만 iTunes 조회 주소(로그인 불필요)로 대신 조회.
/// 행이 화면에 나타날 때 request(id) → 잠깐 모아서 한 번에 요청 → 응답이 오면 그 행만 갱신된다.
/// 받은 URL 은 디스크에 저장해 다음 실행에도 바로 쓴다(이미지 자체는 시스템 URL 캐시가 보관).
final class CatalogArtStore: ObservableObject {
    @Published private(set) var urls: [String: URL] = [:]
    private var requested: Set<String> = []
    private var pending: [String] = []
    private var flushScheduled = false
    private var saveScheduled = false

    /// 목록 한 행(40pt)에 쓰는 정사각 크기(px). 2x 화면을 고려해 넉넉히.
    private static let pixel = 160

    private static let diskURL: URL? = {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("catalogart.json")
    }()

    init() {
        if let url = Self.diskURL, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            urls = saved.compactMapValues { URL(string: $0) }
        }
    }

    func url(for id: String) -> URL? { urls[id] }

    /// 이 곡의 앨범아트가 필요하다고 알린다(이미 알거나 요청했으면 무시).
    func request(_ id: String) {
        guard !id.isEmpty, urls[id] == nil, !requested.contains(id) else { return }
        requested.insert(id)
        pending.append(id)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        let ids = pending
        pending = []
        guard !ids.isEmpty else { return }
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(start + 25, ids.count)])
            start += 25
            Task { [weak self] in
                var found = await Self.fetchMusicKit(chunk)
                let missing = chunk.filter { found[$0] == nil }
                if !missing.isEmpty {
                    found.merge(await Self.fetchITunes(missing)) { a, _ in a }
                }
                await MainActor.run { self?.apply(found, asked: chunk) }
            }
        }
    }

    private func apply(_ found: [String: URL], asked: [String]) {
        for (id, url) in found { urls[id] = url }
        // 끝내 못 받은 곡은 이번 실행에서는 다시 묻지 않는다(재시도 폭주 방지). 다음 실행에 다시 시도한다.
        if !found.isEmpty { scheduleSave() }
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            let snapshot = self.urls.mapValues { $0.absoluteString }
            DispatchQueue.global(qos: .utility).async {
                guard let url = Self.diskURL, let data = try? JSONEncoder().encode(snapshot) else { return }
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - 조회

    /// 곡 ID 하나의 앨범아트 주소를 원하는 크기로. 목록에서 이미 받아 둔 주소가 있으면 그것을 쓴다.
    static func artworkURL(storeID: String, known: URL?, pixel wanted: Int) async -> URL? {
        var url = known
        if url == nil { url = await fetchMusicKit([storeID])[storeID] }
        if url == nil { url = await fetchITunes([storeID])[storeID] }
        return url.map { resized($0, to: wanted) }
    }

    /// 주소 끝의 크기 표기(160x160bb)를 바꾼다. 표기가 없으면 그대로.
    static func resized(_ url: URL, to wanted: Int) -> URL {
        URL(string: url.absoluteString.replacingOccurrences(of: "\(pixel)x\(pixel)", with: "\(wanted)x\(wanted)")) ?? url
    }

    private static func fetchMusicKit(_ ids: [String]) async -> [String: URL] {
        guard MusicAuthorization.currentStatus == .authorized else { return [:] }
        do {
            let request = MusicCatalogResourceRequest<Song>(matching: \.id, memberOf: ids.map { MusicItemID($0) })
            let response = try await request.response()
            var out: [String: URL] = [:]
            for song in response.items {
                if let url = song.artwork?.url(width: pixel, height: pixel) { out[song.id.rawValue] = url }
            }
            return out
        } catch {
            return [:]
        }
    }

    private struct ITunesResponse: Decodable {
        struct Item: Decodable { let trackId: Int?; let artworkUrl100: String? }
        let results: [Item]
    }

    /// iTunes 조회 주소: 로그인 없이 곡 ID 여러 개(쉼표)로 곡 정보를 받는다. 곡 ID 만 보낸다.
    private static func fetchITunes(_ ids: [String]) async -> [String: URL] {
        guard let url = URL(string: "https://itunes.apple.com/lookup?id=" + ids.joined(separator: ",")) else { return [:] }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(ITunesResponse.self, from: data)
            var out: [String: URL] = [:]
            for item in decoded.results {
                guard let id = item.trackId, let art = item.artworkUrl100 else { continue }
                // 주소 끝의 크기 표기(100x100bb)를 원하는 크기로 바꾼다
                let sized = art.replacingOccurrences(of: "100x100bb", with: "\(pixel)x\(pixel)bb")
                if let u = URL(string: sized) { out[String(id)] = u }
            }
            return out
        } catch {
            return [:]
        }
    }
}

/// 스트리밍 곡 앨범아트(40pt) — 행이 나타나면 요청하고, 도착하면 이 행만 갱신된다.
struct CatalogThumb: View {
    let storeID: String
    @ObservedObject var store: CatalogArtStore

    var body: some View {
        AsyncImage(url: store.url(for: storeID)) { phase in
            if let img = phase.image {
                img.resizable().scaledToFill()
            } else {
                Color.white.opacity(0.06)
                    .overlay(Image(systemName: "music.note").font(.system(size: 16)).foregroundStyle(.secondary))
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { store.request(storeID) }
    }
}
