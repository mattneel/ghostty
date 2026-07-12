<!-- status: implemented and verified (2026-07-12) -->
<!-- epic-slug: windows-search-scrollbar -->
# Epic Brief: Native Windows Search and Scrollbars

## Problem

The native Windows runtime renders and accepts input, but it discards
scrollbar/search-result notifications and reports the search UI actions as
unsupported. Windows users therefore cannot open or operate Ghostty's find UI,
cannot see match progress, and cannot use a visual scrollbar for terminal
history.

The current split leaf also has no stable UI-chrome boundary around its D3D11
renderer. Adding controls directly to the tab would make ownership, focus,
layout, teardown, and future overlay/accessibility work increasingly fragile.

## Who Is Affected

- Windows users searching terminal history, including selection-based search.
- Mouse users who rely on a visible, draggable history position.
- Keyboard users who expect find, next/previous match, and Escape behavior.
- High-DPI, split-pane, and multi-tab users who need independent per-surface UI.
- Later Windows parity work for overlays and accessible surface hierarchy.

## Goals

- Provide a native per-surface find overlay with a Unicode input field, match
  count, previous/next controls, close behavior, and four-corner placement.
- Match Ghostty's established search lifecycle, focus, preserved-query,
  selection-seeded search, debounce, navigation, and asynchronous result rules.
- Provide a native per-surface vertical scrollbar synchronized in terminal-row
  units and capable of line, page, endpoint, and thumb navigation.
- Honor `scrollbar=system|never`, native theme/metrics, per-monitor DPI, config
  reload, splits, tabs, zoom, hide/minimize/restore, and teardown.
- Introduce one stable surface-host boundary without changing the renderer HWND,
  D3D11 swap chain, terminal grid semantics, or core search implementation.
- Cover behavior with pure model tests and offscreen native HWND regressions.

## Non-Goals

- Replacing Ghostty's search engine, match ordering, highlighting, or bindings.
- Regular-expression/case-sensitivity controls not offered by current Ghostty UI.
- A Windows-wide find pasteboard; Windows has no equivalent system contract.
- Restyling all native controls or implementing application-wide dark mode.
- Command palette, key-sequence, child-exited, read-only, or tab-overview UI.
- Completing the final UI Automation hierarchy, which remains a later parity item.

## Product Decisions

- Search and scrollbar state are independent for every split surface.
- The search overlay starts top-right and may be dragged to any corner.
- Reopening an empty `start_search` preserves and reruns the prior query; a
  nonempty needle replaces it. Opening always focuses and selects the field.
- Empty and three-plus-character queries dispatch immediately; one- and
  two-character queries use the established 300 ms debounce.
- Enter navigates next, Shift+Enter previous, and Escape/close ends search and
  restores terminal focus. Counts display the zero-based core index as `+ 1`.
- The scrollbar overlays the renderer so history appearing never changes the
  terminal's columns. It is hidden when disabled or no history is scrollable.
- Native controls use current system fonts, metrics, theme, and high-contrast
  behavior at the surface's effective DPI.

## Success Criteria

- All five currently missing search/scrollbar apprt actions are handled with
  accurate per-surface targeting and no duplicate query or scroll feedback.
- Search remains correct through reopen, seeded search, rapid edits, async
  totals, next/previous wrap, tab/split focus changes, and close.
- Scrollbar top/bottom and ordinary positions are exact; ranges beyond Win32's
  signed 32-bit limit scale safely and preserve endpoints.
- Internal focus movement between renderer and chrome does not deactivate the
  surface, while leaving the surface does.
- Existing renderer visibility/frame-pacing, split ownership, and terminal
  typing latency remain unchanged.
- Focused model/native tests, production build, compatibility build, and full
  Zig suite pass before the parity item is checked.

## Constraints

- Keep the runtime and controls in Zig using native Win32 APIs; no C shim or
  second UI framework.
- Preserve `Surface.hwnd` as the renderer HWND and all existing D3D11 contracts.
- All HWND, model, focus, and control mutations remain on the UI thread.
- Preserve the existing uncommitted tab-DPI work and do not commit without a
  fresh explicit request.

## Definitions

- **Surface host**: child HWND that owns one split leaf's renderer and UI chrome.
- **Renderer HWND**: existing `GhosttySurface` window used by D3D11 and input.
- **Chrome**: native search, scrollbar, and non-renderer overlay controls.
- **Internal focus transition**: focus moving between descendants of one host.

## Red-Team Lock Review

- Principal failures are stealing terminal focus, double-dispatching edits,
  feeding programmatic scroll updates back into core, truncating large history,
  or destroying controls after their surface.
- Hidden assumption: native child controls compose above the D3D11 swap chain;
  offscreen native tests and executable smoke are required to validate it.
- Stop if keeping `Surface.hwnd` stable becomes impossible; do not move the swap
  chain to a new HWND merely to simplify chrome layout.
