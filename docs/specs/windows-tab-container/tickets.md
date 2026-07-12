# Windows Tab Container: Implementation Tickets

Status: WTAB-1 through WTAB-4 complete (2026-07-12)

## WTAB-1: Stable tab ordering model

Deliverables:

- Add a GUI-independent stable-pointer tab model.
- Implement insertion, active selection, GTK-compatible goto, cyclic movement,
  removal successor, and close-set calculations.
- Add exhaustive focused Zig tests, including large signed movement amounts and
  stable identity.

Acceptance:

- No USER32 dependency.
- Every ordering/selection rule in `core-flows.md` passes focused tests.

Verification:

- `zig build test -Dtest-filter=TabModel`

Rollback:

- Remove the isolated module and its import.

## WTAB-2: Window/Tab ownership and child surfaces

Deliverables:

- Add `Window.zig` and `Tab.zig`.
- Move top-level HWND state/messages from `Surface` to `Window`.
- Convert terminal surfaces to child HWNDs while preserving input, clipboard,
  D3D11, resize, visibility, and focus behavior.
- Make `App` own/register/unregister windows and both window classes.

Acceptance:

- One visible top-level HWND owns one tab and one terminal child HWND.
- Existing single-window typing/rendering/resize/fullscreen/close behavior
  remains functional.
- Teardown has no stale userdata or double destruction.

Verification:

- Native debug build.
- Existing focused Win32/D3D11 tests.
- Single-window GUI smoke with typing, resize, minimize/restore, fullscreen,
  and close.

Rollback:

- Revert Win32 hierarchy modules and restore flat App/Surface ownership; no
  shared core API rollback is required.

## WTAB-3: Native tab UI and actions

Deliverables:

- Create and lay out a standard tab control.
- Synchronize labels, selection, tab-bar config, and active window title.
- Implement `new_tab`, all `close_tab` modes, `goto_tab`, and `move_tab`.
- Implement mouse selection and drag reordering through the same stable model.
- Preserve terminal focus and renderer occlusion invariants.

Acceptance:

- Keyboard and mouse flows match `core-flows.md`.
- Insertion and tab-bar settings react correctly to config.
- Reorder preserves the exact surface/core objects.
- Closing the last tab/window follows the existing quit path.

Verification:

- Focused model/action tests.
- Automated native GUI smoke covering create, select, wrap, reorder, title,
  close, and focus/input.

Rollback:

- Disable/remove the tab control and action routing while preserving WTAB-2's
  hierarchy only if a native-control defect must be isolated.

## WTAB-4: Hardening and regression gates

Deliverables:

- Add native hidden-window coverage for two child HWNDs and switching/restore.
- Update Windows config support documentation.
- Add or extend native CI smoke coverage where deterministic.
- Format and run native build/tests.

Acceptance:

- Switching/minimizing/restoring cannot leave an inactive renderer visible or
  an active renderer permanently occluded.
- New tests fail against the former one-surface-per-window implementation.
- Build and test gates pass without changing GTK/macOS behavior.

Verification:

- `zig fmt` on changed Zig files.
- Targeted tests.
- `zig build`.
- `zig build test` (or documented unrelated/pre-existing failure if one is
  encountered after focused gates pass).

Rollback:

- Tests and documentation can be reverted independently; production hierarchy
  rollback remains the WTAB-2/WTAB-3 boundary.
