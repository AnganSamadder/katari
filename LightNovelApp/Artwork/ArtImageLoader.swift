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
        try Task.checkCancellation()
        let components = plate.resourcePath.components(separatedBy: "/")
        guard files.directory.isFileURL, (files.directory.host ?? "").isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !plate.resourcePath.contains("\\"), !plate.resourcePath.contains(":"),
              !plate.resourcePath.utf8.contains(0), maxPixelSize > 0 else { throw Failure.unavailable }

        let editionRoot = files.directory.resolvingSymlinksInPath().standardizedFileURL
        let root = editionRoot.appendingPathComponent("Resources", isDirectory: true)
        let url = root.appendingPathComponent(plate.resourcePath)
            .resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { throw Failure.unavailable }

        let pixels = min(maxPixelSize, 3072)
        let key = "\(pixels):\(url.path)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let bytes = values.fileSize,
              (1...32 * 1024 * 1024).contains(bytes) else { throw Failure.unavailable }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let identifier = CGImageSourceGetType(source),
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
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}
