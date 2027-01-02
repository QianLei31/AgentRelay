package local.deskduo.app

import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject

internal enum class ClaudeAction { STATUS, MODELS, PROJECTS, LIST, HISTORY, FILE, CREATE, SEND, STOP, RESPOND, RELEASE, DESKTOP, OPERATION }
internal class ClaudeFailure(val code: String, message: String, val definite: Boolean = true, val httpStatus: Int? = null) : Exception(message)
internal val claudeId = Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")

/** Fixed routes and typed bodies: the WebView cannot use the native cookie as an arbitrary HTTP proxy. */
internal class ClaudeRequest(val action: ClaudeAction, options: JSONObject) {
    val gateway = string(options, "gateway", 1024)
    val writes = action in writeActions
    val maxResponseBytes = if (action == ClaudeAction.FILE) 16L * 1024 * 1024 else 4L * 1024 * 1024
    private val conversationId = if (action in conversationActions) id(options, "conversationId") else null
    private val filePath = if (action == ClaudeAction.FILE) string(options, "path", 4096).takeIf { value ->
        value.none { it.code < 32 || it.code == 127 } &&
            (!Regex("^[A-Za-z][A-Za-z0-9+.-]*:").containsMatchIn(value) || Regex("^[A-Za-z]:[/\\\\]").containsMatchIn(value))
    } ?: invalid() else null
    private val opId = if (writes || action == ClaudeAction.OPERATION) id(options, "opId") else null
    private val kind = when (action) {
        ClaudeAction.CREATE -> "create"; ClaudeAction.SEND -> "send"; ClaudeAction.STOP -> "stop"; ClaudeAction.RESPOND -> "respond"
        ClaudeAction.RELEASE -> "release"; ClaudeAction.DESKTOP -> "desktop"; else -> null
    }
    private val list = action == ClaudeAction.LIST || action == ClaudeAction.HISTORY
    private val cursorName = if (action == ClaudeAction.LIST) "cursor" else "before"
    private val cursor = if (list && !options.isNull(cursorName)) string(options, cursorName, 4096) else null
    private val toolView = if (action == ClaudeAction.HISTORY && options.has("toolView")) {
        string(options, "toolView", 7).takeIf { it == "summary" || it == "detail" && cursor != null } ?: invalid()
    } else null
    private val limit = if (list && options.has("limit")) {
        val value = options.opt("limit") as? Number ?: invalid()
        value.toInt().takeIf { it in 1..100 && it.toDouble() == value.toDouble() } ?: invalid()
    } else null
    private val body = if (writes) JSONObject().put("opId", opId).apply {
        if (options.has("runtimeKey")) put("runtimeKey", string(options, "runtimeKey", 160).takeIf(runtimeId::matches) ?: invalid())
        if (options.has("cliTurn")) {
            if (action !in setOf(ClaudeAction.STOP, ClaudeAction.RESPOND) || options.has("desktopBinding")) invalid()
            put("cliTurn", id(options, "cliTurn"))
        }
        if (options.has("desktopBinding")) {
            if (action !in setOf(ClaudeAction.DESKTOP, ClaudeAction.SEND, ClaudeAction.STOP, ClaudeAction.RESPOND)) invalid()
            put("desktopBinding", string(options, "desktopBinding", 64).takeIf { Regex("^[0-9a-f]{64}$").matches(it) } ?: invalid())
            if (action in setOf(ClaudeAction.STOP, ClaudeAction.RESPOND)) put("desktopTurn", id(options, "desktopTurn"))
        }
        if (options.has("appendTo")) {
            if (action != ClaudeAction.SEND || !has("desktopBinding") || !has("runtimeKey")) invalid()
            put("appendTo", id(options, "appendTo"))
        }
        when (action) {
            ClaudeAction.DESKTOP -> {
                if (!has("desktopBinding") || !has("runtimeKey")) invalid()
                put("enabled", options.opt("enabled") as? Boolean ?: invalid())
            }
            ClaudeAction.CREATE, ClaudeAction.SEND -> {
                if (options.has("images")) {
                    if (action != ClaudeAction.SEND || !has("desktopBinding")) invalid()
                    val files = options.optJSONArray("images") ?: invalid()
                    if (files.length() !in 1..8) invalid()
                    var total = 0
                    val data = JSONArray()
                    for (i in 0 until files.length()) {
                        val file = files.optJSONObject(i) ?: invalid()
                        val mime = string(file, "mimeType", 16)
                        if (mime !in setOf("image/png", "image/jpeg", "image/webp")) invalid()
                        val bytes = string(file, "data", 900000)
                        total += bytes.length
                        if (total > 900000) invalid()
                        data.put(JSONObject().put("mimeType", mime).put("data", bytes))
                    }
                    put("images", data)
                }
                put("text", string(options, "text", 32_000))
                if (action == ClaudeAction.CREATE) put("projectId", string(options, "projectId", 200))
                if (options.has("model")) put("model", string(options, "model", 160).takeIf(modelId::matches) ?: invalid())
                if (options.has("effort")) put("effort", string(options, "effort", 8).takeIf { it in effortLevels } ?: invalid())
                if (options.has("permissionMode")) put("permissionMode", string(options, "permissionMode", 16).takeIf { it in permissionModes } ?: invalid())
                if (action == ClaudeAction.SEND && options.has("handoffConfirmed")) {
                    put("handoffConfirmed", options.opt("handoffConfirmed") as? Boolean ?: invalid())
                }
            }
            ClaudeAction.RESPOND -> {
                put("requestId", string(options, "requestId", 256))
                val allow = options.opt("allow") as? Boolean ?: invalid()
                put("allow", allow)
                if (options.has("answers") && !options.isNull("answers")) {
                    if (!allow) invalid()
                    val answers = options.optJSONObject("answers") ?: invalid()
                    if (answers.length() !in 1..32 || answers.toString().length > 32_768) invalid()
                    for (key in answers.keys()) {
                        if (key.isBlank() || key.length > 1024 || '\u0000' in key) invalid()
                        when (val value = answers.opt(key)) {
                            is String -> if (value.isBlank() || value.length > 4000 || '\u0000' in value) invalid()
                            is JSONArray -> {
                                if (value.length() !in 1..32) invalid()
                                for (i in 0 until value.length()) {
                                    val answer = value.opt(i) as? String ?: invalid()
                                    if (answer.isBlank() || answer.length > 4000 || '\u0000' in answer) invalid()
                                }
                            }
                            else -> invalid()
                        }
                    }
                    put("answers", answers)
                }
            }
            else -> Unit
        }
    } else null

    fun request(session: GatewaySession): Request {
        val url = gatewayEndpoint(session).newBuilder().addPathSegments("api/providers/claude")
        when (action) {
            ClaudeAction.STATUS -> url.addPathSegment("status")
            ClaudeAction.MODELS -> url.addPathSegment("models")
            ClaudeAction.PROJECTS -> url.addPathSegment("projects")
            ClaudeAction.LIST, ClaudeAction.CREATE -> url.addPathSegment("conversations")
            ClaudeAction.HISTORY -> url.addPathSegment("conversations").addPathSegment(conversationId!!).addPathSegment("messages")
            ClaudeAction.FILE -> url.addPathSegment("conversations").addPathSegment(conversationId!!).addPathSegment("file")
                .addQueryParameter("path", filePath)
            ClaudeAction.SEND -> url.addPathSegment("conversations").addPathSegment(conversationId!!).addPathSegment("send")
            ClaudeAction.STOP -> url.addPathSegment("conversations").addPathSegment(conversationId!!).addPathSegment("stop")
            ClaudeAction.DESKTOP -> url.addPathSegment("conversations").addPathSegment(conversationId!!).addPathSegment("desktop")
            ClaudeAction.RELEASE -> url.addPathSegment("conversations").addPathSegment(conversationId!!).addPathSegment("release")
            ClaudeAction.RESPOND -> url.addPathSegment("conversations").addPathSegment(conversationId!!).addPathSegment("respond")
            ClaudeAction.OPERATION -> url.addPathSegment("operations").addPathSegment(opId!!)
        }
        if (cursor != null) url.addQueryParameter(cursorName, cursor)
        if (toolView != null) url.addQueryParameter("toolView", toolView)
        if (limit != null) url.addQueryParameter("limit", limit.toString())
        return Request.Builder().url(url.build()).header("Cookie", session.cookie).header("Accept", "application/json")
            .apply {
                if (action == ClaudeAction.FILE) header("X-AgentRelay-Html", "1")
                if (body != null) post(body.toString().toRequestBody(json))
            }.build()
    }
    fun validates(payload: JSONObject): Boolean {
        if (payload.opt("provider") != "claude") return false
        if (conversationId != null && payload.opt("conversationId") != conversationId) return false
        if (opId != null && payload.opt("opId") != opId) return false
        if (kind != null && payload.opt("kind") != kind) return false
        return when (action) {
            ClaudeAction.STATUS -> payload.opt("status") in setOf("ready", "offline", "unconfigured") && payload.optJSONObject("capabilities") != null
            ClaudeAction.MODELS, ClaudeAction.PROJECTS, ClaudeAction.LIST -> payload.optJSONArray("data") != null
            ClaudeAction.HISTORY -> payload.optJSONObject("conversation")?.optString("id") == conversationId &&
                payload.optJSONArray("items") != null && payload.optJSONArray("requests") != null
            ClaudeAction.FILE -> validFile(payload)
            else -> payload.opt("status") in setOf("accepted", "applied", "unknown", "failed") &&
                payload.opt("kind") in setOf("create", "send", "stop", "respond", "release", "desktop") &&
                (payload.opt("conversationId") == JSONObject.NULL || (payload.opt("conversationId") as? String)?.matches(claudeId) == true)
        }
    }
    private fun validFile(payload: JSONObject): Boolean {
        val path = (payload.opt("path") as? String)?.replace('\\', '/') ?: return false
        val name = payload.opt("name") as? String ?: return false
        if (path.length !in 1..4096 || path.any { it.code < 32 || it.code == 127 } ||
            name.length !in 1..255 || name != path.substringAfterLast('/') || payload.opt("truncated") !is Boolean) return false
        val requested = filePath!!.replace('\\', '/')
        if ((requested.startsWith('/') || Regex("^[A-Za-z]:/").containsMatchIn(requested)) &&
            !requested.equals(path, ignoreCase = Regex("^[A-Za-z]:/").containsMatchIn(requested))) return false
        return when (payload.opt("kind")) {
            "text", "markdown" -> (payload.opt("text") as? String)?.let { it.length <= MAX_HISTORY_DOCUMENT_TEXT && '\u0000' !in it } == true
            "html" -> (payload.opt("text") as? String)?.let { it.length <= MAX_HISTORY_HTML_TEXT && '\u0000' !in it } == true
            "image" -> (payload.opt("url") as? String)?.let { it.length <= 12 * 1024 * 1024 && claudeDataImage.matches(it) } == true
            else -> false
        }
    }
    fun unknownOperation(status: Int? = null) = ClaudeFailure("OPERATION_UNKNOWN", "操作结果未确认，请先核对 Claude 会话。", false, status)
    fun httpError(status: Int, payload: JSONObject?): ClaudeFailure {
        val error = payload?.optJSONObject("error")
        val remoteCode = error?.optString("code")?.takeIf { it.length in 1..96 }
        val remoteMessage = error?.optString("message")?.takeIf { it.length in 1..1500 }
        if (writes && status >= 500) return unknownOperation(status)
        val message = when (status) {
            401 -> "会话已失效，请重新配对。"
            403 -> "此设备无权访问这个 Claude 项目。"
            404 -> if (action == ClaudeAction.STATUS) "请升级电脑网关后使用 Claude CLI。" else "未找到这条 Claude 会话或操作记录。"
            409 -> "会话状态已变化，请核对后再操作。"
            429 -> "请求过于频繁，请稍后重试。"
            503 -> "电脑上的 Claude CLI 尚未就绪。"
            else -> "Claude 请求未成功，请刷新状态。"
        }
        return ClaudeFailure(if (status == 404 && action == ClaudeAction.STATUS) "GATEWAY_UNSUPPORTED" else remoteCode ?: "HTTP_$status",
            remoteMessage ?: message, true, status)
    }
    private companion object {
        private val effortLevels = setOf("default", "low", "medium", "high", "xhigh", "max")
        val json = "application/json".toMediaType()
        val writeActions = setOf(ClaudeAction.CREATE, ClaudeAction.SEND, ClaudeAction.STOP, ClaudeAction.RESPOND, ClaudeAction.RELEASE, ClaudeAction.DESKTOP)
        val conversationActions = setOf(ClaudeAction.HISTORY, ClaudeAction.FILE, ClaudeAction.SEND, ClaudeAction.STOP, ClaudeAction.RESPOND, ClaudeAction.RELEASE, ClaudeAction.DESKTOP)
        val permissionModes = setOf("default", "acceptEdits", "plan")
        val runtimeId = Regex("[A-Za-z0-9._:-]{1,160}")
        val modelId = Regex("[A-Za-z0-9][A-Za-z0-9._:/+@-]{0,159}(?:\\[1[mM]\\])?")
        fun invalid(): Nothing = throw ClaudeFailure("INVALID_REQUEST", "Claude 请求参数无效，尚未发送。")
        fun string(options: JSONObject, key: String, maximum: Int): String =
            (options.opt(key) as? String)?.takeIf { it.isNotBlank() && it.length <= maximum && '\u0000' !in it } ?: invalid()
        fun id(options: JSONObject, key: String) = string(options, key, 36).takeIf(claudeId::matches)?.lowercase() ?: invalid()
    }
}

private val claudeDataImage = Regex("data:image/(?:png|jpeg|webp|gif|bmp|avif);base64,[A-Za-z0-9+/]+={0,2}")
