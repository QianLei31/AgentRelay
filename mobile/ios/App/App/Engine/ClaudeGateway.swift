import Foundation

public enum ClaudeAction: String, CaseIterable {
    case status
    case models
    case projects
    case list
    case history
    case file
    case create
    case send
    case stop
    case respond
    case release
    case desktop
    case operation
}

public struct ClaudeFailure: Error, LocalizedError {
    public let code: String
    public let message: String
    public let definite: Bool
    public let httpStatus: Int?

    public init(
        code: String,
        message: String,
        definite: Bool = true,
        httpStatus: Int? = nil
    ) {
        self.code = code
        self.message = message
        self.definite = definite
        self.httpStatus = httpStatus
    }

    public var errorDescription: String? { message }
}

internal let claudeUUIDPattern = "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

internal func isValidClaudeUUID(_ value: String) -> Bool {
    matchesFullRegex(value, pattern: claudeUUIDPattern)
}

/// Fixed routes and typed bodies: the WebView cannot use the native cookie as an arbitrary HTTP proxy.
public struct ClaudeRequest {
    public let action: ClaudeAction
    public let gateway: String
    public let writes: Bool
    public let maxResponseBytes: Int
    public let httpMethod: String
    public let path: String
    public let queryItems: [URLQueryItem]
    public let bodyObject: [String: Any]?

    private let conversationId: String?
    private let filePath: String?
    private let opId: String?
    private let kind: String?

    private static let effortLevels: Set<String> = ["default", "low", "medium", "high", "xhigh", "max"]
    private static let writeActions: Set<ClaudeAction> = [.create, .send, .stop, .respond, .release, .desktop]
    private static let conversationActions: Set<ClaudeAction> = [
        .history, .file, .send, .stop, .respond, .release, .desktop,
    ]
    private static let permissionModes: Set<String> = ["default", "acceptEdits", "plan"]
    private static let imageMimeTypes: Set<String> = ["image/png", "image/jpeg", "image/webp"]
    private static let runtimeIdPattern = "^[A-Za-z0-9._:-]{1,160}$"
    private static let modelIdPattern = "^[A-Za-z0-9][A-Za-z0-9._:/+@-]{0,159}(?:\\[1[mM]\\])?$"
    private static let desktopBindingPattern = "^[0-9a-f]{64}$"
    private static let uriSchemePrefixPattern = "^[A-Za-z][A-Za-z0-9+.-]*:"
    private static let windowsDrivePrefixPattern = "^[A-Za-z]:[/\\\\]"
    private static let claudeDataImagePattern = "^data:image/(?:png|jpeg|webp|gif|bmp|avif);base64,[A-Za-z0-9+/]+={0,2}$"

    public init(action: ClaudeAction, options: [String: Any]) throws {
        self.action = action
        self.gateway = try Self.requiredString(options, key: "gateway", maxLength: 1024)
        let isWrite = Self.writeActions.contains(action)
        self.writes = isWrite
        self.maxResponseBytes = action == .file ? 16 * 1024 * 1024 : 4 * 1024 * 1024

        let convId: String? = Self.conversationActions.contains(action)
            ? try Self.requiredUUID(options, key: "conversationId")
            : nil
        self.conversationId = convId

        let validatedFilePath: String?
        if action == .file {
            let value = try Self.requiredString(options, key: "path", maxLength: 4096)
            if containsControlScalar(value) { throw Self.invalid() }
            let hasScheme = Self.matchesPrefix(value, pattern: Self.uriSchemePrefixPattern)
            let isDrive = Self.matchesPrefix(value, pattern: Self.windowsDrivePrefixPattern)
            if hasScheme && !isDrive { throw Self.invalid() }
            validatedFilePath = value
        } else {
            validatedFilePath = nil
        }
        self.filePath = validatedFilePath

        let operationId: String? = (isWrite || action == .operation)
            ? try Self.requiredUUID(options, key: "opId")
            : nil
        self.opId = operationId

        let actionKind: String?
        switch action {
        case .create: actionKind = "create"
        case .send: actionKind = "send"
        case .stop: actionKind = "stop"
        case .respond: actionKind = "respond"
        case .release: actionKind = "release"
        case .desktop: actionKind = "desktop"
        default: actionKind = nil
        }
        self.kind = actionKind

        let isList = action == .list || action == .history
        let cursorName = action == .list ? "cursor" : "before"
        let cursor: String? = (isList && hasNonNullKey(options, cursorName))
            ? try Self.requiredString(options, key: cursorName, maxLength: 4096)
            : nil

        let toolView: String?
        if action == .history && options.keys.contains("toolView") {
            let value = try Self.requiredString(options, key: "toolView", maxLength: 7)
            guard value == "summary" || (value == "detail" && cursor != nil) else { throw Self.invalid() }
            toolView = value
        } else {
            toolView = nil
        }

        let limit: Int64?
        if isList && options.keys.contains("limit") {
            guard let num = strictJSONInt64(options["limit"]), num >= 1, num <= 100 else {
                throw Self.invalid()
            }
            limit = num
        } else {
            limit = nil
        }

        let builtBody: [String: Any]?
        if isWrite {
            var dict: [String: Any] = ["opId": operationId!]
            if options.keys.contains("runtimeKey") {
                let runtimeKey = try Self.requiredString(options, key: "runtimeKey", maxLength: 160)
                guard matchesFullRegex(runtimeKey, pattern: Self.runtimeIdPattern) else { throw Self.invalid() }
                dict["runtimeKey"] = runtimeKey
            }
            if options.keys.contains("cliTurn") {
                guard (action == .stop || action == .respond) && !options.keys.contains("desktopBinding") else {
                    throw Self.invalid()
                }
                dict["cliTurn"] = try Self.requiredUUID(options, key: "cliTurn")
            }
            if options.keys.contains("desktopBinding") {
                guard [ClaudeAction.desktop, .send, .stop, .respond].contains(action) else { throw Self.invalid() }
                let binding = try Self.requiredString(options, key: "desktopBinding", maxLength: 64)
                guard matchesFullRegex(binding, pattern: Self.desktopBindingPattern) else { throw Self.invalid() }
                dict["desktopBinding"] = binding
                if action == .stop || action == .respond {
                    dict["desktopTurn"] = try Self.requiredUUID(options, key: "desktopTurn")
                }
            }
            if options.keys.contains("appendTo") {
                guard action == .send && dict["desktopBinding"] != nil && dict["runtimeKey"] != nil else {
                    throw Self.invalid()
                }
                dict["appendTo"] = try Self.requiredUUID(options, key: "appendTo")
            }

            switch action {
            case .desktop:
                guard dict["desktopBinding"] != nil && dict["runtimeKey"] != nil,
                      let enabled = strictJSONBool(options["enabled"]) else {
                    throw Self.invalid()
                }
                dict["enabled"] = enabled

            case .create, .send:
                if options.keys.contains("images") {
                    guard action == .send && dict["desktopBinding"] != nil,
                          let files = options["images"] as? [Any],
                          files.count >= 1, files.count <= 8 else {
                        throw Self.invalid()
                    }
                    var total = 0
                    var sanitizedImages: [[String: Any]] = []
                    sanitizedImages.reserveCapacity(files.count)
                    for item in files {
                        guard let file = item as? [String: Any] else { throw Self.invalid() }
                        let mime = try Self.requiredString(file, key: "mimeType", maxLength: 16)
                        guard Self.imageMimeTypes.contains(mime) else { throw Self.invalid() }
                        let dataStr = try Self.requiredString(file, key: "data", maxLength: 900_000)
                        total += dataStr.count
                        if total > 900_000 { throw Self.invalid() }
                        sanitizedImages.append(["mimeType": mime, "data": dataStr])
                    }
                    dict["images"] = sanitizedImages
                }
                dict["text"] = try Self.requiredString(options, key: "text", maxLength: 32_000)
                if action == .create {
                    dict["projectId"] = try Self.requiredString(options, key: "projectId", maxLength: 200)
                }
                if options.keys.contains("model") {
                    let model = try Self.requiredString(options, key: "model", maxLength: 160)
                    guard matchesFullRegex(model, pattern: Self.modelIdPattern) else { throw Self.invalid() }
                    dict["model"] = model
                }
                if options.keys.contains("effort") {
                    let effort = try Self.requiredString(options, key: "effort", maxLength: 8)
                    guard Self.effortLevels.contains(effort) else { throw Self.invalid() }
                    dict["effort"] = effort
                }
                if options.keys.contains("permissionMode") {
                    let mode = try Self.requiredString(options, key: "permissionMode", maxLength: 16)
                    guard Self.permissionModes.contains(mode) else { throw Self.invalid() }
                    dict["permissionMode"] = mode
                }
                if action == .send && options.keys.contains("handoffConfirmed") {
                    guard let confirmed = strictJSONBool(options["handoffConfirmed"]) else { throw Self.invalid() }
                    dict["handoffConfirmed"] = confirmed
                }

            case .respond:
                dict["requestId"] = try Self.requiredString(options, key: "requestId", maxLength: 256)
                guard let allow = strictJSONBool(options["allow"]) else { throw Self.invalid() }
                dict["allow"] = allow
                if hasNonNullKey(options, "answers") {
                    guard allow,
                          let answers = options["answers"] as? [String: Any],
                          answers.count >= 1, answers.count <= 32,
                          let serialized = try? JSONSerialization.data(withJSONObject: answers),
                          let answersStr = String(data: serialized, encoding: .utf8),
                          answersStr.count <= 32_768 else {
                        throw Self.invalid()
                    }
                    for (key, value) in answers {
                        if key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || key.count > 1024 || key.contains("\u{0000}") {
                            throw Self.invalid()
                        }
                        if let strVal = value as? String {
                            if strVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || strVal.count > 4000 || strVal.contains("\u{0000}") {
                                throw Self.invalid()
                            }
                        } else if let arrVal = value as? [Any] {
                            guard arrVal.count >= 1, arrVal.count <= 32 else { throw Self.invalid() }
                            for entry in arrVal {
                                guard let answer = entry as? String,
                                      !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                      answer.count <= 4000,
                                      !answer.contains("\u{0000}") else {
                                    throw Self.invalid()
                                }
                            }
                        } else {
                            throw Self.invalid()
                        }
                    }
                    dict["answers"] = answers
                }

            default:
                break
            }
            builtBody = dict
        } else {
            builtBody = nil
        }

        self.bodyObject = builtBody
        self.httpMethod = builtBody != nil ? "POST" : "GET"

        var items: [URLQueryItem] = []
        if let validatedFilePath {
            items.append(URLQueryItem(name: "path", value: validatedFilePath))
        }
        if let cursor {
            items.append(URLQueryItem(name: cursorName, value: cursor))
        }
        if let toolView {
            items.append(URLQueryItem(name: "toolView", value: toolView))
        }
        if let limit {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        self.queryItems = items

        let base = "api/providers/claude"
        switch action {
        case .status:
            self.path = "\(base)/status"
        case .models:
            self.path = "\(base)/models"
        case .projects:
            self.path = "\(base)/projects"
        case .list, .create:
            self.path = "\(base)/conversations"
        case .history:
            self.path = "\(base)/conversations/\(convId!)/messages"
        case .file:
            self.path = "\(base)/conversations/\(convId!)/file"
        case .send:
            self.path = "\(base)/conversations/\(convId!)/send"
        case .stop:
            self.path = "\(base)/conversations/\(convId!)/stop"
        case .desktop:
            self.path = "\(base)/conversations/\(convId!)/desktop"
        case .release:
            self.path = "\(base)/conversations/\(convId!)/release"
        case .respond:
            self.path = "\(base)/conversations/\(convId!)/respond"
        case .operation:
            self.path = "\(base)/operations/\(operationId!)"
        }
    }

    public func buildURLRequest(url: URL, cookie: String) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = httpMethod
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if action == .file {
            req.setValue("1", forHTTPHeaderField: "X-AgentRelay-Html")
        }
        if let bodyObject {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: bodyObject)
        }
        return req
    }

    public func validates(_ payload: [String: Any]) -> Bool {
        guard (payload["provider"] as? String) == "claude" else { return false }
        if let conversationId, (payload["conversationId"] as? String) != conversationId { return false }
        if let opId, (payload["opId"] as? String) != opId { return false }
        if let kind, (payload["kind"] as? String) != kind { return false }

        switch action {
        case .status:
            guard let status = payload["status"] as? String,
                  ["ready", "offline", "unconfigured"].contains(status),
                  payload["capabilities"] is [String: Any] else { return false }
            return true
        case .models, .projects, .list:
            return payload["data"] is [Any]
        case .history:
            guard let conv = payload["conversation"] as? [String: Any],
                  (conv["id"] as? String) == conversationId,
                  payload["items"] is [Any],
                  payload["requests"] is [Any] else { return false }
            return true
        case .file:
            return validFile(payload)
        default:
            guard let status = payload["status"] as? String,
                  ["accepted", "applied", "unknown", "failed"].contains(status),
                  let opKind = payload["kind"] as? String,
                  ["create", "send", "stop", "respond", "release", "desktop"].contains(opKind) else {
                return false
            }
            if let cid = payload["conversationId"] {
                if cid is NSNull { return true }
                guard let cidStr = cid as? String, isValidClaudeUUID(cidStr) else { return false }
                return true
            }
            return false
        }
    }

    private func validFile(_ payload: [String: Any]) -> Bool {
        guard let rawPath = payload["path"] as? String,
              let name = payload["name"] as? String,
              strictJSONBool(payload["truncated"]) != nil else { return false }
        let normalizedPath = rawPath.replacingOccurrences(of: "\\", with: "/")
        guard normalizedPath.count >= 1, normalizedPath.count <= 4096,
              !containsControlScalar(normalizedPath),
              name.count >= 1, name.count <= 255 else { return false }
        let lastSegment = normalizedPath.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? normalizedPath
        guard name == lastSegment else { return false }

        if let requestedRaw = filePath {
            let requested = requestedRaw.replacingOccurrences(of: "\\", with: "/")
            let isDrive = Self.matchesPrefix(requested, pattern: "^[A-Za-z]:/")
            if requested.hasPrefix("/") || isDrive {
                let equal = isDrive
                    ? requested.caseInsensitiveCompare(normalizedPath) == .orderedSame
                    : requested == normalizedPath
                if !equal { return false }
            }
        }

        switch payload["kind"] as? String {
        case "text", "markdown":
            guard let text = payload["text"] as? String,
                  text.count <= MAX_HISTORY_DOCUMENT_TEXT,
                  !text.contains("\u{0000}") else { return false }
            return true
        case "html":
            guard let text = payload["text"] as? String,
                  text.count <= MAX_HISTORY_HTML_TEXT,
                  !text.contains("\u{0000}") else { return false }
            return true
        case "image":
            guard let url = payload["url"] as? String,
                  url.count <= 12 * 1024 * 1024,
                  matchesFullRegex(url, pattern: Self.claudeDataImagePattern) else { return false }
            return true
        default:
            return false
        }
    }

    /// Validates and downscales a Claude FILE image payload (`data:image/...;base64,...`)
    /// before crossing the Capacitor bridge into WKWebView.
    public static func validateAndDownscaleImagePayload(_ payload: inout [String: Any]) throws {
        guard let url = payload["url"] as? String,
              url.hasPrefix("data:"),
              let commaIdx = url.firstIndex(of: ",") else {
            throw ClaudeFailure(code: "IMAGE_FORMAT", message: "图片格式无效。")
        }
        let header = String(url[url.index(url.startIndex, offsetBy: 5)..<commaIdx])
        let mimePart = header.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
        guard let mime = historyImageMime(mimePart) else {
            throw ClaudeFailure(code: "IMAGE_FORMAT", message: "图片格式无效。")
        }
        let base64Str = String(url[url.index(after: commaIdx)...])
        guard let bytes = Data(base64Encoded: base64Str) else {
            throw ClaudeFailure(code: "IMAGE_FORMAT", message: "图片编码无效。")
        }
        if bytes.count > MAX_HISTORY_IMAGE_BYTES {
            throw ClaudeFailure(code: "IMAGE_TOO_LARGE", message: "图片太大，请在电脑查看。")
        }
        guard let info = historyImageBoundsAndMime(data: bytes), info.mime == mime else {
            throw ClaudeFailure(code: "IMAGE_FORMAT", message: "图片格式与内容不符。")
        }
        guard historyImageWithinDecodeBounds(width: info.width, height: info.height) else {
            throw ClaudeFailure(code: "IMAGE_TOO_LARGE", message: "图片尺寸超出预览上限，请在电脑查看。")
        }
        do {
            let preview = try historyImagePreview(data: bytes, mime: mime, width: info.width, height: info.height)
            payload["url"] = preview["url"]
            payload["preview"] = preview["preview"]
        } catch let failure as HistoryMediaFailure {
            throw ClaudeFailure(code: failure.code, message: failure.message)
        }
    }

    public func unknownOperation(status: Int? = nil) -> ClaudeFailure {
        ClaudeFailure(
            code: "OPERATION_UNKNOWN",
            message: "操作结果未确认，请先核对 Claude 会话。",
            definite: false,
            httpStatus: status
        )
    }

    public func httpError(status: Int, payload: [String: Any]?) -> ClaudeFailure {
        let errorObj = payload?["error"] as? [String: Any]
        let remoteCode: String? = (errorObj?["code"] as? String).flatMap {
            ($0.count >= 1 && $0.count <= 96) ? $0 : nil
        }
        let remoteMessage: String? = (errorObj?["message"] as? String).flatMap {
            ($0.count >= 1 && $0.count <= 1500) ? $0 : nil
        }
        if writes && status >= 500 {
            return unknownOperation(status: status)
        }
        let fallbackMessage: String
        switch status {
        case 401:
            fallbackMessage = "会话已失效，请重新配对。"
        case 403:
            fallbackMessage = "此设备无权访问这个 Claude 项目。"
        case 404:
            fallbackMessage = action == .status
                ? "请升级电脑网关后使用 Claude CLI。"
                : "未找到这条 Claude 会话或操作记录。"
        case 409:
            fallbackMessage = "会话状态已变化，请核对后再操作。"
        case 429:
            fallbackMessage = "请求过于频繁，请稍后重试。"
        case 503:
            fallbackMessage = "电脑上的 Claude CLI 尚未就绪。"
        default:
            fallbackMessage = "Claude 请求未成功，请刷新状态。"
        }
        let resolvedCode = (status == 404 && action == .status)
            ? "GATEWAY_UNSUPPORTED"
            : (remoteCode ?? "HTTP_\(status)")
        return ClaudeFailure(
            code: resolvedCode,
            message: remoteMessage ?? fallbackMessage,
            definite: true,
            httpStatus: status
        )
    }

    private static func invalid() -> ClaudeFailure {
        ClaudeFailure(code: "INVALID_REQUEST", message: "Claude 请求参数无效，尚未发送。")
    }

    private static func requiredString(_ options: [String: Any], key: String, maxLength: Int) throws -> String {
        guard let value = options[key] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.count <= maxLength,
              !value.contains("\u{0000}") else {
            throw invalid()
        }
        return value
    }

    private static func requiredUUID(_ options: [String: Any], key: String) throws -> String {
        let value = try requiredString(options, key: key, maxLength: 36)
        guard isValidClaudeUUID(value) else { throw invalid() }
        return value.lowercased()
    }

    private static func matchesPrefix(_ value: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.firstMatch(in: value, options: [], range: range) != nil
    }
}
