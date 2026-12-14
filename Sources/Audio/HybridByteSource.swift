import Foundation

/// 서버에서 읽으면서 재생하다가(스트리밍), 소리가 끊기면 곡 전체를 백그라운드로 받아 두었다가
/// 받는 즉시 같은 곡의 읽기를 로컬 파일로 바꾼다. 디코더는 오프셋으로만 읽으므로 재생은 끊기지 않고 이어진다.
final class HybridByteSource: ByteSource, @unchecked Sendable {
    private let remote: ByteSource
    private let lock = NSLock()
    private var local: ByteSource?
    private var requested = false
    private var cleanup: (() -> Void)?

    /// 곡 전체를 받아 파일 주소를 돌려 주는 일(받기 실패면 nil)
    var fetch: (@Sendable () async -> URL?)?
    /// 로컬 복사본으로 바꾼 뒤 부른다(진단 로그 등)
    var onSwitched: (@Sendable () -> Void)?

    var size: UInt64 { remote.size }

    init(remote: ByteSource) { self.remote = remote }

    deinit { cleanup?() }

    var isLocal: Bool { lock.lock(); defer { lock.unlock() }; return local != nil }

    func read(at offset: UInt64, length: Int) throws -> Data {
        lock.lock(); let l = local; lock.unlock()
        if let l, let data = try? l.read(at: offset, length: length) { return data }
        return try remote.read(at: offset, length: length)
    }

    /// 로컬 복사본을 쓰기 시작한다. `release` 는 이 객체가 사라질 때 임시 파일을 정리하는 데 쓴다.
    func attachLocal(_ source: ByteSource, release: (() -> Void)? = nil) {
        lock.lock()
        local = source
        cleanup = release
        lock.unlock()
    }

    /// 소리가 끊겼을 때 부른다. 한 곡에 한 번만 받기를 시작한다.
    func requestLocalCopy() {
        lock.lock()
        let first = !requested && local == nil
        requested = true
        lock.unlock()
        guard first, let fetch else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let url = await fetch(), let self else { return }
            guard let file = try? FileByteSource(url: url) else { return }
            self.attachLocal(file)
            self.onSwitched?()
        }
    }
}
