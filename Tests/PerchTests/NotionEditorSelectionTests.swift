import WebKit
import XCTest
@testable import Perch

@MainActor
final class NotionEditorSelectionTests: XCTestCase {
    func testScriptsRoundTripBackwardSelectionInSameEditableElement() async throws {
        let webView = try await makeLoadedWebView()
        _ = try await webView.callAsyncJavaScript(
            """
            const text = document.getElementById('editor').firstChild;
            document.getElementById('editor').focus();
            window.getSelection().setBaseAndExtent(text, 7, text, 3);
            return true;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        let captureValue = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.capture.script
        )
        let snapshot = try XCTUnwrap(
            NotionEditorSelectionSnapshot(javaScriptValue: captureValue)
        )
        _ = try await webView.callAsyncJavaScript(
            """
            const text = document.getElementById('editor').firstChild;
            window.getSelection().setBaseAndExtent(text, 0, text, 0);
            return true;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        let restored = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.restore(snapshot).script
        ) as? Bool
        let selection = try await webView.callAsyncJavaScript(
            """
            const selection = window.getSelection();
            return {
              anchorOffset: selection.anchorOffset,
              focusOffset: selection.focusOffset,
              selectedText: selection.toString(),
            };
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]

        XCTAssertEqual(restored, true)
        XCTAssertEqual(selection?["anchorOffset"] as? Int, 7)
        XCTAssertEqual(selection?["focusOffset"] as? Int, 3)
        XCTAssertEqual(selection?["selectedText"] as? String, "defg")
    }

    func testRestoreRejectsReplacementEditableElementAtSameDOMPath() async throws {
        let webView = try await makeLoadedWebView()
        _ = try await webView.callAsyncJavaScript(
            """
            const text = document.getElementById('editor').firstChild;
            document.getElementById('editor').focus();
            window.getSelection().setBaseAndExtent(text, 2, text, 5);
            return true;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let captureValue = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.capture.script
        )
        let snapshot = try XCTUnwrap(
            NotionEditorSelectionSnapshot(javaScriptValue: captureValue)
        )
        _ = try await webView.callAsyncJavaScript(
            """
            const editor = document.getElementById('editor');
            editor.replaceWith(editor.cloneNode(true));
            return true;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        let restored = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.restore(snapshot).script
        ) as? Bool

        XCTAssertEqual(restored, false)
    }

    func testMarkdownPasteReplacesStoredSelectionAndMovesCursorAfterPrefill() async throws {
        let webView = try await makeLoadedWebView()
        _ = try await webView.callAsyncJavaScript(
            """
            const text = document.getElementById('editor').firstChild;
            document.getElementById('editor').focus();
            window.getSelection().setBaseAndExtent(text, 3, text, 7);
            return true;
            """, arguments: [:], in: nil, contentWorld: .page
        )
        let value = try await webView.evaluateJavaScript(NotionEditorSelectionEvaluation.capture.script)
        let snapshot = try XCTUnwrap(NotionEditorSelectionSnapshot(javaScriptValue: value))

        let insertionResult = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.pasteMarkdown("CAPTURE", at: snapshot).script
        )
        let result = try await webView.callAsyncJavaScript(
            "return document.getElementById('editor').textContent",
            arguments: [:], in: nil, contentWorld: .page
        ) as? String

        XCTAssertNotNil(NotionEditorSelectionSnapshot(javaScriptValue: insertionResult))
        XCTAssertEqual(result, "abcCAPTUREhij")
    }

    func testMarkdownPasteReturnsAdvancingSnapshotThatAcceptsNextInsertion() async throws {
        let webView = try await makeLoadedWebView()
        _ = try await webView.callAsyncJavaScript(
            """
            const text = document.getElementById('editor').firstChild;
            document.getElementById('editor').focus();
            window.getSelection().setBaseAndExtent(text, 3, text, 3);
            return true;
            """, arguments: [:], in: nil, contentWorld: .page
        )
        let value = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.capture.script
        )
        let firstSnapshot = try XCTUnwrap(
            NotionEditorSelectionSnapshot(javaScriptValue: value)
        )

        let firstInsertion = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.pasteMarkdown("alpha", at: firstSnapshot).script
        )
        let secondSnapshot = try XCTUnwrap(
            NotionEditorSelectionSnapshot(javaScriptValue: firstInsertion)
        )
        let secondInsertion = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.pasteMarkdown("beta", at: secondSnapshot).script
        )
        let finalSnapshot = NotionEditorSelectionSnapshot(
            javaScriptValue: secondInsertion
        )
        let result = try await webView.callAsyncJavaScript(
            "return document.getElementById('editor').textContent",
            arguments: [:], in: nil, contentWorld: .page
        ) as? String

        XCTAssertNotNil(finalSnapshot)
        XCTAssertEqual(result, "abcalphabetadefghij")
    }

    func testMarkdownPasteUsesTheBrowserEditingCommand() async throws {
        let webView = try await makeLoadedWebView()
        let snapshot = try await captureSelection(in: webView, start: 3, end: 3)
        _ = try await webView.callAsyncJavaScript(
            """
            window.__perchTestExecCommands = [];
            const original = document.execCommand.bind(document);
            document.execCommand = (command, ui, value) => {
              window.__perchTestExecCommands.push(command);
              return original(command, ui, value);
            };
            return true;
            """, arguments: [:], in: nil, contentWorld: .page
        )

        let insertion = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.pasteMarkdown("XYZ", at: snapshot).script
        )
        let commands = try await webView.callAsyncJavaScript(
            "return window.__perchTestExecCommands",
            arguments: [:], in: nil, contentWorld: .page
        ) as? [String]

        XCTAssertNotNil(NotionEditorSelectionSnapshot(javaScriptValue: insertion))
        XCTAssertEqual(commands, ["insertText"])
        let text = try await editorText(in: webView)
        XCTAssertEqual(text, "abcXYZdefghij")
    }

    func testMarkdownPasteFallsBackToDirectInsertWhenEditingCommandDoesNothing() async throws {
        let webView = try await makeLoadedWebView()
        let snapshot = try await captureSelection(in: webView, start: 3, end: 3)
        _ = try await webView.callAsyncJavaScript(
            "document.execCommand = () => false; return true;",
            arguments: [:], in: nil, contentWorld: .page
        )

        _ = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.pasteMarkdown("XYZ", at: snapshot).script
        )

        let text = try await editorText(in: webView)
        XCTAssertEqual(text, "abcXYZdefghij")
    }

    func testMarkdownPasteDoesNotDuplicateTextWhenEditorCancelsBeforeInput() async throws {
        let webView = try await makeLoadedWebView()
        let snapshot = try await captureSelection(in: webView, start: 3, end: 3)
        _ = try await webView.callAsyncJavaScript(
            """
            document.getElementById('editor').addEventListener('beforeinput', (event) => {
              event.preventDefault();
            });
            const original = document.execCommand.bind(document);
            document.execCommand = (command, ui, value) => {
              original(command, ui, value);
              return false;
            };
            return true;
            """, arguments: [:], in: nil, contentWorld: .page
        )

        _ = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.pasteMarkdown("XYZ", at: snapshot).script
        )

        let text = try await editorText(in: webView)
        XCTAssertEqual(text, "abcdefghij")
    }

    private func captureSelection(
        in webView: WKWebView,
        start: Int,
        end: Int
    ) async throws -> NotionEditorSelectionSnapshot {
        _ = try await webView.callAsyncJavaScript(
            """
            const text = document.getElementById('editor').firstChild;
            document.getElementById('editor').focus();
            window.getSelection().setBaseAndExtent(text, start, text, end);
            return true;
            """, arguments: ["start": start, "end": end], in: nil, contentWorld: .page
        )
        let value = try await webView.evaluateJavaScript(
            NotionEditorSelectionEvaluation.capture.script
        )
        return try XCTUnwrap(NotionEditorSelectionSnapshot(javaScriptValue: value))
    }

    private func editorText(in webView: WKWebView) async throws -> String? {
        try await webView.callAsyncJavaScript(
            "return document.getElementById('editor').textContent",
            arguments: [:], in: nil, contentWorld: .page
        ) as? String
    }

    private func makeLoadedWebView() async throws -> WKWebView {
        let webView = WKWebView()
        let navigationFinished = expectation(description: "HTML loaded")
        let delegate = SelectionTestNavigationDelegate {
            navigationFinished.fulfill()
        }
        webView.navigationDelegate = delegate
        webView.loadHTMLString(
            """
            <!doctype html>
            <html>
              <body>
                <div id="editor" contenteditable="true">abcdefghij</div>
              </body>
            </html>
            """,
            baseURL: URL(string: "https://www.notion.so/")
        )
        await fulfillment(of: [navigationFinished], timeout: 2)
        withExtendedLifetime(delegate) {}
        return webView
    }
}

@MainActor
private final class SelectionTestNavigationDelegate: NSObject, WKNavigationDelegate {
    private let didFinish: @MainActor () -> Void

    init(didFinish: @escaping @MainActor () -> Void) {
        self.didFinish = didFinish
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        didFinish()
    }
}
