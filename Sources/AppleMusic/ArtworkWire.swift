import UIKit

/// 리모트로 보낼 앨범아트를 만든다. 카탈로그 아트는 100KB 를 넘기도 해 느린 무선(특히 Multipeer)에서는
/// 제목만 오고 그림은 안 오므로, 큰 그림은 줄이고 아주 작은 그림은 곡 정보에 바로 싣는다.
enum ArtworkWire {
    static let maxPixel: CGFloat = 480
    static let previewPixel: CGFloat = 96
    /// 이보다 큰 미리보기는 싣지 않는다(곡 정보 꾸러미는 가벼워야 한다)
    static let previewLimit = 8_000
    /// 이 크기 이하면 다시 압축하지 않는다
    static let keepBelow = 40_000

    /// 보낼 큰 그림. 이미 작으면 그대로, 줄여도 작아지지 않거나 읽지 못하면 원본.
    static func full(_ jpeg: Data) -> Data {
        guard jpeg.count > keepBelow, let small = scaled(jpeg, to: maxPixel, quality: 0.7), small.count < jpeg.count else { return jpeg }
        return small
    }

    static func preview(_ jpeg: Data) -> Data? {
        guard let d = scaled(jpeg, to: previewPixel, quality: 0.5), d.count <= previewLimit else { return nil }
        return d
    }

    private static func scaled(_ jpeg: Data, to limit: CGFloat, quality: CGFloat) -> Data? {
        guard let image = UIImage(data: jpeg), image.size.width > 0, image.size.height > 0 else { return nil }
        let ratio = min(1, limit / max(image.size.width, image.size.height))
        let size = CGSize(width: max(1, (image.size.width * ratio).rounded()), height: max(1, (image.size.height * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format)
            .image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            .jpegData(compressionQuality: quality)
    }
}
