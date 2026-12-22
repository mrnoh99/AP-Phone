import UIKit
import XCTest
@testable import AP_Phone

final class ArtworkWireTests: XCTestCase {
    /// 압축이 잘 안 되는 그림(실제 앨범 표지보다 불리한 조건)
    private func noisy(_ side: Int, cell: Int = 6) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        var seed: UInt64 = 7
        func next() -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(seed >> 56) / 255 }
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            for x in stride(from: 0, to: side, by: cell) {
                for y in stride(from: 0, to: side, by: cell) {
                    UIColor(red: next(), green: next(), blue: next(), alpha: 1).setFill()
                    ctx.fill(CGRect(x: x, y: y, width: cell, height: cell))
                }
            }
        }.jpegData(compressionQuality: 0.95)!
    }

    func testLargeArtworkIsReduced() throws {
        let big = noisy(600)
        XCTAssertGreaterThan(big.count, ArtworkWire.keepBelow)
        let out = ArtworkWire.full(big)
        XCTAssertLessThan(out.count, big.count)
        XCTAssertEqual(try XCTUnwrap(UIImage(data: out)).size.width, 480)
    }

    func testSmallOrBrokenArtworkIsKept() {
        let broken = Data(repeating: 1, count: 50_000)
        XCTAssertEqual(ArtworkWire.full(broken), broken)
        XCTAssertNil(ArtworkWire.preview(broken))
        let small = Data([1, 2, 3])
        XCTAssertEqual(ArtworkWire.full(small), small)
    }

    func testPreviewIsTiny() throws {
        let p = try XCTUnwrap(ArtworkWire.preview(noisy(600, cell: 30)))
        XCTAssertLessThanOrEqual(p.count, ArtworkWire.previewLimit)
        XCTAssertEqual(try XCTUnwrap(UIImage(data: p)).size.width, 96)
    }
}
