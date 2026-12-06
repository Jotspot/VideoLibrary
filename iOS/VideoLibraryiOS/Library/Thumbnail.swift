import ImageIO
import SwiftUI
import UIKit

/// Downscaled, cached thumbnails (the iOS counterpart of the Mac's ArtworkCache):
/// decoding a full 1280×720 jpg for every card while scrolling is slow.
actor ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()

    func image(at path: String, maxPixelSize: Int) -> UIImage? {
        let key = "\(path)#\(maxPixelSize)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let url = URL(fileURLWithPath: path) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cgImage)
        cache.setObject(image, forKey: key)
        return image
    }
}

struct ThumbnailView: View {
    let path: String?
    var maxPixelSize = 640
    var placeholderSymbol = "film"

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: placeholderSymbol)
                    .font(.title)
                    .foregroundStyle(.tertiary)
            }
        }
        .task(id: path) {
            guard let path else { image = nil; return }
            image = await ThumbnailCache.shared.image(at: path, maxPixelSize: maxPixelSize)
        }
    }
}
