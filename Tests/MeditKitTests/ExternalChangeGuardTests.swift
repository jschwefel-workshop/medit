import XCTest
@testable import MeditKit

/// Tests the guard that prevents the reload banner from firing on a file's own
/// open/save (the false-positive bug) — it must only report a genuine on-disk
/// change (newer mtime AND different bytes).
final class ExternalChangeGuardTests: XCTestCase {

    private var tempURL: URL!

    override func setUp() {
        super.setUp()
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("medit-ecg-\(UUID().uuidString).txt")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempURL)
        super.tearDown()
    }

    /// Build a document "loaded" from `bytes` at `tempURL`, with the recorded
    /// modification date captured from the file on disk.
    private func makeLoadedDoc(_ bytes: Data) throws -> TextDocument {
        try bytes.write(to: tempURL)
        let doc = TextDocument()
        try doc.read(from: bytes, ofType: "public.plain-text")
        // Associate the URL so the guard can stat the file; NSDocument exposes
        // fileURL as settable.
        doc.fileURL = tempURL
        doc.setOriginalDataForTesting(bytes)
        doc.captureModificationDateForTesting()
        return doc
    }

    func testNoChangeReportsNotGenuine() throws {
        let doc = try makeLoadedDoc(Data("hello".utf8))
        // No modification at all -> not a genuine change (the open false-positive).
        XCTAssertFalse(doc.isGenuineExternalChangeForTesting(url: tempURL))
    }

    func testSameContentReportsNotGenuine() throws {
        let doc = try makeLoadedDoc(Data("hello".utf8))
        // Re-write identical bytes (e.g. a touch / our own atomic save).
        try Data("hello".utf8).write(to: tempURL)
        XCTAssertFalse(doc.isGenuineExternalChangeForTesting(url: tempURL),
                       "same content must not count as a change (the open/save false positive)")
    }

    func testDifferentContentReportsGenuine() throws {
        let doc = try makeLoadedDoc(Data("hello".utf8))
        // Write genuinely different bytes — content is the authoritative signal.
        try Data("hello world, edited externally".utf8).write(to: tempURL)
        XCTAssertTrue(doc.isGenuineExternalChangeForTesting(url: tempURL),
                      "different bytes on disk is a genuine external change")
    }

    func testGenuineChangeIsNotReReportedTwice() throws {
        let doc = try makeLoadedDoc(Data("hello".utf8))
        try Data("changed".utf8).write(to: tempURL)
        XCTAssertTrue(doc.isGenuineExternalChangeForTesting(url: tempURL))
        // The change was adopted as the new baseline; a second check with no
        // further edit must report false.
        XCTAssertFalse(doc.isGenuineExternalChangeForTesting(url: tempURL),
                       "the same change must not be reported again")
    }

    // MARK: Save through the real NSDocument path (the banner-on-save bug)

    /// The reported bug: editing then saving popped "This file has changed on disk."
    /// The prior tests wrote bytes DIRECTLY to disk and set originalData to match, so
    /// they never exercised a real save — where data(ofType:) transforms the bytes
    /// (whitespace strip / line-ending normalize) while originalData stayed the old
    /// loaded bytes, so the guard saw new-on-disk ≠ old-baseline = "external change".
    /// A real save must refresh the baseline so it is NOT seen as an external change.
    func testEditThenRealSaveIsNotGenuineChange() throws {
        let doc = try makeLoadedDoc(Data("hello\n".utf8))
        doc.setTextForTesting("hello world, edited in medit\n")
        try doc.write(to: tempURL, ofType: "public.plain-text",
                      for: .saveOperation, originalContentsURL: tempURL)
        XCTAssertFalse(doc.isGenuineExternalChangeForTesting(url: tempURL),
                       "medit's own save must never be reported as an external change")
    }

    /// The save must adopt the exact ON-DISK bytes as the new baseline — including
    /// the whitespace/line-ending transform data(ofType:) applies — so even a save
    /// that rewrites the content differently from the in-memory text stays quiet.
    func testSaveWithTrailingWhitespaceStripStillNotGenuine() throws {
        Preferences.shared.stripTrailingWhitespaceOnSave = true
        defer { Preferences.shared.stripTrailingWhitespaceOnSave = false }
        let doc = try makeLoadedDoc(Data("hello\n".utf8))
        doc.setTextForTesting("trailing spaces here   \nand more   ")  // no final newline
        try doc.write(to: tempURL, ofType: "public.plain-text",
                      for: .saveOperation, originalContentsURL: tempURL)
        // data(ofType:) stripped the spaces + added a final newline; the baseline
        // must match what actually landed on disk, not the pre-transform text.
        XCTAssertFalse(doc.isGenuineExternalChangeForTesting(url: tempURL),
                       "a whitespace-transforming save must still not look external")
    }

    /// The fix must NOT blind the guard: a genuine outside edit AFTER a save must
    /// still be caught.
    func testExternalEditAfterSaveStillGenuine() throws {
        let doc = try makeLoadedDoc(Data("hello\n".utf8))
        doc.setTextForTesting("saved content\n")
        try doc.write(to: tempURL, ofType: "public.plain-text",
                      for: .saveOperation, originalContentsURL: tempURL)
        XCTAssertFalse(doc.isGenuineExternalChangeForTesting(url: tempURL),
                       "precondition: the save itself is quiet")
        // Now something else changes the file on disk.
        try Data("changed by another program\n".utf8).write(to: tempURL)
        XCTAssertTrue(doc.isGenuineExternalChangeForTesting(url: tempURL),
                      "a real external edit after a save must still be detected")
    }
}
