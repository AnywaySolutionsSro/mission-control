import SwiftUI
import WebKit

/// How an HTML artifact is shown without running it or reaching the network: loaded from a
/// string with no base URL, JavaScript off, a non-persistent data store, a Content Security
/// Policy that allows nothing but inline styles and `data:` images and fonts, a content rule
/// list blocking every subresource load, and no navigation away from the document.
enum HTMLPreviewPolicy {
    static let contentSecurityPolicy =
        "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; form-action 'none'"

    /// Blocks every subresource (`document` loads are left to the navigation policy).
    static let blockingRules = #"""
        [{"trigger":{"url-filter":".*","resource-type":["image","style-sheet","script","font","raw","svg-document","media","popup"]},"action":{"type":"block"}}]
        """#

    static let ruleListIdentifier = "mc-artifact-preview-block-all"

    /// The CSP goes first, so nothing in the document can load before it applies (a second
    /// policy in the document can only narrow it).
    static func document(_ html: String) -> String {
        #"<meta http-equiv="Content-Security-Policy" content="\#(contentSecurityPolicy)">"# + "\n" + html
    }

    /// Only the document itself (`about:blank`, as loaded from a string) may load.
    static func allows(_ url: URL?) -> Bool {
        url?.absoluteString == "about:blank"
    }

    @MainActor
    static func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        return configuration
    }
}

/// Where the finished document goes: the web view itself, or a recorder in tests (which
/// must not start WebKit's content processes: they disturb other tests' windows).
@MainActor
protocol HTMLDocumentPresenting: AnyObject {
    @discardableResult
    func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation?
}

extension WKWebView: HTMLDocumentPresenting {}

/// Owns the web view, installs the rule list before loading, and refuses navigation.
@MainActor
final class HTMLPreviewController: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private let presenter: any HTMLDocumentPresenting

    init(presenter: (any HTMLDocumentPresenting)? = nil) {
        let webView = WKWebView(frame: .zero, configuration: HTMLPreviewPolicy.configuration())
        self.webView = webView
        self.presenter = presenter ?? webView
        super.init()
        webView.navigationDelegate = self
    }

    /// Loads `html` once the blocking rules are installed; without them nothing is loaded.
    func load(_ html: String, rules compile: () async -> WKContentRuleList? = compiledRules) async {
        guard let rules = await compile() else { return }
        webView.configuration.userContentController.add(rules)
        presenter.loadHTMLString(HTMLPreviewPolicy.document(html), baseURL: nil)
    }

    static func compiledRules() async -> WKContentRuleList? {
        try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: HTMLPreviewPolicy.ruleListIdentifier, encodedContentRuleList: HTMLPreviewPolicy.blockingRules)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        HTMLPreviewPolicy.allows(navigationAction.request.url) ? .allow : .cancel
    }
}

/// An HTML artifact, rendered by `HTMLPreviewController`.
struct HTMLPreview: NSViewRepresentable {
    let html: String
    var presenter: (any HTMLDocumentPresenting)?

    func makeCoordinator() -> HTMLPreviewController {
        HTMLPreviewController(presenter: presenter)
    }

    func makeNSView(context: Context) -> WKWebView {
        let controller = context.coordinator
        let html = html
        Task { await controller.load(html) }
        return controller.webView
    }

    func updateNSView(_ view: WKWebView, context: Context) {}
}
