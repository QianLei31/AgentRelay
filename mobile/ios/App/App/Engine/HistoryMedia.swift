import Foundation
import ImageIO
import UIKit

public let MAX_HISTORY_IMAGE_BYTES = 8 * 1024 * 1024
public let MAX_HISTORY_DOCUMENT_RESPONSE = 2 * 1024 * 1024 + 4096
public let MAX_HISTORY_HTML_RESPONSE = 16 * 1024 * 1024 + 4096
public let MAX_HISTORY_DOCUMENT_TEXT = 1024 * 1024
public let MAX_HISTORY_HTML_TEXT = 8 * 1024 * 1024
public let MAX_HISTORY_IMAGE_SIDE = 8192
public let MAX_HISTORY_IMAGE_PIXELS: Int64 = 24 * 1024 * 1024
public let MAX_HISTORY_PREVIEW_BYTES = 1024 * 1024
public let MAX_HISTORY_PREVIEW_SIDE = 1600
public let MAX_IMAGE_FRAME = 1020 * 1024

public enum HistoryMedia {
    case image
    case pdf
    case document

    public var endpoint: String {
        switch self {
        case .image: return "api/local-image"
        case .pdf: return "api/file-preview/content"
        case .document: return "api/file-preview"
        }
    }

    public var accept: String {
        switch self {
        case .image: return "image/png,image/jpeg,image/webp,image/gif,image/bmp,image/avif"
        case .pdf: return "application/pdf"
        case .document: return "application/json"
        }
    }

    public var extensions: Set<String> {
        switch self {
        case .image: return ["png", "jpg", "jpeg", "webp", "gif", "bmp", "avif"]
        case .pdf: return ["pdf"]
        case .document: return ["md", "markdown", "txt", "csv", "tsv", "json", "log", "html", "htm"]
        }
    }
}

public enum HistoryMediaReason: String {
    case binary
    case format
    case forbidden
    case notFound = "not_found"
    case tooLarge = "too_large"
    case network

    public var wire: String { rawValue }
}

public func inferHistoryMediaReason(code: String) -> String {
    switch code {
    case "DOCUMENT_BINARY":
        return HistoryMediaReason.binary.wire
    case "DOCUMENT_INVALID_UTF8", "DOCUMENT_FORMAT", "IMAGE_FORMAT", "INVALID_ATTACHMENT":
        return HistoryMediaReason.format.wire
    case "DOCUMENT_FORBIDDEN", "FORBIDDEN", "LAN_PIN_MISMATCH":
        return HistoryMediaReason.forbidden.wire
    case "DOCUMENT_NOT_FOUND", "NOT_FOUND":
        return HistoryMediaReason.notFound.wire
    case "DOCUMENT_TOO_LARGE", "IMAGE_TOO_LARGE", "TOO_LARGE":
        return HistoryMediaReason.tooLarge.wire
    default:
        return HistoryMediaReason.network.wire
    }
}

public struct HistoryMediaFailure: Error, LocalizedError {
    public let code: String
    public let message: String
    public let reason: String
    public let httpStatus: Int?

    public init(
        code: String,
        message: String,
        reason: String? = nil,
        httpStatus: Int? = nil
    ) {
        self.code = code
        self.message = message
        self.reason = reason ?? inferHistoryMediaReason(code: code)
        self.httpStatus = httpStatus
    }

    public var errorDescription: String? { message }
}

public struct HistorySanitizedNulls {
    public let count: Int
    public let firstOffset: Int
    public let firstLine: Int
    public let firstColumn: Int

    public func toJSObject() -> [String: Any] {
        [
            "count": count,
            "firstOffset": firstOffset,
            "firstLine": firstLine,
            "firstColumn": firstColumn,
        ]
    }
}

public struct HistoryDocument {
    public let name: String
    public let text: String
    public let truncated: Bool
    public let sanitizedNulls: HistorySanitizedNulls?
    public let kind: String

    public init(
        name: String,
        text: String,
        truncated: Bool,
        sanitizedNulls: HistorySanitizedNulls? = nil,
        kind: String = "text"
    ) {
        self.name = name
        self.text = text
        self.truncated = truncated
        self.sanitizedNulls = sanitizedNulls
        self.kind = kind
    }

    public func toJSObject() -> [String: Any] {
        var obj: [String: Any] = [
            "name": name,
            "text": text,
            "truncated": truncated,
            "kind": kind,
        ]
        if let sanitizedNulls {
            obj["sanitizedNulls"] = sanitizedNulls.toJSObject()
        }
        return obj
    }
}

public func historyHttpFailure(status: Int, payload: [String: Any]? = nil) -> HistoryMediaFailure {
    let reason = (payload?["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if status == 401 {
        return HistoryMediaFailure(
            code: "SESSION_EXPIRED",
            message: "会话已失效，请重新配对。",
            reason: HistoryMediaReason.network.wire,
            httpStatus: status
        )
    }
    if status == 403 || reason == "forbidden" {
        return HistoryMediaFailure(
            code: "DOCUMENT_FORBIDDEN",
            message: "当前无权读取该文件，请在电脑查看。",
            reason: HistoryMediaReason.forbidden.wire,
            httpStatus: status
        )
    }
    if status == 404 || reason == "not_found" {
        return HistoryMediaFailure(
            code: "DOCUMENT_NOT_FOUND",
            message: "电脑上未找到该文件，可能已移动或删除。",
            reason: HistoryMediaReason.notFound.wire,
            httpStatus: status
        )
    }
    if status == 413 || reason == "too_large" {
        return HistoryMediaFailure(
            code: "DOCUMENT_TOO_LARGE",
            message: "文件过大，请在电脑查看。",
            reason: HistoryMediaReason.tooLarge.wire,
            httpStatus: status
        )
    }
    if reason == "binary" {
        return HistoryMediaFailure(
            code: "DOCUMENT_BINARY",
            message: "文件内容异常或为二进制，请在电脑查看。",
            reason: HistoryMediaReason.binary.wire,
            httpStatus: status
        )
    }
    if reason == "invalid_utf8" {
        return HistoryMediaFailure(
            code: "DOCUMENT_INVALID_UTF8",
            message: "文件编码异常，无法作为文本预览，请在电脑查看。",
            reason: HistoryMediaReason.format.wire,
            httpStatus: status
        )
    }
    if status == 422 || status == 400 {
        return HistoryMediaFailure(
            code: "DOCUMENT_FORMAT",
            message: "文件内容异常或暂不支持手机预览，请在电脑查看。",
            reason: HistoryMediaReason.format.wire,
            httpStatus: status
        )
    }
    if status == 429 || status >= 500 {
        return HistoryMediaFailure(
            code: "NETWORK_TRANSIENT",
            message: "电脑网关暂时不可用，请重试。",
            reason: HistoryMediaReason.network.wire,
            httpStatus: status
        )
    }
    return HistoryMediaFailure(
        code: "ATTACHMENT_READ_FAILED",
        message: "暂时无法读取电脑上的附件。",
        reason: HistoryMediaReason.network.wire,
        httpStatus: status
    )
}

public struct HistoryMediaRequest {
    public let gateway: String
    public let path: String
    public let media: HistoryMedia

    private static let drivePathPattern = "^[A-Za-z]:/.+$"
    private static let forbiddenPartChars = Set<Character>("\\<>:\"|?*")

    public init(gateway: String, path: String, media: HistoryMedia) throws {
        let validGateway = !gateway.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && gateway.count <= 1024
        let validDrive = path.count <= 4096 && matchesFullRegex(path, pattern: Self.drivePathPattern)
        var validParts = false
        var validExt = false
        if validDrive {
            let suffix = String(path.dropFirst(3))
            let parts = suffix.split(separator: "/", omittingEmptySubsequences: false)
            validParts = !parts.isEmpty && parts.allSatisfy { part in
                guard !part.isEmpty else { return false }
                if part.hasSuffix(".") || part.hasSuffix(" ") { return false }
                for scalar in part.unicodeScalars where isControlScalar(scalar) {
                    return false
                }
                for ch in part where Self.forbiddenPartChars.contains(ch) {
                    return false
                }
                return true
            }
            if let dotIdx = path.lastIndex(of: ".") {
                let ext = String(path[path.index(after: dotIdx)...]).lowercased()
                validExt = media.extensions.contains(ext)
            }
        }
        guard validGateway && validDrive && validParts && validExt else {
            throw HistoryMediaFailure(
                code: "INVALID_ATTACHMENT",
                message: "附件路径或格式无效。",
                reason: HistoryMediaReason.format.wire
            )
        }
        self.gateway = gateway
        self.path = path
        self.media = media
    }

    /// Relative path (percent-encoded per segment for PDF) suitable for `PhoneNetworkClient.prepare`.
    public var requestPath: String {
        switch media {
        case .pdf:
            let segments = path.split(separator: "/", omittingEmptySubsequences: false).map { seg -> String in
                String(seg)
            }
            return ([media.endpoint] + segments).joined(separator: "/")
        case .image, .document:
            return media.endpoint
        }
    }

    public var maxResponseBytes: Int {
        if media == .document {
            let ext = path.split(separator: ".").last.map { String($0).lowercased() } ?? ""
            if ext == "html" || ext == "htm" {
                return MAX_HISTORY_HTML_RESPONSE
            }
        }
        return MAX_HISTORY_DOCUMENT_RESPONSE
    }

    public var queryItems: [URLQueryItem] {
        switch media {
        case .pdf:
            return []
        case .image, .document:
            return [URLQueryItem(name: "path", value: path)]
        }
    }

    public func buildURLRequest(url: URL, cookie: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue(media.accept, forHTTPHeaderField: "Accept")
        if media == .pdf {
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        return req
    }

    public func parseDocument(data: Data) throws -> HistoryDocument {
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw HistoryMediaFailure(
                code: "DOCUMENT_FORMAT",
                message: "电脑返回的文件不符合文本预览格式。",
                reason: HistoryMediaReason.format.wire
            )
        }
        return try document(payload: payload)
    }

    public func document(payload: [String: Any]) throws -> HistoryDocument {
        guard media == .document else {
            throw HistoryMediaFailure(
                code: "DOCUMENT_FORMAT",
                message: "电脑返回的文件不符合文本预览格式。",
                reason: HistoryMediaReason.format.wire
            )
        }
        let returnedPath = (payload["path"] as? String)?.replacingOccurrences(of: "\\", with: "/")
        let name = payload["name"] as? String
        let expectedName = path.split(separator: "/").last.map(String.init) ?? ""
        guard let returnedPath,
              path.caseInsensitiveCompare(returnedPath) == .orderedSame,
              let name,
              name.caseInsensitiveCompare(expectedName) == .orderedSame else {
            throw HistoryMediaFailure(
                code: "DOCUMENT_FORMAT",
                message: "电脑返回的文件不符合文本预览格式。",
                reason: HistoryMediaReason.format.wire
            )
        }
        let returnedKind = payload["kind"] as? String
        if returnedKind == "binary" {
            let reason = (payload["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if reason == "invalid_utf8" {
                throw HistoryMediaFailure(
                    code: "DOCUMENT_INVALID_UTF8",
                    message: "文件编码异常，无法作为文本预览，请在电脑查看。",
                    reason: HistoryMediaReason.format.wire
                )
            }
            throw HistoryMediaFailure(
                code: "DOCUMENT_BINARY",
                message: "文件内容异常或为二进制，请在电脑查看。",
                reason: HistoryMediaReason.binary.wire
            )
        }
        let ext = path.split(separator: ".").last.map { String($0).lowercased() } ?? ""
        let expectedKind = (ext == "md" || ext == "markdown") ? "markdown"
            : ((ext == "html" || ext == "htm") ? "html" : "text")
        let kindMatches = returnedKind == expectedKind || (expectedKind == "html" && returnedKind == "text")
        guard kindMatches,
              let text = payload["text"] as? String,
              !text.contains("\u{0000}"),
              let truncated = strictJSONBool(payload["truncated"]) else {
            throw HistoryMediaFailure(
                code: "DOCUMENT_FORMAT",
                message: "电脑返回的文件不符合文本预览格式。",
                reason: HistoryMediaReason.format.wire
            )
        }
        let maxText = expectedKind == "html" ? MAX_HISTORY_HTML_TEXT : MAX_HISTORY_DOCUMENT_TEXT
        if text.count > maxText {
            throw HistoryMediaFailure(
                code: "DOCUMENT_TOO_LARGE",
                message: "文件过大，请在电脑查看。",
                reason: HistoryMediaReason.tooLarge.wire
            )
        }
        let sanitizedNulls = try parseSanitizedNulls(payload, maxText: maxText)
        return HistoryDocument(name: name, text: text, truncated: truncated, sanitizedNulls: sanitizedNulls, kind: expectedKind)
    }

    private func parseSanitizedNulls(_ payload: [String: Any], maxText: Int = MAX_HISTORY_DOCUMENT_TEXT) throws -> HistorySanitizedNulls? {
        guard hasNonNullKey(payload, "sanitizedNulls") else { return nil }
        guard let raw = payload["sanitizedNulls"] as? [String: Any] else {
            throw HistoryMediaFailure(
                code: "DOCUMENT_FORMAT",
                message: "电脑返回的异常字符位置信息无效。",
                reason: HistoryMediaReason.format.wire
            )
        }
        func exactInt(_ key: String, min: Int, max: Int) throws -> Int {
            guard let val64 = strictJSONInt64(raw[key]),
                  val64 >= Int64(min),
                  val64 <= Int64(max) else {
                throw HistoryMediaFailure(
                    code: "DOCUMENT_FORMAT",
                    message: "电脑返回的异常字符位置信息无效。",
                    reason: HistoryMediaReason.format.wire
                )
            }
            return Int(val64)
        }
        return HistorySanitizedNulls(
            count: try exactInt("count", min: 1, max: maxText),
            firstOffset: try exactInt("firstOffset", min: 0, max: maxText - 1),
            firstLine: try exactInt("firstLine", min: 1, max: maxText),
            firstColumn: try exactInt("firstColumn", min: 1, max: maxText)
        )
    }
}

public func historyImageMime(_ value: String?) -> String? {
    guard let raw = value else { return nil }
    let clean = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        .first?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    switch clean {
    case "image/png": return "image/png"
    case "image/jpeg": return "image/jpeg"
    case "image/webp": return "image/webp"
    case "image/gif": return "image/gif"
    case "image/bmp", "image/x-ms-bmp": return "image/bmp"
    case "image/avif": return "image/avif"
    default: return nil
    }
}

public func historyImageMimeFromUTI(_ uti: String?) -> String? {
    guard let uti = uti?.lowercased() else { return nil }
    switch uti {
    case "public.png": return "image/png"
    case "public.jpeg", "public.jpeg-2000": return "image/jpeg"
    case "org.webmproject.webp": return "image/webp"
    case "com.compuserve.gif": return "image/gif"
    case "com.microsoft.bmp": return "image/bmp"
    case "public.avif": return "image/avif"
    default: return nil
    }
}

public func historyImageWithinDecodeBounds(width: Int, height: Int) -> Bool {
    guard width >= 1, width <= MAX_HISTORY_IMAGE_SIDE,
          height >= 1, height <= MAX_HISTORY_IMAGE_SIDE else {
        return false
    }
    return Int64(width) * Int64(height) <= MAX_HISTORY_IMAGE_PIXELS
}

public func historyImageBoundsAndMime(data: Data) -> (width: Int, height: Int, mime: String)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let uti = CGImageSourceGetType(source) as String?,
          let mime = historyImageMimeFromUTI(uti),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let widthNum = props[kCGImagePropertyPixelWidth] as? NSNumber,
          let heightNum = props[kCGImagePropertyPixelHeight] as? NSNumber else {
        return nil
    }
    return (widthNum.intValue, heightNum.intValue, mime)
}

private func cgImageHasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
        return true
    default:
        return false
    }
}

/// Inspects image dimensions via ImageIO, validates decode bounds (<= 8192 per side, <= 24MP),
/// and downscales > 1600px or > 1 MiB into a bounded `data:image/jpeg;base64,...` or `image/png`
/// payload matching Android `{ url, preview, width, height }`.
public func historyImagePreview(data: Data, mime: String) throws -> [String: Any] {
    guard let info = historyImageBoundsAndMime(data: data), info.mime == mime else {
        throw HistoryMediaFailure(code: "IMAGE_FORMAT", message: "图片格式有误，暂时无法显示。")
    }
    guard historyImageWithinDecodeBounds(width: info.width, height: info.height) else {
        throw HistoryMediaFailure(code: "IMAGE_TOO_LARGE", message: "图片尺寸太大，请在电脑上查看原图。")
    }
    return try historyImagePreview(data: data, mime: mime, width: info.width, height: info.height)
}

public func historyImagePreview(data: Data, mime: String, width: Int, height: Int) throws -> [String: Any] {
    guard historyImageWithinDecodeBounds(width: width, height: height) else {
        throw HistoryMediaFailure(code: "IMAGE_TOO_LARGE", message: "图片尺寸太大，请在电脑上查看原图。")
    }
    if max(width, height) <= MAX_HISTORY_PREVIEW_SIDE && data.count <= MAX_HISTORY_PREVIEW_BYTES {
        return [
            "url": "data:\(mime);base64,\(data.base64EncodedString())",
            "preview": false,
            "width": width,
            "height": height,
        ]
    }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
        throw HistoryMediaFailure(code: "IMAGE_FORMAT", message: "无法解码图片。")
    }
    let targetMaxSide = min(max(width, height), MAX_HISTORY_PREVIEW_SIDE)
    let thumbOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: targetMaxSide,
    ]
    guard var cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw HistoryMediaFailure(code: "IMAGE_FORMAT", message: "无法解码图片。")
    }

    var uiImage = UIImage(cgImage: cgImage)
    var quality: CGFloat = 0.85

    for _ in 0..<8 {
        let hasAlpha = cgImageHasAlpha(cgImage)
        let encodedData: Data?
        let encodedMime: String
        if hasAlpha {
            encodedData = uiImage.pngData()
            encodedMime = "image/png"
        } else {
            encodedData = uiImage.jpegData(compressionQuality: quality)
            encodedMime = "image/jpeg"
        }
        guard let bytes = encodedData else {
            throw HistoryMediaFailure(code: "IMAGE_FORMAT", message: "无法生成图片预览。")
        }
        if bytes.count <= MAX_HISTORY_PREVIEW_BYTES {
            return [
                "url": "data:\(encodedMime);base64,\(bytes.base64EncodedString())",
                "preview": true,
                "width": width,
                "height": height,
            ]
        }
        if !hasAlpha && quality > 0.56 {
            quality = max(0.55, quality - 0.15)
        } else {
            let nextWidth = max(1, cgImage.width / 2)
            let nextHeight = max(1, cgImage.height / 2)
            let rendererFormat = UIGraphicsImageRendererFormat()
            rendererFormat.scale = 1.0
            rendererFormat.opaque = !hasAlpha
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: nextWidth, height: nextHeight), format: rendererFormat)
            let scaled = renderer.image { _ in
                uiImage.draw(in: CGRect(x: 0, y: 0, width: nextWidth, height: nextHeight))
            }
            guard let nextCG = scaled.cgImage else {
                throw HistoryMediaFailure(code: "IMAGE_FORMAT", message: "无法生成图片预览。")
            }
            cgImage = nextCG
            uiImage = scaled
        }
    }

    throw HistoryMediaFailure(code: "IMAGE_TOO_LARGE", message: "图片预览过大，请在电脑查看原图。")
}

/// Deterministic, opaque, zero-PII correlation ID matching mobile JS & Android
/// `mediaProgressKey(gateway, path)` bit-for-bit over UTF-16 code units.
public func mediaProgressKey(gateway: String, path: String) -> String {
    let input = "\(gateway)\u{0000}\(path)"
    var h1: UInt32 = 0x811c9dc5
    var h2: UInt32 = 0x9e3779b9
    for unit in input.utf16 {
        let code = UInt32(unit)
        h1 = (h1 ^ code) &* 0x01000193
        h2 = (h2 ^ code) &* 0x85ebca6b
    }
    return String(format: "m_%08x%08x", h1, h2)
}

/// Validates bounded image RPC messages before sending over WebSocket (matching `ImageChatFrame.kt`).
internal func isBoundedImageMessage(_ frame: [String: Any]) -> Bool {
    guard (frame["type"] as? String) == "rpc",
          let method = frame["method"] as? String,
          ["turn/start", "turn/steer", "thread/queue/add"].contains(method),
          var params = frame["params"] as? [String: Any],
          var input = params["input"] as? [Any],
          input.count >= 1, input.count <= 21 else {
        return false
    }
    var images = 0
    var totalBytes = 0
    for index in 0..<input.count {
        guard var part = input[index] as? [String: Any],
              let partType = part["type"] as? String else { return false }
        switch partType {
        case "text":
            continue
        case "image":
            guard let url = part["url"] as? String,
                  let commaIndex = url.firstIndex(of: ",") else { return false }
            let header = String(url[..<commaIndex])
            guard ["data:image/jpeg;base64", "data:image/png;base64", "data:image/webp;base64"].contains(header) else {
                return false
            }
            let body = String(url[url.index(after: commaIndex)...])
            if body.isEmpty || body.count % 4 != 0 || body.count > 800 * 1024 { return false }
            guard let decoded = Data(base64Encoded: body),
                  matchesImageMagic(header: header, bytes: decoded),
                  decoded.base64EncodedString() == body else {
                return false
            }
            totalBytes += decoded.count
            images += 1
            if images > 20 || totalBytes > 600 * 1024 { return false }
            part["url"] = ""
            input[index] = part
        default:
            return false
        }
    }
    guard images > 0 else { return false }
    var stripped = frame
    params["input"] = input
    stripped["params"] = params
    guard let serialized = try? JSONSerialization.data(withJSONObject: stripped) else { return false }
    return serialized.count <= 65_536
}

private func matchesImageMagic(header: String, bytes: Data) -> Bool {
    guard bytes.count >= 12 else { return false }
    let arr = Array(bytes.prefix(12))
    switch header {
    case "data:image/png;base64":
        return arr[0] == 0x89 && arr[1] == 0x50 && arr[2] == 0x4E && arr[3] == 0x47
            && arr[4] == 0x0D && arr[5] == 0x0A && arr[6] == 0x1A && arr[7] == 0x0A
    case "data:image/jpeg;base64":
        return arr[0] == 0xFF && arr[1] == 0xD8 && arr[2] == 0xFF
    default:
        // WEBP: "RIFF" .... "WEBP"
        return arr[0] == 0x52 && arr[1] == 0x49 && arr[2] == 0x46 && arr[3] == 0x46
            && arr[8] == 0x57 && arr[9] == 0x45 && arr[10] == 0x42 && arr[11] == 0x50
    }
}
