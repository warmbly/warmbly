import SwiftUI
import UIKit
import WebKit

/// How a message body treats remote content and wide layouts, set by the screen that shows it.
struct MailBodyOptions: Equatable {
    /// Loads remote images (and CSS backgrounds) only after the member asked for this message, never in a preview; all else stays refused.
    var loadsRemote = false
    /// Recognizable quoted history is hidden until `showsQuotes`.
    var collapsesQuotes = false
    var showsQuotes = false
    var size: MailBodySize = .automatic
    /// The view scrolls inside a fixed frame instead of growing to its content.
    var scrolls = false
}

/// Fit-to-width or actual size for a layout wider than the screen. Automatic fits unless that halves the text.
enum MailBodySize: Equatable {
    case automatic, fit, actual
}

/// What the body found after layout, so the screen can offer the matching controls.
struct MailBodyReport: Equatable {
    var hasQuote = false
    var wide = false
    var actual = false
}

/// Renders an email HTML body in a WKWebView sized to its content, with a
/// plain-text fallback. Height is reported back through a binding so the view
/// participates in normal scrolling instead of nesting a scroll region.
///
/// Every body loads under a Content-Security-Policy that refuses scripts, frames,
/// plugins, forms and `<base>`, with content JavaScript off and a non-persistent
/// data store. Remote content stays refused unless `options.loadsRemote`, which a
/// preview never honors; a preview also keeps every link inert.
struct UniboxWebView: UIViewRepresentable {
    let html: String?
    let plain: String?
    @Binding var height: CGFloat
    var isPreview = false
    var options = MailBodyOptions()
    var onReport: (@MainActor (MailBodyReport) -> Void)?
    /// Handles a tapped safe link instead of opening it; ignored for a preview.
    var onLink: (@MainActor (URL) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.websiteDataStore = .nonPersistent()
        config.dataDetectorTypes = []
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsInlineMediaPlayback = false
        config.allowsAirPlayForMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        // A realistic starting frame: a .zero-sized webview created mid
        // navigation transition can lay out at width 0 and blank its first load.
        let initialFrame = CGRect(x: 0, y: 0, width: 360, height: 120)
        let webView = WKWebView(frame: initialFrame, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.currentWebView = webView
        // A link preview would load the page (and any tracker behind it) on a long press.
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.isScrollEnabled = options.scrolls
        webView.scrollView.bounces = options.scrolls
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.isDirectionalLockEnabled = true
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        // Content size changes as images load or the width changes; re-measure then.
        let coordinator = context.coordinator
        coordinator.sizeObservation = webView.scrollView.observe(\.contentSize, options: [.new]) { [weak coordinator] _, change in
            let size = change.newValue ?? .zero
            Task { @MainActor [weak coordinator] in
                coordinator?.contentSizeChanged(size)
            }
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.parent.options
        coordinator.parent = self
        let document = coordinator.document(html: html, plain: plain, remote: !isPreview && options.loadsRemote)
        // Reload when the content changed, or when a previous load left a
        // blank view behind: never committed (url nil), or committed but never
        // painted (zero content size). Capped so a genuinely empty body can't loop.
        let blank = !webView.isLoading
            && (webView.url == nil || webView.scrollView.contentSize.height < 2)
        let shouldRetryBlank = blank && coordinator.blankRetries < 3
        if document != coordinator.lastLoaded || shouldRetryBlank {
            if document == coordinator.lastLoaded {
                coordinator.blankRetries += 1
            } else {
                coordinator.blankRetries = 0
            }
            coordinator.load(document, in: webView)
            return
        }
        if previous != options {
            webView.scrollView.bounces = options.scrolls
            if previous.size != options.size { coordinator.resetZoom(webView) }
            coordinator.measure(webView)
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.sizeObservation = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    // MARK: Native fast path

    /// Returns the plain text when a body is plain-equivalent (its HTML is
    /// just the plain text with breaks and simple wrappers). Those render as
    /// native SwiftUI text — instant and immune to webview blank-outs — so
    /// only genuinely rich HTML pays for a webview.
    static func nativeText(html: String?, plain: String?) -> String? {
        let plainText = (plain ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let htmlText = (html ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if htmlText.isEmpty { return plainText.isEmpty ? nil : plainText }
        guard !plainText.isEmpty else { return nil }
        var stripped = htmlText
        for tag in [
            "<br>", "<br/>", "<br />", "<p>", "</p>", "<div>", "</div>",
            "<span>", "</span>", "<body>", "</body>", "<html>", "</html>"
        ] {
            stripped = stripped.replacingOccurrences(of: tag, with: "", options: .caseInsensitive)
        }
        return stripped.contains("<") ? nil : plainText
    }

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: UniboxWebView
        var lastLoaded: String?
        var blankRetries = 0
        var sizeObservation: NSKeyValueObservation?
        private var lastWidth: CGFloat = 0
        private var lastReport: MailBodyReport?
        private var measureQueued = false
        /// Bumped on every load, so a measurement started for an earlier document is dropped.
        private var generation = 0
        /// Fit decisions made for this document; bounds re-deciding when late images widen it.
        private var decisions = 0
        /// Heights taken without the layout script for this document; capped so a layout that grows with its frame cannot loop.
        private var unmeasured = 0
        /// The webview this coordinator drives.
        weak var currentWebView: WKWebView?

        init(_ parent: UniboxWebView) { self.parent = parent }

        private var built: (html: String?, plain: String?, remote: Bool, document: String)?

        /// The document for this input, rebuilt only when the body or the remote choice changes.
        func document(html: String?, plain: String?, remote: Bool) -> String {
            if let built, built.html == html, built.plain == plain, built.remote == remote { return built.document }
            let document = MailDocument.build(html: html, plain: plain, remote: remote)
            built = (html, plain, remote, document)
            return document
        }

        func load(_ document: String, in webView: WKWebView) {
            lastLoaded = document
            lastReport = nil
            generation += 1
            decisions = 0
            unmeasured = 0
            resetZoom(webView)
            webView.loadHTMLString(document, baseURL: nil)
        }

        func resetZoom(_ webView: WKWebView) {
            webView.pageZoom = 1
            webView.scrollView.setContentOffset(.zero, animated: false)
        }

        /// A killed web content process leaves a white, empty view behind —
        /// the classic blank-message failure. Reload the same document.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let document = lastLoaded else { return }
            load(document, in: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            retryOnce(webView)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            retryOnce(webView)
        }

        private func retryOnce(_ webView: WKWebView) {
            guard blankRetries < 3, let document = lastLoaded else { return }
            blankRetries += 1
            load(document, in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            lastWidth = webView.bounds.width
            measure(webView)
            // Second pass after layout settles; the first measurement can run
            // before the final width is applied.
            Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, let webView else { return }
                self.measure(webView)
            }
        }

        func contentSizeChanged(_ size: CGSize) {
            guard let webView = currentWebView, size.width > 0 else { return }
            if abs(webView.bounds.width - lastWidth) > 1 {
                // A new width (rotation, split view) decides fit again from actual size.
                lastWidth = webView.bounds.width
                resetZoom(webView)
            } else if webView.pageZoom < 0.999, size.width > webView.bounds.width + 1, decisions < 3 {
                // Images that arrived after the fit widened the layout: decide fit again from actual size.
                resetZoom(webView)
            }
            scheduleMeasure(webView)
        }

        private func scheduleMeasure(_ webView: WKWebView) {
            guard !measureQueued else { return }
            measureQueued = true
            Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(for: .milliseconds(120))
                guard let self else { return }
                self.measureQueued = false
                if let webView { self.measure(webView) }
            }
        }

        /// Runs the app's fixed layout script (page scripts stay off) to mark quotes, pin roots and report sizes; zoom is native.
        func measure(_ webView: WKWebView) {
            currentWebView = webView
            guard lastLoaded != nil, !webView.isLoading else { return }
            let options = parent.options
            let zoom = webView.pageZoom
            let requested = generation
            let script = MailDocument.layoutScript(
                collapse: options.collapsesQuotes && !options.showsQuotes,
                mode: options.size,
                decide: zoom >= 0.999
            )
            webView.evaluateJavaScript(script) { [weak self, weak webView] result, _ in
                // A reply for an earlier document, other options or another zoom no longer describes the view.
                guard let self, let webView, requested == self.generation,
                      options == self.parent.options, zoom == webView.pageZoom else { return }
                if let json = result as? String, let layout = MailDocument.Layout(json: json) {
                    self.apply(layout, zoom: zoom, to: webView)
                } else {
                    self.applyUnmeasured(webView)
                }
            }
        }

        private func apply(_ layout: MailDocument.Layout, zoom: CGFloat, to webView: WKWebView) {
            let options = parent.options
            if zoom >= 0.999, layout.fit < 0.999, !layout.actual {
                // Fit: lay out at the content's natural width and scale it to the screen.
                decisions += 1
                webView.pageZoom = max(layout.fit, 0.1)
                webView.scrollView.isScrollEnabled = options.scrolls
                report(MailBodyReport(hasQuote: layout.hasQuote, wide: true, actual: false))
                scheduleMeasure(webView)
                return
            }
            let wide = layout.fit < 0.999 || zoom < 0.999
            let actual = wide && zoom >= 0.999
            webView.scrollView.isScrollEnabled = options.scrolls || actual
            report(MailBodyReport(hasQuote: layout.hasQuote, wide: wide, actual: actual))
            guard !options.scrolls else { return }
            let height = ceil(layout.height * zoom)
            if height > 1, abs(parent.height - height) > 1 { parent.height = height }
        }

        /// No layout answer: size to WebKit's layout and scroll wide content sideways rather than collapse.
        private func applyUnmeasured(_ webView: WKWebView) {
            guard unmeasured < 6 else { return }
            unmeasured += 1
            let options = parent.options
            let content = webView.scrollView.contentSize
            let wide = content.width > webView.bounds.width + 1
            webView.scrollView.isScrollEnabled = options.scrolls || wide
            report(MailBodyReport(hasQuote: false, wide: false, actual: false))
            guard !options.scrolls else { return }
            let height = ceil(content.height)
            if height > 1, abs(parent.height - height) > 1 { parent.height = height }
        }

        private func report(_ value: MailBodyReport) {
            guard value != lastReport else { return }
            lastReport = value
            parent.onReport?(value)
        }

        /// Only the loaded document displays; tapped http(s), mailto and tel leave the app (or go to `onLink`), all else and previews are refused.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            let url = navigationAction.request.url
            let isMain = navigationAction.targetFrame?.isMainFrame ?? false
            if navigationAction.navigationType == .other, isMain, url?.absoluteString == "about:blank" {
                return .allow
            }
            guard navigationAction.navigationType == .linkActivated, !parent.isPreview,
                  let url, MailDocument.isOpenable(url) else { return .cancel }
            if let onLink = parent.onLink {
                onLink(url)
            } else {
                await UIApplication.shared.open(url)
            }
            return .cancel
        }

        /// No popups or new windows: a `target` link is handled by the policy above.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            nil
        }
    }
}
