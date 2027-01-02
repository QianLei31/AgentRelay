package local.deskduo.app

import com.getcapacitor.JSObject
import com.getcapacitor.Plugin
import com.getcapacitor.PluginCall
import com.getcapacitor.PluginMethod
import com.getcapacitor.annotation.CapacitorPlugin

/**
 * Thin Capacitor bridge delegating all networking, WebSocket lifecycle, and provider RPCs
 * to the process-wide GatewayConnectionEngine singleton.
 */
@CapacitorPlugin(name = "GatewayClient")
class GatewayClientPlugin : Plugin() {
    private var computerPage: ComputerPageDialog? = null
    private var htmlPreview: HtmlPreviewDialog? = null
    private var pdf: PdfViewerDialog? = null
    private val engine by lazy { GatewayConnectionEngine.get(context.applicationContext) }
    private val foregroundBridge = object : GatewayConnectionEngine.ForegroundBridge {
        override fun onConnectionState(state: JSObject) {
            notifyListeners("connection", state)
        }

        override fun onRouteChanged(payload: JSObject) {
            notifyListeners("routeChanged", payload)
        }

        override fun onChatFrame(frame: String) {
            notifyListeners("chatFrame", JSObject().put("frame", frame))
        }

        override fun onMediaProgress(payload: JSObject) {
            notifyListeners("mediaProgress", payload)
        }
    }

    override fun load() {
        engine.attachForeground(foregroundBridge)
    }

    override fun handleOnResume() {
        engine.onActivityResume()
    }

    override fun handleOnPause() {
        engine.onActivityPause()
    }

    override fun handleOnDestroy() {
        computerPage?.dismiss()
        computerPage = null
        htmlPreview?.dismiss()
        htmlPreview = null
        pdf?.dismiss()
        pdf = null
        engine.detachForeground(foregroundBridge)
    }

    @PluginMethod
    fun networkDiagnostics(call: PluginCall) = engine.networkDiagnostics(call)

    @PluginMethod
    fun pair(call: PluginCall) = engine.pair(call)

    @PluginMethod
    fun restorePairing(call: PluginCall) = engine.restorePairing(call)

    @PluginMethod
    fun connect(call: PluginCall) = engine.connect(call)

    @PluginMethod
    fun setRouteMode(call: PluginCall) = engine.setRouteMode(call)

    @PluginMethod
    fun probeLanAddress(call: PluginCall) = engine.probeLanAddress(call)

    @PluginMethod
    fun resumeConnection(call: PluginCall) = engine.resumeConnection(call)

    @PluginMethod
    fun disconnect(call: PluginCall) = engine.disconnect(call)

    @PluginMethod
    fun setVisibleThread(call: PluginCall) = engine.setVisibleThread(call)

    @PluginMethod
    fun getAntigravityStatus(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.STATUS)

    @PluginMethod
    fun listAntigravityProjects(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.PROJECTS)

    @PluginMethod
    fun createAntigravityConversation(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.CREATE)

    @PluginMethod
    fun listAntigravityConversations(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.LIST)

    @PluginMethod
    fun readAntigravityMessages(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.HISTORY)

    @PluginMethod
    fun readAntigravityUsage(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.USAGE)

    @PluginMethod
    fun readAntigravityQuota(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.QUOTA)

    @PluginMethod
    fun getAntigravityControl(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.CONTROL)

    @PluginMethod
    fun submitAntigravityControl(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.CONTROL_SUBMIT)

    @PluginMethod
    fun getAntigravityControlOperation(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.CONTROL_OPERATION)

    @PluginMethod
    fun sendAntigravityMessage(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.SEND)

    @PluginMethod
    fun uploadAntigravityImage(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.UPLOAD_IMAGE)

    @PluginMethod
    fun stopAntigravityNext(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.STOP_NEXT)

    @PluginMethod
    fun getAntigravityOperation(call: PluginCall) = engine.antigravityCall(call, AntigravityAction.OPERATION)

    @PluginMethod
    fun getClaudeStatus(call: PluginCall) = engine.claudeCall(call, ClaudeAction.STATUS)

    @PluginMethod
    fun listClaudeModels(call: PluginCall) = engine.claudeCall(call, ClaudeAction.MODELS)

    @PluginMethod
    fun listClaudeProjects(call: PluginCall) = engine.claudeCall(call, ClaudeAction.PROJECTS)

    @PluginMethod
    fun listClaudeConversations(call: PluginCall) = engine.claudeCall(call, ClaudeAction.LIST)

    @PluginMethod
    fun readClaudeMessages(call: PluginCall) = engine.claudeCall(call, ClaudeAction.HISTORY)

    @PluginMethod
    fun getClaudeFile(call: PluginCall) = engine.claudeCall(call, ClaudeAction.FILE)

    @PluginMethod
    fun createClaudeConversation(call: PluginCall) = engine.claudeCall(call, ClaudeAction.CREATE)

    @PluginMethod
    fun sendClaudeMessage(call: PluginCall) = engine.claudeCall(call, ClaudeAction.SEND)

    @PluginMethod
    fun stopClaudeConversation(call: PluginCall) = engine.claudeCall(call, ClaudeAction.STOP)

    @PluginMethod
    fun configureClaudeDesktop(call: PluginCall) = engine.claudeCall(call, ClaudeAction.DESKTOP)

    @PluginMethod
    fun releaseClaudeConversation(call: PluginCall) = engine.claudeCall(call, ClaudeAction.RELEASE)

    @PluginMethod
    fun respondClaudeRequest(call: PluginCall) = engine.claudeCall(call, ClaudeAction.RESPOND)

    @PluginMethod
    fun getClaudeOperation(call: PluginCall) = engine.claudeCall(call, ClaudeAction.OPERATION)

    @PluginMethod
    fun readLocalUsage(call: PluginCall) = engine.readLocalUsage(call)

    @PluginMethod
    fun listThreads(call: PluginCall) = engine.listThreads(call)

    @PluginMethod
    fun readHistory(call: PluginCall) = engine.readHistory(call)

    @PluginMethod
    fun readHistoryItem(call: PluginCall) = engine.readHistoryItem(call)

    @PluginMethod
    fun openComputerPage(call: PluginCall) {
        val host = activity ?: return call.reject("请回到对话后重试。")
        val gateway = call.getString("gateway").orEmpty()
        val url = call.getString("url").orEmpty()
        host.runOnUiThread {
            if (host.isDestroyed || host.isFinishing) {
                call.reject("请重新打开对话。")
                return@runOnUiThread
            }
            try {
                if (computerPage?.isShowing != true) {
                    val page = ComputerPage(url)
                    val reader = engine.computerPageReader(gateway, page)
                    val dialog = ComputerPageDialog(host, page, reader::read, reader::close)
                    dialog.setOnDismissListener { if (computerPage === dialog) computerPage = null }
                    computerPage = dialog
                    dialog.show()
                }
                call.resolve()
            } catch (_: Exception) {
                computerPage?.dismiss()
                call.reject("电脑网页未能打开。")
            }
        }
    }

    @PluginMethod
    fun openHtmlPreview(call: PluginCall) {
        val host = activity ?: return call.reject("请回到对话后重试。")
        val html = call.getString("html")
        if (html == null || '\u0000' in html) {
            return call.reject("HTML 内容无效。", "INVALID_HTML")
        }
        if (html.length > MAX_HISTORY_HTML_TEXT) {
            return call.reject("HTML 文件过大，请在电脑查看。", "DOCUMENT_TOO_LARGE")
        }
        val title = (call.getString("title")?.trim()?.takeIf { it.isNotEmpty() } ?: "HTML 预览").take(255)
        val truncated = call.getBoolean("truncated") ?: false
        host.runOnUiThread {
            if (host.isDestroyed || host.isFinishing) {
                call.reject("请重新打开对话。")
                return@runOnUiThread
            }
            try {
                htmlPreview?.dismiss()
                val dialog = HtmlPreviewDialog(host, title, html, truncated)
                dialog.setOnDismissListener { if (htmlPreview === dialog) htmlPreview = null }
                htmlPreview = dialog
                dialog.show()
                call.resolve()
            } catch (_: Exception) {
                htmlPreview?.dismiss()
                htmlPreview = null
                call.reject("HTML 预览未能打开。")
            }
        }
    }

    @PluginMethod
    fun openHistoryPdf(call: PluginCall) {
        val host = activity ?: return call.reject("请回到对话后重试。")
        val gateway = call.getString("gateway").orEmpty()
        val path = call.getString("path").orEmpty()
        val page = call.getInt("page") ?: 1
        host.runOnUiThread {
            if (host.isDestroyed || host.isFinishing) {
                call.reject("请重新打开对话。")
                return@runOnUiThread
            }
            try {
                if (pdf?.isShowing != true) {
                    val reader = PdfViewerDialog(
                        host,
                        gateway,
                        path,
                        page,
                        engine::downloadPdf,
                        downloadRich = engine::downloadPdfRich,
                        diagnosticsRecorder = engine.mediaTransferRecorder,
                    )
                    reader.setOnDismissListener { if (pdf === reader) pdf = null }
                    pdf = reader
                    reader.show()
                }
                call.resolve()
            } catch (_: Exception) {
                pdf?.dismiss()
                call.reject("PDF 阅读器未能打开。")
            }
        }
    }

    @PluginMethod
    fun readHistoryImage(call: PluginCall) = engine.readHistoryMedia(call, HistoryMedia.IMAGE)

    @PluginMethod
    fun readHistoryDocument(call: PluginCall) = engine.readHistoryMedia(call, HistoryMedia.DOCUMENT)

    @PluginMethod
    fun listCodexModels(call: PluginCall) = engine.listCodexModels(call)

    @PluginMethod
    fun readCodexModelDefaults(call: PluginCall) = engine.readCodexModelDefaults(call)

    @PluginMethod
    fun sendChatFrame(call: PluginCall) = engine.sendChatFrame(call)

    @PluginMethod
    fun forget(call: PluginCall) = engine.forget(call)
}
