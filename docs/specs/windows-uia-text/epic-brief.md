<!-- status: implemented and verified (2026-07-12) -->
<!-- epic-slug: windows-uia-text -->
# Epic Brief: Windows UI Automation Text Providers

## Problem

The Win32 terminal renderer is annotated through legacy MSAA properties, but
its HWND does not answer `WM_GETOBJECT` with a UI Automation provider. Narrator
and other UIA clients can discover a named pane but cannot read terminal text,
navigate ranges, find the caret or selection, hit-test a point, or obtain
truthful visible geometry.

## Goals

- Expose one COM-safe `IRawElementProviderSimple` implementing UI Automation
  `Text` and `Text2` for every live renderer HWND.
- Present the active terminal screen, including retained scrollback, as an
  immutable UTF-16 document with soft wraps unwrapped and hard line endings
  represented consistently.
- Preserve an owned mapping from UTF-16 endpoints to copied terminal row/cell
  coordinates so ranges, selection, scrolling, hit testing, and physical
  screen rectangles agree with the exact document snapshot.
- Implement the complete `ITextProvider`, `ITextProvider2`, and
  `ITextRangeProvider` contracts, including document, visible, selection,
  caret, character, word, line, page, and document behavior.
- Keep retained providers and ranges memory-safe after Surface or HWND teardown
  without retaining terminal pages, pins, renderer locks, or a raw Surface.
- Build snapshots lazily and cache them by generation so an inactive provider
  adds no hot render-path work and UIA reads do not recreate typing latency.
- Verify pure range semantics and hidden, offscreen, nonactivating native COM
  behavior without manipulating the foreground desktop.

## Non-Goals

- Publishing text-changed, selection-changed, caret/focus, or live-output
  announcements. Those remain the next distinct accessibility parity item.
- Exposing the child shell's edit buffer as a local editable-value provider;
  Ghostty owns a terminal document, not the remote process's command model.
- Styled-text attributes that cannot be reported truthfully from the copied
  snapshot, embedded image/hyperlink children, annotations, or multi-selection.
- Reusing TSF's bounded composition/reconversion document as terminal content.
- Manual certification with every screen reader. That remains in the Windows
  manual assistive-technology matrix after provider and event work is complete.
- Foreground-window manipulation, focus theft, cursor movement, injected input,
  desktop automation, or launching an interactive Ghostty window in tests.

## Locked Decisions

| Concern | Decision |
|---|---|
| Provider boundary | The renderer HWND handles only `UiaRootObjectId`; other `WM_GETOBJECT` requests retain default/MSAA behavior. |
| UIA identity | One refcounted object supplies `IRawElementProviderSimple`, `ITextProvider`, and `ITextProvider2` with canonical `IUnknown` identity. |
| Document | The active screen plus retained scrollback, encoded as well-formed UTF-16; soft wraps are unwrapped and hard breaks are CRLF. |
| Snapshot | A generation-stamped, immutable allocation owns text, logical/physical boundaries, endpoint mappings, selection, caret, viewport, and copied geometry. |
| Terminal ownership | Snapshots never retain `PageList.Pin`, page/cell pointers, renderer locks, or Surface pointers. |
| Index units | All public offsets count UTF-16 code units; movement and truncation never split a surrogate pair or grapheme cluster. |
| Selection | Report `SupportedTextSelection_Single`; `GetSelection` returns the terminal selection or a degenerate caret, and `Select` validates the snapshot generation before updating terminal selection. |
| Retained ranges | Read-only operations remain coherent against their owned snapshot; live actions reject detached or stale generations rather than targeting unrelated reflowed content. |
| Geometry | Rectangle arrays contain visible, clipped physical-screen-pixel row segments; hidden/minimized renderers return no visible geometry. |
| Performance | Snapshot construction is demand-driven, cached, and split into a short synchronized copy phase plus an unlocked UTF-16/index phase. |
| Teardown | Surface detach clears the provider owner/HWND, disconnects UIA, then releases its reference before native/core destruction. |
| Events | Provider dirty/generation seams may be established, but raising UIA events is reserved for the next parity epic. |
| Tests | Pure model/COM tests plus offscreen `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE` fixtures, using `SW_SHOWNA` only where native visibility semantics require it. |

## Success Criteria

- `WM_GETOBJECT(UiaRootObjectId)` returns a server-side provider whose host
  provider, control type, identity, name, focus, enabled, offscreen, and native
  HWND properties are truthful.
- Text/Text2 clients can query the complete document, visible range, selection,
  caret, point hit, text, children, attributes, searches, comparisons,
  movements, and bounding rectangles with correct COM ownership.
- ASCII, non-BMP characters, combining sequences, wide glyphs, authored spaces,
  soft wraps, hard breaks, rectangular selection, reflow, and pruning do not
  create malformed UTF-16 or mismatched range geometry.
- Selection and scrolling actions operate only on a live matching generation;
  detached and stale ranges fail safely without touching a later Surface.
- Provider/range references can outlive HWND destruction, and teardown cannot
  call a detached Surface or leak a provider.
- With no UIA query, ordinary typing/rendering performs no full-history
  formatting. Snapshot contention or repeat-query cost high enough to recreate
  visible typing latency is a release-blocking failure.
- Focused tests, native and compatibility builds, formatting checks, and the
  complete suite pass before the Text/Text2 parity item is checked.

## Red-Team Review

- **Likely failure:** a long-lived range silently changes meaning after terminal
  reflow or scrollback pruning. **Defense:** ranges own immutable snapshots;
  cross-snapshot operations and stale live actions are rejected.
- **Likely failure:** UTF-8 byte-to-cell maps are mistaken for UTF-16 offsets.
  **Defense:** conversion creates explicit code-unit/grapheme spans and tests
  non-BMP, combining, variation-selector, and wide-cell cases.
- **Likely failure:** full-history formatting under the renderer mutex delays
  keystrokes. **Defense:** lazy generation caching, two-phase construction, and
  a focused repeated-query/renderer-wakeup latency gate.
- **Hidden assumption:** the formatter's byte-to-pin map contains enough
  information to reconstruct authored whitespace, hard breaks, visual rows,
  and wide-cell geometry. This must be proven by the snapshot ticket before the
  provider is integrated.
- **Kill criterion:** stop and redesign the snapshot seam if it cannot produce
  an atomic copied map without retaining terminal memory, holding renderer locks
  during UIA calls, or adding work to the no-client render path.
