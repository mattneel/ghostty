<!-- status: locked (2026-07-12) -->
# Tickets: Windows UI Automation Text Providers

## WUIA-1: Owned UTF-16 terminal snapshot

- [ ] Add the pure immutable snapshot and two-phase builder input model.
- [ ] Convert semantic formatter UTF-8/byte maps into UTF-16 grapheme and
  physical-row spans without retaining terminal pins.
- [ ] Model logical lines, hard CRLF, soft wraps, viewport, selection, caret,
  rectangular provenance, and copied DPI-aware geometry.
- [ ] Cover Unicode, whitespace, wrapping, width, reflow/pruning generations,
  malformed input, and allocation failure.
- [ ] Prove the formatter mapping assumption and the no-query cost boundary.
- [ ] Pass focused pure tests and commit.

## WUIA-2: Range model and `ITextRangeProvider`

- [ ] Add boundary-safe Character, Word, Line, Page, and Document movement.
- [ ] Implement clone, compare, endpoint movement, expand, text, find-text,
  attributes, children, and selection collection behavior.
- [ ] Implement visible clipped physical-screen bounding rectangles.
- [ ] Implement generation-validated Select and ScrollIntoView owner actions;
  reject multiple selection and stale/cross-snapshot operations.
- [ ] Cover BSTR, VARIANT, SAFEARRAY, refcount, detach, Unicode truncation,
  rectangular selection, and endpoint-crossing contracts.
- [ ] Pass focused pure/fake-COM tests and commit.

## WUIA-3: Provider identity, discovery, and lifetime

- [ ] Add the provider's Simple/Text/Text2 interfaces with canonical identity,
  atomic refcounting, pattern/property dispatch, and host-provider lookup.
- [ ] Add lazy generation-stamped snapshot caching and detached-owner handling.
- [ ] Integrate exact `UiaRootObjectId` handling in renderer `WM_GETOBJECT` while
  preserving every default/MSAA object-id path.
- [ ] Detach/disconnect before Surface/HWND teardown and promote the renderer's
  accessible control role only after Text is available.
- [ ] Cover partial initialization, repeated detach, retained providers/ranges,
  and HWND destruction without callbacks into freed Zig ownership.
- [ ] Pass hidden offscreen nonactivating native tests and commit.

## WUIA-4: Terminal integration and truthful ranges

- [ ] Add the synchronized copied terminal-document seam and explicit
  accessibility generation without adding full-history work to render/input.
- [ ] Return truthful document, visible, selection, caret, point, child, and
  annotation results through Text/Text2.
- [ ] Validate selection and viewport actions against current terminal state.
- [ ] Handle alternate screen, resize/reflow, scrollback pruning, hidden,
  minimized, focused, and scrolled-history cases.
- [ ] Add cached-query and renderer-wakeup latency regressions.
- [ ] Pass focused integration and broad Win32 tests and commit.

## WUIA-5: Regression and parity completion

- [ ] Audit every provider/range method, success criterion, non-goal, COM
  ownership edge, latency boundary, and native test non-interference rule.
- [ ] Run targeted UIA/Win32 tests, native and compatibility builds, formatting,
  diff/process audits, and the complete test suite.
- [ ] Mark specs verified and check only the UI Automation Text/Text2 parity
  item; leave event/live-output and manual certification items unchecked.
- [ ] Commit locally; do not push.
