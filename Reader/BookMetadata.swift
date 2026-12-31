import Foundation
import PDFKit
import UIKit
import ImageIO
import ZIPFoundation

// 文件中不存在的作者/国籍不自动猜测。
struct ExtractedBookMetadata {
    var author: String?
    var country: String?
    var coverJPEG: Data?
}

private final class EPUBPackageXML: NSObject, XMLParserDelegate {
    var rootfile: String?
    var author: String?
    var nationality: String?
    var coverID: String?
    var coverHref: String?
    var images: [String: String] = [:]
    var guideCover: String?
    var embeddedImage: String?
    private var selectedTag: String?
    private var collected = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if name == "rootfile" {
            rootfile = attributeDict["full-path"]
        } else if name == "item" {
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                images[id] = href
                if attributeDict["properties"]?.split(separator: " ").contains("cover-image") == true {
                    coverHref = href
                }
                if coverHref == nil && href.lowercased().contains("cover") &&
                    (attributeDict["media-type"] ?? "").hasPrefix("image/") {
                    coverHref = href
                }
            }
        } else if name == "reference", attributeDict["type"]?.split(separator: " ").contains("cover") == true {
            guideCover = attributeDict["href"]
        } else if name == "img" || name == "image" {
            embeddedImage = embeddedImage ?? attributeDict["src"] ?? attributeDict["href"] ?? attributeDict["xlink:href"]
        } else if name == "meta" {
            let metaName = (attributeDict["name"] ?? "").lowercased()
            if metaName == "cover" { coverID = attributeDict["content"] }
            if ["author-nationality", "nationality", "author-country"].contains(metaName) {
                nationality = attributeDict["content"]
            }
        } else if name == "creator" || name == "language" {
            selectedTag = name
            collected = ""
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let value = String(data: CDATABlock, encoding: .utf8), selectedTag != nil { collected += value }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if selectedTag != nil { collected += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        guard selectedTag == name else { return }
        if name == "creator" && author == nil {
            let result = collected.trimmingCharacters(in: .whitespacesAndNewlines)
            if !result.isEmpty { author = result }
        }
        selectedTag = nil
        collected = ""
    }
}

enum BookMetadataExtractor {
    static func read(url: URL, type: String) -> ExtractedBookMetadata {
        switch type {
        case "epub": return readEPUB(at: url)
        case "pdf": return readPDF(at: url)
        case "txt": return readTXT(at: url)
        default: return ExtractedBookMetadata()
        }
    }

    private static func trim(_ value: String?) -> String? {
        guard let result = value?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty
        else { return nil }
        return result
    }

    private static func readTXT(at url: URL) -> ExtractedBookMetadata {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .init() }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: 8192)) ?? Data()
        guard let content = try? TextEncodingDetector.decodePrefix(prefix).text else { return .init() }
        var author: String?
        var country: String?
        for line in content.components(separatedBy: .newlines).prefix(35) {
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("作者：") || value.hasPrefix("作者:") {
                author = trim(String(value.dropFirst(3)))
            } else if value.hasPrefix("国籍：") || value.hasPrefix("国籍:") {
                country = trim(String(value.dropFirst(3)))
            }
        }
        return .init(author: author, country: country, coverJPEG: nil)
    }

    private static func readPDF(at url: URL) -> ExtractedBookMetadata {
        guard let doc = PDFDocument(url: url) else { return .init() }
        let author = trim(doc.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String)
        let jpeg = doc.page(at: 0)?
            .thumbnail(of: CGSize(width: 240, height: 350), for: .mediaBox)
            .jpegData(compressionQuality: 0.76)
        return .init(author: author, country: nil, coverJPEG: jpeg)
    }

    private static func readEPUB(at url: URL) -> ExtractedBookMetadata {
        (try? readValidatedEPUB(at: url)) ?? .init()
    }

    private static func readValidatedEPUB(at url: URL) throws -> ExtractedBookMetadata {
        // Read bounded ZIP entries directly. Temporary-directory symlinks and
        // filesystem case sensitivity must not discard otherwise valid metadata.
        guard let archive = try? Archive(url: url, accessMode: .read) else { return .init() }
        let budget = EPUBResourceBudget()
        guard (try? budget.preflight(archive)) != nil else { return .init() }
        let paths = archive.filter { $0.type == .file }.map(\.path)
        func resolve(_ href: String, relativeTo parent: String = "") -> String? {
            EPUBResourceBudget.resourcePath(href, relativeTo: parent)
        }
        func data(_ path: String) throws -> Data? {
            let actual = paths.first { $0 == path } ?? paths.first { $0.lowercased() == path.lowercased() }
            guard let actual, let entry = archive[actual] else { return nil }
            return try budget.extract(entry, from: archive)
        }

        func parse(_ bytes: Data) -> EPUBPackageXML {
            let result = EPUBPackageXML()
            let parser = XMLParser(data: bytes)
            parser.shouldResolveExternalEntities = false
            parser.delegate = result
            _ = parser.parse()
            return result
        }
        let root = try data("META-INF/container.xml").flatMap { parse($0).rootfile }
        let opf: String?
        if let root, !root.isEmpty {
            guard let path = resolve(root) else { return .init() }
            opf = path
        } else { opf = paths.first { $0.lowercased().hasSuffix(".opf") } }
        guard let opf, let bytes = try data(opf) else { return .init() }
        let index = parse(bytes)
        let parent = (opf as NSString).deletingLastPathComponent
        let candidates = [index.coverHref, index.coverID.flatMap { index.images[$0] }, index.guideCover]
            .compactMap { $0 }
        var jpeg: Data?
        for candidate in candidates {
            guard var path = resolve(candidate, relativeTo: parent), var bytes = try data(path) else { continue }
            // EPUB 2 often points at an XHTML/SVG cover page, not the image itself.
            for _ in 0..<2 {
                if CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) != nil { break }
                guard let href = parse(bytes).embeddedImage,
                      let nested = resolve(href, relativeTo: (path as NSString).deletingLastPathComponent),
                      let nestedData = try data(nested) else { break }
                path = nested
                bytes = nestedData
            }
            if let thumbnail = ReaderCoverThumbnail.jpeg(from: bytes) {
                jpeg = thumbnail
                break
            }
        }
        return .init(author: trim(index.author), country: trim(index.nationality), coverJPEG: jpeg)
    }
}
