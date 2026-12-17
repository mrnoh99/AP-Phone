import XCTest
@testable import AP_Phone

final class LoudnessNormalizerTests: XCTestCase {
    func testParse() {
        XCTAssertEqual(LoudnessNormalizer.parseDB("-7.32 dB"), -7.32)
        XCTAssertEqual(LoudnessNormalizer.parseDB("+3,1 dB"), 3.1)
        XCTAssertNil(LoudnessNormalizer.parseDB("abc"))
    }

    func testAlbumPreferredThenTrack() {
        let tags = ["REPLAYGAIN_TRACK_GAIN": "-5.0 dB", "REPLAYGAIN_ALBUM_GAIN": "-8.0 dB"]
        XCTAssertEqual(LoudnessNormalizer.rawGain(tags: tags, mode: "album"), -8.0)
        XCTAssertEqual(LoudnessNormalizer.rawGain(tags: tags, mode: "track"), -5.0)
        XCTAssertEqual(LoudnessNormalizer.rawGain(tags: ["REPLAYGAIN_TRACK_GAIN": "-5.0 dB"], mode: "album"), -5.0)
        XCTAssertNil(LoudnessNormalizer.rawGain(tags: [:], mode: "album"))
    }

    func testR128ConvertsToMinus18Reference() {
        // R128 값 0 = -23 LUFS 기준에 맞음 → -18 기준으로는 +5 dB
        XCTAssertEqual(LoudnessNormalizer.rawGain(tags: ["R128_TRACK_GAIN": "0"], mode: "track"), 5.0)
    }

    func testFactorNeverExceedsOne() {
        XCTAssertEqual(LoudnessNormalizer.factor(rawDB: 9, headroom: 6), 1.0)             // 올릴 폭이 여유를 넘으면 그대로
        XCTAssertEqual(LoudnessNormalizer.factor(rawDB: -10, headroom: 6), pow(10, -16.0 / 20), accuracy: 1e-9)
        XCTAssertEqual(LoudnessNormalizer.factor(rawDB: 3, headroom: 6), pow(10, -3.0 / 20), accuracy: 1e-9)
    }
}

final class LoudnessMeterTests: XCTestCase {
    private func sine(_ amp: Float, seconds: Double, fs: Double = 48000) -> [Float] {
        (0..<Int(fs * seconds)).map { amp * Float(sin(2 * Double.pi * 997 * Double($0) / fs)) }
    }

    func testFullScaleMonoSineIsAboutMinus3_0LUFS() throws {
        let m = LoudnessMeter(sampleRate: 48000, channels: 1)
        m.process([sine(1, seconds: 5)])
        let l = try XCTUnwrap(m.integratedLoudness())
        XCTAssertEqual(l, -3.01, accuracy: 0.1)   // 10·log10(0.5): K 가중치의 1 kHz 이득과 -0.691 이 서로 상쇄
    }

    func testHalfAmplitudeIsSixDbQuieter() throws {
        let a = LoudnessMeter(sampleRate: 48000, channels: 1); a.process([sine(1, seconds: 5)])
        let b = LoudnessMeter(sampleRate: 48000, channels: 1); b.process([sine(0.5, seconds: 5)])
        let la = try XCTUnwrap(a.integratedLoudness())
        let lb = try XCTUnwrap(b.integratedLoudness())
        XCTAssertEqual(la - lb, 6.02, accuracy: 0.1)
    }

    func testSilenceAndTooShortGiveNil() {
        let s = LoudnessMeter(sampleRate: 48000, channels: 1); s.process([[Float](repeating: 0, count: 48000 * 3)])
        XCTAssertNil(s.integratedLoudness())
        let t = LoudnessMeter(sampleRate: 48000, channels: 1); t.process([sine(1, seconds: 0.2)])
        XCTAssertNil(t.integratedLoudness())
    }
}
