import XCTest
import AppKit
import WebKit
@testable import MeditKit

/// Regression guard for the reported bug: **Find in the rendered Markdown preview
/// produced no identifiable highlight.** The old code computed matches against the
/// editor *source* and only proportionally *scrolled* the web view — it never marked
/// the matched text, so the user saw nothing.
///
/// The fix runs the search in the rendered DOM (`window.__meditFind`) and marks
/// matches with the CSS Custom Highlight API: every match under `medit-find-all`,
/// the active one under `medit-find-current`. These tests assert those highlight
/// registries are actually populated — the thing that was missing.
///
/// WKWebView needs a window server, so the DOM tests poll for render and skip when
/// headless (matching the repo's other live-preview tests). The template/JS-shape
/// tests below are pure and always run.
final class PreviewFindHighlightTests: XCTestCase {
    override func setUp() { super.setUp(); _ = NSApplication.shared }

    // MARK: Pure (always run) — the wiring must exist in the shipped template.

    func testTemplateDeclaresHighlightPseudos() {
        let doc = PreviewHTMLTemplate.htmlDocument(body: "<p>x</p>", isDark: true)
        XCTAssertTrue(doc.contains("::highlight(medit-find-all)"),
                      "the all-matches highlight style must ship in the preview CSS")
        XCTAssertTrue(doc.contains("::highlight(medit-find-current)"),
                      "the active-match highlight style must ship in the preview CSS")
    }

    func testFindEngineExposesEntryPoints() {
        let js = PreviewHTMLTemplate.findEngineJS
        XCTAssertTrue(js.contains("window.__meditFind"), "engine must install __meditFind")
        XCTAssertTrue(js.contains("window.__meditClearFind"), "engine must install __meditClearFind")
        XCTAssertTrue(js.contains("CSS.highlights"), "engine must use the CSS Custom Highlight API")
    }

    // MARK: Live DOM (skip when headless) — highlights are actually registered.

    private func makePreviewController(body: String) -> EditorWindowController {
        let prefs = Preferences(defaults: UserDefaults(suiteName: "medit.find.\(UUID().uuidString)")!)
        prefs.autoShowPreviewForMarkdown = true
        let doc = TextDocument()
        doc.setTextForTesting(body)
        doc.languageOverride = "markdown"
        let wc = EditorWindowController(document: doc, preferences: prefs)
        _ = wc.window
        wc.loadViewIfNeededForTesting()
        wc.window?.makeKeyAndOrderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        return wc
    }

    /// Poll until the preview has rendered the sentinel text, or time out (headless).
    private func waitForRender(_ wv: WKWebView, sentinel: String) -> Bool {
        var rendered = false
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !rendered {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            let done = expectation(description: "render")
            wv.evaluateJavaScript("document.body.innerText.indexOf('\(sentinel)') >= 0") { r, _ in
                rendered = (r as? Bool) == true
                done.fulfill()
            }
            _ = XCTWaiter().wait(for: [done], timeout: 1)
        }
        return rendered
    }

    private func count(_ block: (@escaping (Int) -> Void) -> Void) -> Int {
        var value = -99
        let done = expectation(description: "count")
        block { value = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        return value
    }

    func testFindHighlightsEveryMatchAndTheActiveOne() throws {
        // "alpha" appears 3 times in the RENDERED text.
        let wc = makePreviewController(body: "alpha beta\n\nalpha gamma\n\nalpha delta")
        let editor = try XCTUnwrap(wc.editorForTesting)
        let wv = try XCTUnwrap(editor.previewWebViewForTesting)
        try XCTSkipUnless(waitForRender(wv, sentinel: "alpha"),
                          "WKWebView did not render (headless / no window server)")

        let query = SearchQuery(term: "alpha", isRegex: false, caseSensitive: false)
        let matchCount = count { done in editor.runPreviewFindForTesting(query, moveTo: 0, completion: done) }
        XCTAssertEqual(matchCount, 3, "all three rendered occurrences of 'alpha' must be found")

        // The active match is registered on its own; the rest under the all-highlight.
        let current = count { done in editor.previewHighlightCountForTesting("medit-find-current", completion: done) }
        let all = count { done in editor.previewHighlightCountForTesting("medit-find-all", completion: done) }
        XCTAssertEqual(current, 1, "exactly one active match must be highlighted")
        XCTAssertEqual(all, 2, "the other two matches must be highlighted as non-active")
    }

    func testNoMatchClearsHighlightsAndReportsZero() throws {
        let wc = makePreviewController(body: "alpha beta gamma")
        let editor = try XCTUnwrap(wc.editorForTesting)
        let wv = try XCTUnwrap(editor.previewWebViewForTesting)
        try XCTSkipUnless(waitForRender(wv, sentinel: "alpha"),
                          "WKWebView did not render (headless / no window server)")

        let query = SearchQuery(term: "NOSUCHWORD", isRegex: false, caseSensitive: false)
        let matchCount = count { done in editor.runPreviewFindForTesting(query, moveTo: 0, completion: done) }
        XCTAssertEqual(matchCount, 0, "a query with no rendered match reports zero")

        let current = count { done in editor.previewHighlightCountForTesting("medit-find-current", completion: done) }
        XCTAssertEqual(current, 0, "no active highlight when nothing matches")
    }

    func testCaseSensitiveFindRespectsCase() throws {
        let wc = makePreviewController(body: "Alpha alpha ALPHA")
        let editor = try XCTUnwrap(wc.editorForTesting)
        let wv = try XCTUnwrap(editor.previewWebViewForTesting)
        try XCTSkipUnless(waitForRender(wv, sentinel: "Alpha"),
                          "WKWebView did not render (headless / no window server)")

        let sensitive = SearchQuery(term: "alpha", isRegex: false, caseSensitive: true)
        let n = count { done in editor.runPreviewFindForTesting(sensitive, moveTo: 0, completion: done) }
        XCTAssertEqual(n, 1, "case-sensitive 'alpha' matches only the lowercase occurrence")
    }
}
