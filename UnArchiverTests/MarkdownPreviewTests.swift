import WebKit
import XCTest
@testable import UnArchiver

final class MarkdownPreviewTests: XCTestCase, WKNavigationDelegate {
    private let loaded = XCTestExpectation(description: "Markdown preview loaded")

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded.fulfill()
    }

    @MainActor
    func testFragmentLinksScrollToDuplicateHeadingAndBackToTop() async throws {
        let filler = String(repeating: "Paragraph\n\n", count: 40)
        let markdown = """
        [Jump](#caf%C3%A9-api_v1_docs-1) [Top](#)

        ## Café **API_v1_docs**!

        \(filler)
        ###### Café API_v1_docs

        \(filler)
        """
        let preview = MarkdownWebView(markdown: markdown, fontSize: 16)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 350, height: 500))
        webView.navigationDelegate = self
        webView.loadHTMLString(preview.generateHTML(from: markdown), baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)

        let ids = try await webView.evaluateJavaScript("Array.from(document.querySelectorAll('h2,h6'), h => h.id)")
        XCTAssertEqual(ids as? [String], ["café-api_v1_docs", "café-api_v1_docs-1"])

        for (index, condition) in ["scrollY > 0 && Math.abs(document.querySelector('h6').getBoundingClientRect().top) < 2",
                                   "scrollY === 0"].enumerated() {
            let reached = try await webView.callAsyncJavaScript("""
                document.links[\(index)].click();
                for (let i = 0; i < 50; i++) {
                    if (\(condition)) return true;
                    await new Promise(resolve => setTimeout(resolve, 20));
                }
                return false;
                """, contentWorld: .page)
            XCTAssertEqual(reached as? Bool, true, "Failed to reach link \(index)")
        }
    }
}
