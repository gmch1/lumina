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
    private static let sourceCreateOptions: CFDictionary = [
        kCGImageSourceShouldCache: false
    ] as CFDictionary

    /// Thread-safe lock-free parser for standard EXIF `yyyy:MM:dd HH:mm:ss` timestamps.
    private static func parseExifDate(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = s.split(whereSeparator: { $0 == ":" || $0 == "-" || $0 == " " || $0 == "T" })
        guard parts.count >= 6,
              let year = Int(parts[0]), (1970...2100).contains(year),
              let month = Int(parts[1]), (1...12).contains(month),
              let day = Int(parts[2]), (1...31).contains(day),
              let hour = Int(parts[3]), (0...23).contains(hour),
              let minute = Int(parts[4]), (0...59).contains(minute),
              let second = Int(parts[5].prefix(2)), (0...59).contains(second) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone.current
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return comps.date
    }

    static func probeLocal(path: String, itemId: UUID, isPrivate: Bool = false) -> PhotoProbeResult? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceCreateOptions) else { return nil }
        return extract(from: source, itemId: itemId, isPrivate: isPrivate, embeddedOnly: false)
    }

    static func probe(access: RemoteSourceAccess, relativePath: String, itemId: UUID, isPrivate: Bool = false) -> PhotoProbeResult? {
        switch access {
        case .local(let rootPath):
            let full = URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath).path
            return probeLocal(path: full, itemId: itemId, isPrivate: isPrivate)
        default:
            // Fast header-slice path: read up to 512 KB first.
            // - If total file <= 512 KB, we already have the complete file (zero second transfer!).
            // - If larger, strictly inspect embedded EXIF thumbnail ONLY (never decode truncated full image
            //   to avoid half-gray corrupted thumbnails), and accept only if >= 320px and aspect ratio matches!
            let headerCap = 512 * 1024
            if let reader = access.makeByteReader(relativePath: relativePath, knownFileSize: nil, isPrivate: isPrivate),
               reader.totalSize > 0 {
                let toRead = Int(min(Int64(headerCap), reader.totalSize))
                if let slice = reader.read(at: 0, count: toRead), !slice.isEmpty,
                   let sliceSource = CGImageSourceCreateWithData(slice as CFData, sourceCreateOptions) {
                    let isComplete = Int64(slice.count) >= reader.totalSize
                    if isComplete {
                        return extract(from: sliceSource, itemId: itemId, isPrivate: isPrivate, embeddedOnly: false)
                    }
                    if let fastHit = extract(from: sliceSource, itemId: itemId, isPrivate: isPrivate, embeddedOnly: true),
                       fastHit.thumbnailPath != nil {
                        return fastHit
                    }
                }
            }

            guard let data = try? access.readSmallFile(relativePath: relativePath, maxBytes: 40 * 1024 * 1024, isPrivate: isPrivate),
                  let source = CGImageSourceCreateWithData(data as CFData, sourceCreateOptions) else {
                return nil
            }
            return extract(from: source, itemId: itemId, isPrivate: isPrivate, embeddedOnly: false)
        }
    }

    static func loadFullPhotoData(item: MediaItem, access: RemoteSourceAccess?, isPrivate: Bool = false) -> Data? {
        guard let access else { return nil }
        return try? access.readSmallFile(relativePath: item.relativePath, maxBytes: 50 * 1024 * 1024, isPrivate: isPrivate)
    }

    private static func extract(
        from source: CGImageSource,
        itemId: UUID,
        isPrivate: Bool,
        embeddedOnly: Bool
    ) -> PhotoProbeResult? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (props?[kCGImagePropertyOrientation] as? Int) ?? 1

        let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]

        var capturedAt: Date?
        if let dateStr = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String) {
            capturedAt = parseExifDate(dateStr)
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

        let options: [CFString: Any]
        if embeddedOnly {
            // Strictly extract embedded EXIF thumbnail only — never decode a truncated full image!
            options = [
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceThumbnailMaxPixelSize: 720,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false
            ]
        } else {
            options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 720,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false
            ]
        }

        var thumbPath: String?
        if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            var acceptThumb = true
            if embeddedOnly {
                guard width > 0 && height > 0 else { return nil }
                let maxDim = max(cgThumb.width, cgThumb.height)
                if maxDim < 320 {
                    acceptThumb = false
                } else {
                    let swapped = (orientation >= 5 && orientation <= 8)
                    let orientedW = Double(swapped ? height : width)
                    let orientedH = Double(swapped ? width : height)
                    let fullAR = orientedW / max(1.0, orientedH)
                    let thumbAR = Double(cgThumb.width) / max(1.0, Double(cgThumb.height))
                    if abs(fullAR - thumbAR) / max(fullAR, 0.01) > 0.06 {
                        acceptThumb = false
                    }
                }
            }

            if acceptThumb {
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
