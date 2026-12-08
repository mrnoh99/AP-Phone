import Foundation
import CryptoKit

/// 클라우드에 올라가는 항목 한 개: 값(nil 이면 삭제됨)과 마지막으로 바꾼 시각
struct CloudItem<T: Codable>: Codable {
    var value: T?
    var modified: Date
}

/// 이 기기가 마지막으로 맞춘 값의 지문과 시각(내 변경을 알아내는 기준)
struct CloudKnown: Codable, Equatable { var hash: String; var modified: Date; var deleted: Bool }

/// iCloud 동기화의 합치기 규칙 — 순수 로직(단위 테스트 대상).
enum CloudMerge {
    /// 한 종류(플레이리스트 또는 SMB)를 합친다. 클라우드에 올려야 할 변경이 있으면 true.
    static func merge<T: Codable & Equatable>(
        now: Date = Date(),
        local: [String: T], cloud: inout [String: CloudItem<T>], known: inout [String: CloudKnown],
        firstSightUnion: (String, T, T?) -> T?, apply: (String, T?) -> Void
    ) -> Bool {
        var changed = false
        for id in Set(local.keys).union(cloud.keys).union(known.keys) {
            let l = local[id], k = known[id], c = cloud[id]
            // 이 기기의 값과 마지막으로 바뀐 시각
            let localMod: Date
            if let l {
                let h = hash(l)
                if let k, !k.deleted, k.hash == h { localMod = k.modified }
                else if k == nil, let c, c.value != nil {
                    // 이 기기가 처음 보는 항목인데 클라우드에 이미 있다 → 클라우드 쪽을 받는다(새 기기가 덮어쓰지 않게)
                    if let merged = firstSightUnion(id, l, c.value) {
                        apply(id, merged)
                        known[id] = CloudKnown(hash: hash(merged), modified: now, deleted: false)
                        cloud[id] = CloudItem(value: merged, modified: now); changed = true
                    } else {
                        apply(id, c.value)
                        known[id] = CloudKnown(hash: hash(c.value!), modified: c.modified, deleted: false)
                    }
                    continue
                } else { localMod = now; known[id] = CloudKnown(hash: h, modified: now, deleted: false) }
            } else if let k {
                if k.deleted { localMod = k.modified }
                else { localMod = now; known[id] = CloudKnown(hash: "", modified: now, deleted: true) }
            } else {
                // 이 기기엔 없고 처음 보는 항목: 클라우드에 있으면 받는다
                if let c {
                    apply(id, c.value)
                    known[id] = CloudKnown(hash: c.value.map(hash) ?? "", modified: c.modified, deleted: c.value == nil)
                }
                continue
            }
            guard let c else {
                cloud[id] = CloudItem(value: l, modified: localMod); changed = true
                continue
            }
            if c.modified > localMod.addingTimeInterval(0.5) {
                apply(id, c.value)
                known[id] = CloudKnown(hash: c.value.map(hash) ?? "", modified: c.modified, deleted: c.value == nil)
            } else if localMod > c.modified.addingTimeInterval(0.5) {
                cloud[id] = CloudItem(value: l, modified: localMod); changed = true
            }
        }
        return changed
    }

    static func hash<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let data = (try? enc.encode(value)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
