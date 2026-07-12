<!-- status: implemented and verified (2026-07-12) -->
# Technical Plan: Native Windows Tab State and Overview

## Architecture

The implementation remains native Zig/Win32 and follows the existing
App → Window → Tab → Surface ownership graph. Pure models own and transform
state; native components own HWND/GDI/timer resources; App performs exact action
routing; Window coordinates presentation consumers and modeless popup exclusion.

No public ABI changes are required. The only shared-core change is completing
the already parsed OSC 9;3 stream dispatch through the existing
`apprt.action.set_tab_title` path.

## New Modules

### `TitleState.zig`

Pure allocator-backed Surface title state.

- owns raw terminal/config UTF-8 title;
- owns optional frontend surface override;
- transactional `setRaw` and `setOverride` operations;
- blank override clears, without trimming nonblank values;
- `raw()` for terminal reports and `effective()` for native UI;
- replacement/clear/deinit are idempotent and leak-free;
- tests cover borrowed-buffer poisoning, empty/whitespace, replacement failure,
  precedence, and repeated teardown.

Tab stores its own optional allocator-owned override and exposes a unified
`effectiveTitle()` that chooses tab override → active Surface effective title →
`Ghostty`, then applies the existing zoom decoration exactly once.

### `TitleEditor.zig`

Window-owned modeless native popup.

- target union contains only `{ surface: usize }` or `{ tab: usize }`;
- owns copied initial/edit text; never stores a Surface/Tab pointer;
- Unicode EDIT plus STATIC prompt, OK, and Cancel controls;
- dedicated registered native class or an established safe popup class pattern;
- `WS_EX_TOOLWINDOW | WS_EX_CONTROLPARENT`, owned by the Window;
- system message font, system colors, DPI-scaled metrics, tab navigation,
  Enter/Escape, and accessible real labels;
- callbacks receive target/value, re-resolve exact identity in Window, and treat
  the callback as final if it can destroy or retarget UI;
- dismiss modes distinguish commit, cancel, owner-hidden, and teardown so focus
  restoration occurs only when safe;
- hidden tests cover both target modes, Unicode, empty/whitespace, validation,
  stale target, keyboard commands via direct window messages, 96/192 DPI,
  owner hide, partial initialization, callback-time destruction, and deinit.

### `ProgressModel.zig`

Pure value model mapping `terminal.osc.Command.ProgressReport` to native state.

- state: hidden, determinate normal/error/paused, or marquee normal/error;
- position retained for pause-without-value and otherwise clamped 0–100;
- remove/reset and configuration-disabled transitions clear state;
- change generation supports stale timer suppression without wall-clock tests;
- optional short summary for overview detail;
- exhaustive transition-table tests, including nil values and clamp boundaries.

### `ProgressOverlay.zig`

Surface-owned wrapper around `msctls_progress32`.

- hidden child `PROGRESS_CLASSW` control created transactionally;
- uses `PBM_SETRANGE32`, `PBM_SETPOS`, `PBM_SETSTATE`, and
  `PBM_SETMARQUEE`/`PBS_MARQUEE` as appropriate;
- owns an idempotent UI-thread 15-second timer/generation and cancels it before
  callback/state/host teardown;
- thin top layout, clamped to Surface host and excluding right scrollbar inset;
- does not reserve renderer/grid space;
- settings/DPI refresh reapplies native state and metrics without leaking fonts
  or handles;
- hidden tests cover every state transition, repeated updates, expiry generation,
  disabled config, two independent components, hide/restore, tiny panes,
  invalid parent/unwind, callback-time deinit, and repeated teardown.

### `TabOverviewModel.zig`

Pure copied snapshot/filter/selection model.

- entry: exact Tab address, owned effective title, owned optional location and
  status detail, original order, active flag;
- rebuild is transactional and preserves exact selected address where possible;
- filtering matches Unicode-aware title/location text and produces an index view
  without sorting or mutating base order;
- active entry is default selection, otherwise first filtered entry;
- empty results expose deterministic empty state;
- no borrowed Window/Tab/Surface pointer survives snapshot construction;
- tests cover order, duplicates, Unicode, empty strings, location matches,
  selection preservation, reorder/removal, allocation failures, and deinit.

### `TabOverview.zig`

Window-owned native modeless overview popup.

- Unicode EDIT, SysListView32, STATIC empty/help text, and BUTTON controls for
  New Tab, Close Tab, and Close;
- owned tool-window popup, system font/colors, Explorer/common-controls theme
  where already used by project conventions, DPI-scaled bounded layout;
- ListView columns `Title` and `Location`; active status is expressed in text or
  state image in addition to selection/color;
- rows carry exact address through model lookup, never a raw object pointer;
- callbacks: filter changed, activate exact, create from current context, queue
  exact close, dismiss/focus restore, and layout/owner state;
- keyboard: Escape closes, Enter activates, Delete/Ctrl+W closes selected,
  Ctrl+T creates, arrows navigate, Tab traverses native controls;
- refresh is idempotent and preserves exact selection/filter when possible;
- hidden tests cover populate/filter/selection, Unicode, double-click/direct
  command dispatch, stale exact target, reorder, empty results, popup exclusion,
  owner hide/minimize, 96/192 DPI, settings, partial init, callback-time
  teardown, and repeated deinit.

## Existing File Changes

### `src/terminal/stream.zig`

- Move `conemu_change_tab_title` out of the unimplemented group.
- Append a distinct internal stream `tab_title` action, copy it through a fixed
  app-thread Surface message, then emit the existing apprt `.set_tab_title`
  action for the exact Surface. This keeps terminal window-title state and title
  reports independent and leaves the public apprt ABI unchanged.
- Preserve empty-title reset and add focused stream tests proving exact command
  dispatch; do not add a Windows-specific conditional.

### `src/apprt/win32/Surface.zig`

- Replace/adapt `title_text` ownership with `TitleState` while retaining the
  external raw `getTitle()` contract.
- Add surface override APIs used only by the title editor.
- Add a `ProgressOverlay` field initialized/unwound/deinitialized at the Surface
  host boundary and a `setProgressReport` entry point.
- Use effective title for native presentation/clipboard consumers.
- Integrate progress layout, configuration gating, DPI/settings, ancestor
  visibility, timer cancellation, and status/search/key/scrollbar coexistence.

### `src/apprt/win32/Tab.zig`

- Own optional tab override and free it before Window/allocator ownership ends.
- Implement transactional set/clear and effective-title precedence.
- Notify Window on override and active-split changes.
- Expose only exact-address lookup-friendly helpers; no external pointer caching.

### `src/apprt/win32/Window.zig`

- Own `TitleEditor` and `TabOverview`, initialize/teardown with command palette.
- Centralize effective title allocation/update for native tab items, window
  caption, command palette, and overview.
- Add exact Tab/Surface address resolution, title-edit commit, overview snapshot,
  activation/create/queued-close, and idempotent visible refresh helpers.
- Make command palette, overview, and title editor mutually exclusive.
- Refresh at tab/split/title/pwd/progress/config/DPI/settings lifecycle seams.
- Dismiss Window popups on hide/minimize without focus restoration.

### `src/apprt/win32/App.zig`

- Route `.set_title`, `.set_tab_title`, `.prompt_title`, `.progress_report`, and
  `.toggle_tab_overview` only through explicit `.surface` target switches.
- Remove implemented actions from unsupported/discarded buckets and update
  command-palette support policy.
- Change copy-title-to-clipboard to exact Surface effective title.
- App/stale targets return false and mutate nothing.

### `src/apprt/win32.zig` and native registration

- Export new pure/native modules.
- Register/unregister any dedicated popup class through existing process/app
  native lifetime, with balanced failure unwind.
- Initialize only common-control classes that are actually consumed.

### `PARITY.md` and this spec chain

- Check only `Tab titles, progress state and tab overview` after every gate.
- Leave separate taskbar progress and accessibility hierarchy items unchecked.
- Record actual commands/results and any failures before marking implemented.

## Effective Title API Contract

| API | Ownership | Empty behavior | Consumer |
|---|---|---|---|
| `Surface.setTitle(raw)` | copied by Surface | valid empty raw title | core terminal/config updates |
| `Surface.setTitleOverride(value?)` | copied by Surface | null/blank clears override | surface prompt |
| `Surface.getTitle()` | borrowed from Surface state | raw value or null per existing contract | terminal title report |
| `Surface.effectiveTitle()` | borrowed from Surface state | falls through to raw/default at caller | native presentation |
| `Tab.setTitleOverride(value?)` | copied by Tab | null/empty clears; whitespace retained | set/OSC/tab prompt |
| `Tab.effectiveTitle()` | borrowed/temporary presentation helper | falls through active Surface/default | tab/window/overview |

Every replacement allocates before freeing prior storage. Any temporary zoom
decoration is allocated only at the final UTF-16 presentation boundary and is
not stored as title state.

## Progress Mapping

| Report | Model | Native messages | Visible |
|---|---|---|---|
| remove | hidden/cleared | stop marquee, hide | no |
| set(N) | determinate normal N | normal state, position N | yes |
| set(null) | marquee normal | normal state, marquee on | yes |
| error(N) | determinate error N | error state, position N | yes |
| error(null) | marquee error | error state, marquee on | yes |
| indeterminate | marquee normal | normal state, marquee on | yes |
| pause(N) | determinate paused N | marquee off, paused state, position N | yes |
| pause(null) | determinate paused previous position | marquee off, paused state | yes |

Native ordering must stop marquee before applying a determinate position and set
the state after any style recreation. Values are clamped even if parser behavior
already constrains them.

## Overview Snapshot and Callback Safety

```text
Window ordered Tabs
        |
        v  copy exact address + effective text/detail
TabOverviewModel base entries ---- filter indices ----> ListView rows
        ^                                      |
        | rebuild/re-resolve                   v
Window exact lookup <---- selected exact address ---- native callback
```

- Filtered row indices are presentation-only.
- Activation/close always recovers the exact address from the model, then asks
  Window to resolve it against live ownership.
- Destructive queue dispatch is final; component code performs no reads after.
- Visible refresh builds a replacement model before swapping it in.

## Layout and Accessibility

- All visible strings live in native Unicode controls and use system message
  fonts/colors; progress state must not be conveyed by color alone when exposed
  in overview/status text.
- DPI helpers use the owner/Surface DPI and integer mul/div conventions already
  established by the Win32 runtime.
- Progress sits inside Surface chrome without changing renderer bounds.
- Modeless Window popups clamp to owner work area and remain owned tool windows.
- Hidden tests may send messages directly but may not call foreground-window
  APIs, move the cursor, inject global input, or show a Ghostty app window.

## Verification Strategy

1. Pure unit tests for all ownership, precedence, transition, filtering, and
   allocation-failure behavior.
2. Hidden offscreen native tests for control creation, messages, geometry,
   fonts/colors, DPI/settings, timers, focus policy, callbacks, and teardown.
3. Exact App/Window/Tab/Surface integration tests for all action target modes,
   split/tab locality, live mutation, popup exclusion, and stale identities.
4. Focused stream/title/progress/overview/tab/window/split/input tests.
5. `zig fmt --check`, `git diff --check`, `zig build`, runtime-none build, and
   full `zig build test` while auditing that no Ghostty process or visible test
   window remains.

## Rollback Boundaries

- Pure models/shared OSC dispatch can be reverted independently before native
  integration.
- Title editor, progress overlay, and overview native components remain
  standalone until their integration tickets.
- Integration commits must not leave partially initialized Window/Surface fields;
  field/init/unwind/deinit changes form one atomic ticket each.
- Parity stays unchecked until the final full gate.
