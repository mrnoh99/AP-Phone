import Foundation

/// Small HTTP helpers shared by the media-server sources (Jellyfin, DLNA).
enum HTTPSupport {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FileSourceError.serverFailure("올바르지 않은 응답")
        }
        return (data, http)
    }

    /// Like `data`, but any status outside 2xx is an error.
    static func okData(_ request: URLRequest) async throws -> Data {
        let (data, http) = try await Self.data(request)
        guard (200..<300).contains(http.statusCode) else {
            throw FileSourceError.serverFailure("HTTP \(http.statusCode)")
        }
        return data
    }

    /// The size of a remote file, learned from the headers only (nothing is downloaded).
    static func probeSize(_ request: URLRequest) async throws -> UInt64 {
        var req = request
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: req)
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw FileSourceError.serverFailure("파일 정보를 읽지 못했습니다")
        }
        if http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let n = UInt64(total) { return n }
        if http.expectedContentLength > 0 { return UInt64(http.expectedContentLength) }
        throw FileSourceError.serverFailure("파일 크기를 알 수 없습니다")
    }

    /// Downloads a file to a temporary place named `name` (so the extension tells the player the format).
    static func download(_ request: URLRequest, named name: String) async throws -> URL {
        let (temp, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temp)
            throw FileSourceError.serverFailure("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let dest = try TemporaryDownloads.newFileURL(named: name)
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
    }
}

private final class HTTPResultBox: @unchecked Sendable {
    var value: Result<Data, Error>?
}

/// A remote file read in ranged chunks as the player asks for bytes (HTTP `Range`). The player's
/// producer thread blocks here while a chunk arrives.
final class HTTPByteSource: ByteSource, @unchecked Sendable {
    let size: UInt64
    private let request: URLRequest
    private let lock = NSLock()
    private var chunkOffset: UInt64 = 0
    private var chunk = Data()
    private static let chunkSize = 2 * 1024 * 1024

    init(request: URLRequest, size: UInt64) {
        self.request = request
        self.size = size
    }

    func read(at offset: UInt64, length: Int) throws -> Data {
        guard length > 0, offset < size else { return Data() }
        lock.lock(); defer { lock.unlock() }
        var result = Data()
        var position = offset
        let end = min(size, offset + UInt64(length))
        while position < end {
            if position < chunkOffset || position >= chunkOffset + UInt64(chunk.count) {
                let want = Int(min(UInt64(Self.chunkSize), size - position))
                chunk = try fetch(offset: position, length: want)
                chunkOffset = position
                if chunk.isEmpty { break }
            }
            let start = chunk.startIndex + Int(position - chunkOffset)
            let take = Int(min(UInt64(chunk.count) - (position - chunkOffset), end - position))
            result.append(chunk[start..<(start + take)])
            position += UInt64(take)
        }
        return result
    }

    /// Blocks the calling (non-async) thread until the ranged read completes.
    private func fetch(offset: UInt64, length: Int) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        let box = HTTPResultBox()
        var req = request
        req.setValue("bytes=\(offset)-\(offset + UInt64(length) - 1)", forHTTPHeaderField: "Range")
        Task.detached(priority: .userInitiated) { [req] in
            do {
                let (data, http) = try await HTTPSupport.data(req)
                if http.statusCode == 206 {
                    box.value = .success(data)
                } else if http.statusCode == 200 {
                    // The server ignored the range and sent everything: cut out the part we asked for.
                    let from = Int(min(UInt64(data.count), offset))
                    box.value = .success(Data(data.dropFirst(from).prefix(length)))
                } else {
                    box.value = .failure(FileSourceError.serverFailure("HTTP \(http.statusCode)"))
                }
            } catch {
                box.value = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return try (box.value ?? .failure(FileSourceError.timedOut)).get()
    }
}
