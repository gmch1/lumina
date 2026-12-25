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

    static func probeLocal(path: String, itemId: UUID, isPrivate: Bool = false) -> PhotoProbeResult? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return extract(from: source, itemId: itemId, isPrivate: isPrivate)
    }

    static func probe(access: RemoteSourceAccess, relativePath: String, itemId: UUID, isPrivate: Bool = false) -> PhotoProbeResult? {
        switch access {
        case .local(let rootPath):
            let full = URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath).path
            return probeLocal(path: full, itemId: itemId, isPrivate: isPrivate)
        default:
            guard let data = try? access.readSmallFile(relativePath: relativePath, maxBytes: 40 * 1024 * 1024, isPrivate: isPrivate),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                return nil
            }
            return extract(from: source, itemId: itemId, isPrivate: isPrivate)
        }
    }

    static func loadFullPhotoData(item: MediaItem, access: RemoteSourceAccess?, isPrivate: Bool = false) -> Data? {
        guard let access else { return nil }
        return try? access.readSmallFile(relativePath: item.relativePath, maxBytes: 50 * 1024 * 1024, isPrivate: isPrivate)
    }

    private static func extract(from source: CGImageSource, itemId: UUID, isPrivate: Bool) -> PhotoProbeResult? {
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
            if isPrivate {
                let mutableData = NSMutableData()
                if let dest = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, cgThumb, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
                    if CGImageDestinationFinalize(dest) {
                        thumbPath = PrivateSpaceManager.shared.writeEncryptedThumbnail(mutableData as Data, itemId: itemId)
                    }
                }
            } else {
                let outURL = DatabaseManager.shared.thumbnailsDirectory
                    .appendingPathComponent("\(itemId.uuidString).jpg")
                if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, cgThumb, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
                    if CGImageDestinationFinalize(dest) {
                        thumbPath = outURL.path
                    }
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
