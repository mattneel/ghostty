<!-- status: implemented and verified (2026-07-12) -->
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

- [x] Add boundary-safe Character, Word, Line, Page, and Document movement.
- [x] Implement clone, compare, endpoint movement, expand, text, find-text,
  attributes, children, and selection collection behavior.
- [x] Implement visible clipped physical-screen bounding rectangles.
- [x] Implement generation-validated Select and ScrollIntoView owner actions;
  reject multiple selection and stale/cross-snapshot operations.
- [x] Cover BSTR, VARIANT, SAFEARRAY, refcount, detach, Unicode truncation,
  rectangular selection, and endpoint-crossing contracts.
- [x] Pass focused pure/fake-COM tests and commit.

Implemented on 2026-07-12. The pure range model keeps every endpoint on a
terminal-grapheme or CRLF span boundary and implements Character, configured
terminal Word, physical-row Line, viewport-sized Page, and Document units.
Unsupported Format and Paragraph units promote upward. Complete-range and
endpoint movement normalize, clamp, count, and collapse on crossing according
to UIA rules; cross-snapshot comparisons and actions are rejected. Text
truncation never returns half a surrogate, combining cell, variation sequence,
or CRLF span. Visible wide-cell row segments are clipped to copied client bounds
and converted to physical screen-pixel rectangles.

The refcounted `ITextRangeProvider` implements every vtable slot with canonical
IUnknown identity, clones, endpoint comparisons, Windows Unicode-insensitive
search, truthful read-only/unsupported attributes, BSTR text, `VT_R8` rectangle
arrays, an empty `VT_UNKNOWN` child array, single-selection rejection for
Add/Remove, and generation-tagged Select/ScrollIntoView owner callbacks. It
retains both its immutable snapshot and provider owner, so old ranges remain
safe after detach while live actions return the owner's element-unavailable
result. Pure and fake-COM tests cover soft physical lines, unit promotion,
endpoint crossing, empty documents, wide/non-BMP/combining/variation cells,
clipping, foreign-provider rejection, reserved UIA values, allocation failure,
COM ownership, detach, and action forwarding. The native build and focused
repository suites pass without creating or activating a window.

## WUIA-3: Provider identity, discovery, and lifetime

- [x] Add the provider's Simple/Text/Text2 interfaces with canonical identity,
  atomic refcounting, pattern/property dispatch, and host-provider lookup.
- [x] Add lazy generation-stamped snapshot caching and detached-owner handling.
- [x] Integrate exact `UiaRootObjectId` handling in renderer `WM_GETOBJECT` while
  preserving every default/MSAA object-id path.
- [x] Detach/disconnect before Surface/HWND teardown and promote the renderer's
  accessible control role only after Text is available.
- [x] Cover partial initialization, repeated detach, retained providers/ranges,
  and HWND destruction without callbacks into freed Zig ownership.
- [x] Pass hidden offscreen nonactivating native tests and commit.

Implemented on 2026-07-12. Each renderer HWND owns one canonical
`IRawElementProviderSimple`/Text/Text2 COM identity with atomic external
ownership, host-provider lookup, live properties, tab-aware names, and a
bounded generation cache. `WM_GETOBJECT` handles only `UiaRootObjectId`; a
real hidden `IUIAutomation::ElementFromHandle` client consumes that path while
all MSAA/default IDs remain untouched. Surface teardown first makes callbacks
unavailable, removes the HWND provider map, disconnects UIA, and releases the
owner reference before TSF, core, or HWND storage can disappear. Tests cover
allocation rollback, repeated detach, retained ranges, stale generations,
live geometry, and discovery without showing or activating a window.

## WUIA-4: Terminal integration and truthful ranges

- [x] Add the synchronized copied terminal-document seam and explicit
  accessibility generation without adding full-history work to render/input.
- [x] Return truthful document, visible, selection, caret, point, child, and
  annotation results through Text/Text2.
- [x] Validate selection and viewport actions against current terminal state.
- [x] Handle alternate screen, resize/reflow, scrollback pruning, hidden,
  minimized, focused, and scrolled-history cases.
- [x] Add cached-query and renderer-wakeup latency regressions.
- [x] Pass focused integration and broad Win32 tests and commit.

Implemented on 2026-07-12. Core owns a monotonic accessibility generation
whose no-client path is one atomic increment per relevant terminal, selection,
viewport, config, or geometry mutation. On a cache miss, capture samples scalar
state atomically and copies at most one independently owned page per demand-lock
section. Text/grapheme walking and UTF indexing run unlocked, compressed history
stays compressed, mutations abort the attempt, and only one provider retry is
allowed. The completed DTO retains no page, pin, style, image, or Zig owner
pointer.

Text/Text2 now reports the active screen and scrollback, hard-break-aware caret
and selection ranges, physical visible rows, blank-row point provenance,
single selection, live focus/offscreen state, and current physical screen
geometry. Range actions map back to copied screen points, revalidate generation
under the renderer demand lock, and never activate or focus native UI. Cached
queries avoid rebuilding; a compressed 4,096-line page-clone plus UTF-16
regression must complete under 100 ms using the faster of two runs, and the
existing end-to-end renderer wakeup gate remains in the suite.

## WUIA-5: Regression and parity completion

- [x] Audit every provider/range method, success criterion, non-goal, COM
  ownership edge, latency boundary, and native test non-interference rule.
- [x] Run targeted UIA/Win32 tests, native and compatibility builds, formatting,
  diff/process audits, and the complete test suite.
- [x] Mark specs verified and check only the UI Automation Text/Text2 parity
  item; leave event/live-output and manual certification items unchecked.
- [x] Commit locally; do not push.

Completed on 2026-07-12. Focused UIA, hidden native discovery, broad Win32
Surface and Tab, and fixture-teardown regressions pass, as do `zig build`,
`zig build -Dapp-runtime=none`, `zig build test -Dapp-runtime=none`, and the
complete native `zig build test --summary all` suite (50/50 build steps, 3,165
tests passed, 55 skipped). Zig formatting, diff, status, and process audits are
clean. Native fixtures use only hidden/offscreen, no-activate windows and do
not activate the foreground window, inject input, move the cursor, or launch
the application. No test Ghostty process remains.
