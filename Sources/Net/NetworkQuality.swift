import Foundation

/// 서버(SMB)에서 실제로 읽은 속도를 재 두었다가, 와이파이가 느린지 판단한다.
/// 느리면 스트리밍 재생(읽으면서 바로 재생) 대신 곡을 먼저 받은 뒤 재생하고, 다음 곡도 미리 받아 둔다.
final class NetworkQuality: @unchecked Sendable {
    static let shared = NetworkQuality()

    /// 설정: 0 = 자동, 1 = 항상 받은 뒤 재생, 2 = 항상 스트리밍
    static let modeKey = "apphone.slowWifiMode"
    /// 이 속도(바이트/초) 아래면 느린 것으로 본다. DSD128(약 1.4MB/s) 스트리밍에 여유를 두는 값.
    static let slowThreshold: Double = 2_000_000

    private let lock = NSLock()
    private var ema: Double?
    private var lastAt = Date.distantPast

    /// 한 번 읽은 결과를 기록한다. 너무 작은 읽기는 지연시간에 좌우되어 무시한다.
    func record(bytes: Int, seconds: TimeInterval) {
        guard bytes >= 256 * 1024, seconds > 0.001 else { return }
        let sample = Double(bytes) / seconds
        lock.lock(); defer { lock.unlock() }
        // 최근 값에 무게를 두어, 느려지면 빨리 알아차리고 빨라지면 두어 번 읽고 풀린다
        ema = ema.map { 0.5 * $0 + 0.5 * sample } ?? sample
        lastAt = Date()
        if sample < Self.slowThreshold {
            DiagnosticsLog.log("net", String(format: "slow read %.1f MB/s (avg %.1f MB/s)", sample / 1e6, (ema ?? sample) / 1e6))
        }
    }

    /// 최근(10분 안)에 잰 평균 속도(바이트/초). 모르면 nil
    var bytesPerSecond: Double? {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastAt) < 600 ? ema : nil
    }

    /// 스트리밍에는 곡이 필요로 하는 속도의 이 배수가 필요하다(읽기 속도는 들쭉날쭉하므로 여유를 둔다)
    static let headroom: Double = 3

    /// 지금 곡을 스트리밍하지 말고 먼저 받아서 재생해야 하는가. `need` 는 그 곡이 재생에 필요한 속도(바이트/초)로,
    /// 모르면 고음질 FLAC 정도로 본다. CD 음질 FLAC 은 느려도 스트리밍되고 DSD128 처럼 큰 곡만 먼저 받게 된다.
    func preferDownloadFirst(need: Double) -> Bool {
        switch UserDefaults.standard.integer(forKey: Self.modeKey) {
        case 1: return true
        case 2: return false
        default: return bytesPerSecond.map { $0 < need * Self.headroom } ?? false
        }
    }

    var preferDownloadFirst: Bool { preferDownloadFirst(need: 0.7e6) }

    /// 스트리밍은 되지만 여유가 크지 않은 속도인가(이때는 앞읽기 버퍼를 늘린다)
    var isMarginal: Bool {
        bytesPerSecond.map { $0 < 8_000_000 } ?? false
    }

    /// 곡이 스트리밍 재생에 필요로 하는 속도(바이트/초) 추정. 파일을 열기 전이라 알려진 샘플레이트·비트 수로 어림한다.
    static func streamNeed(isDSD: Bool, sampleRate: Double?, bitDepth: Int?) -> Double {
        if isDSD {
            // DSD 는 샘플레이트가 비트 속도(2.8224MHz 등)로 기록되어 있으면 그대로, 모르면 DSD128 정도로 본다
            if let sr = sampleRate, sr >= 1_000_000 { return sr * 2 / 8 }
            return 1.4e6
        }
        if let sr = sampleRate, sr > 0 { return sr * 2 * Double(bitDepth ?? 24) / 8 * 0.7 }   // FLAC 은 원본의 70% 정도
        return 0.6e6
    }

    func reset() {
        lock.lock(); ema = nil; lastAt = .distantPast; lock.unlock()
    }
}
