# Windows Tab Container: Technical Plan

Status: implemented and verified (2026-07-12)

## Architecture

```text
Win32 App
  ArrayList(*Window)
      |
      +-- top-level HWND (GhosttyWindow)
      +-- SysTabControl32
      +-- ArrayList(*Tab), active index
              |
              +-- *Surface
                    +-- child HWND (GhosttySurface)
                    +-- CoreSurface
                    +-- D3D11 swap chain
```

The core `App` continues to own its existing flat core-surface registry. The
hierarchy is strictly an application-runtime concern, matching how GTK wraps
core surfaces without teaching terminal core about tabs.

## New modules

### `src/apprt/win32/TabModel.zig`

A GUI-independent, generic stable-pointer ordering model. It owns no tab
objects. It provides insertion, lookup, active selection, GTK-compatible goto,
cyclic movement, removal/successor behavior, and close-range snapshots. Pure
tests cover every ordering rule without requiring USER32.

### `src/apprt/win32/Tab.zig`

An allocated stable object that owns one `*Surface`. `activeSurface()` is the
only window-facing content API so the next split epic can replace its single
surface with a split tree without changing tab ordering or action routing.

### `src/apprt/win32/Window.zig`

Owns top-level window state that currently lives on `Surface`: HWND, tab
control, ordered tabs, placement/fullscreen/floating state, size limits,
effective visibility, title routing, layout, and top-level messages. It also
owns tab-control synchronization and drag tracking.

## Modified modules

### `App.zig`

- Replace `surfaces` with `windows` as the runtime ownership registry.
- Register distinct top-level and child window classes.
- Resolve surfaces to windows by scanning tabs; action volume is low and this
  avoids fragile backpointer ownership during teardown.
- Route new/close/goto/move/window-state actions through `Window`.
- Keep a safe surface-address lookup for queued close requests.

### `Surface.zig`

- Create `WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | WS_CLIPCHILDREN` under a
  supplied parent window/content rectangle.
- Retain terminal input, clipboard, renderer, title storage, cursor, and child
  message handling.
- Delegate top-level title/size/fullscreen/maximize/visibility/floating calls to
  its owning `Window`.
- Remove top-level-only message handling and placement state.

### Native/build integration

- Add `commctrl.h` to the existing Windows C import.
- Link `comctl32` for the native runtime.
- Initialize tab common controls before creating a window.
- Export both Win32 classes through `native.zig` constants.
- Update configuration documentation to state Windows support.

## Native tab control

- Use `WC_TABCONTROLW` with `WS_CHILD | WS_CLIPSIBLINGS | TCS_FOCUSNEVER`.
- Store UTF-16 tab labels in the control only for the duration of insert/update
  messages; the durable UTF-8 title remains on `Surface`.
- Handle `TCN_SELCHANGE` in the parent `WM_NOTIFY` handler.
- Subclass the tab control for drag hit testing and capture. Reordering calls a
  single `Window.moveTabToIndex` path shared with action-based movement.
- `window-show-tab-bar`: always shows; auto shows at count >= 2; never hides.
- Use `TCM_ADJUSTRECT` to calculate the child content rectangle when visible.

## Lifecycle and invariants

- `App` exclusively owns `Window`; `Window` exclusively owns `Tab`; `Tab`
  exclusively owns `Surface`.
- Registries are updated before destructive teardown so reentrant messages see
  an object as absent.
- `GWLP_USERDATA` is cleared before freeing either owning Zig object.
- Exactly one tab is active for every non-empty window.
- Only the active surface may be `renderer_visible=true`.
- Tab moves reorder pointers; they never recreate surfaces or core state.
- Window close owns aggregate confirmation; tab close owns per-surface
  confirmation.

## Error handling

- Initialization uses `errdefer` at every ownership transfer.
- USER32/Common Controls failures return typed Zig errors where creation cannot
  continue and log warnings for recoverable presentation failures.
- Native control/model synchronization changes the model only when the control
  operation can be completed or explicitly rebuilds the control from the model
  on failure.
- A failed new-tab creation leaves the previous active tab visible and focused.

## Testing

1. Pure `TabModel` tests:
   insertion at current/end, previous/next wrap, last/numeric selection,
   positive/negative/large movement, one-tab no-ops, stable identity, successor
   after removal, and close-other/right ranges.
2. Native unit/integration test:
   create a hidden parent with two child surface HWNDs (using the existing WARP
   test strategy where a renderer is needed), select/switch/resize, and assert
   parentage, visibility, model identity, and renderer occlusion transitions.
3. Manual automated GUI smoke:
   launch the native executable, create and cycle tabs, reorder, close each
   mode, and verify focus/input and window teardown.
4. Regression gates:
   targeted tests, `zig fmt`, `zig build`, then relevant/full `zig build test`
   as runtime permits.

## Risk review

- **D3D child swap chains:** DXGI swap chains target child HWNDs, so renderer
  ownership does not change. Resize notifications continue on child `WM_SIZE`.
- **Pacer deadlock:** tab selection uses the same occlusion callback hardened by
  the earlier race fix and makes the destination visible only after sizing.
- **Import cycles:** keep ownership helpers on `Window` and pass opaque parent
  operations through narrow methods if Zig's declaration analysis exposes a
  cycle; do not weaken lifetime invariants.
- **Control/model divergence:** native items are rebuilt from the authoritative
  pointer model after structural failures.
- **Teardown reentrancy:** unregister/remove before destroy, clear userdata, and
  make close operations idempotent.
- **Scope creep:** split trees and custom tab chrome are deliberately separate
  epics; the `Tab.activeSurface()` seam prepares for them without implementing
  them now.

## Rollback boundary

All new behavior is confined to `src/apprt/win32`, Windows C imports/linking,
and one documentation annotation. Reverting this epic does not change terminal
core, renderer APIs, or other application runtimes.
