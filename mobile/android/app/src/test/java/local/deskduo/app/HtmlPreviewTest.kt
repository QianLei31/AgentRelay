package local.deskduo.app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class HtmlPreviewTest {
    private val session = GatewaySession("PC", "https://pc.example.ts.net:4546/", "session=synthetic", 0, fingerprint = "a".repeat(64))
    private val conversationId = "20000000-0000-4000-8000-000000000001"

    @Test fun acceptsHtmlAndHtmDocumentsWithHtmlOrBackwardCompatibleTextKind() {
        val htmlReq = HistoryMediaRequest(session.origin, "E:/proj/report.html", HistoryMedia.DOCUMENT)
        val htmlPayload = JSONObject()
            .put("path", "E:\\proj\\report.html")
            .put("name", "report.html")
            .put("kind", "html")
            .put("text", "<!doctype html><h1>Report</h1>")
            .put("truncated", false)
        assertEquals(
            HistoryDocument("report.html", "<!doctype html><h1>Report</h1>", false, kind = "html"),
            htmlReq.document(htmlPayload),
        )

        val compatPayload = JSONObject(htmlPayload.toString()).put("kind", "text")
        assertEquals(
            HistoryDocument("report.html", "<!doctype html><h1>Report</h1>", false, kind = "html"),
            htmlReq.document(compatPayload),
        )

        val htmReq = HistoryMediaRequest(session.origin, "E:/proj/LEGACY.HTM", HistoryMedia.DOCUMENT)
        val htmPayload = JSONObject()
            .put("path", "E:\\proj\\LEGACY.HTM")
            .put("name", "LEGACY.HTM")
            .put("kind", "text")
            .put("text", "<p>ok</p>")
            .put("truncated", true)
        assertEquals(
            HistoryDocument("LEGACY.HTM", "<p>ok</p>", true, kind = "html"),
            htmReq.document(htmPayload),
        )
    }

    @Test fun rejectsBinaryNullAndOversizedHtmlDocuments() {
        val req = HistoryMediaRequest(session.origin, "E:/proj/report.html", HistoryMedia.DOCUMENT)
        val binary = JSONObject().put("path", "E:/proj/report.html").put("name", "report.html")
            .put("kind", "binary").put("reason", "binary").put("truncated", false)
        assertEquals("DOCUMENT_BINARY", assertThrows(HistoryMediaFailure::class.java) { req.document(binary) }.code)

        val withNull = JSONObject().put("path", "E:/proj/report.html").put("name", "report.html")
            .put("kind", "html").put("text", "<h1>\u0000</h1>").put("truncated", false)
        assertEquals("DOCUMENT_FORMAT", assertThrows(HistoryMediaFailure::class.java) { req.document(withNull) }.code)

        val wrongKind = JSONObject().put("path", "E:/proj/report.html").put("name", "report.html")
            .put("kind", "markdown").put("text", "# no").put("truncated", false)
        assertEquals("DOCUMENT_FORMAT", assertThrows(HistoryMediaFailure::class.java) { req.document(wrongKind) }.code)

        val largeHtml = JSONObject().put("path", "E:/proj/report.html").put("name", "report.html")
            .put("kind", "html").put("text", "a".repeat(2 * 1024 * 1024)).put("truncated", false)
        assertEquals(2 * 1024 * 1024, req.document(largeHtml).text.length)

        val oversized = JSONObject().put("path", "E:/proj/report.html").put("name", "report.html")
            .put("kind", "html").put("text", "a".repeat(MAX_HISTORY_HTML_TEXT + 1)).put("truncated", true)
        assertEquals("DOCUMENT_TOO_LARGE", assertThrows(HistoryMediaFailure::class.java) { req.document(oversized) }.code)

        val txtReq = HistoryMediaRequest(session.origin, "E:/proj/notes.txt", HistoryMedia.DOCUMENT)
        val oversizedTxt = JSONObject().put("path", "E:/proj/notes.txt").put("name", "notes.txt")
            .put("kind", "text").put("text", "a".repeat(MAX_HISTORY_DOCUMENT_TEXT + 1)).put("truncated", true)
        assertEquals("DOCUMENT_TOO_LARGE", assertThrows(HistoryMediaFailure::class.java) { txtReq.document(oversizedTxt) }.code)
    }

    @Test fun claudeFileRequestValidatesHtmlKind() {
        val options = JSONObject()
            .put("gateway", session.origin)
            .put("conversationId", conversationId)
            .put("path", "/home/dev/project/report.html")
        val action = ClaudeRequest(ClaudeAction.FILE, options)
        assertEquals("1", action.request(session).header("X-AgentRelay-Html"))
        val payload = JSONObject()
            .put("provider", "claude")
            .put("conversationId", conversationId)
            .put("path", "/home/dev/project/report.html")
            .put("name", "report.html")
            .put("kind", "html")
            .put("text", "<html><body><canvas></canvas></body></html>")
            .put("truncated", false)
        assertTrue(action.validates(payload))
        assertTrue(action.validates(JSONObject(payload.toString()).put("text", "a".repeat(2 * 1024 * 1024))))
        assertFalse(action.validates(JSONObject(payload.toString()).put("text", "a".repeat(MAX_HISTORY_HTML_TEXT + 1))))
        assertFalse(action.validates(JSONObject(payload.toString()).put("kind", "text").put("text", "a".repeat(MAX_HISTORY_DOCUMENT_TEXT + 1))))
        assertFalse(action.validates(JSONObject(payload.toString()).put("text", "<p>\u0000</p>")))
        val clippedSource = formatHtmlSourcePreview("x".repeat(MAX_HTML_SOURCE_PREVIEW_CHARS + 500))
        assertTrue(clippedSource.startsWith("x".repeat(128)))
        assertTrue(clippedSource.contains("256 KB"))
    }

    @Test fun htmlPreviewRoutingAllowsOnlyMainEntryAndSameDocumentFragments() {
        assertTrue(isHtmlPreviewMainRequest(HTML_PREVIEW_URL, "GET"))
        assertFalse(isHtmlPreviewMainRequest(HTML_PREVIEW_URL, "POST"))
        assertFalse(isHtmlPreviewMainRequest("$HTML_PREVIEW_URL?x=1", "GET"))
        assertFalse(isHtmlPreviewMainRequest("https://example.com/index.html", "GET"))

        assertFalse(shouldBlockHtmlPreviewNavigation("$HTML_PREVIEW_URL#section-2", "GET"))
        assertFalse(shouldBlockHtmlPreviewNavigation("$HTML_PREVIEW_URL#", "GET"))
        assertTrue(shouldBlockHtmlPreviewNavigation(HTML_PREVIEW_URL, "GET"))
        assertTrue(shouldBlockHtmlPreviewNavigation("$HTML_PREVIEW_URL#section-2", "POST"))
        assertTrue(shouldBlockHtmlPreviewNavigation("https://example.com/#section-2", "GET"))
        assertTrue(shouldBlockHtmlPreviewNavigation("javascript:alert(1)", "GET"))
        assertTrue(shouldBlockHtmlPreviewNavigation("file:///etc/hosts", "GET"))
    }
}
