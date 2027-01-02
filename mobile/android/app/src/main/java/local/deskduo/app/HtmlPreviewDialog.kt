package local.deskduo.app

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.graphics.Typeface
import android.os.Bundle
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import kotlin.math.roundToInt

internal const val HTML_PREVIEW_URL = "https://html-preview.invalid/index.html"
internal const val MAX_HTML_SOURCE_PREVIEW_CHARS = 256 * 1024
internal const val HTML_PREVIEW_CSP =
    "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; " +
    "script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; " +
    "font-src data:; connect-src 'none'; worker-src 'none'; object-src 'none'; frame-src 'none'"

internal fun isHtmlPreviewMainRequest(url: String?, method: String?): Boolean =
    method.equals("GET", ignoreCase = true) && url == HTML_PREVIEW_URL

internal fun shouldBlockHtmlPreviewNavigation(url: String?, method: String?): Boolean =
    !(method.equals("GET", ignoreCase = true) && url != null && url.startsWith("$HTML_PREVIEW_URL#"))

internal fun formatHtmlSourcePreview(html: String): String =
    if (html.length > MAX_HTML_SOURCE_PREVIEW_CHARS) {
        html.substring(0, MAX_HTML_SOURCE_PREVIEW_CHARS) + "\n\n…（源码较长，仅展示前 256 KB；点右上角「渲染」可查看完整页面）"
    } else {
        html
    }

/**
 * Dedicated, non-Capacitor native WebView dialog for local HTML previews.
 * Zero addJavascriptInterface bridges, zero cookies/storage, zero file/network access,
 * strict CSP allowing inline CSS/JS + data:/blob: images and data: fonts, plus a 源码/渲染 toggle.
 */
internal class HtmlPreviewDialog(
    host: Activity,
    private val title: String,
    private val html: String,
    private val truncated: Boolean = false,
) : Dialog(host, android.R.style.Theme_Material_NoActionBar) {
    private val browser = WebView(context)
    private val sourceScroll = ScrollView(context)
    private val sourceText = TextView(context)
    private lateinit var toggleButton: Button
    private val htmlBytes = html.toByteArray(Charsets.UTF_8)
    private var showSource = false
    private var sourcePopulated = false
    @Volatile private var closed = false

    private fun dp(n: Int) = (context.resources.displayMetrics.density * n).roundToInt()
    private fun action(label: String, click: () -> Unit) =
        Button(context, null, android.R.attr.borderlessButtonStyle).apply {
            text = label
            setTextColor(0xffabcfff.toInt())
            textSize = 15f
            setPadding(0, 0, 0, 0)
            setOnClickListener { click() }
        }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(0xff171a21.toInt())
        }
        window?.let { WindowCompat.setDecorFitsSystemWindows(it, false) }
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val safe = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            v.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            insets
        }
        val titleView = TextView(context).apply {
            text = title.trim().ifEmpty { "HTML 预览" }.take(255)
            isSingleLine = true
            ellipsize = TextUtils.TruncateAt.MIDDLE
            textSize = 15f
            setTextColor(0xfff3f6ff.toInt())
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(16), 0, dp(8), 0)
        }
        toggleButton = action("源码") { toggleViewMode() }
        root.addView(LinearLayout(context).apply {
            addView(titleView, LinearLayout.LayoutParams(0, MATCH_PARENT, 1f))
            addView(toggleButton, dp(60), MATCH_PARENT)
            addView(action("关闭") { dismiss() }, dp(60), MATCH_PARENT)
        }, MATCH_PARENT, dp(52))

        if (truncated) {
            val banner = TextView(context).apply {
                text = "文件较大，仅加载前 8 MB 预览，完整内容请在电脑查看。"
                textSize = 13f
                setTextColor(0xfff3d8a8.toInt())
                setBackgroundColor(0xff2b2419.toInt())
                setPadding(dp(16), dp(10), dp(16), dp(10))
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            }
            root.addView(banner, MATCH_PARENT, WRAP_CONTENT)
        }

        sourceText.apply {
            typeface = Typeface.MONOSPACE
            textSize = 12.5f
            setTextColor(0xffe4ebfa.toInt())
            setPadding(dp(14), dp(12), dp(14), dp(16))
            setTextIsSelectable(true)
        }
        sourceScroll.apply {
            setBackgroundColor(0xff11141a.toInt())
            visibility = View.GONE
            addView(sourceText, ViewGroup.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
        }

        val stage = FrameLayout(context).apply {
            addView(browser, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
            addView(sourceScroll, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        }
        root.addView(stage, LinearLayout.LayoutParams(MATCH_PARENT, 0, 1f))
        setContentView(root)

        browser.settings.apply {
            allowFileAccess = false
            allowContentAccess = false
            blockNetworkLoads = true
            cacheMode = WebSettings.LOAD_NO_CACHE
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            javaScriptCanOpenWindowsAutomatically = false
            javaScriptEnabled = true
            domStorageEnabled = false
            setGeolocationEnabled(false)
            builtInZoomControls = true
            displayZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = true
        }
        browser.setDownloadListener { _, _, _, _, _ -> }
        browser.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) =
                closed || shouldBlockHtmlPreviewNavigation(request.url?.toString(), request.method)

            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
                if (!closed && isHtmlPreviewMainRequest(request.url?.toString(), request.method)) {
                    return WebResourceResponse("text/html", "UTF-8", 200, "OK", responseHeaders(), htmlBytes.inputStream())
                }
                return WebResourceResponse("text/plain", "UTF-8", 403, "Forbidden", responseHeaders(), ByteArray(0).inputStream())
            }
        }
        browser.loadUrl(HTML_PREVIEW_URL)
    }

    private fun toggleViewMode() {
        showSource = !showSource
        if (showSource && !sourcePopulated) {
            sourceText.text = formatHtmlSourcePreview(html)
            sourcePopulated = true
        }
        browser.visibility = if (showSource) View.GONE else View.VISIBLE
        sourceScroll.visibility = if (showSource) View.VISIBLE else View.GONE
        toggleButton.text = if (showSource) "渲染" else "源码"
    }

    private fun responseHeaders(): Map<String, String> = mapOf(
        "Cache-Control" to "no-store",
        "X-Content-Type-Options" to "nosniff",
        "Referrer-Policy" to "no-referrer",
        "X-DNS-Prefetch-Control" to "off",
        "Content-Security-Policy" to HTML_PREVIEW_CSP,
    )

    override fun onStop() {
        if (!closed) {
            closed = true
            browser.stopLoading()
            (browser.parent as? ViewGroup)?.removeView(browser)
            browser.destroy()
        }
        super.onStop()
    }
}
