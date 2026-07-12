# Windows Tab Container: Core Flows

Status: implemented and verified (2026-07-12)

## 1. Start a window

1. Core sends `new_window`.
2. Win32 `App` allocates and initializes a top-level `Window`.
3. `Window` creates its top-level HWND and native tab control.
4. `Window` creates its first `Tab` with a `.window` surface context.
5. The tab creates a child-HWND `Surface`, which initializes its core surface
   and D3D11 renderer.
6. Layout sizes the child to the content rectangle.
7. The window becomes visible and the child receives focus.

Failure rule: partially initialized tabs, HWNDs, core surfaces, and windows are
unwound in reverse ownership order; the app registry never retains them.

## 2. Create a tab

1. Resolve a surface target to its owning window. For an app target without a
   focused surface, use the new-window flow.
2. Allocate a tab and create its surface using `.tab` context.
3. If `window-inherit-font-size` is enabled, copy the source surface font size.
4. Compute insertion index: after source/active for `current`, or length for
   `end`.
5. Insert into the stable model and native control.
6. De-occlude/show/select the new surface; hide/occlude the old surface.
7. Update tab-bar visibility and layout, then focus the new surface.

Failure rule: the previously active tab remains active and usable.

## 3. Select a tab

Inputs are a native tab-control selection, `previous`, `next`, `last`, or an
explicit number.

1. Resolve the destination with GTK-compatible rules:
   previous/next wrap; last selects the final tab; numeric zero is ignored;
   positive numeric values are 1-based and clamp to the final tab.
2. If unchanged, preserve focus and return no change.
3. Mark the old surface renderer-invisible before hiding it.
4. Change the active model/control index.
5. Size and show the destination surface, publish its current size, then mark
   it renderer-visible if the parent is visible and not minimized.
6. Update the top-level title and focus the destination surface.

## 4. Reorder tabs

Keyboard flow:

1. Resolve the target surface's tab.
2. Compute `(index + amount) mod count`; a single tab or zero effective move is
   a no-op.
3. Move the stable tab pointer and corresponding control item.
4. Keep the same tab active and the same terminal focused.

Mouse flow:

1. Begin drag only after left-button down hits a tab item.
2. Capture the mouse and retain the stable dragged-tab pointer.
3. While moving, hit-test the tab under the pointer and reorder through the
   same model operation.
4. Release capture on button up/cancel; keep the dragged tab selected.

## 5. Close tabs

`this`:

1. Confirm if the target surface has an active child process.
2. Remove and destroy that tab.
3. Prefer the same numeric position after removal; otherwise select the new
   last tab.

`other`:

1. Build a stable list of every tab except the target.
2. Confirm each tab that requires it; a declined confirmation leaves that tab
   intact.
3. Keep the target active and destroy accepted tabs.

`right`:

1. Build a stable list strictly to the right of the target at action time.
2. Apply the same per-tab confirmation rule.
3. Keep the target active.

When removal leaves no tabs, destroy the owning window. When no windows remain,
follow the existing non-confirming application quit path.

## 6. Close a window

1. `WM_CLOSE` or `close_window` resolves the owning `Window`.
2. If any core surface needs confirmation, show one aggregate confirmation.
3. On acceptance, remove the window from `App`, then destroy all tabs and
   child surfaces, the tab control, and the top-level HWND.
4. If it was the final window, quit the message loop.

## 7. Resize, DPI, visibility, and focus

- Top-level `WM_SIZE` computes the tab bar and active content rectangles and
  moves the controls. A minimized window marks all surfaces renderer-invisible.
- Top-level `WM_SHOWWINDOW` propagates effective visibility only to the active
  surface.
- Top-level `WM_DPICHANGED` applies the suggested outer rectangle, updates the
  tab font/layout via the system control, and sends content-scale callbacks to
  every surface.
- Child `WM_SIZE` sends terminal cell/grid size changes only for the surface
  being resized.
- Top-level activation is reported once to core; terminal focus is reported by
  the active child HWND.
- Clicking the tab control never leaves keyboard focus there after selection or
  drag.

## 8. Configuration reload

- `window-show-tab-bar` is reapplied to every window immediately.
- Active titles and all tab labels remain synchronized.
- Existing surface configuration propagation remains owned by core/App.
- Changes to `window-new-tab-position` affect subsequent insertions only.

## Required edge cases

- One-tab previous/next/move are no-ops.
- Large positive and negative move amounts wrap correctly.
- Closing the active first, middle, and last tabs chooses a valid successor.
- Reordering preserves surface pointer identity and active identity.
- An inactive renderer remains occluded during parent restore.
- A tab destroyed while a queued asynchronous close message exists is ignored
  safely by address lookup.
- Window teardown cannot recursively double-destroy a tab from `WM_NCDESTROY`.
