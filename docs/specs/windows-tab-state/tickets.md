<!-- status: implemented and verified (2026-07-12) -->
# Tickets: Native Windows Tab State and Overview

Tickets are intentionally detailed because borrowed title memory, modeless
popup identity, native control lifetime, timers, and destructive tab callbacks
make partial implementations unsafe. Verification remains non-interactive.

## Execution Order

`WTAB-1 → WTAB-2 → WTAB-3 → WTAB-4 → WTAB-5 → WTAB-6 → WTAB-7`

The pure/native components have separate review boundaries, but production
Window/Surface integration remains sequential so every intermediate commit owns
complete initialization and teardown.

---

## WTAB-1: Owned title state and OSC 9;3 dispatch ✅

**Specs**: `epic-brief.md` title goals/definitions, `core-flows.md` Flows 1–2,
`tech-plan.md` `TitleState.zig` and title API contract
**Files**: `src/apprt/win32/TitleState.zig`, `src/apprt/win32.zig`,
`src/terminal/stream.zig`, focused stream tests
**Touch list**: raw/surface title ownership, transactional replacement,
precedence, ConEmu tab-title dispatch/reset, module export
**Dependencies**: none
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Add allocator-owned raw and optional surface-override title state with
   transactional replace/clear/deinit and distinct raw/effective accessors.
2. Preserve intentional whitespace and define blank override clearing exactly as
   the locked API contract.
3. Add allocator-failure, borrowed-buffer, precedence, replacement, and teardown
   unit tests.
4. Dispatch parsed `conemu_change_tab_title` as existing `.set_tab_title`,
   preserving empty reset, and remove it from the unimplemented group.
5. Add focused stream tests for Unicode set and empty reset.
6. Export modules, format, run focused tests, and commit before native use.

**Acceptance criteria**:

- [x] No borrowed title slice survives the action/OSC callback.
- [x] Failed replacement preserves the prior raw/override state.
- [x] Surface override takes precedence without changing raw title reporting.
- [x] Empty override clears; whitespace remains byte-exact.
- [x] OSC 9;3 set/reset uses the shared action pipeline on all runtimes.
- [x] Pure/stream tests pass without leaks.

**Verification**:

- `zig build test -Dtest-filter=TitleState`
- targeted OSC 9;3/stream test filter chosen from implemented test name
- `zig fmt --check src/apprt/win32/TitleState.zig src/terminal/stream.zig src/apprt/win32.zig`
- `git diff --check`

All focused gates passed on 2026-07-12. `TitleState` tests cover borrowed-input
poisoning, raw/override precedence, empty and whitespace semantics,
transactional allocator failures, replacement, idempotent clearing, and
repeated teardown. OSC 9;3 parser/stream tests cover Unicode-capable copied
dispatch, reset, and whitespace-only titles. The internal stream action is
appended without renumbering existing tags, and the termio bridge copies into
the app-thread Surface mailbox before invoking the existing apprt action.

**Rollback**: remove the unintegrated model/export and restore OSC 9;3 to the
unimplemented group.

**Failure journal**:

- The first focused compile rejected a test-local `raw` variable because it
  shadowed the model's `raw()` accessor. Renaming the fixture to `raw_input`
  satisfied the project rule; no model behavior changed.

---

## WTAB-2: Tab override ownership and unified title consumers ✅

**Specs**: `core-flows.md` Flows 1–2/7, `tech-plan.md` existing-file changes
and effective-title API contract
**Files**: `src/apprt/win32/{Surface,Tab,Window,App}.zig`, focused tab/window
tests and reference fixtures
**Touch list**: Surface raw/override integration, Tab override, exact action
routing, tab/window/palette/clipboard titles, active split and lifecycle refresh
**Dependencies**: WTAB-1
**Effort**: medium-large
**Parallel group**: none

**Implementation steps**:

1. Replace/adapt Surface `title_text` with `TitleState`; keep `getTitle()` raw and
   add explicit effective presentation access.
2. Add allocator-owned transactional Tab override and the locked precedence,
   including existing zoom decoration at presentation time.
3. Route `.set_title` and `.set_tab_title` only for exact Surface targets; reject
   app/stale/no-containing-tab targets without mutation.
4. Update native tab items, selected window caption, command-palette tab/split
   rows, and copy-title-to-clipboard to use the correct unified title helper.
5. Refresh consumers on raw/override/active-split/tab move/select/config changes.
6. Update all fixtures and cover allocation failure, split locality, override
   survival, clear/whitespace, raw title report, app rejection, stale targets,
   zoom decoration, and teardown.

**Acceptance criteria**:

- [x] Tab override survives active split changes and remains exact to one Tab.
- [x] Surface override is exact to one Surface and raw title remains reportable.
- [x] Every presentation consumer follows the same precedence.
- [x] App/stale targets return false and never fall back to selected Surface.
- [x] Replacement/unwind/deinit leak no title allocation.
- [x] Existing native tab, window title, and command-palette tests stay green.

**Verification**:

- `zig build test -Dtest-filter="Win32 title"`
- `zig build test -Dtest-filter="Win32 tab"`
- `zig build test -Dtest-filter="Win32 command palette"`
- `zig build test -Dtest-filter="Win32 split"`
- `zig fmt --check` on changed Zig files and `git diff --check`

All gates passed on 2026-07-12. Surface now owns `TitleState`, retains raw title
reporting, and exposes a distinct effective title. Tab owns its override with
transactional replacement and exact empty-reset/whitespace semantics. Native
tab items, the selected window caption, command-palette jump rows, and exact
Surface clipboard copy consume the locked effective-title helpers. Set-title,
set-tab-title, and copy-title app targets are rejected instead of resolving a
focused/default Surface; foreign and closing targets are rejected by the same
tested policy.

The broad hidden `Win32` test sweep, focused Tab ownership/title and command-
palette filters, exact-target policy test, production `zig build`, formatting,
and diff checks passed. TestingAllocator and forced replacement failure cover
owned raw/surface/tab state and final split-tree teardown.

**Rollback**: restore prior raw title storage/consumers and unsupported
`set_tab_title` case while retaining the standalone model/OSC tests.

---

## WTAB-3: Native modeless surface/tab title editor ✅

**Specs**: `core-flows.md` Flow 3/8, `tech-plan.md` `TitleEditor.zig`
**Files**: `src/apprt/win32/TitleEditor.zig`, native registration/export,
standalone hidden tests
**Touch list**: popup class, Unicode label/edit/buttons, exact target value,
commit/cancel callbacks, keyboard/focus policy, DPI/settings, teardown
**Dependencies**: WTAB-2
**Effort**: medium-large
**Parallel group**: none

**Implementation steps**:

1. Build a Window-owned modeless native editor that stores only copied text and
   exact integer Surface/Tab identity.
2. Implement transactional initialization, Unicode text exchange, blank clear,
   whitespace preservation, OK/Cancel, Enter/Escape, native tab navigation,
   and callback-as-final lifetime rules.
3. Apply system message font/colors and clamped 96–300% DPI layout.
4. Implement explicit dismissal reasons for user cancel, owner hide/minimize,
   replacement, and teardown; restore renderer focus only for safe user paths.
5. Add hidden offscreen tests for both target kinds, Unicode, text semantics,
   direct messages, stale target response, owner state, DPI/settings, failure
   unwind, callback-time destruction, and repeated teardown.
6. Export/register the standalone component and run focused gates.

**Acceptance criteria**:

- [x] Editor never retains an object pointer or borrowed input text.
- [x] OK targets only the original exact live identity; stale target is a no-op.
- [x] Cancel/owner hide/teardown never mutate titles or steal foreground focus.
- [x] All controls expose real Unicode text and keyboard navigation.
- [x] Metrics/fonts scale and replace cleanly across DPI/settings changes.
- [x] Partial init and callback-time destruction leave no HWND/font/userdata.

**Verification**:

- `zig build test -Dtest-filter="Win32 title editor"`
- `zig build test -Dtest-filter="Win32 control message font"`
- `zig fmt --check src/apprt/win32/TitleEditor.zig src/apprt/win32.zig`
- `git diff --check`

All gates passed on 2026-07-12. The Window-owned editor stores only an integer
Surface/Tab target, presents native Unicode STATIC/EDIT/BUTTON controls, limits
input explicitly, and passes borrowed stack text to a callback that re-resolves
the exact live target before copying. Empty commits clear the selected
override, whitespace is retained, and stale addresses no-op. Prompt actions are
exact-surface only and are now available through configured command-palette
entries.

Hidden offscreen tests cover surface/tab and stale identities, Unicode, empty
and whitespace values, OK/Enter, Cancel/Escape, owner hide, 96/192 DPI font
replacement, invalid-class unwind, and callback-time component destruction.
The broad hidden `Win32` sweep, command-palette regression, production build,
formatting, and diff checks passed. No test activated a foreground window.

**Rollback**: restore prompt actions to unsupported, remove the complete
Window-owned editor field/class/callback chain, and retain owned title state and
exact set actions.

**Failure journal**:

- The first exact-commit integration fixture intentionally had no native Window
  HWND and exposed that `updateWindowTitle` lacked a null-HWND teardown guard.
  The resulting test-only invalid allocator dereference was fixed by returning
  before title encoding when no HWND exists, matching the existing tab-control
  guard and hardening real teardown callbacks.

---

## WTAB-4: Progress model and native Surface progress overlay ✅

**Specs**: `core-flows.md` Flow 4/8, `tech-plan.md` progress modules/mapping
**Files**: `src/apprt/win32/{ProgressModel,ProgressOverlay}.zig`, exports,
standalone pure/hidden tests
**Touch list**: transition model, clamp/retention, native progress control,
marquee/state messages, 15-second generation timer, layout, teardown
**Dependencies**: WTAB-3 (native component conventions locked)
**Effort**: medium-large
**Parallel group**: none

**Implementation steps**:

1. Implement the exhaustive pure progress transition model and optional overview
   summary with no native dependencies.
2. Add a hidden native progress child with exact message ordering for normal,
   error, paused, determinate, and marquee states.
3. Add an idempotent 15-second UI-thread expiry timer guarded by generation;
   stop it before removal, replacement, or component teardown.
4. Implement top/scrollbar-aware clamped layout without reserving renderer/grid
   space, plus settings/DPI/native-state reapplication.
5. Add pure transition-table tests and hidden tests for every mapping, repeated
   reports, stale expiry, independent Surface instances, disabled/hidden state,
   owner hide/restore, tiny panes, invalid parent, and callback-time teardown.
6. Export the standalone modules and run focused gates.

**Acceptance criteria**:

- [x] Every locked report mapping produces the expected visible/native state.
- [x] Values clamp to 0–100; pause without value retains prior position.
- [x] Remove/config disable and current-generation expiry hide and clear state.
- [x] Stale timer callbacks cannot hide newer state or touch destroyed hosts.
- [x] Renderer bounds/grid dimensions are unchanged.
- [x] Native controls/timers leak no handles or callbacks.

**Verification**:

- `zig build test -Dtest-filter=ProgressModel`
- `zig build test -Dtest-filter="Win32 progress overlay"`
- `zig fmt --check src/apprt/win32/ProgressModel.zig src/apprt/win32/ProgressOverlay.zig src/apprt/win32.zig`
- `git diff --check`

All gates passed on 2026-07-12. `ProgressModel` exhaustively maps hidden,
normal/error determinate, normal/error marquee, and paused states; clamps to
0–100; retains the last determinate position for pause-without-value; exposes
non-color-only summary text; and rejects stale generations. The native wrapper
uses `msctls_progress32`, `PBM_SETSTATE`, position and marquee messages, a
DPI-scaled top layout that excludes the right inset, and a 15-second timer.

Each report receives a distinct native timer ID in addition to its model
generation, preventing an already-queued `WM_TIMER` from an older report from
expiring newer state. Hidden tests cover every mapping, stale/current expiry,
configuration disable, removal, independent Surface hosts, 96/192 DPI, invalid
parent unwind, and repeated teardown. The broad hidden `Win32` sweep,
production build, formatting, and diff checks passed.

**Rollback**: remove standalone progress modules/export; no production routing
has changed yet.

---

## WTAB-5: Pure tab overview snapshot and native popup ✅

**Specs**: `core-flows.md` Flows 5–6, `tech-plan.md` overview modules and safety
diagram
**Files**: `src/apprt/win32/{TabOverviewModel,TabOverview}.zig`, exports/native
registration, pure/hidden tests
**Touch list**: copied ordered entries, Unicode filter/selection, ListView/editor/
buttons, exact callbacks, keyboard/focus, DPI/settings, lifecycle
**Dependencies**: WTAB-4
**Effort**: large
**Parallel group**: none

**Implementation steps**:

1. Implement a transactional copied snapshot model with stable Tab addresses,
   ordered filter indices, active/default selection, exact selection
   preservation, Unicode title/location matching, and allocation-failure tests.
2. Build the Window-owned native overview using EDIT, SysListView32, STATIC,
   and New Tab/Close Tab/Close buttons with system text/font/colors.
3. Populate Title/Location rows from model indices and expose active/progress
   state textually where present.
4. Implement query, navigation, Enter/double-click activation, Delete/Ctrl+W
   close, Ctrl+T create, Escape dismiss, and native Tab traversal.
5. Store/dispatch exact addresses only; callbacks that queue destructive work are
   final, and stale address resolution refreshes/no-ops.
6. Add hidden tests for Unicode/order/filter/selection, duplicate titles, live
   rebuild/reorder/removal, zero matches, commands, popup exclusion hooks,
   owner hide/minimize, 96/192 DPI, settings, init unwind, callback destruction,
   and repeated teardown.

**Acceptance criteria**:

- [x] Snapshot owns all displayed data and preserves current Window tab order.
- [x] Filtering never changes base order or mistakes duplicate titles.
- [x] Selection and callbacks are address-based, not filtered-index based.
- [x] Every required keyboard/mouse-equivalent command dispatches once.
- [x] Empty results remain accessible and New Tab/Close popup work.
- [x] Native resources and copied model allocations are fully released.

**Verification**:

- `zig build test -Dtest-filter=TabOverviewModel`
- `zig build test -Dtest-filter="Win32 tab overview"`
- `zig build test -Dtest-filter="Win32 control message font"`
- `zig fmt --check src/apprt/win32/TabOverviewModel.zig src/apprt/win32/TabOverview.zig src/apprt/win32.zig`
- `git diff --check`

All gates passed on 2026-07-12. `TabOverviewModel` copies every exact address,
title, location, detail, order, and active flag; Unicode-casefolds title and
location; filters without sorting; preserves exact selection; and falls back to
the active/first visible entry. The Window-ready popup uses native Unicode
EDIT/ListView/STATIC/BUTTON controls with Title/Location columns and explicit
active/status text.

Hidden tests cover Unicode and location filtering, duplicate titles, stable
order, selection wrapping, empty results, allocation/population failure,
transactional live refresh and removal, arrows/Delete/Escape/Enter, double-click
activation, New Tab context, exact close identity, duplicate-close suppression,
owner hide, 96/192 DPI, invalid-class unwind, and callback-time teardown. The
broad hidden `Win32` sweep, production build, formatting, and diff checks passed.

The first broad sweep exposed an older order-dependent native test: USER32 can
defer the topmost style of a never-shown HWND even when `SetWindowPos` succeeds.
Its fixture now enters the z-order with offscreen `SW_SHOWNA` before asserting
the same TOPMOST/NOTOPMOST semantics. The focused probe and repeated broad sweep
then passed without activating or displaying anything on the user's desktop.

**Rollback**: unregister/remove unintegrated overview components while retaining
prior title/progress work.

---

## WTAB-6: Exact Window/Surface integration and lifecycle ✅

**Specs**: entire locked chain, especially `core-flows.md` Flows 3–8 and
`tech-plan.md` existing-file changes
**Files**: `src/apprt/win32/{App,Window,Tab,Surface}.zig`, component modules,
native exports/registration, integration fixtures/tests
**Touch list**: fields/init/unwind/deinit, exact actions, prompt callbacks,
progress config/timer/layout, overview snapshot/actions/refresh, popup exclusion,
DPI/settings/owner state, queued close/focus
**Dependencies**: WTAB-5
**Effort**: large (one ownership boundary; do not split into invalid commits)
**Parallel group**: none

**Implementation steps**:

1. Add zero-initialized Window editor/overview and Surface progress fields to
   production and every reference fixture; initialize/unwind/deinit in strict
   reverse ownership order.
2. Route `.prompt_title`, `.progress_report`, and `.toggle_tab_overview` only for
   exact Surface targets; remove all now-implemented actions from unsupported or
   discarded buckets and update command-palette support policy.
3. Implement exact prompt commits, safe focus restoration, mutual popup
   exclusion, and owner hide/minimize/restore handling.
4. Build overview snapshots from live ordered Tabs/effective titles/location/
   progress, and implement exact select/create/queued close callbacks.
5. Integrate per-Surface progress config gating, 15-second expiry, layout,
   visibility, DPI/settings, and teardown with scrollbar/search/status/key chrome.
6. Add idempotent title/overview refresh at every locked mutation seam.
7. Add failure-oriented integration tests for app targets, split-local state,
   stale prompt/overview identities, duplicates/reorder, progress independence,
   config reload, timer replacement, popup exclusion, exact queued close,
   inactive tabs/zoom, owner state, DPI/settings, init failure, and final unref.
8. Run broad Win32/title/tab/window/split/input gates and production build.

**Acceptance criteria**:

- [x] App targets return false; no action guesses active Surface/Tab.
- [x] Prompts, progress, and overview target exact live ownership only.
- [x] Command palette/editor/overview visibility and focus are mutually safe.
- [x] Progress remains per split and never alters renderer input/wakeup/grid paths.
- [x] Overview remains correct through insert/remove/move/select/title/pwd/progress.
- [x] Exact destructive operations dispatch once with no post-dispatch access.
- [x] Owner/DPI/settings/teardown paths leave no stale timer/HWND/font/model state.
- [x] Existing Win32 input, renderer, tab, split, and status behavior remains green.

**Verification**:

- focused filters for Windows title/editor/progress/overview
- `zig build test -Dtest-filter="Win32 tab"`
- `zig build test -Dtest-filter="Win32 split"`
- `zig build test -Dtest-filter="Win32 input"`
- `zig build test -Dtest-filter="Win32 command palette"`
- `zig build`
- `zig fmt --check` on every changed Zig file and `git diff --check`

All integration gates passed on 2026-07-12. Window now owns and coordinates the
command palette, title editor, and tab overview with mutual exclusion,
owner-hide/minimize handling, settings refresh, focus restoration, and reverse
teardown. Exact title/prompt/overview/progress/pwd actions reject app, foreign,
closing, and stale targets rather than resolving focused/default state.

Each Surface owns its native progress control and timer, initializes/unwinds it
with existing chrome, gates it from the per-Surface `progress-style` value,
excludes the scrollbar gutter, retains full renderer bounds, refreshes overview
detail on reports and expiry, and cancels native state before host/core teardown.
Window builds overview snapshots from ordered live Tabs, effective titles,
active-Surface working directories, and textual progress state; insert/remove/
move/select/split/title/pwd/progress seams refresh only when the popup is live.
Activation and New Tab re-resolve exact context, while Close queues one exact
Tab address and performs no post-dispatch access.

Focused progress/overview/title/command/status tests, the complete hidden
`Win32` sweep, input, split, Tab, production `zig build`, formatting, and diff
checks passed. Tests remain offscreen and nonactivating.

**Failure journal**:

- Production integration made the standalone progress tests reachable through
  Surface and exposed two lazy test-only errors: `try` on a void DPI helper and
  a deliberately invalid but unaligned HWND constant. The fixture now uses the
  void call directly and an aligned invalid handle that reaches USER32.
- The real common-controls progress class showed that `PBM_SETMARQUEE(false)`
  does not make determinate positions effective while `PBS_MARQUEE` remains in
  the HWND style. Mode transitions now toggle that style bit, frame-refresh the
  control, and reapply range/state/position with checked native errors.
- The DPI fixture initially compared synthetic 192-DPI geometry against the
  machine's actual initial DPI, which can already be 192. It now establishes an
  explicit 96-DPI baseline before verifying scale and exact right-inset width.
- Additional exact `performAction` instantiations exceeded Zig's default branch
  quota in the shared reflected `Action.Value` resolver. A local 2,000-branch
  quota on that generic helper covers the existing action union without raising
  quotas across unrelated compilation.

**Rollback**: restore unsupported/discarded App cases and remove complete
Window/Surface-owned component fields together; do not leave partial init state.

---

## WTAB-7: Regression gates and parity completion ✅

**Specs**: entire locked spec chain
**Files**: tests, changed modules, specs, `PARITY.md`
**Touch list**: criterion audit, hidden native lifecycle matrix, formatting,
builds, full regression, parity checklist, verification/failure journal
**Dependencies**: WTAB-6
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Audit every brief success criterion and ticket acceptance item; add the
   smallest missing pure/hidden regression before claiming completion.
2. Run a fully hidden native matrix for title set/reset/prompt, raw/effective
   consumers, progress states/expiry, overview filter/activate/new/close, split/
   tab mutation, popup exclusion, DPI/settings, owner hide/restore, and repeated
   teardown. Do not manipulate the foreground desktop.
3. Run formatting/diff/status and process/window-resource audits.
4. Run all focused tests, `zig build`, `zig build -Dapp-runtime=none`, and full
   `zig build test`; desktop-sensitive existing tests may use bounded semantic
   retry but may not activate or manipulate the user's windows.
5. Check only `Tab titles, progress state and tab overview` in `PARITY.md` after
   every gate succeeds; leave taskbar progress/accessibility items unchecked.
6. Mark specs/tickets implemented and verified, commit locally under the user's
   standing authorization, and do not push.

**Acceptance criteria**:

- [x] Failure-oriented regressions cover borrowed memory, allocation failure,
      stale identity, timer generation, exact destructive action, and teardown.
- [x] Hidden native matrix leaves no HWND/font/timer/process/model state behind.
- [x] No verification moves cursor, injects global input, steals focus, calls a
      foreground-window API, or opens a visible Ghostty app window.
- [x] `zig fmt --check` and `git diff --check` are clean.
- [x] Production and runtime-none compatibility builds pass.
- [x] All focused tests and full `zig build test` pass.
- [x] Parity/spec state reflects only verified completion.
- [x] All task changes are committed locally and nothing is pushed.

**Verification**:

- Commands above plus `git status --short`, process audit, and explicit
  success-criterion record under this ticket.

Completed on 2026-07-12. Pure title/progress/overview models, OSC 9;3 stream,
standalone native controls, exact Window/Surface integration, command-palette,
status-chrome, native Win32, input, split, and Tab tests passed. `zig build`,
`zig build -Dapp-runtime=none`, and the full repository `zig build test` run
passed; the full suite completed in 221.6 seconds. Formatting, diff, worktree,
and process audits were clean.

Verification used only pure tests and offscreen `WS_EX_TOOLWINDOW` fixtures
shown with `SW_SHOWNA` where native visibility/z-order semantics required it.
It launched no Ghostty application, moved no cursor, injected no input, called
no foreground-window API from a test, and left no Ghostty process running.

**Rollback**: leave parity unchecked and report the first failed gate; revert to
the earliest incomplete ticket boundary without disturbing completed tickets.

## Quality Check

- Every ticket references locked specs, exact files/touch list, dependencies,
  implementation steps, acceptance criteria, verification, and rollback.
- Dependencies are explicit and acyclic; native conventions are established
  before integrated ownership fields.
- Shared OSC dispatch, pure models, standalone controls, integration, and final
  regression each have independent review boundaries.
- Red-team risks appear in failure-oriented acceptance or verification cases.
- All tests are compatible with the user actively operating the same desktop.
