import Foundation
import UIKit
import ImageIO

/// Both the Reader app and ReaderLiveActivityWidget Extension must enable this App Group.
enum ReaderLiveActivityCoverStore {
    static let appGroupIdentifier = "group.remark.Reader"
    private static let folderName = "ReaderLiveActivityCovers"
    private static var sharedContainerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        )
    }
    private static let imageCache = NSCache<NSString, UIImage>()

    static func fileName(for bookID: String) -> String {
        let safeID = bookID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "\(safeID).jpg"
    }

    /// Saves the real embedded cover when available. Books without an embedded cover get
    /// a generated title cover so the Lock Screen and Dynamic Island never stay as placeholders.
    @discardableResult
    static func save(
        image: UIImage?,
        title: String,
        author: String? = nil,
        bookID: String,
        containerURL: URL? = nil
    ) -> Bool {
        guard let container = containerURL ?? sharedContainerURL else {
            print("【Reader】无法访问 App Group \(appGroupIdentifier)。请在 Reader 与 Widget Extension 两个 Target 中启用同一 App Group。")
            return false
        }

        let sourceImage = image ?? makeFallbackCover(title: title, author: author)
        let file = fileName(for: bookID)
        let folder = container.appendingPathComponent(folderName, isDirectory: true)
        let destination = folder.appendingPathComponent(file)

        do {
            try FileManager.default.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: nil
            )

            let maxDimension: CGFloat = 960
            let longestSide = max(sourceImage.size.width, sourceImage.size.height)
            let scale = longestSide > maxDimension ? maxDimension / longestSide : 1
            let outputSize = CGSize(
                width: max(1, sourceImage.size.width * scale),
                height: max(1, sourceImage.size.height * scale)
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1 // Pixel budget; never multiply by the device screen scale.
            let renderer = UIGraphicsImageRenderer(size: outputSize, format: format)
            let resized = renderer.image { _ in
                sourceImage.draw(in: CGRect(origin: .zero, size: outputSize))
            }
            guard let data = resized.jpegData(compressionQuality: 0.86) else { return false }

            // Always replace the existing file. A real embedded cover may become available
            // after the generated fallback was saved during the first playback update.
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            imageCache.removeAllObjects()
            return true
        } catch {
            print("【Reader】共享封面保存失败：\(error.localizedDescription)")
            return false
        }
    }

    static func loadImage(fileName: String?, size: CGSize? = nil, scale: CGFloat = 3, containerURL: URL? = nil) -> UIImage? {
        guard let fileName, !fileName.isEmpty,
              URL(fileURLWithPath: fileName).lastPathComponent == fileName,
              let container = containerURL ?? sharedContainerURL else { return nil }

        let url = container
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(fileName)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else { return nil }

        // Include the file version in the cache key. If a fallback cover is replaced by the
        // book's real cover, the widget must decode the new bytes instead of showing stale cache.
        let byteCount = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let maxPixels = size.map { max(1, Int(ceil(max($0.width, $0.height) * scale))) } ?? 960
        let cacheKey = "\(url.path)|\(modified.timeIntervalSince1970)|\(byteCount)|\(maxPixels)" as NSString
        if let cached = imageCache.object(forKey: cacheKey) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels
              ] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: thumbnail, scale: size == nil ? 1 : scale, orientation: .up)
        imageCache.setObject(image, forKey: cacheKey)
        return image
    }

    private static func makeFallbackCover(title: String, author: String?) -> UIImage {
        let size = CGSize(width: 600, height: 900)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            let cg = context.cgContext
            let colors = [
                UIColor(red: 0.20, green: 0.37, blue: 0.61, alpha: 1).cgColor,
                UIColor(red: 0.08, green: 0.19, blue: 0.34, alpha: 1).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0, 1]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }

            let border = UIBezierPath(
                roundedRect: CGRect(x: 34, y: 34, width: 532, height: 832),
                cornerRadius: 16
            )
            UIColor.white.withAlphaComponent(0.30).setStroke()
            border.lineWidth = 3
            border.stroke()

            let labelStyle = NSMutableParagraphStyle()
            labelStyle.alignment = .center
            "READER".draw(
                in: CGRect(x: 70, y: 105, width: 460, height: 36),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.70),
                    .paragraphStyle: labelStyle
                ]
            )

            let safeTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = safeTitle.isEmpty ? "未命名书籍" : safeTitle
            let titleFontSize: CGFloat = displayTitle.count > 16 ? 38 : (displayTitle.count > 9 ? 46 : 54)
            let titleStyle = NSMutableParagraphStyle()
            titleStyle.alignment = .center
            titleStyle.lineBreakMode = .byWordWrapping
            displayTitle.draw(
                in: CGRect(x: 70, y: 280, width: 460, height: 300),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: titleFontSize, weight: .semibold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: titleStyle
                ]
            )

            let authorText = (author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !authorText.isEmpty && authorText != "作者未知" {
                let authorStyle = NSMutableParagraphStyle()
                authorStyle.alignment = .center
                authorText.draw(
                    in: CGRect(x: 70, y: 620, width: 460, height: 90),
                    withAttributes: [
                        .font: UIFont.systemFont(ofSize: 26, weight: .regular),
                        .foregroundColor: UIColor.white.withAlphaComponent(0.82),
                        .paragraphStyle: authorStyle
                    ]
                )
            }
        }
    }
}

