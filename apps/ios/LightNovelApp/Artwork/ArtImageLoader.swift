import Foundation
import ImageIO
import UniformTypeIdentifiers

actor ArtImageLoader {
    static let shared = ArtImageLoader()
    private let cache = NSCache<NSString, CGImage>()

    enum Failure: Error {
        case unavailable
    }

    init() {
        cache.totalCostLimit = 32 * 1024 * 1024
    }

    func image(for plate: ReachedArtwork.Plate, files: EditionFiles,
               maxPixelSize: Int) throws -> CGImage {
        try image(resource: plate.resourcePath, files: files, maxPixelSize: maxPixelSize)
    }

    func image(resource: String, files: EditionFiles, maxPixelSize: Int) throws -> CGImage {
        try Task.checkCancellation()
        let components = resource.components(separatedBy: "/")
        guard files.directory.isFileURL, (files.directory.host ?? "").isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !resource.contains("\\"), !resource.contains(":"),
              !resource.utf8.contains(0), maxPixelSize > 0 else { throw Failure.unavailable }

        let editionRoot = files.directory.resolvingSymlinksInPath().standardizedFileURL
        let root = editionRoot.appendingPathComponent("Resources", isDirectory: true)
        let url = root.appendingPathComponent(resource)
            .resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { throw Failure.unavailable }

        let pixels = min(maxPixelSize, 3072)
        let key = "\(pixels):\(url.path)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let bytes = values.fileSize,
              (1...32 * 1024 * 1024).contains(bytes) else { throw Failure.unavailable }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { throw Failure.unavailable }
        let image = try Self.thumbnail(source, pixels: pixels)
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    func cover(data: Data, pixels: Int) throws -> CGImage {
        try Self.thumbnail(data: data, pixels: pixels)
    }

    /// Sample a wash of color once per plate instead of blurring a full-size
    /// copy of the illustration while the transcript scrolls.
    func palette(for image: CGImage) -> CGImage? {
        guard let context = CGContext(data: nil, width: 3, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 3, height: 4))

        // Keep the dimmer transcript lines readable even against white manga
        // pages. Scale only bright swatches, preserving their hue and alpha.
        let ceiling = 110
        for y in 0..<context.height {
            let row = data.advanced(by: y * context.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<context.width {
                let pixel = row.advanced(by: x * 4)
                let peak = Int(max(pixel[0], pixel[1], pixel[2]))
                guard peak > ceiling else { continue }
                for channel in 0..<3 {
                    pixel[channel] = UInt8(Int(pixel[channel]) * ceiling / peak)
                }
            }
        }
        return context.makeImage()
    }

    static func thumbnail(data: Data, pixels: Int) throws -> CGImage {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { throw Failure.unavailable }
        return try thumbnail(source, pixels: pixels)
    }

    private static func thumbnail(_ source: CGImageSource, pixels: Int) throws -> CGImage {
        guard let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String),
              [UTType.png, .jpeg, .gif, .webP, .heic, .tiff, .bmp].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 100_000_000 / height else { throw Failure.unavailable }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else {
            throw Failure.unavailable
        }
        try Task.checkCancellation()
        return image
    }
}
