<!-- status: implemented and verified (2026-07-12) -->
<!-- epic-slug: windows-split-panes -->
# Epic Brief: Native Windows Split Panes

## Problem

The native Windows runtime can now group terminal surfaces into real windows
and tabs, but every tab still contains exactly one terminal. Split-related
bindings return unsupported, so Windows users cannot build or operate the pane
layouts available in Ghostty on macOS and GTK.

## Who Is Affected

- Windows users who organize concurrent shells within one tab.
- Keyboard-driven users who depend on directional navigation and resize
  bindings.
- Mouse users who expect draggable native-feeling dividers and click-to-focus.
- Later Windows parity work that needs a real pane hierarchy for search,
  overlays, accessibility, and tab summaries.

## Goals

- Support arbitrary nested horizontal and vertical splits in every tab.
- Implement new-split, wrapped sequential and spatial navigation, keyboard and
  mouse resizing, equalization, zoom/unzoom, pane presentation, and pane close.
- Match established Ghostty behavior for focus selection, close successor,
  working-directory/font inheritance, zoom preservation, and resize units.
- Honor split divider color, inactive-pane opacity/fill, and
  focus-follows-mouse configuration on Windows.
- Preserve independent D3D11 rendering, input, clipboard, process ownership,
  and titles for every pane.
- Keep hidden tabs, zoom-hidden panes, minimized windows, and zero-sized panes
  renderer-occluded without reintroducing frame-pacer hangs.

## Non-Goals

- Dragging panes between tabs/windows or drop-zone rearrangement.
- Undo/redo history for structural split changes.
- Search, scrollbars, child-exited/read-only overlays, or command-palette UI.
- UI Automation providers and the final accessible split-control hierarchy.
- Persisting/restoring split layouts across launches.

## Product Decisions

- A new pane divides the targeted pane equally and becomes focused.
- All four creation directions are supported: left, right, up, and down.
- Previous/next and spatial navigation use Ghostty's existing wrapped split-tree
  semantics, including wrapping at the outer edge.
- Keyboard resize amounts remain pixel values relative to the full tab content
  area and ratios clamp safely at the edges.
- Mouse dividers support continuous resizing with the appropriate resize
  cursor; double-clicking a divider equalizes the tab.
- Zoom shows the focused pane over the full tab content area. Navigation either
  exits zoom or moves zoom with focus according to `split-preserve-zoom`.
- Closing an individual pane prefers the previous pane, or the next pane when
  closing the first. Closing the final pane closes the tab. Closing a tab still
  closes every pane in that tab rather than only its active pane.
- A tab and top-level window display the active pane's title.

## Success Criteria

- Nested layouts remain stable through creation, focus changes, resize,
  equalize, zoom, tab switching, DPI changes, minimize/restore, and pane close.
- Exactly the structurally visible panes in the selected tab are shown and
  renderer-visible.
- Pane identity and running processes survive immutable tree replacements.
- Split actions return accurate performability so unused bindings can reach the
  terminal.
- Focused model/layout/native tests, production and compatibility builds, and
  the full Zig suite pass.

## Constraints

- Reuse Ghostty's shared split-tree semantics; do not create a Windows-only
  algorithm.
- Keep the native runtime in Zig and the production renderer on D3D11.
- Preserve the current dirty worktree and do not commit without permission.
- Do not require custom C helper code or a second UI framework.

## Definitions

- **Pane**: one terminal surface/child HWND inside a tab's split tree.
- **Split**: an internal tree node that divides a rectangle horizontally or
  vertically.
- **Active pane**: the pane receiving keyboard focus and defining the tab title.
- **Structurally visible**: included by the selected tab's current non-zoomed or
  zoomed layout, independent of parent-window minimization.

## Red-Team Lock Review

- Failure scenarios: immutable replacement frees a live surface; a hidden pane
  remains renderer-visible; tab close removes only one pane; divider rounding
  creates overlap/gaps; a dim overlay captures input.
- Hidden assumption: multiple visible child-HWND D3D11 swap chains remain
  independent when laid out as siblings.
- Stop condition: if the shared tree cannot own stable Win32 surfaces through a
  verifiable reference-count contract, stop and introduce an explicit leaf
  owner rather than weakening lifetime safety.
