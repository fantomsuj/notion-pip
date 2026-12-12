import WebKit

extension NotionWebSession {
    static func restoreScroll(
        in webView: WKWebView,
        restoration: DurablePageRestoration,
        callAsyncJavaScript: @escaping NotionWebScrollJavaScriptCaller = {
            webView,
            script,
            arguments in
            try await webView.callAsyncJavaScript(
                script,
                arguments: arguments,
                in: nil,
                contentWorld: .page
            )
        }
    ) {
        Task { @MainActor [weak webView] in
            guard let webView else { return }
            // Notion renders its page scroller late, so look it up again on every attempt
            // and keep retrying until the target is reachable or the deadline passes.
            let script = """
                \(NotionScrollBridge.scrollerHelpers)
                return await new Promise((resolve) => {
                  const deadline = performance.now() + timeoutMilliseconds;
                  const apply = () => {
                    const scroller = perchNotionScroller();
                    if (scroller) {
                      const maximum = Math.max(0, scroller.scrollHeight - scroller.clientHeight);
                      const target = maximum > 0
                        ? Math.max(scrollY, maximum * scrollProgress)
                        : scrollY;
                      scroller.scrollTo(scrollX, target);
                      if (Math.abs(scroller.scrollTop - target) < tolerancePixels) {
                        resolve(true);
                        return;
                      }
                    }
                    if (performance.now() >= deadline) {
                      resolve(false);
                      return;
                    }
                    window.setTimeout(
                      () => window.requestAnimationFrame(apply),
                      retryDelayMilliseconds
                    );
                  };
                  apply();
                });
                """
            _ = try? await callAsyncJavaScript(
                webView,
                script,
                [
                    "scrollX": restoration.scrollX,
                    "scrollY": restoration.scrollY,
                    "scrollProgress": restoration.scrollProgress,
                    "timeoutMilliseconds": 2000,
                    "tolerancePixels": 4,
                    "retryDelayMilliseconds": 100,
                ]
            )
        }
    }
}
