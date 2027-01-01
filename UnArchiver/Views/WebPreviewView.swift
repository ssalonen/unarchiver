import SwiftUI
import WebKit

@MainActor
struct WebPreviewView: View {
    let document: WebPreviewDocument
    var interactive = false
    @State private var error: String?

    var body: some View {
        if let error {
            ContentUnavailableView("Cannot Preview", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else {
            RestrictedWebView(document: document, interactive: interactive) { error = $0.localizedDescription }
        }
    }
}

/// Both modes use an ephemeral data store, a restrictive
/// CSP, a content blocker installed BEFORE loading, and no navigation away from the document.
@MainActor
struct RestrictedWebView: UIViewRepresentable {
    let document: WebPreviewDocument
    let interactive: Bool
    let onError: (Error) -> Void

    static let blockingRules = """
    [
      {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^unarchiver-preview:"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^data:image/","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}
    ]
    """

    func makeCoordinator() -> Coordinator { Coordinator(document: document, interactive: interactive, onError: onError) }

    func makeUIView(context: Context) -> WKWebView {
        let webView = Self.makeWebView(coordinator: context.coordinator)
        context.coordinator.load(webView)
        return webView
    }

    static func makeWebView(coordinator: Coordinator,
                            configuration: WKWebViewConfiguration? = nil) -> WKWebView {
        let config = configuration ?? WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = coordinator.interactive
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsAirPlayForMediaPlayback = false
        if coordinator.interactive {
            // WebRTC connections do not go through ordinary resource loading.
            config.userContentController.addUserScript(WKUserScript(source: """
                for (const key of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
                    Object.defineProperty(window, key, { value: undefined, configurable: false, writable: false });
                }
                """, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.dataDetectorTypes = []
        config.setURLSchemeHandler(coordinator, forURLScheme: WebPreviewDocument.scheme)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsLinkPreview = false
        webView.accessibilityIdentifier = "webDocumentPreview"
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKUIDelegate {
        let document: WebPreviewDocument
        let interactive: Bool
        private let onError: (Error) -> Void
        private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        private var lastTask: Task<Void, Never>?
        private var cancelled = false
        private var awaitingInitialNavigation = true
        var onFinish: (() -> Void)?

        init(document: WebPreviewDocument, interactive: Bool = false,
             onError: @escaping (Error) -> Void) {
            self.document = document
            self.interactive = interactive && document.kind == .html
            self.onError = onError
        }

        func load(_ webView: WKWebView) {
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "UnArchiverOfflinePreview-v1", encodedContentRuleList: RestrictedWebView.blockingRules
            ) { [weak self, weak webView] rules, error in
                Task { @MainActor in
                    guard let self, let webView, !self.cancelled else { return }
                    guard let rules else {
                        // Fail closed: never render without the network blocker.
                        self.onError(error ?? WebPreviewDocument.PreviewError.unavailable)
                        return
                    }
                    webView.configuration.userContentController.add(rules)
                    webView.load(URLRequest(url: self.document.url))
                }
            }
        }

        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            let id = ObjectIdentifier(urlSchemeTask)
            guard !cancelled, tasks.count <= WebPreviewDocument.maxImageCount,
                  urlSchemeTask.request.httpMethod == "GET", let url = urlSchemeTask.request.url else {
                urlSchemeTask.didFailWithError(WebPreviewDocument.PreviewError.unavailable)
                return
            }
            // Serialize extraction so a page with many images cannot inflate
            // several copies of a compressed archive at the same time.
            let previous = lastTask
            tasks[id] = Task { @MainActor [weak self] in
                await previous?.value
                guard let self, !Task.isCancelled, !self.cancelled else { return }
                defer { self.tasks.removeValue(forKey: id) }
                do {
                    let resource = try await self.document.resource(at: url, interactive: self.interactive)
                    guard !Task.isCancelled, !self.cancelled else { return }
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                        "Content-Type": resource.mimeType + (resource.mimeType == "text/html" ? "; charset=utf-8" : ""),
                        "Content-Security-Policy": self.document.policy(interactive: self.interactive)
                            + (self.interactive ? "; sandbox allow-scripts" : "; sandbox"),
                        "Permissions-Policy": "camera=(), microphone=(), geolocation=(), display-capture=()",
                        "X-Content-Type-Options": "nosniff",
                        "X-DNS-Prefetch-Control": "off",
                        "Cache-Control": "no-store",
                        "Referrer-Policy": "no-referrer"
                    ])!
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(resource.data)
                    urlSchemeTask.didFinish()
                } catch {
                    guard !Task.isCancelled, !self.cancelled else { return }
                    urlSchemeTask.didFailWithError(error)
                }
            }
            lastTask = tasks[id]
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
            tasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
        }

        func cancel() {
            cancelled = true
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
            lastTask = nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let initial = awaitingInitialNavigation && navigationAction.targetFrame?.isMainFrame == true
                && navigationAction.navigationType == .other && navigationAction.request.url == document.url
            if initial { awaitingInitialNavigation = false }
            // The generated document URL has no fragment. Require its exact serialized
            // URL up to the "#" so even a changed query or another archive entry is blocked.
            let fragmentLink = !awaitingInitialNavigation
                && navigationAction.navigationType == .linkActivated
                && navigationAction.sourceFrame.isMainFrame
                && navigationAction.targetFrame?.isMainFrame == true
                && !navigationAction.shouldPerformDownload
                && navigationAction.request.httpMethod == "GET"
                && navigationAction.request.url?.absoluteString.hasPrefix(document.url.absoluteString + "#") == true
            decisionHandler(initial || fragmentLink ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }

        #if compiler(>=6.1)
        @available(iOS 18.4, *)
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            completionHandler(nil)
        }
        #endif

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { onError(error) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onFinish?()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onError(WebPreviewDocument.PreviewError.unavailable)
        }
    }
}
