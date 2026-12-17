import Foundation

/// 음량 자동 조절(ReplayGain). 파일 태그의 보정값으로 곡·앨범마다 다른 음량을 맞춘다.
/// 보정값은 "기준(-18 LUFS)에 맞추려면 이만큼(dB) 바꿔라" 이다. 양수 = 이 곡이 기준보다 작다.
/// 소프트웨어 볼륨은 1.0 을 넘길 수 없으므로 `headroom`(dB)만큼 기준을 낮춰, 큰 곡은 더 줄이고 작은 곡도 올릴 수 있게 한다.
enum LoudnessNormalizer {
    static let modeKey = "apphone.normMode"            // off(기본) / track / album
    static let headroomKey = "apphone.normHeadroom"    // 기준을 낮추는 양(dB), 기본 6

    static var mode: String { UserDefaults.standard.string(forKey: modeKey) ?? "off" }
    static var headroom: Double {
        (UserDefaults.standard.object(forKey: headroomKey) as? Double) ?? 6
    }
    static var isOn: Bool { mode == "track" || mode == "album" }
    /// 태그가 없는 곡을 받아 둔 파일이면 직접 잰다(기본 켬)
    static let measureKey = "apphone.normMeasure"
    static var measureUntagged: Bool { (UserDefaults.standard.object(forKey: measureKey) as? Bool) ?? true }

    /// "-7.32 dB", "+3,1 dB" 같은 글자에서 숫자(dB)를 뽑는다.
    static func parseDB(_ text: String?) -> Double? {
        guard var t = text?.trimmingCharacters(in: .whitespaces).lowercased(), !t.isEmpty else { return nil }
        t = t.replacingOccurrences(of: "db", with: "").replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespaces)
        guard let v = Double(t), v.isFinite, abs(v) < 60 else { return nil }
        return v
    }

    /// 태그(대문자 키)에서 이 곡의 보정값(dB). 앨범 모드면 앨범 값을 먼저, 없으면 곡 값. R128(-23 LUFS 기준)은 -18 기준으로 바꾼다.
    static func rawGain(tags: [String: String], mode: String) -> Double? {
        let track = parseDB(tags["REPLAYGAIN_TRACK_GAIN"]) ?? r128(tags["R128_TRACK_GAIN"])
        let album = parseDB(tags["REPLAYGAIN_ALBUM_GAIN"]) ?? r128(tags["R128_ALBUM_GAIN"])
        return mode == "album" ? (album ?? track) : (track ?? album)
    }

    private static func r128(_ text: String?) -> Double? {
        guard let t = text?.trimmingCharacters(in: .whitespaces), let q = Int(t) else { return nil }
        return Double(q) / 256 + 5
    }

    /// 실제로 곱할 크기(0…1). 올리는 것은 headroom 으로 만든 여유 안에서만 가능하다.
    static func factor(rawDB: Double, headroom: Double) -> Double {
        min(1, pow(10, (rawDB - headroom) / 20))
    }

    /// 비트 퍼펙트 등으로 직접 줄이지 못할 때 보여 줄 안내.
    static func advice(rawDB: Double) -> String {
        let d = abs(rawDB)
        if d < 1 { return "음량: 기준과 비슷함" }
        return String(format: "음량: 기준보다 약 %.0f dB %@ — 앰프 음량을 %@", d, rawDB > 0 ? "작음" : "큼", rawDB > 0 ? "올리세요" : "내리세요")
    }
}
