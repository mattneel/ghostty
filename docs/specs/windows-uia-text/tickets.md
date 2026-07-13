<!-- status: locked (2026-07-12) -->
# Tickets: Windows UI Automation Text Providers

## WUIA-1: Owned UTF-16 terminal snapshot

- [x] Add the pure immutable snapshot and two-phase builder input model.
- [x] Convert copied terminal UTF-8/cell maps into UTF-16 grapheme and
  physical-row spans without retaining terminal pins.
- [x] Model logical lines, hard CRLF, soft wraps, viewport, selection, caret,
  rectangular provenance, and copied DPI-aware geometry.
- [x] Cover Unicode, whitespace, wrapping, width, reflow/pruning generations,
  malformed input, and allocation failure.
- [x] Prove the formatter mapping assumption and the no-query cost boundary.
- [x] Pass focused pure tests and commit.

Implemented on 2026-07-12. `UiaTextSnapshot` converts a pointer-free capture
into owned, well-formed UTF-16 with explicit logical lines, physical rows,
cell/newline spans, viewport, single/rectangular selection provenance, caret,
generation, and copied geometry. It unwraps soft rows, emits hard CRLF, maps
surrogate pairs and combining sequences as terminal-cell spans, preserves
authored trailing spaces, and materializes only the otherwise-empty cells
needed before later content. Construction is transactional and every retained
value is independent of terminal pages and renderer locks.

The formatter audit disproved the original assumption that `PinMap` alone was a
sufficient accessibility source: its trailing state intentionally approximates
some cross-page newline/blank positions and it cannot identify authored versus
unwritten terminal cells. The snapshot therefore takes a dedicated per-cell
capture whose short synchronized producer will be added by WUIA-4; UTF
conversion and indexing remain unlocked. Until that on-demand producer is
wired, the new model is absent from render/input paths and has zero no-client
cost. Standalone and repository-filtered tests cover spatial blanks, authored
spaces, emoji, combining text, wide cells, soft/hard rows, empty trailing rows,
selection/caret mapping, malformed captures, and exhaustive allocation-failure
unwind without creating a native window.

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
