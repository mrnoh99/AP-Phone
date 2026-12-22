import Foundation
import CryptoKit

/// LAN 직접 연결의 프레임 부호화 — 네트워크와 분리한 순수 로직(단위 테스트 대상).
/// 프레임: [4바이트 BE 길이][AES-GCM combined(nonce|ciphertext|tag)], 평문 첫 바이트 = 태그.
/// 키는 PIN 에서 파생하므로, PIN 이 다르면 복호화가 실패한다.
struct LANFrameCodec {
    static let tagHello: UInt8 = 1
    static let tagData: UInt8 = 2
    /// 압축한 데이터. 상대가 인사말에서 풀 수 있다고 알렸을 때만 쓴다(이전 빌드는 모르는 태그를 받으면 끊는다)
    static let tagPacked: UInt8 = 3
    /// 리모트가 인사말(기기 이름) 뒤에 붙이는 표시: 압축을 풀 수 있다
    static let packedMark = "\u{0}z1"
    static let maxFrame = 16 * 1024 * 1024
    /// nonce 12 + tag 16 + 평문(최소 1바이트) 보다 작을 수 없다
    static let minFrame = 29

    private let key: SymmetricKey
    /// Bonjour TXT 로 광고/비교하는 PIN 식별자(키는 노출하지 않는다)
    let token: String

    init(code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        // PIN 무차별 대입을 조금이라도 어렵게 하려고 SHA256 을 반복(키 늘이기)
        var digest = Data(SHA256.hash(data: Data("ptp-lan-v1:\(trimmed)".utf8)))
        for _ in 0..<20_000 { digest = Data(SHA256.hash(data: digest)) }
        key = SymmetricKey(data: digest)
        let id = SHA256.hash(data: Data("ptp-lan-id:\(trimmed)".utf8))
        token = String(id.map { String(format: "%02x", $0) }.joined().prefix(12))
    }

    /// 느린 무선에 보낼 양을 줄인다. 작거나(효과 없음) 아주 크면(압축하는 동안 화면이 멈춤) nil — 그대로 보낸다.
    static func packed(_ data: Data) -> Data? {
        guard data.count > 1024, data.count < 2 * 1024 * 1024,
              let z = try? (data as NSData).compressed(using: .zlib) as Data, z.count < data.count * 9 / 10 else { return nil }
        return z
    }

    static func unpacked(_ data: Data) -> Data? {
        try? (data as NSData).decompressed(using: .zlib) as Data
    }

    /// 인사말에서 기기 이름과 압축 가능 여부를 나눈다.
    static func parseHello(_ text: String) -> (name: String, packs: Bool) {
        guard text.hasSuffix(packedMark) else { return (text, false) }
        return (String(text.dropLast(packedMark.count)), true)
    }

    /// 길이 헤더까지 붙은 전송용 프레임
    func encode(tag: UInt8, payload: Data) -> Data? {
        var plain = Data([tag])
        plain.append(payload)
        guard let sealed = try? AES.GCM.seal(plain, using: key).combined else { return nil }
        var n = UInt32(sealed.count).bigEndian
        var frame = Data(bytes: &n, count: 4)
        frame.append(sealed)
        return frame
    }

    /// 길이 헤더를 뺀 본문을 복호화한다. 실패하면 nil (PIN 불일치·변조·손상).
    func decode(body: Data) -> (tag: UInt8, payload: Data)? {
        guard let box = try? AES.GCM.SealedBox(combined: body),
              let plain = try? AES.GCM.open(box, using: key),
              let tag = plain.first else { return nil }
        return (tag, Data(plain.dropFirst()))
    }

    /// 4바이트 헤더에서 본문 길이를 읽는다. 범위를 벗어나면 nil.
    static func length(fromHeader head: Data) -> Int? {
        guard head.count == 4 else { return nil }
        let len = Int(head.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard len >= minFrame, len <= maxFrame else { return nil }
        return len
    }
}
