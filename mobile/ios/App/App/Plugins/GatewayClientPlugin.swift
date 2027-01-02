import Capacitor
import Foundation
import UIKit

/// Thin Capacitor 7 bridge delegating all networking, WebSocket lifecycle, media transfers,
/// and provider RPCs to the process-wide `GatewayConnectionEngine.shared` singleton.
@objc(GatewayClientPlugin)
public final class GatewayClientPlugin: CAPPlugin, CAPBridgedPlugin, GatewayForegroundBridge {
    public let identifier = "GatewayClientPlugin"
    public let jsName = "GatewayClient"
    public let pluginMethods: [CAPPluginMethod] = [
        // Pairing, lifecycle, routing, diagnostics
        CAPPluginMethod(name: "pair", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "scanPairingQr", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "restorePairing", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "connect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "resumeConnection", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "disconnect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setVisibleThread", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "networkDiagnostics", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "forget", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setRouteMode", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "probeLanAddress", returnType: CAPPluginReturnPromise),

        // Codex threads, history, media, viewers, usage, WebSocket
        CAPPluginMethod(name: "listThreads", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readHistory", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readHistoryItem", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readHistoryImage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readHistoryDocument", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openHistoryPdf", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openComputerPage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openHtmlPreview", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readLocalUsage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listCodexModels", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readCodexModelDefaults", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "sendChatFrame", returnType: CAPPluginReturnPromise),

        // Antigravity (exact JS/Android names)
        CAPPluginMethod(name: "getAntigravityStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listAntigravityProjects", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "createAntigravityConversation", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listAntigravityConversations", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readAntigravityMessages", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readAntigravityUsage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readAntigravityQuota", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getAntigravityControl", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "submitAntigravityControl", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getAntigravityControlOperation", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "sendAntigravityMessage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "uploadAntigravityImage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stopAntigravityNext", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getAntigravityOperation", returnType: CAPPluginReturnPromise),

        // Antigravity (short aliases)
        CAPPluginMethod(name: "antigravityStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityProjects", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityCreate", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityList", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityHistory", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityUsage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityQuota", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityControl", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityControlSubmit", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityControlOperation", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravitySend", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityUploadImage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityStopNext", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "antigravityOperation", returnType: CAPPluginReturnPromise),

        // Claude (exact JS/Android names)
        CAPPluginMethod(name: "getClaudeStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listClaudeModels", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listClaudeProjects", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listClaudeConversations", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readClaudeMessages", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getClaudeFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "createClaudeConversation", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "sendClaudeMessage", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stopClaudeConversation", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "respondClaudeRequest", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "releaseClaudeConversation", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "configureClaudeDesktop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getClaudeOperation", returnType: CAPPluginReturnPromise),

        // Claude (short aliases)
        CAPPluginMethod(name: "claudeStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeModels", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeProjects", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeList", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeHistory", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeCreate", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeSend", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeStop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeRespond", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeRelease", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeDesktop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "claudeOperation", returnType: CAPPluginReturnPromise),
    ]

    private let engine = GatewayConnectionEngine.shared
    private weak var presentedPdfViewer: UIViewController?
    private weak var presentedComputerPage: UIViewController?
    private weak var presentedHtmlPreview: UIViewController?
    private weak var presentedQrScanner: UIViewController?

    public override func load() {
        super.load()
        engine.attachForeground(self)
    }

    deinit {
        engine.detachForeground(self)
    }

    // MARK: - GatewayForegroundBridge

    public func onConnectionState(_ state: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.notifyListeners("connection", data: state)
        }
    }

    public func onRouteChanged(_ payload: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.notifyListeners("routeChanged", data: payload)
        }
    }

    public func onChatFrame(_ frame: String) {
        DispatchQueue.main.async { [weak self] in
            self?.notifyListeners("chatFrame", data: ["frame": frame])
        }
    }

    public func onMediaProgress(_ payload: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.notifyListeners("mediaProgress", data: payload)
        }
    }

    // MARK: - Pairing, Lifecycle, Routing & Diagnostics

    @objc func pair(_ call: CAPPluginCall) {
        engine.pair(call: call)
    }

    @objc func scanPairingQr(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.topPresenter() else {
                call.reject("请回到应用前台后重试。", "UNAVAILABLE")
                return
            }
            if self.presentedQrScanner != nil {
                call.reject("扫码界面已打开。", "BUSY")
                return
            }
            var settled = false
            let scanner = QrScannerViewController { [weak self] code in
                DispatchQueue.main.async {
                    guard !settled else { return }
                    settled = true
                    self?.presentedQrScanner = nil
                    if let code, !code.isEmpty {
                        call.resolve(["qr": code])
                    } else {
                        call.resolve([:])
                    }
                }
            }
            self.presentedQrScanner = scanner
            host.present(scanner, animated: true)
        }
    }

    @objc func restorePairing(_ call: CAPPluginCall) {
        engine.restorePairing(call: call)
    }

    @objc func connect(_ call: CAPPluginCall) {
        engine.connect(call: call)
    }

    @objc func resumeConnection(_ call: CAPPluginCall) {
        engine.resumeConnection(call: call)
    }

    @objc func disconnect(_ call: CAPPluginCall) {
        engine.disconnect(call: call)
    }

    @objc func setVisibleThread(_ call: CAPPluginCall) {
        engine.setVisibleThread(call: call)
    }

    @objc func networkDiagnostics(_ call: CAPPluginCall) {
        engine.networkDiagnostics(call: call)
    }

    @objc func forget(_ call: CAPPluginCall) {
        engine.forget(call: call)
    }

    @objc func setRouteMode(_ call: CAPPluginCall) {
        engine.setRouteMode(call: call)
    }

    @objc func probeLanAddress(_ call: CAPPluginCall) {
        engine.probeLanAddress(call: call)
    }

    // MARK: - Codex, History, Usage & WebSocket

    @objc func listThreads(_ call: CAPPluginCall) {
        engine.listThreads(call: call)
    }

    @objc func readHistory(_ call: CAPPluginCall) {
        engine.readHistory(call: call)
    }

    @objc func readHistoryItem(_ call: CAPPluginCall) {
        engine.readHistoryItem(call: call)
    }

    @objc func readHistoryImage(_ call: CAPPluginCall) {
        engine.readHistoryImage(call: call)
    }

    @objc func readHistoryDocument(_ call: CAPPluginCall) {
        engine.readHistoryDocument(call: call)
    }

    @objc func readLocalUsage(_ call: CAPPluginCall) {
        engine.readLocalUsage(call: call)
    }

    @objc func listCodexModels(_ call: CAPPluginCall) {
        engine.listCodexModels(call: call)
    }

    @objc func readCodexModelDefaults(_ call: CAPPluginCall) {
        engine.readCodexModelDefaults(call: call)
    }

    @objc func sendChatFrame(_ call: CAPPluginCall) {
        engine.sendChatFrame(call: call)
    }

    // MARK: - Native Modal Viewers

    @objc func openHistoryPdf(_ call: CAPPluginCall) {
        let gateway = call.getString("gateway") ?? ""
        let path = call.getString("path") ?? ""
        let page = max(1, call.getInt("page") ?? 1)
        let explicitTitle = call.getString("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = path.split(separator: "/").last.map(String.init) ?? "PDF 预览"
        let title = (explicitTitle?.isEmpty == false) ? explicitTitle! : fallbackTitle

        do {
            _ = try HistoryMediaRequest(gateway: gateway, path: path, media: .pdf)
        } catch let failure as HistoryMediaFailure {
            call.reject(failure.message, failure.code)
            return
        } catch {
            call.reject("PDF 路径无效。", "INVALID_ATTACHMENT")
            return
        }

        guard engine.currentDisplayedGateway() == gateway else {
            call.reject("配对电脑已变化，请重新打开对话。", "GATEWAY_CHANGED")
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.topPresenter() else {
                call.reject("请回到对话后重试。")
                return
            }
            if self.presentedPdfViewer != nil {
                call.resolve()
                return
            }
            let viewer = PdfViewerViewController(
                gateway: gateway,
                path: path,
                title: title,
                initialPage: page
            )
            viewer.modalPresentationStyle = .fullScreen
            self.presentedPdfViewer = viewer
            host.present(viewer, animated: true) {
                call.resolve()
            }
        }
    }

    @objc func openComputerPage(_ call: CAPPluginCall) {
        let gateway = call.getString("gateway") ?? ""
        let url = call.getString("url") ?? ""
        let title = call.getString("title")?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard Self.isValidComputerPageURL(url) else {
            call.reject("电脑网页地址无效。", "INVALID_URL")
            return
        }
        guard engine.currentDisplayedGateway() == gateway else {
            call.reject("配对电脑已变化，请重新打开对话。", "GATEWAY_CHANGED")
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, let host = self.topPresenter() else {
                call.reject("请回到对话后重试。")
                return
            }
            if self.presentedComputerPage != nil {
                call.resolve()
                return
            }
            guard let viewer = ComputerPageViewController(
                gateway: gateway,
                url: url,
                title: (title?.isEmpty == false) ? title : nil
            ) else {
                call.reject("电脑网页地址无效。", "INVALID_URL")
                return
            }
            viewer.modalPresentationStyle = .fullScreen
            self.presentedComputerPage = viewer
            host.present(viewer, animated: true) {
                call.resolve()
            }
        }
    }

    @objc func openHtmlPreview(_ call: CAPPluginCall) {
        guard let html = call.getString("html"), !html.contains("\u{0000}") else {
            call.reject("HTML 内容无效。", "INVALID_HTML")
            return
        }
        if html.count > MAX_HISTORY_HTML_TEXT {
            call.reject("HTML 文件过大，请在电脑查看。", "DOCUMENT_TOO_LARGE")
            return
        }
        let rawTitle = call.getString("title")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = String((rawTitle.isEmpty ? "HTML 预览" : rawTitle).prefix(255))
        let truncated = call.getBool("truncated") ?? false

        DispatchQueue.main.async { [weak self] in
            guard let self, self.topPresenter() != nil else {
                call.reject("请回到对话后重试。")
                return
            }
            let presentViewer = { [weak self] in
                guard let self, let presenter = self.topPresenter() else {
                    call.reject("请回到对话后重试。")
                    return
                }
                let viewer = HtmlPreviewViewController(title: title, html: html, truncated: truncated)
                viewer.modalPresentationStyle = .fullScreen
                self.presentedHtmlPreview = viewer
                presenter.present(viewer, animated: true) {
                    call.resolve()
                }
            }
            if let existing = self.presentedHtmlPreview, !existing.isBeingDismissed {
                self.presentedHtmlPreview = nil
                existing.dismiss(animated: false) {
                    presentViewer()
                }
            } else {
                presentViewer()
            }
        }
    }

    // MARK: - Antigravity Provider RPCs

    @objc func getAntigravityStatus(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .status) }
    @objc func antigravityStatus(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .status) }

    @objc func listAntigravityProjects(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .projects) }
    @objc func antigravityProjects(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .projects) }

    @objc func createAntigravityConversation(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .create) }
    @objc func antigravityCreate(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .create) }

    @objc func listAntigravityConversations(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .list) }
    @objc func antigravityList(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .list) }

    @objc func readAntigravityMessages(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .history) }
    @objc func antigravityHistory(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .history) }

    @objc func readAntigravityUsage(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .usage) }
    @objc func antigravityUsage(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .usage) }

    @objc func readAntigravityQuota(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .quota) }
    @objc func antigravityQuota(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .quota) }

    @objc func getAntigravityControl(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .control) }
    @objc func antigravityControl(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .control) }

    @objc func submitAntigravityControl(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .controlSubmit) }
    @objc func antigravityControlSubmit(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .controlSubmit) }

    @objc func getAntigravityControlOperation(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .controlOperation) }
    @objc func antigravityControlOperation(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .controlOperation) }

    @objc func sendAntigravityMessage(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .send) }
    @objc func antigravitySend(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .send) }

    @objc func uploadAntigravityImage(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .uploadImage) }
    @objc func antigravityUploadImage(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .uploadImage) }

    @objc func stopAntigravityNext(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .stopNext) }
    @objc func antigravityStopNext(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .stopNext) }

    @objc func getAntigravityOperation(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .operation) }
    @objc func antigravityOperation(_ call: CAPPluginCall) { engine.antigravityCall(call: call, action: .operation) }

    // MARK: - Claude Provider RPCs

    @objc func getClaudeStatus(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .status) }
    @objc func claudeStatus(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .status) }

    @objc func listClaudeModels(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .models) }
    @objc func claudeModels(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .models) }

    @objc func listClaudeProjects(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .projects) }
    @objc func claudeProjects(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .projects) }

    @objc func listClaudeConversations(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .list) }
    @objc func claudeList(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .list) }

    @objc func readClaudeMessages(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .history) }
    @objc func claudeHistory(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .history) }

    @objc func getClaudeFile(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .file) }
    @objc func claudeFile(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .file) }

    @objc func createClaudeConversation(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .create) }
    @objc func claudeCreate(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .create) }

    @objc func sendClaudeMessage(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .send) }
    @objc func claudeSend(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .send) }

    @objc func stopClaudeConversation(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .stop) }
    @objc func claudeStop(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .stop) }

    @objc func respondClaudeRequest(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .respond) }
    @objc func claudeRespond(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .respond) }

    @objc func releaseClaudeConversation(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .release) }
    @objc func claudeRelease(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .release) }

    @objc func configureClaudeDesktop(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .desktop) }
    @objc func claudeDesktop(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .desktop) }

    @objc func getClaudeOperation(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .operation) }
    @objc func claudeOperation(_ call: CAPPluginCall) { engine.claudeCall(call: call, action: .operation) }

    // MARK: - Helpers

    private func topPresenter() -> UIViewController? {
        guard var current = bridge?.viewController else { return nil }
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }

    private static let computerPagePattern = "^https?://(127\\.0\\.0\\.1|localhost|\\[::1\\]):[1-9]\\d{3,4}(/|[?#]|$)"

    private static func isValidComputerPageURL(_ raw: String) -> Bool {
        guard raw.count <= 8192, !raw.contains("\\"),
              let comps = URLComponents(string: raw),
              let port = comps.port, port >= 1024,
              (comps.user ?? "").isEmpty,
              (comps.password ?? "").isEmpty else {
            return false
        }
        guard let regex = try? NSRegularExpression(pattern: computerPagePattern) else { return false }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return regex.firstMatch(in: raw, options: [], range: range) != nil
    }
}
