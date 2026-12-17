import Foundation
import AVFoundation

/// ITU-R BS.1770 / EBU R128 통합 음량(LUFS) 측정기. 태그가 없는 파일의 음량을 직접 잰다.
/// 앞 두 채널만 쓴다(왼쪽·오른쪽 가중치 1). 100 ms 단위로 쌓아 400 ms 블록(75 % 겹침)을 만들고 -70 LUFS 절대 문턱,
/// 평균보다 10 LU 낮은 상대 문턱으로 거른다.
final class LoudnessMeter {
    private struct Biquad {
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        mutating func run(_ x: Double) -> Double {
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return y
        }
    }

    private var shelf: [Biquad]
    private var highPass: [Biquad]
    private let channels: Int
    private let subLen: Int
    private var subSum: [Double]
    private var subCount = 0
    private var subMeans: [[Double]]   // [채널][100ms 구간의 평균 제곱]

    init(sampleRate: Double, channels: Int) {
        self.channels = max(1, min(channels, 2))
        let fs = sampleRate
        var s = Biquad()
        do {
            let f0 = 1681.9744509555319, g = 3.99984385397, q = 0.7071752369554193
            let k = tan(Double.pi * f0 / fs), vh = pow(10, g / 20), vb = pow(vh, 0.4996667741545416)
            let a0 = 1 + k / q + k * k
            s.b0 = (vh + vb * k / q + k * k) / a0
            s.b1 = 2 * (k * k - vh) / a0
            s.b2 = (vh - vb * k / q + k * k) / a0
            s.a1 = 2 * (k * k - 1) / a0
            s.a2 = (1 - k / q + k * k) / a0
        }
        var h = Biquad()
        do {
            let f0 = 38.13547087613982, q = 0.5003270373253953
            let k = tan(Double.pi * f0 / fs)
            let a0 = 1 + k / q + k * k
            h.b0 = 1; h.b1 = -2; h.b2 = 1
            h.a1 = 2 * (k * k - 1) / a0
            h.a2 = (1 - k / q + k * k) / a0
        }
        shelf = Array(repeating: s, count: self.channels)
        highPass = Array(repeating: h, count: self.channels)
        subLen = max(1, Int((fs * 0.1).rounded()))
        subSum = Array(repeating: 0, count: self.channels)
        subMeans = Array(repeating: [], count: self.channels)
    }

    /// 채널별 표본(-1…1)을 넣는다. `samples[c]` 는 같은 길이.
    func process(_ samples: [[Float]]) {
        guard let n = samples.first?.count, n > 0 else { return }
        for i in 0..<n {
            for c in 0..<channels {
                let x = Double(samples[min(c, samples.count - 1)][i])
                let y = highPass[c].run(shelf[c].run(x))
                subSum[c] += y * y
            }
            subCount += 1
            if subCount == subLen {
                for c in 0..<channels { subMeans[c].append(subSum[c] / Double(subLen)); subSum[c] = 0 }
                subCount = 0
            }
        }
    }

    /// 통합 음량(LUFS). 측정할 만큼 길지 않거나 무음이면 nil.
    func integratedLoudness() -> Double? {
        let n = subMeans[0].count
        guard n >= 4 else { return nil }
        var z: [Double] = []
        for j in 0...(n - 4) {
            var sum = 0.0
            for c in 0..<channels { sum += (0..<4).reduce(0.0) { $0 + subMeans[c][j + $1] } / 4 }
            z.append(sum)
        }
        func lufs(_ v: Double) -> Double { -0.691 + 10 * log10(v) }
        let abs = z.filter { $0 > 0 && lufs($0) > -70 }
        guard !abs.isEmpty else { return nil }
        let gate = lufs(abs.reduce(0, +) / Double(abs.count)) - 10
        let rel = abs.filter { lufs($0) > gate }
        guard !rel.isEmpty else { return nil }
        return lufs(rel.reduce(0, +) / Double(rel.count))
    }
}

enum LoudnessAnalyzer {
    /// 파일 전체를 읽어 통합 음량(LUFS)을 잰다. 읽지 못하거나 30분이 넘으면 nil. 무거우니 백그라운드에서 부른다.
    static func analyze(url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) else { return nil }
        let fmt = file.processingFormat
        guard fmt.sampleRate > 0, file.length > 0, Double(file.length) / fmt.sampleRate < 1800 else { return nil }
        let meter = LoudnessMeter(sampleRate: fmt.sampleRate, channels: Int(fmt.channelCount))
        let chunk: AVAudioFrameCount = 65536
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk) else { return nil }
        while file.framePosition < file.length {
            if Task.isCancelled { return nil }
            do { try file.read(into: buf, frameCount: chunk) } catch { return nil }
            guard buf.frameLength > 0, let data = buf.floatChannelData else { break }
            let n = Int(buf.frameLength)
            let chans = min(Int(fmt.channelCount), 2)
            meter.process((0..<chans).map { Array(UnsafeBufferPointer(start: data[$0], count: n)) })
        }
        return meter.integratedLoudness()
    }
}

/// 직접 잰 곡 음량(ReplayGain 기준 -18 LUFS 에 맞출 보정값, dB)을 저장해 둔다. 집·학교 서버의 같은 곡은 같은 값을 쓴다.
final class LoudnessStore: @unchecked Sendable {
    static let shared = LoudnessStore()
    private let lock = NSLock()
    private var values: [String: Double]
    private let url: URL

    private init() {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        url = base.appendingPathComponent("Loudness-v1.json")
        if let d = try? Data(contentsOf: url), let v = try? JSONDecoder().decode([String: Double].self, from: d) { values = v } else { values = [:] }
    }

    /// 서버 맨 위 폴더를 뺀 경로(거울 서버 공통). 짧은 경로는 그대로.
    static func key(path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count >= 3 ? parts.dropFirst().joined(separator: "/") : path
    }

    func value(path: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return values[Self.key(path: path)]
    }

    func set(_ db: Double, path: String) {
        lock.lock()
        values[Self.key(path: path)] = (db * 10).rounded() / 10
        let snapshot = values
        lock.unlock()
        if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: url, options: .atomic) }
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
    func clear() {
        lock.lock(); values = [:]; lock.unlock()
        try? FileManager.default.removeItem(at: url)
    }
}
