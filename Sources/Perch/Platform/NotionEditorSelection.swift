import Foundation
import WebKit

typealias NotionEditorSelectionEvaluationCompletion = @MainActor (
    Result<Any?, Error>
) -> Void
typealias NotionEditorSelectionEvaluator = @MainActor (
    WKWebView,
    NotionEditorSelectionEvaluation,
    @escaping NotionEditorSelectionEvaluationCompletion
) -> Void

struct NotionEditorSelectionSnapshot: Equatable {
    static let version = 1
    private static let maximumPathDepth = 128
    private static let maximumOffset = 10_000_000

    let token: String
    let editablePath: [Int]
    let anchorPath: [Int]
    let anchorOffset: Int
    let focusPath: [Int]
    let focusOffset: Int

    init?(javaScriptValue: Any?) {
        guard let value = javaScriptValue as? [String: Any],
              value["version"] as? Int == Self.version,
              let token = value["token"] as? String,
              !token.isEmpty,
              token.utf8.count <= 128,
              let editablePath = Self.path(value["editablePath"]),
              let anchorPath = Self.path(value["anchorPath"]),
              let anchorOffset = Self.offset(value["anchorOffset"]),
              let focusPath = Self.path(value["focusPath"]),
              let focusOffset = Self.offset(value["focusOffset"])
        else {
            return nil
        }

        self.token = token
        self.editablePath = editablePath
        self.anchorPath = anchorPath
        self.anchorOffset = anchorOffset
        self.focusPath = focusPath
        self.focusOffset = focusOffset
    }

    var javaScriptValue: [String: Any] {
        [
            "version": Self.version,
            "token": token,
            "editablePath": editablePath,
            "anchorPath": anchorPath,
            "anchorOffset": anchorOffset,
            "focusPath": focusPath,
            "focusOffset": focusOffset,
        ]
    }

    private static func path(_ value: Any?) -> [Int]? {
        guard let components = value as? [Any],
              components.count <= maximumPathDepth
        else {
            return nil
        }

        var path: [Int] = []
        path.reserveCapacity(components.count)
        for component in components {
            guard let index = component as? Int,
                  (0 ... maximumOffset).contains(index)
            else {
                return nil
            }
            path.append(index)
        }
        return path
    }

    private static func offset(_ value: Any?) -> Int? {
        guard let offset = value as? Int,
              (0 ... maximumOffset).contains(offset)
        else {
            return nil
        }
        return offset
    }
}

enum NotionEditorSelectionEvaluation: Equatable {
    case capture
    case restore(NotionEditorSelectionSnapshot)
    case insert(String, at: NotionEditorSelectionSnapshot)
    /// Paste Markdown so Notion converts structure (headings, lists, fences).
    case pasteMarkdown(String, at: NotionEditorSelectionSnapshot)
    /// Appends Markdown to the active Notion page's last editable body block
    /// when no explicit editor cursor is saved (used by Offline Scratchpad).
    case appendMarkdownToPage(String)

    var script: String {
        switch self {
        case .capture:
            Self.captureScript
        case let .restore(snapshot):
            Self.restoreScript(for: snapshot)
        case let .insert(text, snapshot):
            Self.insertScript(text: text, snapshot: snapshot)
        case let .pasteMarkdown(markdown, snapshot):
            Self.pasteMarkdownScript(markdown: markdown, snapshot: snapshot)
        case let .appendMarkdownToPage(markdown):
            Self.appendMarkdownToPageScript(markdown: markdown)
        }
    }

    private static let captureScript = #"""
        (() => {
          const selection = window.getSelection();
          const activeElement = document.activeElement;
          if (!selection || selection.rangeCount === 0 ||
              !selection.anchorNode || !selection.focusNode ||
              !(activeElement instanceof Element)) {
            return null;
          }

          const editable = activeElement.closest('[contenteditable]');
          if (!editable || !editable.isConnected || !editable.isContentEditable ||
              editable.getAttribute('contenteditable') === 'false') {
            return null;
          }

          const containsNode = (root, node) =>
            node === root || root.contains(
              node.nodeType === Node.ELEMENT_NODE ? node : node.parentNode
            );
          if (!containsNode(editable, selection.anchorNode) ||
              !containsNode(editable, selection.focusNode)) {
            return null;
          }

          const pathFrom = (root, node) => {
            const path = [];
            let current = node;
            while (current && current !== root) {
              const parent = current.parentNode;
              if (!parent) return null;
              const index = Array.prototype.indexOf.call(parent.childNodes, current);
              if (index < 0) return null;
              path.push(index);
              current = parent;
            }
            return current === root ? path.reverse() : null;
          };

          const editablePath = pathFrom(document.documentElement, editable);
          const anchorPath = pathFrom(editable, selection.anchorNode);
          const focusPath = pathFrom(editable, selection.focusNode);
          if (!editablePath || !anchorPath || !focusPath) return null;

          const token = globalThis.crypto?.randomUUID?.() ??
            `perch-${Date.now()}-${Math.random()}`;
          Object.defineProperty(editable, '__perchSelectionToken', {
            configurable: true,
            value: token,
          });

          return {
            version: 1,
            token,
            editablePath,
            anchorPath,
            anchorOffset: selection.anchorOffset,
            focusPath,
            focusOffset: selection.focusOffset,
          };
        })();
        """#

    private static func restoreScript(for snapshot: NotionEditorSelectionSnapshot) -> String {
        guard JSONSerialization.isValidJSONObject(snapshot.javaScriptValue),
              let data = try? JSONSerialization.data(withJSONObject: snapshot.javaScriptValue),
              let value = String(data: data, encoding: .utf8)
        else {
            return "false"
        }

        return #"""
            (() => {
              const snapshot = \#(value);
              const resolve = (root, path) => {
                let node = root;
                for (const index of path) {
                  if (!Number.isSafeInteger(index) || index < 0 ||
                      !node?.childNodes || index >= node.childNodes.length) {
                    return null;
                  }
                  node = node.childNodes[index];
                }
                return node;
              };
              const validOffset = (node, offset) => {
                if (!node || !Number.isSafeInteger(offset) || offset < 0) return false;
                if (node.nodeType === Node.TEXT_NODE ||
                    node.nodeType === Node.CDATA_SECTION_NODE) {
                  return offset <= (node.nodeValue?.length ?? 0);
                }
                return offset <= node.childNodes.length;
              };

              const editable = resolve(document.documentElement, snapshot.editablePath);
              if (!(editable instanceof Element) || !editable.isConnected ||
                  !editable.isContentEditable ||
                  editable.__perchSelectionToken !== snapshot.token) {
                return false;
              }

              const anchor = resolve(editable, snapshot.anchorPath);
              const focus = resolve(editable, snapshot.focusPath);
              if (!validOffset(anchor, snapshot.anchorOffset) ||
                  !validOffset(focus, snapshot.focusOffset)) {
                delete editable.__perchSelectionToken;
                return false;
              }

              editable.focus({ preventScroll: true });
              const selection = window.getSelection();
              if (!selection || typeof selection.setBaseAndExtent !== 'function') {
                delete editable.__perchSelectionToken;
                return false;
              }
              selection.setBaseAndExtent(
                anchor,
                snapshot.anchorOffset,
                focus,
                snapshot.focusOffset
              );
              delete editable.__perchSelectionToken;
              return true;
            })();
            """#
    }

    private static func insertScript(
        text: String,
        snapshot: NotionEditorSelectionSnapshot
    ) -> String {
        mutationScript(mode: "insert", text: text, snapshot: snapshot)
    }

    private static func pasteMarkdownScript(
        markdown: String,
        snapshot: NotionEditorSelectionSnapshot
    ) -> String {
        mutationScript(mode: "pasteMarkdown", text: markdown, snapshot: snapshot)
    }

    private static func appendMarkdownToPageScript(markdown: String) -> String {
        let payload: [String: Any] = ["text": markdown]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let value = String(data: data, encoding: .utf8)
        else { return "false" }

        return #"""
            (() => {
              const payload = \#(value);
              const isVisibleEditable = (el) => {
                if (!(el instanceof Element) || !el.isConnected || !el.isContentEditable) {
                  return false;
                }
                if (el.getAttribute('contenteditable') === 'false') return false;
                const rect = el.getBoundingClientRect();
                const style = window.getComputedStyle(el);
                return rect.width > 0 && rect.height > 0 &&
                  style.display !== 'none' && style.visibility !== 'hidden';
              };

              const findTargetEditable = () => {
                const active = document.activeElement instanceof Element
                  ? document.activeElement.closest('[contenteditable]')
                  : null;
                if (active && isVisibleEditable(active)) {
                  return { editable: active, preserveSelection: true };
                }

                const pageContent = document.querySelector('.notion-page-content');
                const candidates = pageContent
                  ? Array.from(pageContent.querySelectorAll('[contenteditable="true"]'))
                  : Array.from(document.querySelectorAll('[data-content-editable-root="true"] [contenteditable="true"], [data-content-editable-root="true"]'));
                const visible = candidates.filter(isVisibleEditable);
                if (visible.length === 0) return null;
                return { editable: visible[visible.length - 1], preserveSelection: false };
              };

              const target = findTargetEditable();
              if (!target) return false;

              const { editable, preserveSelection } = target;
              try {
                editable.focus({ preventScroll: false });
                const selection = window.getSelection();
                if (!selection) return false;
                if (!preserveSelection || selection.rangeCount === 0) {
                  const range = document.createRange();
                  range.selectNodeContents(editable);
                  range.collapse(false);
                  selection.removeAllRanges();
                  selection.addRange(range);
                }

                const existingText = (editable.textContent || '').trim();
                const textToPaste = !preserveSelection && existingText.length > 0
                  ? '\n\n' + payload.text
                  : payload.text;

                const data = new DataTransfer();
                data.setData('text/plain', textToPaste);
                data.setData('text/markdown', textToPaste);
                const pasteEvent = new ClipboardEvent('paste', {
                  bubbles: true,
                  cancelable: true,
                  clipboardData: data,
                });
                const pasteHandled = !editable.dispatchEvent(pasteEvent) || pasteEvent.defaultPrevented;
                if (pasteHandled) return true;

                const before = editable.textContent;
                let editorTookInput = false;
                const noteBeforeInput = (event) => {
                  if (event.defaultPrevented) editorTookInput = true;
                };
                window.addEventListener('beforeinput', noteBeforeInput);
                let handled = false;
                try {
                  handled = document.execCommand('insertText', false, textToPaste);
                } catch (_) {
                  handled = false;
                } finally {
                  window.removeEventListener('beforeinput', noteBeforeInput);
                }
                if (handled || editorTookInput || editable.textContent !== before) {
                  return true;
                }

                const range = selection.rangeCount > 0
                  ? selection.getRangeAt(0)
                  : document.createRange();
                if (selection.rangeCount === 0) {
                  range.selectNodeContents(editable);
                  range.collapse(false);
                }
                range.deleteContents();
                const inserted = document.createTextNode(textToPaste);
                range.insertNode(inserted);
                range.setStartAfter(inserted);
                range.collapse(true);
                selection.removeAllRanges();
                selection.addRange(range);
                editable.dispatchEvent(new InputEvent('input', {
                  bubbles: true,
                  inputType: 'insertFromPaste',
                  data: textToPaste,
                }));
                return true;
              } catch (_) {
                return false;
              }
            })();
            """#
    }

    private static func mutationScript(
        mode: String,
        text: String,
        snapshot: NotionEditorSelectionSnapshot
    ) -> String {
        let payload: [String: Any] = [
            "snapshot": snapshot.javaScriptValue,
            "text": text,
            "mode": mode,
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let value = String(data: data, encoding: .utf8)
        else { return "false" }

        return #"""
            (() => {
              const payload = \#(value);
              const snapshot = payload.snapshot;
              const resolve = (root, path) => {
                let node = root;
                for (const index of path) {
                  if (!node?.childNodes || index < 0 || index >= node.childNodes.length) return null;
                  node = node.childNodes[index];
                }
                return node;
              };
              const editable = resolve(document.documentElement, snapshot.editablePath);
              if (!(editable instanceof Element) || !editable.isConnected ||
                  !editable.isContentEditable ||
                  editable.__perchSelectionToken !== snapshot.token) return false;
              const anchor = resolve(editable, snapshot.anchorPath);
              const focus = resolve(editable, snapshot.focusPath);
              if (!anchor || !focus) return false;
              try {
                editable.focus({ preventScroll: true });
                const selection = window.getSelection();
                selection.setBaseAndExtent(anchor, snapshot.anchorOffset, focus, snapshot.focusOffset);
                // Prefer the browser's own editing command: it fires real
                // beforeinput and input events that Notion's editor handles.
                // Fall back to a direct DOM insert only when the command did
                // nothing, so the text is never inserted twice.
                const insertPlainText = (fallbackInputType) => {
                  const before = editable.textContent;
                  let handled = false;
                  // An editor that cancels beforeinput has taken the text
                  // itself, even if it applies it after this script returns.
                  let editorTookInput = false;
                  const noteBeforeInput = (event) => {
                    if (event.defaultPrevented) editorTookInput = true;
                  };
                  window.addEventListener('beforeinput', noteBeforeInput);
                  try {
                    handled = document.execCommand('insertText', false, payload.text);
                  } catch (_) {
                    handled = false;
                  } finally {
                    window.removeEventListener('beforeinput', noteBeforeInput);
                  }
                  if (handled || editorTookInput || editable.textContent !== before) return;
                  const range = selection.getRangeAt(0);
                  range.deleteContents();
                  const inserted = document.createTextNode(payload.text);
                  range.insertNode(inserted);
                  range.setStartAfter(inserted);
                  range.collapse(true);
                  selection.removeAllRanges();
                  selection.addRange(range);
                  editable.dispatchEvent(new InputEvent('input', {
                    bubbles: true, inputType: fallbackInputType, data: payload.text,
                  }));
                };
                if (payload.mode === 'pasteMarkdown') {
                  const data = new DataTransfer();
                  data.setData('text/plain', payload.text);
                  data.setData('text/markdown', payload.text);
                  const pasteEvent = new ClipboardEvent('paste', {
                    bubbles: true,
                    cancelable: true,
                    clipboardData: data,
                  });
                  const pasteHandled = !editable.dispatchEvent(pasteEvent) || pasteEvent.defaultPrevented;
                  if (!pasteHandled) insertPlainText('insertFromPaste');
                } else {
                  insertPlainText('insertText');
                }
                delete editable.__perchSelectionToken;

                const currentSelection = window.getSelection();
                const currentActiveElement = document.activeElement;
                const currentEditable = currentActiveElement instanceof Element
                  ? currentActiveElement.closest('[contenteditable]')
                  : null;
                if (!currentSelection || currentSelection.rangeCount === 0 ||
                    !currentSelection.anchorNode || !currentSelection.focusNode ||
                    !(currentEditable instanceof Element) ||
                    !currentEditable.isConnected || !currentEditable.isContentEditable) {
                  return false;
                }
                const containsNode = (root, node) =>
                  node === root || root.contains(
                    node.nodeType === Node.ELEMENT_NODE ? node : node.parentNode
                  );
                if (!containsNode(currentEditable, currentSelection.anchorNode) ||
                    !containsNode(currentEditable, currentSelection.focusNode)) {
                  return false;
                }
                const pathFrom = (root, node) => {
                  const path = [];
                  let current = node;
                  while (current && current !== root) {
                    const parent = current.parentNode;
                    if (!parent) return null;
                    const index = Array.prototype.indexOf.call(parent.childNodes, current);
                    if (index < 0) return null;
                    path.push(index);
                    current = parent;
                  }
                  return current === root ? path.reverse() : null;
                };
                const nextEditablePath = pathFrom(
                  document.documentElement,
                  currentEditable
                );
                const nextAnchorPath = pathFrom(
                  currentEditable,
                  currentSelection.anchorNode
                );
                const nextFocusPath = pathFrom(
                  currentEditable,
                  currentSelection.focusNode
                );
                if (!nextEditablePath || !nextAnchorPath || !nextFocusPath) return false;
                const nextToken = globalThis.crypto?.randomUUID?.() ??
                  `perch-${Date.now()}-${Math.random()}`;
                Object.defineProperty(currentEditable, '__perchSelectionToken', {
                  configurable: true,
                  value: nextToken,
                });
                return {
                  version: 1,
                  token: nextToken,
                  editablePath: nextEditablePath,
                  anchorPath: nextAnchorPath,
                  anchorOffset: currentSelection.anchorOffset,
                  focusPath: nextFocusPath,
                  focusOffset: currentSelection.focusOffset,
                };
              } catch (_) {
                delete editable.__perchSelectionToken;
                return false;
              }
            })();
            """#
    }
}
