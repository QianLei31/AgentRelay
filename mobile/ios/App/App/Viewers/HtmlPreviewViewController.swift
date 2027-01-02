import UIKit
import WebKit

/// Isolated, non-Capacitor WKWebView preview for local HTML documents.
/// Never imports Capacitor, attaches zero WKScriptMessageHandler instances, uses a
/// non-persistent data store, enforces a strict CSP allowing inline CSS/JS and data:/blob:
/// images + data: fonts, blocks all external requests/navigations, and provides a 源码/渲染 toggle.
final class HtmlPreviewViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKURLSchemeHandler {
    private static let virtualScheme = "agentrelay-html"
    private static let previewCSP =
        "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; " +
        "script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; " +
        "font-src data:; connect-src 'none'; worker-src 'none'; object-src 'none'; frame-src 'none'"

    private let displayTitle: String
    private let html: String
    private let htmlData: Data
    private let truncated: Bool
    private let virtualHost: String
    private let entryURL: URL

    private let toolbarView = UIView()
    private let toolbarSeparator = UIView()
    private let titleLabel = UILabel()
    private let toggleButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
    private let noticeContainerView = UIView()
    private let noticeLabel = UILabel()
    private let contentContainer = UIView()
    private let sourceTextView = UITextView()
    private var webView: WKWebView!

    private var showSource = false
    private var sourceLoaded = false
    private var isClosed = false

    init(title: String, html: String, truncated: Bool = false) {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanedTitle.isEmpty ? "HTML 预览" : cleanedTitle
        self.displayTitle = String(resolvedTitle.prefix(255))
        self.html = html
        self.htmlData = Data(html.utf8)
        self.truncated = truncated
        let vHost = "preview-\(UUID().uuidString.lowercased()).invalid"
        self.virtualHost = vHost
        self.entryURL = URL(string: "\(Self.virtualScheme)://\(vHost)/index.html")!
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupWebView()
        setupUI()
        webView.load(URLRequest(url: entryURL))
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            shutdown()
        }
    }

    deinit {
        shutdown()
    }

    // MARK: - Strict Request & Navigation Validation

    private func isMainDocumentRequest(_ request: URLRequest) -> Bool {
        let method = (request.httpMethod ?? "GET").uppercased()
        guard method == "GET",
              let url = request.url,
              url.scheme?.lowercased() == Self.virtualScheme,
              url.host?.lowercased() == virtualHost,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        return components.percentEncodedPath == "/index.html" && components.percentEncodedQuery == nil
    }

    // MARK: - UI & WebView Setup

    private func setupWebView() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: Self.virtualScheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.allowsInlineMediaPlayback = false

        let view = WKWebView(frame: .zero, configuration: configuration)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false
        view.allowsLinkPreview = false
        view.backgroundColor = .white
        self.webView = view
    }

    private func setupUI() {
        toolbarView.translatesAutoresizingMaskIntoConstraints = false
        toolbarView.backgroundColor = .secondarySystemBackground
        view.addSubview(toolbarView)

        toolbarSeparator.translatesAutoresizingMaskIntoConstraints = false
        toolbarSeparator.backgroundColor = .separator
        toolbarView.addSubview(toolbarSeparator)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = displayTitle
        titleLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toolbarView.addSubview(titleLabel)

        toggleButton.translatesAutoresizingMaskIntoConstraints = false
        toggleButton.setTitle("源码", for: .normal)
        toggleButton.setTitleColor(.systemBlue, for: .normal)
        toggleButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        toggleButton.accessibilityLabel = "切换源码视图"
        toggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        toggleButton.addTarget(self, action: #selector(handleToggleTapped), for: .touchUpInside)
        toolbarView.addSubview(toggleButton)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setTitle("关闭", for: .normal)
        closeButton.setTitleColor(.systemBlue, for: .normal)
        closeButton.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .medium)
        closeButton.accessibilityLabel = "关闭 HTML 预览"
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        closeButton.addTarget(self, action: #selector(handleCloseTapped), for: .touchUpInside)
        toolbarView.addSubview(closeButton)

        noticeContainerView.translatesAutoresizingMaskIntoConstraints = false
        noticeContainerView.backgroundColor = .secondarySystemBackground
        noticeContainerView.isHidden = !truncated

        noticeLabel.translatesAutoresizingMaskIntoConstraints = false
        noticeLabel.text = "文件较大，仅加载前 8 MB 预览，完整内容请在电脑查看。"
        noticeLabel.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        noticeLabel.textColor = .secondaryLabel
        noticeLabel.numberOfLines = 0
        noticeContainerView.addSubview(noticeLabel)

        sourceTextView.translatesAutoresizingMaskIntoConstraints = false
        sourceTextView.isEditable = false
        sourceTextView.isSelectable = true
        sourceTextView.alwaysBounceVertical = true
        sourceTextView.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        sourceTextView.textColor = .label
        sourceTextView.backgroundColor = .secondarySystemBackground
        sourceTextView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 16, right: 12)
        sourceTextView.isHidden = true

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(webView)
        contentContainer.addSubview(sourceTextView)

        let stack = UIStackView(arrangedSubviews: [noticeContainerView, contentContainer])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .fill
        stack.distribution = .fill
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            toolbarView.topAnchor.constraint(equalTo: view.topAnchor),
            toolbarView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbarView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbarView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 52),

            toolbarSeparator.leadingAnchor.constraint(equalTo: toolbarView.leadingAnchor),
            toolbarSeparator.trailingAnchor.constraint(equalTo: toolbarView.trailingAnchor),
            toolbarSeparator.bottomAnchor.constraint(equalTo: toolbarView.bottomAnchor),
            toolbarSeparator.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),

            titleLabel.leadingAnchor.constraint(equalTo: toolbarView.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            titleLabel.centerYAnchor.constraint(equalTo: toolbarView.bottomAnchor, constant: -26),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: toggleButton.leadingAnchor, constant: -10),

            toggleButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            toggleButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -14),

            closeButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: toolbarView.safeAreaLayoutGuide.trailingAnchor, constant: -14),

            stack.topAnchor.constraint(equalTo: toolbarView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            noticeLabel.topAnchor.constraint(equalTo: noticeContainerView.topAnchor, constant: 10),
            noticeLabel.bottomAnchor.constraint(equalTo: noticeContainerView.bottomAnchor, constant: -10),
            noticeLabel.leadingAnchor.constraint(equalTo: noticeContainerView.leadingAnchor, constant: 16),
            noticeLabel.trailingAnchor.constraint(equalTo: noticeContainerView.trailingAnchor, constant: -16),

            webView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            webView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),

            sourceTextView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            sourceTextView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            sourceTextView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            sourceTextView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
    }

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let request = urlSchemeTask.request
        let requestURL = request.url ?? entryURL
        let allowed = !isClosed && isMainDocumentRequest(request)
        let statusCode = allowed ? 200 : 403
        let contentType = allowed ? "text/html; charset=utf-8" : "text/plain; charset=utf-8"
        let body = allowed ? htmlData : Data()
        let headers: [String: String] = [
            "Content-Type": contentType,
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer",
            "X-DNS-Prefetch-Control": "off",
            "Content-Security-Policy": Self.previewCSP,
        ]
        if let response = HTTPURLResponse(
            url: requestURL,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            urlSchemeTask.didReceive(response)
        } else {
            let fallback = URLResponse(
                url: requestURL,
                mimeType: allowed ? "text/html" : "text/plain",
                expectedContentLength: body.count,
                textEncodingName: "utf-8"
            )
            urlSchemeTask.didReceive(fallback)
        }
        if !body.isEmpty {
            urlSchemeTask.didReceive(body)
        }
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // In-memory responses complete synchronously in start(_:).
    }

    // MARK: - WKNavigationDelegate & WKUIDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard !isClosed,
              navigationAction.targetFrame?.isMainFrame == true,
              isMainDocumentRequest(navigationAction.request) else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        return nil
    }

    // MARK: - Actions & Shutdown

    @objc private func handleToggleTapped() {
        showSource.toggle()
        if showSource && !sourceLoaded {
            let maxSourceChars = 256 * 1024
            if html.count > maxSourceChars {
                sourceTextView.text = String(html.prefix(maxSourceChars))
                    + "\n\n…（源码较长，仅展示前 256 KB；点右上角「渲染」可查看完整页面）"
            } else {
                sourceTextView.text = html
            }
            sourceLoaded = true
        }
        webView.isHidden = showSource
        sourceTextView.isHidden = !showSource
        toggleButton.setTitle(showSource ? "渲染" : "源码", for: .normal)
        toggleButton.accessibilityLabel = showSource ? "切换渲染预览" : "切换源码视图"
    }

    @objc private func handleCloseTapped() {
        shutdown()
        dismiss(animated: true)
    }

    private func shutdown() {
        let alreadyClosed = isClosed
        isClosed = true
        if !alreadyClosed, Thread.isMainThread, let webView = webView {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
        }
    }
}
