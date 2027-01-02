package local.deskduo.app

import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.Request
import org.json.JSONObject

internal const val MAX_HISTORY_IMAGE_BYTES = 8L * 1024 * 1024
internal const val MAX_HISTORY_DOCUMENT_RESPONSE = 2L * 1024 * 1024 + 4096
internal const val MAX_HISTORY_HTML_RESPONSE = 16L * 1024 * 1024 + 4096
internal const val MAX_HISTORY_DOCUMENT_TEXT = 1024 * 1024
internal const val MAX_HISTORY_HTML_TEXT = 8 * 1024 * 1024
private const val MAX_HISTORY_IMAGE_SIDE = 8192
private const val MAX_HISTORY_IMAGE_PIXELS = 24L * 1024 * 1024
private val drivePath = Regex("[A-Za-z]:/.+")

internal enum class HistoryMedia(
    val endpoint: String, val accept: String, val extensions: Set<String>,
) {
    IMAGE("api/local-image", "image/png,image/jpeg,image/webp,image/gif,image/bmp,image/avif",
        setOf("png", "jpg", "jpeg", "webp", "gif", "bmp", "avif")),
    PDF("api/file-preview/content", "application/pdf", setOf("pdf")),
    DOCUMENT("api/file-preview", "application/json", setOf("md", "markdown", "txt", "csv", "tsv", "json", "log", "html", "htm")),
}

internal enum class HistoryMediaReason(val wire: String) {
    BINARY("binary"),
    FORMAT("format"),
    FORBIDDEN("forbidden"),
    NOT_FOUND("not_found"),
    TOO_LARGE("too_large"),
    NETWORK("network"),
}

internal fun inferHistoryMediaReason(code: String): String = when (code) {
    "DOCUMENT_BINARY" -> HistoryMediaReason.BINARY.wire
    "DOCUMENT_INVALID_UTF8", "DOCUMENT_FORMAT", "IMAGE_FORMAT", "INVALID_ATTACHMENT" -> HistoryMediaReason.FORMAT.wire
    "DOCUMENT_FORBIDDEN", "FORBIDDEN", "LAN_PIN_MISMATCH" -> HistoryMediaReason.FORBIDDEN.wire
    "DOCUMENT_NOT_FOUND", "NOT_FOUND" -> HistoryMediaReason.NOT_FOUND.wire
    "DOCUMENT_TOO_LARGE", "IMAGE_TOO_LARGE", "TOO_LARGE" -> HistoryMediaReason.TOO_LARGE.wire
    else -> HistoryMediaReason.NETWORK.wire
}

internal class HistoryMediaFailure(
    val code: String,
    message: String,
    val reason: String = inferHistoryMediaReason(code),
    val httpStatus: Int? = null,
) : Exception(message)

internal data class HistorySanitizedNulls(
    val count: Int,
    val firstOffset: Int,
    val firstLine: Int,
    val firstColumn: Int,
)

internal fun historyHttpFailure(status: Int, payload: JSONObject? = null): HistoryMediaFailure {
    val reason = (payload?.opt("reason") as? String)?.trim()?.lowercase()
    return when {
        status == 401 ->
            HistoryMediaFailure("SESSION_EXPIRED", "会话已失效，请重新配对。", HistoryMediaReason.NETWORK.wire, status)
        status == 403 || reason == "forbidden" ->
            HistoryMediaFailure("DOCUMENT_FORBIDDEN", "当前无权读取该文件，请在电脑查看。", HistoryMediaReason.FORBIDDEN.wire, status)
        status == 404 || reason == "not_found" ->
            HistoryMediaFailure("DOCUMENT_NOT_FOUND", "电脑上未找到该文件，可能已移动或删除。", HistoryMediaReason.NOT_FOUND.wire, status)
        status == 413 || reason == "too_large" ->
            HistoryMediaFailure("DOCUMENT_TOO_LARGE", "文件过大，请在电脑查看。", HistoryMediaReason.TOO_LARGE.wire, status)
        reason == "binary" ->
            HistoryMediaFailure("DOCUMENT_BINARY", "文件内容异常或为二进制，请在电脑查看。", HistoryMediaReason.BINARY.wire, status)
        reason == "invalid_utf8" ->
            HistoryMediaFailure("DOCUMENT_INVALID_UTF8", "文件编码异常，无法作为文本预览，请在电脑查看。", HistoryMediaReason.FORMAT.wire, status)
        status == 422 || status == 400 ->
            HistoryMediaFailure("DOCUMENT_FORMAT", "文件内容异常或暂不支持手机预览，请在电脑查看。", HistoryMediaReason.FORMAT.wire, status)
        status == 429 || status >= 500 ->
            HistoryMediaFailure("NETWORK_TRANSIENT", "电脑网关暂时不可用，请重试。", HistoryMediaReason.NETWORK.wire, status)
        else ->
            HistoryMediaFailure("ATTACHMENT_READ_FAILED", "暂时无法读取电脑上的附件。", HistoryMediaReason.NETWORK.wire, status)
    }
}

private fun parseSanitizedNulls(payload: JSONObject, maxText: Int = MAX_HISTORY_DOCUMENT_TEXT): HistorySanitizedNulls? {
    if (!payload.has("sanitizedNulls") || payload.isNull("sanitizedNulls")) return null
    val raw = payload.opt("sanitizedNulls") as? JSONObject
        ?: throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的异常字符位置信息无效。", HistoryMediaReason.FORMAT.wire)
    fun exactInt(key: String, min: Int, max: Int): Int {
        val value = raw.opt(key)
        if (value !is Number) {
            throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的异常字符位置信息无效。", HistoryMediaReason.FORMAT.wire)
        }
        val asDouble = value.toDouble()
        val asInt = value.toInt()
        if (!asDouble.isFinite() || asDouble != asInt.toDouble() || asInt !in min..max) {
            throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的异常字符位置信息无效。", HistoryMediaReason.FORMAT.wire)
        }
        return asInt
    }
    return HistorySanitizedNulls(
        count = exactInt("count", 1, maxText),
        firstOffset = exactInt("firstOffset", 0, maxText - 1),
        firstLine = exactInt("firstLine", 1, maxText),
        firstColumn = exactInt("firstColumn", 1, maxText),
    )
}

internal class HistoryMediaRequest(private val gateway: String, private val path: String, val media: HistoryMedia) {
    val maxResponseBytes: Long = if (media == HistoryMedia.DOCUMENT && path.substringAfterLast('.', "").lowercase() in setOf("html", "htm")) {
        MAX_HISTORY_HTML_RESPONSE
    } else {
        MAX_HISTORY_DOCUMENT_RESPONSE
    }
    init {
        val valid = gateway.isNotBlank() && gateway.length <= 1024 &&
            path.length <= 4096 && drivePath.matches(path) &&
            path.substring(3).split('/').all { part ->
                part.isNotEmpty() && !part.endsWith('.') && !part.endsWith(' ') &&
                    part.none { it.code < 32 || it.code == 127 || it in "\\<>:\"|?*" }
            } && path.substringAfterLast('.', "").lowercase() in media.extensions
        if (!valid) throw HistoryMediaFailure("INVALID_ATTACHMENT", "附件路径或格式无效。", HistoryMediaReason.FORMAT.wire)
    }

    fun request(session: GatewaySession): Request {
        if (displayedGateway(session) != gateway) {
            throw HistoryMediaFailure("GATEWAY_CHANGED", "配对电脑已变化，请重新打开对话。", HistoryMediaReason.NETWORK.wire)
        }
        val url = gatewayEndpoint(session).newBuilder().addPathSegments(media.endpoint)
        if (media == HistoryMedia.PDF) {
            path.split('/').forEach { url.addPathSegment(it) }
        } else {
            url.addQueryParameter("path", path)
        }
        return Request.Builder().url(url.build()).header("Cookie", session.cookie)
            .header("Accept", media.accept)
            .apply { if (media == HistoryMedia.PDF) header("Accept-Encoding", "identity") }
            .build()
    }

    fun parseDocument(rawJson: String): HistoryDocument {
        val payload = try {
            JSONObject(rawJson)
        } catch (_: Exception) {
            throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的文件不符合文本预览格式。", HistoryMediaReason.FORMAT.wire)
        }
        return document(payload)
    }

    fun document(payload: JSONObject): HistoryDocument {
        if (media != HistoryMedia.DOCUMENT) {
            throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的文件不符合文本预览格式。", HistoryMediaReason.FORMAT.wire)
        }
        val returnedPath = (payload.opt("path") as? String)?.replace('\\', '/')
        val name = payload.opt("name") as? String
        if (!path.equals(returnedPath, ignoreCase = true) ||
            name == null || !name.equals(path.substringAfterLast('/'), ignoreCase = true)) {
            throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的文件不符合文本预览格式。", HistoryMediaReason.FORMAT.wire)
        }
        val returnedKind = payload.opt("kind") as? String
        if (returnedKind == "binary") {
            val reason = (payload.opt("reason") as? String)?.trim()?.lowercase()
            if (reason == "invalid_utf8") {
                throw HistoryMediaFailure("DOCUMENT_INVALID_UTF8", "文件编码异常，无法作为文本预览，请在电脑查看。", HistoryMediaReason.FORMAT.wire)
            }
            throw HistoryMediaFailure("DOCUMENT_BINARY", "文件内容异常或为二进制，请在电脑查看。", HistoryMediaReason.BINARY.wire)
        }
        val text = payload.opt("text") as? String
        val truncated = payload.opt("truncated") as? Boolean
        val expectedKind = when (path.substringAfterLast('.').lowercase()) {
            "md", "markdown" -> "markdown"
            "html", "htm" -> "html"
            else -> "text"
        }
        val kindMatches = returnedKind == expectedKind || (expectedKind == "html" && returnedKind == "text")
        if (!kindMatches || text == null || '\u0000' in text || truncated == null) {
            throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的文件不符合文本预览格式。", HistoryMediaReason.FORMAT.wire)
        }
        val maxText = if (expectedKind == "html") MAX_HISTORY_HTML_TEXT else MAX_HISTORY_DOCUMENT_TEXT
        if (text.length > maxText) {
            throw HistoryMediaFailure("DOCUMENT_TOO_LARGE", "文件过大，请在电脑查看。", HistoryMediaReason.TOO_LARGE.wire)
        }
        val sanitizedNulls = parseSanitizedNulls(payload, maxText)
        return HistoryDocument(name, text, truncated, sanitizedNulls, kind = expectedKind)
    }
}

internal data class HistoryDocument(
    val name: String,
    val text: String,
    val truncated: Boolean,
    val sanitizedNulls: HistorySanitizedNulls? = null,
    val kind: String = "text",
)

internal fun historyImageMime(value: String?): String? = when (value?.substringBefore(';')?.trim()?.lowercase()) {
    "image/png" -> "image/png"
    "image/jpeg" -> "image/jpeg"
    "image/webp" -> "image/webp"
    "image/gif" -> "image/gif"
    "image/bmp", "image/x-ms-bmp" -> "image/bmp"
    "image/avif" -> "image/avif"
    else -> null
}

internal fun historyImageWithinDecodeBounds(width: Int, height: Int) =
    width in 1..MAX_HISTORY_IMAGE_SIDE && height in 1..MAX_HISTORY_IMAGE_SIDE &&
        width.toLong() * height <= MAX_HISTORY_IMAGE_PIXELS
