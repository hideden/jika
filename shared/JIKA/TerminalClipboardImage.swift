import Foundation
import ImageIO
import UniformTypeIdentifiers

enum TerminalClipboardImage {
    static let maximumPixels = 40_000_000
    enum ReadError: LocalizedError {
        case unreadable, dimensionsTooLarge

        var errorDescription: String? {
            switch self {
            case .unreadable: return L("paste.image.unreadable")
            case .dimensionsTooLarge: return L("paste.image.dimensions.too.large")
            }
        }
    }

    /// Export the visible, oriented pixels only, including any flattened markup.
    static func png(from data: Data) throws -> Data {
        try png(from: CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary))
    }

    #if os(macOS)
    static func png(from file: URL) throws -> Data {
        try png(from: CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary))
    }
    #endif

    private static func png(from source: CGImageSource?) throws -> Data {
        guard let source,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { throw ReadError.unreadable }
        // Bound the decoded bitmap independently of the size of the compressed clipboard item.
        guard width <= maximumPixels / height else { throw ReadError.dimensionsTooLarge }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ]
        let png = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { throw ReadError.unreadable }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ReadError.unreadable }
        guard png.length <= FileTransferSession.maximumTerminalImageBytes else { throw FileTransferError.imageTooLarge }
        return png as Data
    }
}
