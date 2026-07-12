# Windows Tab Container

Status: implemented and verified (2026-07-12)

## Problem

The native Win32 runtime currently treats every terminal surface as a separate
top-level window. Consequently `new_tab` opens another window and the
`goto_tab`, `move_tab`, and multi-tab close actions are unsupported. This is a
functional parity gap with the GTK and macOS runtimes and prevents later split,
tab-title, overview, and accessibility work from having the right ownership
model.

## Outcome

The native runtime will have an explicit `Window -> Tab -> Surface` hierarchy:

- `App` owns top-level `Window` objects.
- A `Window` owns an ordered collection of stable `Tab` objects and one active
  tab.
- A `Tab` initially owns one terminal `Surface`; its API leaves room for the
  split tree that will be added in the next parity epic.
- A terminal `Surface` owns a child HWND and its existing input, clipboard,
  core-surface, renderer, and D3D11 swap-chain state.
- A standard Win32 tab control presents the tab list and supports mouse
  selection and drag reordering without taking keyboard focus from the active
  terminal.

## Users and jobs

- Keyboard users can create, select, cycle, move, and close tabs with the same
  bindings and edge-case behavior as GTK.
- Mouse users can select and reorder tabs directly.
- A single terminal remains uncluttered when `window-show-tab-bar=auto`.
- The renderer only considers the active, visible surface unobscured.
- Later Windows features can address a real window/tab hierarchy instead of
  retrofitting one around top-level surface HWNDs.

## Scope

In scope:

- Parent-window and child-surface ownership.
- Stable ordered tab model with insertion, selection, cyclic navigation,
  cyclic movement, and close-set calculations.
- `new_window`, `new_tab`, `close_window`, all `close_tab` modes,
  `goto_tab`, and `move_tab`.
- Native tab control, labels, mouse selection, and drag reordering.
- `window-new-tab-position` and `window-show-tab-bar` on Windows.
- Correct activation, focus, visibility/occlusion, resizing, DPI propagation,
  window title, fullscreen/maximize/floating, and last-tab teardown.
- Unit tests for the platform-independent ordering model and native Win32
  regression coverage suitable for CI.

Out of scope:

- Split panes (the following parity epic).
- Tab overview, progress indicators, custom tab chrome, close buttons, pinned
  tabs, and search/command-palette UI.
- TSF and UI Automation providers beyond using an accessible system tab
  control.
- Persisted window/tab restoration.

## Product decisions

- Match the established GTK behavior where the shared action declaration is
  ambiguous: explicit numeric `goto_tab` values are user-facing and 1-based,
  values beyond the end select the last tab, previous/next wrap, and movement
  wraps.
- `new_tab` targets the selected surface's containing window; an app-targeted
  `new_tab` creates a new window because there is no containing window.
- New tabs inherit font size from the source surface when configured.
- `window-new-tab-position=current` inserts after the source/active tab;
  `end` appends.
- The active tab's title is the top-level window title; inactive title changes
  update only their tab label.
- Closing a top-level window confirms once for the aggregate window and then
  tears down every tab. Closing individual tabs retains per-surface
  confirmation behavior.
- The native system tab control is the initial Windows UI. It gives correct
  native hit testing, theme behavior, keyboard-independent mouse access, and a
  sound base for the dedicated accessibility epic.

## Acceptance criteria

- One top-level HWND can contain two or more independently running terminal
  surfaces, exactly one of which is visible and renderer-visible.
- All tab actions above match the locked core flows and preserve stable surface
  identity through reorder operations.
- Mouse selection and drag reorder update the same model used by key bindings.
- Hiding, minimizing, switching, and restoring a window cannot strand a paced
  renderer or reveal a stale inactive surface.
- Closing the last tab closes its window; closing the last window exits the
  application through the existing quit path.
- Focus returns to the active terminal after tab interactions.
- Focused unit tests, a native Win32 integration test, `zig fmt`, the native
  build, and the relevant Zig tests pass.

## Guardrails

- No C helper layer: the Win32 runtime remains Zig and uses the project's
  existing translated SDK bindings.
- D3D11 remains the production renderer; tabs do not introduce OpenGL.
- No ownership by HWND user data after the owning Zig allocation is freed.
- No direct renderer calls from the UI thread beyond the existing surface
  callback/wakeup interfaces.
- No commits, issues, or pull requests as part of this work.
