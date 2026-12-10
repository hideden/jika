import WebKit
import XCTest
@testable import JIKA

@MainActor
final class BrowserSiteDialogTests: XCTestCase {
    func testWebKitResumesPageScriptsWithTheUsersResponses() async throws {
        let server = try BrowserPageTestServer()
        defer { server.stop() }
        try await server.start()
        let origin = "http://127.0.0.1:\(server.port)"
        let page = try XCTUnwrap(URL(string: origin))
        let dialogs = BrowserSiteDialogs()
        dialogs.setAvailable(true)
        defer { dialogs.setAvailable(false) }
        let view = WKWebView()
        view.uiDelegate = dialogs
        view.load(URLRequest(url: page))
        let loadDeadline = ContinuousClock.now + .seconds(8)
        while (try? await view.evaluateJavaScript("document.title") as? String) != "Test Page" {
            guard ContinuousClock.now < loadDeadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(30))
        }

        let finished = expectation(description: "JavaScript resumes after all three dialogs")
        view.evaluateJavaScript("""
            alert("Notice");
            [confirm("Continue?"), prompt("Name?", "Guest")];
            """) { result, error in
            XCTAssertNil(error)
            let answers = result as? [Any]
            XCTAssertEqual(answers?.first as? Bool, false)
            XCTAssertEqual(answers?.last as? String, "Ada")
            finished.fulfill()
        }
        for (kind, message, response): (BrowserSiteDialogs.Request.Kind, String, String?) in
            [(.alert, "Notice", ""), (.confirm, "Continue?", nil), (.prompt, "Name?", "Ada")] {
            let deadline = ContinuousClock.now + .seconds(5)
            while dialogs.request == nil {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(30))
            }
            let request = try XCTUnwrap(dialogs.request)
            XCTAssertEqual(request.kind, kind)
            XCTAssertEqual(request.message, message)
            XCTAssertEqual(request.origin, origin)
            if kind == .prompt { XCTAssertEqual(dialogs.input, "Guest") }
            dialogs.finish(request.id, response: response)
        }
        await fulfillment(of: [finished], timeout: 5)
    }

    func testOnlyTheVisibleTabCanPresentAndEveryRequestGetsOneResponse() throws {
        let dialogs = BrowserSiteDialogs()
        var replies: [String?] = []
        dialogs.present(.confirm, origin: nil, message: "hidden") { replies.append($0) }
        XCTAssertEqual(replies, [nil])
        XCTAssertNil(dialogs.request)

        dialogs.setAvailable(true)
        dialogs.present(.prompt, origin: "https://example.com", message: "Name?", defaultText: "Guest") {
            replies.append($0)
        }
        let first = try XCTUnwrap(dialogs.request)
        XCTAssertEqual(first.origin, "https://example.com")
        XCTAssertEqual(first.message, "Name?")
        XCTAssertEqual(dialogs.input, "Guest")
        dialogs.present(.alert, origin: nil, message: "second frame") { replies.append($0) }
        XCTAssertEqual(dialogs.request?.id, first.id)
        dialogs.setAvailable(false)
        dialogs.setAvailable(false)
        XCTAssertNil(dialogs.request)
        XCTAssertEqual(replies, [nil, nil, nil])

        dialogs.setAvailable(true)
        dialogs.present(.prompt, origin: nil, message: "Optional") { replies.append($0) }
        let next = try XCTUnwrap(dialogs.request)
        dialogs.finish(first.id, response: "stale")
        XCTAssertEqual(dialogs.request?.id, next.id)
        XCTAssertEqual(dialogs.input, "")
        dialogs.finish(next.id, response: "")
        dialogs.finish(next.id, response: nil)
        XCTAssertEqual(replies, [nil, nil, nil, ""])
    }

    #if os(macOS)
    func testFileChooserRepliesOnceWhenItCannotBeShown() {
        let dialogs = BrowserSiteDialogs()
        var replies: [[URL]?] = []
        dialogs.chooseFiles(in: NSWindow(), multiple: true, directories: false) { replies.append($0) }
        XCTAssertEqual(replies, [nil])
        dialogs.setAvailable(true)
        dialogs.chooseFiles(in: nil, multiple: false, directories: true) { replies.append($0) }
        XCTAssertEqual(replies, [nil, nil])
        dialogs.setAvailable(false)
        dialogs.setAvailable(false)
        XCTAssertEqual(replies, [nil, nil])
    }
    #endif

    func testOriginLabelsDistinguishSchemeAndPortAndHandleIPv6() {
        XCTAssertEqual(BrowserSiteDialogs.origin(scheme: "https", host: "example.com", port: 443),
                       "https://example.com")
        XCTAssertEqual(BrowserSiteDialogs.origin(scheme: "http", host: "localhost", port: 8080),
                       "http://localhost:8080")
        XCTAssertEqual(BrowserSiteDialogs.origin(scheme: "http", host: "::1", port: 3000),
                       "http://[::1]:3000")
        XCTAssertEqual(BrowserSiteDialogs.origin(scheme: "http", host: "[::1]", port: 0),
                       "http://[::1]")
        XCTAssertNil(BrowserSiteDialogs.origin(scheme: "about", host: "", port: 0))
        XCTAssertNil(BrowserSiteDialogs.origin(scheme: "https", host: "", port: 0))
    }
}
