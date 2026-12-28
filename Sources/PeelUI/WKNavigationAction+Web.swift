#if canImport(WebKit)
import WebKit

extension WKNavigationAction {
    /// Whether a page of the web in strut's page (`webView`), its side
    /// panel's, started this (`OrgPageRules.isWeb`).
    @MainActor public func isFromWeb(in webView: WKWebView) -> Bool {
        let from = sourceFrame.securityOrigin
        return !sourceFrame.isMainFrame
            && OrgPageRules.isWeb(frame: PageMedia.origin(scheme: from.protocol, host: from.host, port: from.port), in: webView.url)
    }
}
#endif
