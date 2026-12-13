import SwiftUI
import WebKit

struct NotionWebView: NSViewRepresentable {
    let webView: WKWebView
    let pooledWebViews: [WKWebView]

    init(webView: WKWebView, pooledWebViews: [WKWebView] = []) {
        self.webView = webView
        self.pooledWebViews = pooledWebViews
    }

    func makeNSView(context _: Context) -> PanelWebViewHostView {
        let host = PanelWebViewHostView(frame: .zero)
        host.update(activeWebView: webView, pooledWebViews: pooledWebViews)
        return host
    }

    func updateNSView(_ nsView: PanelWebViewHostView, context _: Context) {
        nsView.update(activeWebView: webView, pooledWebViews: pooledWebViews)
    }
}
