import AppKit
import WebKit
import XCTest

@testable import Eleven

@MainActor
final class WebFileUploadTests: XCTestCase {
    private final class Panel: NSOpenPanel {
        var selected: [URL] = []
        var delay: TimeInterval = 0
        var response: NSApplication.ModalResponse = .OK
        var presentedOn: NSWindow?
        override var urls: [URL] { selected }

        override func beginSheetModal(for window: NSWindow,
                                      completionHandler handler: @escaping (NSApplication.ModalResponse) -> Void) {
            presentedOn = window
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                handler(self.response)
            }
        }
    }

    private final class Page: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let loaded: XCTestExpectation
        var finished: XCTestExpectation
        var result: [String: Any]?

        init(loaded: XCTestExpectation, finished: XCTestExpectation) {
            self.loaded = loaded
            self.finished = finished
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded.fulfill()
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            result = message.body as? [String: Any]
            finished.fulfill()
        }
    }

    func testPhotoInputReceivesSelectedFile() async throws {
        try await verifySelectedImage(format: .png, extension: "png")
    }

    func testJPEGInputCanBeDecodedAndReencodedForUpload() async throws {
        try await verifySelectedImage(format: .jpeg, extension: "jpg")
    }

    func testChangingAnImageOpensAnotherPickerAndReadsTheReplacement() async throws {
        try await verifySelectedImage(format: .jpeg, extension: "jpg", replace: true)
    }

    func testDetachedInputSurvivesWhileThePickerIsOpen() async throws {
        try await verifySelectedImage(format: .jpeg, extension: "jpg", delay: 6)
    }

    private func verifySelectedImage(format: NSBitmapImageRep.FileType, extension suffix: String,
                                     replace: Bool = false, delay: TimeInterval = 0) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + suffix)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 4, bitsPerPixel: 32)!
        bitmap.setColor(.systemBlue, atX: 0, y: 0)
        let data = try XCTUnwrap(bitmap.representation(using: format, properties: [:]))
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let panel = Panel()
        panel.selected = [file]
        panel.delay = delay
        let replacementFile = file.deletingLastPathComponent().appendingPathComponent("replacement-" + file.lastPathComponent)
        try data.write(to: replacementFile)
        defer { try? FileManager.default.removeItem(at: replacementFile) }
        let replacement = Panel()
        replacement.selected = [replacementFile]
        let result = try await exerciseInput(panel: panel, replacement: replace ? replacement : nil)
        XCTAssertEqual(result["name"] as? String, (replace ? replacementFile : file).lastPathComponent)
        XCTAssertEqual(result["bytes"] as? Int, data.count)
        XCTAssertNil(result["error"])
        XCTAssertGreaterThan(result["uploadBytes"] as? Int ?? 0, 0)
        XCTAssertFalse(panel.allowsMultipleSelection)
        XCTAssertFalse(panel.canChooseDirectories)
        XCTAssertTrue(panel.canChooseFiles)
    }

    func testCancelReachesThePageAndMultipleSelectionIsHonoured() async throws {
        let panel = Panel()
        panel.response = .cancel
        let result = try await exerciseInput(panel: panel, multiple: true)
        XCTAssertEqual(result["cancelled"] as? Bool, true)
        XCTAssertTrue(panel.allowsMultipleSelection)
    }

    func testSuccessfulPhotoChangesNotifyTheWorkspaceWithoutChangingFetchResults() async throws {
        let loaded = expectation(description: "Page loaded")
        let page = Page(loaded: loaded, finished: XCTestExpectation(description: "Unused input callback"))
        let refreshed = expectation(description: "Upload and removal notify the workspace")
        refreshed.expectedFulfillmentCount = 2
        refreshed.assertForOverFulfill = true
        let origin = "https://upload.example.invalid"
        let observer = NotificationCenter.default.addObserver(forName: .lchatServerAvatarChanged,
                                                              object: nil, queue: .main) { note in
            XCTAssertEqual(note.userInfo?["origin"] as? String, origin)
            refreshed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: """
            window.nextStatus = 200;
            window.fetch = async () => {
                window.originalResponse = new Response('unchanged', {status: window.nextStatus});
                return window.originalResponse;
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.addUserScript(MacWebBridge.avatarChangesScript)
        let bridge = MacWebBridge()
        bridge.origin = origin
        config.userContentController.add(bridge, name: "lchat")
        let web = WKWebView(frame: .zero, configuration: config)
        bridge.webView = web
        web.navigationDelegate = page
        defer { config.userContentController.removeScriptMessageHandler(forName: "lchat") }
        web.loadHTMLString("<p>Photo settings</p>", baseURL: URL(string: origin))
        await fulfillment(of: [loaded], timeout: 10)
        let result = try await web.callAsyncJavaScript("""
            const uploaded = await fetch('/api/admin/server-avatar?alt=test', {method: 'POST'});
            const sameResponse = uploaded === window.originalResponse;
            const body = await uploaded.text();
            await fetch(new Request(location.origin + '/api/admin/server-avatar', {method: 'DELETE'}));
            window.nextStatus = 403;
            await fetch('/api/admin/server-avatar', {method: 'POST'});
            window.nextStatus = 200;
            await fetch('/api/admin/server-avatar');
            await fetch('/api/admin/settings', {method: 'POST'});
            await fetch('https://other.example.invalid/api/admin/server-avatar', {method: 'POST'});
            return sameResponse && body === 'unchanged';
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? Bool, true)
        await fulfillment(of: [refreshed], timeout: 5)
    }

    private func exerciseInput(panel: Panel, multiple: Bool = false,
                               replacement: Panel? = nil) async throws -> [String: Any] {
        let loaded = expectation(description: "Page loaded")
        let finished = expectation(description: "File input completed")
        let page = Page(loaded: loaded, finished: finished)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(page, name: "result")
        config.userContentController.addUserScript(MacWebBridge.fileInputLifetimeScript)
        let web = WKWebView(frame: .zero, configuration: config)
        let bridge = MacWebBridge()
        var panels = [panel] + (replacement.map { [$0] } ?? [])
        bridge.makeOpenPanel = { panels.removeFirst() }
        web.uiDelegate = bridge
        web.navigationDelegate = page
        let window = NSWindow(contentRect: NSRect(x: -12000, y: -12000, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = web
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            withExtendedLifetime(bridge) {}
            config.userContentController.removeScriptMessageHandler(forName: "result")
        }
        // Match Admin's picker: create a detached image input from the click
        // handler, then return its File to the page's upload code.
        web.loadHTMLString("""
            <button id="upload" onclick="pick()">Upload</button>
            <script>
            function pick() {
                const input = document.createElement('input');
                input.type = 'file'; input.accept = 'image/*';
                input.multiple = \(multiple ? "true" : "false");
                input.onchange = async () => {
                  try {
                    const file = input.files[0];
                    const bytes = await file.arrayBuffer();
                    const bitmap = await createImageBitmap(file);
                    const canvas = document.createElement('canvas');
                    canvas.width = bitmap.width; canvas.height = bitmap.height;
                    canvas.getContext('2d').drawImage(bitmap, 0, 0);
                    const jpeg = await new Promise(resolve => canvas.toBlob(resolve, 'image/jpeg', 0.85));
                    document.getElementById('upload').textContent = 'Change';
                    window.webkit.messageHandlers.result.postMessage({name: file.name, bytes: bytes.byteLength,
                        uploadBytes: (await jpeg.arrayBuffer()).byteLength});
                  } catch(error) {
                    window.webkit.messageHandlers.result.postMessage({error: error.name});
                  }
                };
                input.oncancel = () => window.webkit.messageHandlers.result.postMessage({cancelled: true});
                input.click();
                if (\(panel.delay > 0 ? "true" : "false")) {
                    // Allocation pressure while the native sheet is open reproduces
                    // collection of Admin's otherwise unreferenced detached input.
                    let rounds = 0;
                    const pressure = setInterval(() => {
                        const objects = Array.from({length: 100000}, (_, i) => ({i}));
                        window.pressureCount = objects.length;
                        if (++rounds === 40) clearInterval(pressure);
                    }, 100);
                }
            }
            </script>
            """, baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        _ = try await web.evaluateJavaScript("document.getElementById('upload').click()")
        // 🤖 The sheet's deliberate delay comes on top of the usual budget:
        // a flat 10s left the 6s-delay case ~3.5s of slack (it takes ~6.5s
        // alone, 12 runs of 12), and under a loaded machine — the full suite,
        // a build beside it — the page's allocation pressure ate that and the
        // test flaked.
        await fulfillment(of: [finished], timeout: 10 + panel.delay)
        XCTAssertTrue(panel.presentedOn === window)
        if let replacement {
            XCTAssertNil(page.result?["error"])
            page.result = nil
            page.finished = expectation(description: "Replacement selected")
            _ = try await web.evaluateJavaScript("document.getElementById('upload').click()")
            await fulfillment(of: [page.finished], timeout: 10)
            XCTAssertTrue(replacement.presentedOn === window)
        }
        let remainingInputs = try await web.evaluateJavaScript("document.querySelectorAll('input[type=file]').length")
        XCTAssertEqual(remainingInputs as? Int, 0, "Selection and cancellation must remove temporary inputs")
        return page.result ?? [:]
    }
}
