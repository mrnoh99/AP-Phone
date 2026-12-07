import SwiftUI

/// 리모컨: 목록 썸네일 지연 로딩 저장소.
/// 행이 화면에 나타날 때 request(id) → 잠깐 모아서 한 번에 플레이어에 요청 → 응답이 오면 해당 행만 갱신.
/// AppModel 과 분리된 별도 ObservableObject 라서, 진행 위치(초당 갱신) 때문에 행이 다시 그려지지 않는다.
final class ThumbStore: ObservableObject {
    @Published private(set) var images: [String: Data] = [:]
    /// 요청했거나 응답받은 ID (재요청 방지). 아트가 없는 항목도 포함.
    private var requested: Set<String> = []
    /// 응답을 받은 ID (아트 없음 포함)
    private var received: Set<String> = []
    private var batch: [String] = []
    private var flushScheduled = false

    /// 실제 전송 (AppModel 이 연결)
    var send: (([String]) -> Void)?

    init() {
        DispatchQueue.global(qos: .utility).async { Self.trimDisk() }
    }

    // MARK: - 디스크 캐시 (오프라인에서도 썸네일 표시)

    private static let maxAge: TimeInterval = 7 * 24 * 3600     // 7일이 지나면 새로 받는다
    private static let diskDir: URL? = {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static func fileURL(_ id: String) -> URL? {
        let safe = String(id.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        return diskDir?.appendingPathComponent(safe + ".jpg")
    }

    private static func diskRead(_ id: String) -> Data? {
        guard let url = fileURL(id),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < maxAge else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func diskWrite(_ entries: [(String, Data)]) {
        DispatchQueue.global(qos: .utility).async {
            for (id, data) in entries {
                if let url = fileURL(id) { try? data.write(to: url, options: .atomic) }
            }
        }
    }

    /// 40MB 를 넘으면 오래된 것부터 지워 20MB 이하로 줄인다.
    private static func trimDisk() {
        guard let dir = diskDir,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        var files = urls.compactMap { url -> (URL, Date, Int)? in
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
            return (url, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
        }
        var total = files.reduce(0) { $0 + $1.2 }
        guard total > 40 * 1024 * 1024 else { return }
        files.sort { $0.1 < $1.1 }
        for f in files where total > 20 * 1024 * 1024 {
            try? FileManager.default.removeItem(at: f.0)
            total -= f.2
        }
    }

    func data(for id: String) -> Data? { images[id] }

    /// 화면에 보이는 행이 호출
    func request(_ id: String) {
        guard !requested.contains(id) else { return }
        requested.insert(id)
        // 디스크에 최근 받아 둔 것이 있으면 네트워크 없이 바로 쓴다(오프라인에서도 표시)
        if let cached = Self.diskRead(id) {
            received.insert(id)
            images[id] = cached
            return
        }
        batch.append(id)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            let ids = self.batch
            self.batch = []
            guard !ids.isEmpty else { return }
            // 한 번에 너무 많이 보내지 않도록 나눈다: 작은 썸네일(72px)은 40개씩, 큰 앨범아트("L:", 400px)는 8개씩
            let large = ids.filter { $0.hasPrefix("L:") }
            let small = ids.filter { !$0.hasPrefix("L:") }
            for chunk in stride(from: 0, to: small.count, by: 40) {
                self.send?(Array(small[chunk..<min(chunk + 40, small.count)]))
            }
            for chunk in stride(from: 0, to: large.count, by: 8) {
                self.send?(Array(large[chunk..<min(chunk + 8, large.count)]))
            }
        }
    }

    func receive(_ entries: [ThumbEntry]) {
        var next = images
        var toDisk: [(String, Data)] = []
        for e in entries {
            received.insert(e.id)
            if let d = e.jpeg { next[e.id] = d; toDisk.append((e.id, d)) }
        }
        // 메모리 상한: 4000장을 넘으면 절반을 버린다. 디스크에 있으므로 다시 보이면 바로 복원된다.
        if next.count > 4000 {
            for key in Array(next.keys.prefix(next.count - 2000)) {
                next[key] = nil
                requested.remove(key)
                received.remove(key)
            }
        }
        images = next
        if !toDisk.isEmpty { Self.diskWrite(toDisk) }
    }

    /// 재연결 시: 요청했지만 응답을 못 받은 것만 다시 요청한다(이미 받은 이미지는 유지).
    func resendMissing() {
        let missing = requested.subtracting(received).sorted()
        for chunk in stride(from: 0, to: missing.count, by: 40) {
            send?(Array(missing[chunk..<min(chunk + 40, missing.count)]))
        }
    }
}
