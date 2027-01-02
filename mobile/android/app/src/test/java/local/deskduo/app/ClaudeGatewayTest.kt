package local.deskduo.app

import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ClaudeGatewayTest {
    private val id = "20000000-0000-4000-8000-000000000001"
    private val op = "30000000-0000-4000-8000-000000000001"
    private val session = GatewaySession("Test", "https://test.ts.net:4546/", "sample-cookie", 0, fingerprint = "a".repeat(64))
    private fun options() = JSONObject().put("gateway", session.origin).put("conversationId", id).put("opId", op)
    @Test fun historyKeepsSummaryAndDetailBoundToTheCurrentConversation() {
        val input = options().put("toolView", "summary")
        val head = ClaudeRequest(ClaudeAction.HISTORY, input).request(session).url
        assertEquals("summary", head.queryParameter("toolView"))
        assertTrue(runCatching { ClaudeRequest(ClaudeAction.HISTORY, input.put("toolView", "detail")) }.isFailure)
        val detail = ClaudeRequest(ClaudeAction.HISTORY, input.put("before", "cl2.test").put("limit", 1)).request(session).url
        assertEquals("/api/providers/claude/conversations/$id/messages", detail.encodedPath)
        assertEquals("detail", detail.queryParameter("toolView"))
        assertEquals("cl2.test", detail.queryParameter("before"))
    }

    @Test fun desktopModePreservesBoundRequestsAndOnlyCarriesImageBytes() {
        val binding = "b".repeat(64)
        val payload = options().put("runtimeKey", "c".repeat(64)).put("desktopBinding", binding)
        val control = ClaudeRequest(ClaudeAction.DESKTOP, JSONObject(payload.toString()).put("enabled", true)).request(session)
        assertEquals("/api/providers/claude/conversations/$id/desktop", control.url.encodedPath)
        val picture = JSONObject().put("mimeType","image/png").put("data","AQID").put("filePath","private.png")
        val req = ClaudeRequest(ClaudeAction.SEND, payload.put("text","图片").put("images", JSONArray().put(picture))).request(session)
        val buffer = Buffer()
        req.body!!.writeTo(buffer)
        val json = JSONObject(buffer.readUtf8())
        assertEquals(binding, json.getString("desktopBinding"))
        assertEquals("AQID", json.getJSONArray("images").getJSONObject(0).getString("data"))
        assertFalse(json.toString().contains("private.png"))
        val stop = ClaudeRequest(ClaudeAction.STOP, options().put("desktopBinding",binding).put("desktopTurn",op)).request(session)
        stop.body!!.writeTo(buffer)
        assertEquals(op, JSONObject(buffer.readUtf8()).getString("desktopTurn"))
        assertTrue(runCatching { ClaudeRequest(ClaudeAction.STOP, options().put("desktopBinding",binding)) }.isFailure)
    }

    @Test fun appendsRequireDesktopRuntimeAndPreserveTargetWithoutInterrupting() {
        val input = options().put("appendTo", id).put("text", "继续").put("priority", "now")
        assertTrue(runCatching { ClaudeRequest(ClaudeAction.SEND, input) }.isFailure)
        input.put("desktopBinding", "b".repeat(64))
        assertTrue(runCatching { ClaudeRequest(ClaudeAction.SEND, input) }.isFailure)
        input.put("runtimeKey", "c".repeat(64))
        val buffer = Buffer()
        ClaudeRequest(ClaudeAction.SEND, input).request(session).body!!.writeTo(buffer)
        val json = JSONObject(buffer.readUtf8())
        assertEquals(id, json.getString("appendTo"))
        assertFalse(json.has("priority") || json.has("desktopTurn") || json.has("cliTurn"))
        assertTrue(runCatching { ClaudeRequest(ClaudeAction.STOP, input.put("desktopTurn", op)) }.isFailure)
        assertTrue(runCatching { ClaudeRequest(ClaudeAction.SEND, input.put("appendTo", "bad")) }.isFailure)
    }

    @Test fun controlsPreserveCliTurnWithNoCrossRouteFallback() {
        val target = "70000000-0000-4000-8000-000000000001"
        for (kind in listOf(ClaudeAction.RESPOND, ClaudeAction.STOP)) {
            val input = options().put("cliTurn", target)
            if (kind == ClaudeAction.RESPOND) input.put("requestId","request-1").put("allow",false)
            val request = ClaudeRequest(kind, input).request(session)
            val buffer = Buffer()
            request.body!!.writeTo(buffer)
            val json = JSONObject(buffer.readUtf8())
            assertEquals(target, json.getString("cliTurn"))
            assertFalse(json.has("desktopBinding"))
            assertTrue(runCatching { ClaudeRequest(kind, input.put("desktopBinding","c".repeat(64))) }.isFailure)
        }
        assertTrue(runCatching { ClaudeRequest(ClaudeAction.STOP, options().put("cliTurn","x")) }.isFailure)
    }

    @Test fun fixedRoutesIgnoreArbitraryUrlsAndCredentials() {
        val action = ClaudeRequest(ClaudeAction.HISTORY, options().put("before", "../?x=1").put("limit", 20).put("url", "https://other.invalid"))
        val request = action.request(session)
        assertEquals("test.ts.net", request.url.host)
        assertEquals("/api/providers/claude/conversations/$id/messages", request.url.encodedPath)
        assertEquals("../?x=1", request.url.queryParameter("before"))
        assertEquals("sample-cookie", request.header("Cookie"))
        assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.HISTORY, options().put("conversationId", "../secrets")) }
    }
    @Test fun claudeUsesSelectedLanRouteWithoutChangingGatewayIdentity() {
        val routed = session.copy(identityOrigin = session.origin, lanUrls = listOf("https://192.168.1.20:4547/"),
            fingerprint = "a".repeat(64), lanRoute = "https://192.168.1.20:4547/")
        val action = ClaudeRequest(ClaudeAction.SEND, options().put("text", "检查代码"))
        val request = action.request(routed)
        assertEquals(session.origin, action.gateway)
        assertEquals(session.origin, displayedGateway(routed))
        assertEquals("https", request.url.scheme)
        assertEquals("192.168.1.20", request.url.host)
        assertEquals(4547, request.url.port)
        assertEquals("/api/providers/claude/conversations/$id/send", request.url.encodedPath)
        assertEquals("sample-cookie", request.header("Cookie"))
    }
    @Test fun claudeReadsUseRecoveredTailnetRouteAfterLanPairing() {
        val routed = session.copy(origin = "https://192.168.1.20:4547/", identityOrigin = session.origin,
            tailnetOrigin = "https://recovered.ts.net:4546/", lanRoute = null)
        val request = ClaudeRequest(ClaudeAction.HISTORY, options()).request(routed)
        assertEquals("https", request.url.scheme)
        assertEquals("recovered.ts.net", request.url.host)
        assertEquals("/api/providers/claude/conversations/$id/messages", request.url.encodedPath)
        assertEquals(session.origin, displayedGateway(routed))
        assertEquals("sample-cookie", request.header("Cookie"))
    }
    @Test fun writesCarryOnlyTypedFieldsAndNoPermissionBypass() {
        val action = ClaudeRequest(ClaudeAction.SEND, options().put("text", "请检查代码").put("permissionMode", "default")
            .put("handoffConfirmed", true).put("model", "sonnet").put("command", "ignored").put("apiKey", "ignored"))
        val body = JSONObject(Buffer().also { action.request(session).body!!.writeTo(it) }.readUtf8())
        assertEquals(setOf("opId", "text", "permissionMode", "handoffConfirmed", "model"), body.keys().asSequence().toSet())
        for (mode in listOf("bypassPermissions", "dangerously-skip-permissions", "other")) {
            assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.SEND, options().put("text", "test").put("permissionMode", mode)) }
        }
    }
    @Test fun onlySendAndCreateCarryAnAllowlistedThinkingEffort() {
        val input = options().put("text", "test").put("effort", "high").put("projectId", "project-1")
        for (action in listOf(ClaudeAction.SEND, ClaudeAction.CREATE)) {
            val request = ClaudeRequest(action, input).request(session)
            val body = JSONObject(Buffer().also { request.body!!.writeTo(it) }.readUtf8())
            assertEquals("high", body.getString("effort"))
        }
        assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.SEND, input.put("effort", "other")) }
        val stop = ClaudeRequest(ClaudeAction.STOP, input).request(session)
        assertFalse(JSONObject(Buffer().also { stop.body!!.writeTo(it) }.readUtf8()).has("effort"))
    }
    @Test fun permissionAnswersAreExplicitAndBounded() {
        val input = options().put("requestId", "request-1").put("allow", true)
            .put("answers", JSONObject().put("Which?", JSONArray().put("One").put("Two")))
        val request = ClaudeRequest(ClaudeAction.RESPOND, input).request(session)
        assertEquals("/api/providers/claude/conversations/$id/respond", request.url.encodedPath)
        assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.RESPOND, options().put("requestId", "r")) }
        assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.RESPOND, input.put("allow", false)) }
    }
    @Test fun releaseUsesOriginalSessionWithOnlyAnOperationIdAndNeverConfirmsUnknownWrites() {
        val action = ClaudeRequest(ClaudeAction.RELEASE, options().put("runtimeKey", "runtime-example").put("text", "must not be sent")
            .put("command", "printf local-check").put("url", "https://other.invalid"))
        val request = action.request(session)
        assertTrue(action.writes)
        assertEquals("POST", request.method)
        assertEquals("test.ts.net", request.url.host)
        assertEquals("/api/providers/claude/conversations/$id/release", request.url.encodedPath)
        val body = JSONObject(Buffer().also { request.body!!.writeTo(it) }.readUtf8())
        assertEquals(setOf("opId", "runtimeKey"), body.keys().asSequence().toSet())
        assertEquals(op, body.getString("opId"))
        assertEquals("runtime-example", body.getString("runtimeKey"))
        assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.RELEASE, options().put("runtimeKey", "bad\nkey")) }
        val receipt = JSONObject().put("provider", "claude").put("conversationId", id).put("opId", op)
            .put("kind", "release").put("status", "applied")
        assertTrue(action.validates(receipt))
        assertTrue(ClaudeRequest(ClaudeAction.OPERATION, options()).validates(receipt))
        assertFalse(action.validates(receipt.put("kind", "send")))
        assertFalse(action.validates(receipt.put("kind", "release").put("conversationId", op)))
        assertFalse(action.httpError(503, null).definite)
        assertFalse(action.unknownOperation().definite)
        assertTrue(action.httpError(409, null).definite)
    }
    @Test fun wslFilePathsRetainLinuxCaseAndConversationScope() {
        val path = "/home/developer/项目/src/Model.ts"
        val action = ClaudeRequest(ClaudeAction.FILE, options().put("path", path))
        assertEquals(path, action.request(session).url.queryParameter("path"))
        val response = JSONObject().put("provider", "claude").put("conversationId", id).put("path", path)
            .put("name", "Model.ts").put("kind", "text").put("text", "export const x = 1;").put("truncated", false)
        assertTrue(action.validates(response))
        assertFalse(action.validates(response.put("path", "/home/developer/项目/src/model.ts").put("name", "model.ts")))
    }
    @Test fun mismatchedReceiptsAndServerFailuresDoNotConfirmWrites() {
        val action = ClaudeRequest(ClaudeAction.SEND, options().put("text", "test"))
        val receipt = JSONObject().put("provider", "claude").put("conversationId", id).put("opId", op).put("kind", "send").put("status", "applied")
        assertTrue(action.validates(receipt))
        assertFalse(action.validates(receipt.put("conversationId", op)))
        assertFalse(action.validates(receipt.put("conversationId", id).put("provider", "codex")))
        assertFalse(action.httpError(503, null).definite)
        assertFalse(action.unknownOperation().definite)
        assertTrue(action.httpError(400, null).definite)
    }
    @Test fun filePreviewsUseConversationScopedRouteAndAcceptHtmlOrText() {
        val path = "C:/Projects/Example/src/main.ts"
        val action = ClaudeRequest(ClaudeAction.FILE, options().put("path", path).put("url", "https://other.invalid"))
        val request = action.request(session)
        assertEquals("/api/providers/claude/conversations/$id/file", request.url.encodedPath)
        assertEquals(path, request.url.queryParameter("path"))
        assertFalse(action.writes)
        assertEquals(16L * 1024 * 1024, action.maxResponseBytes)
        val response = JSONObject().put("provider", "claude").put("conversationId", id).put("path", path)
            .put("name", "main.ts").put("kind", "text").put("text", "<script>literal code</script>").put("truncated", false)
        assertTrue(action.validates(response))
        assertFalse(action.validates(response.put("kind", "binary")))
        assertFalse(action.validates(response.put("kind", "text").put("conversationId", op)))
        assertFalse(action.validates(response.put("conversationId", id).put("path", "C:/Other/main.ts")))
        assertFalse(action.validates(response.put("path", path).put("text", "x".repeat(1024 * 1024 + 1))))
        val htmlPath = "C:/Projects/Example/public/report.html"
        val htmlAction = ClaudeRequest(ClaudeAction.FILE, options().put("path", htmlPath))
        val htmlResponse = JSONObject().put("provider", "claude").put("conversationId", id).put("path", htmlPath)
            .put("name", "report.html").put("kind", "html").put("text", "<h1>Report</h1>").put("truncated", false)
        assertTrue(htmlAction.validates(htmlResponse))
        assertFalse(htmlAction.validates(JSONObject(htmlResponse.toString()).put("text", "<h1>\u0000</h1>")))
        assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.FILE, options().put("path", "https://other.invalid/file.ts")) }
        assertThrows(ClaudeFailure::class.java) { ClaudeRequest(ClaudeAction.FILE, options().put("path", "src/line\nfile.ts")) }
    }
}
