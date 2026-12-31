import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// 保留 iOS 封面比例与阴影，尺寸随 Mac 阅读区域调整。
struct MacBookLoadingView: View {
    let title: String
    let cover: NSImage?

    var body: some View {
        GeometryReader { geometry in
            let ratio: CGFloat = 168.0 / 238.0
            let height = max(0, min(geometry.size.height * 0.72, geometry.size.width * 0.70 / ratio))
            Group {
                if let cover {
                    Image(nsImage: cover).resizable().scaledToFill()
                } else {
                    ZStack {
                        Color(red: 0.20, green: 0.37, blue: 0.61)
                        Text(title)
                            .font(.system(size: max(12, height * 21 / 238), weight: .semibold))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white)
                            .padding(18)
                    }
                }
            }
            .frame(width: height * ratio, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 14, y: 7)
            .accessibilityLabel("正在打开图书：\(title)")
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }
}

/// 只提取封面及包描述，复用正文的安全资源读取，不等待整本解析。
enum MacEPUBCover {
    static func read(resources: MacEPUBResources) throws -> Data? {
        let paths = Dictionary(uniqueKeysWithValues: resources.paths.map { ($0.lowercased(), $0) })
        func data(_ path: String) throws -> Data? {
            guard let actual = paths[path.lowercased()] else { return nil }
            return try resources.data(actual)
        }
        func parse(_ bytes: Data) -> CoverXML {
            let delegate = CoverXML()
            let parser = XMLParser(data: bytes)
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            _ = parser.parse()
            return delegate
        }
        let container = try data("META-INF/container.xml").map(parse)
        guard let opf = container?.root ?? resources.paths.first(where: { $0.lowercased().hasSuffix(".opf") }),
              let safeOPF = EPUBResourceBudget.resourcePath(opf),
              let bytes = try data(safeOPF) else { return nil }
        let package = parse(bytes)
        let candidates = [package.cover, package.coverID.flatMap { package.items[$0] }, package.guide, package.fallback].compactMap { $0 }
        for candidate in candidates {
            guard var path = EPUBResourceBudget.resourcePath(candidate, relativeTo: (safeOPF as NSString).deletingLastPathComponent),
                  var imageBytes = try data(path) else { continue }
            for _ in 0..<3 {
                if let source = CGImageSourceCreateWithData(imageBytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                   let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 600,
                    kCGImageSourceCreateThumbnailWithTransform: true
                   ] as CFDictionary) {
                    let output = NSMutableData()
                    guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { break }
                    CGImageDestinationAddImage(destination, image, nil)
                    if CGImageDestinationFinalize(destination) { return output as Data }
                    break
                }
                guard let href = parse(imageBytes).image,
                      let next = EPUBResourceBudget.resourcePath(href, relativeTo: (path as NSString).deletingLastPathComponent),
                      let nextBytes = try data(next) else { break }
                path = next; imageBytes = nextBytes
            }
        }
        return nil
    }

    private final class CoverXML: NSObject, XMLParserDelegate {
        var root: String?, cover: String?, coverID: String?, guide: String?, image: String?, fallback: String?
        var items: [String: String] = [:]
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            switch name.split(separator: ":").last.map(String.init) ?? name {
            case "rootfile": root = a["full-path"]
            case "item":
                if let id = a["id"], let href = a["href"] {
                    items[id] = href
                    if a["properties"]?.split(separator: " ").contains("cover-image") == true { cover = href }
                    if fallback == nil, (a["media-type"] ?? "").hasPrefix("image/"), href.lowercased().contains("cover") { fallback = href }
                }
            case "meta": if a["name"]?.lowercased() == "cover" { coverID = a["content"] }
            case "reference": if a["type"]?.split(separator: " ").contains("cover") == true { guide = a["href"] }
            case "img", "image": image = image ?? a["src"] ?? a["href"] ?? a["xlink:href"]
            default: break
            }
        }
    }
}
