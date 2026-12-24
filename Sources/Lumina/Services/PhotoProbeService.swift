import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

struct PhotoProbeResult {
    let width: Int
    let height: Int
    let capturedAt: Date?
    let cameraModel: String?
    let thumbnailPath: String?
}

/// Fast, 100% offline EXIF metadata & thumbnail extractor for Home Photos (JPG, HEIC, PNG, WebP, TIFF).
enum PhotoProbeService {
    private static let exifDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return df
    }()

    static func probeLocal(path: String, itemId: UUID) -> PhotoProbeResult? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return extract(from: source, itemId: itemId)
    }

    static func probeSMB(config: SMBConfig, relativePath: String, itemId: UUID) -> PhotoProbeResult? {
        guard let data = try? SMBClient.readSmallFile(config, relativePath: relativePath, maxBytes: 40 * 1024 * 1024),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return extract(from: source, itemId: itemId)
    }

    static func loadFullPhotoData(item: MediaItem, source: MediaSource, smbConfig: SMBConfig?) -> Data? {
        switch source.kind {
        case .local:
            guard let base = source.localPath else { return nil }
            let url = URL(fileURLWithPath: base).appendingPathComponent(item.relativePath)
            return try? Data(contentsOf: url)
        case .smb:
            guard let cfg = smbConfig else { return nil }
            return try? SMBClient.readSmallFile(cfg, relativePath: item.relativePath, maxBytes: 50 * 1024 * 1024)
        }
    }

    private static func extract(from source: CGImageSource, itemId: UUID) -> PhotoProbeResult? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0

        let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]

        var capturedAt: Date?
        if let dateStr = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String) {
            capturedAt = exifDateFormatter.date(from: dateStr)
        }

        let make = (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let camera: String?
        if let model, !model.isEmpty {
            if let make, !make.isEmpty, !model.localizedCaseInsensitiveContains(make) {
                camera = "\(make) \(model)"
            } else {
                camera = model
            }
        } else {
            camera = make
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 720,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        var thumbPath: String?
        if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            let outURL = DatabaseManager.shared.thumbnailsDirectory
                .appendingPathComponent("\(itemId.uuidString).jpg")
            if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cgThumb, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
                if CGImageDestinationFinalize(dest) {
                    thumbPath = outURL.path
                }
            }
        }

        return PhotoProbeResult(
            width: width,
            height: height,
            capturedAt: capturedAt,
            cameraModel: camera,
            thumbnailPath: thumbPath
        )
    }
}
