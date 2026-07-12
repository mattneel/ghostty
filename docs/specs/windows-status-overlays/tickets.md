<!-- status: implemented and verified (2026-07-12) -->
# Tickets: Native Windows Surface Status Overlays

Tickets are detailed because native control lifetime, destructive callbacks,
focus containment, and cross-overlay layout leave little room for inference.
The user has already selected the recommended detailed/autonomous workflow and
authorized local commits. Verification is strictly non-interactive.

## Execution Order

`WSTATUS-1 → WSTATUS-2 → WSTATUS-3 → WSTATUS-4 → WSTATUS-5 → WSTATUS-6`

No tickets are declared parallel. WSTATUS-2 and WSTATUS-3 have separate primary
modules, but both establish control-subclass/tooltip/color conventions and touch
the shared Win32 export/spec chain; sequential execution prevents inconsistent
lifetime patterns before Surface integration.

---

## WSTATUS-1: Child-exit presentation model ✅

**Specs**: `epic-brief.md` Goals/Definitions, `core-flows.md` Flow 3,
`tech-plan.md` Data Model and `ChildExitedModel.zig`
**Files**: `src/apprt/win32/ChildExitedModel.zig`,
`src/apprt/win32.zig`, planning specs
**Touch list**: copied child-exit value state, severity, exit/runtime formatting,
accessible message text, pure tests, module export
**Dependencies**: none
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Add a value-owning model around `apprt.surface.Message.ChildExited` with
   idempotent set/replace/clear operations.
2. Classify exit code zero as success and every nonzero value as failure.
3. Format ordinary codes in decimal and high-bit Windows status values as
   uppercase, zero-padded `0xXXXXXXXX`.
4. Format runtimes below one second in milliseconds and longer runtimes in
   seconds with millisecond precision.
5. Compose the exact full success/failure strings from the tech plan.
6. Test empty state, replacement/clear, all boundaries, NTSTATUS-like values,
   and allocator/error propagation with no leaks.
7. Export the model and run formatting/focused tests before committing.

**Acceptance criteria**:

- [x] The model retains no borrowed pointer and replacement is deterministic.
- [x] Exit code `0` is success; all nonzero values are failure.
- [x] `1`, `999`, `1000`, multi-second, and maximum runtimes format exactly.
- [x] `0xC0000005` is presented as `0xC0000005`, not unsigned decimal.
- [x] Full banner text includes the existing any-key close instruction.
- [x] Pure allocator-backed tests pass without leaks.

**Verification**:

- `zig build test -Dtest-filter=ChildExitedModel`
- `zig fmt --check src/apprt/win32/ChildExitedModel.zig src/apprt/win32.zig`
- `git diff --check`

All three gates passed on 2026-07-12. Tests also cover empty/replaced/cleared
state and fixed-writer failure propagation.

**Rollback**: remove the unintegrated model/export and planning files.

---

## WSTATUS-2: Native read-only indicator and disable action ✅

**Specs**: `core-flows.md` Flows 1–2/5–6,
`tech-plan.md` `ReadonlyOverlay.zig`
**Files**: `src/apprt/win32/ReadonlyOverlay.zig`,
`src/apprt/win32.zig`, ticket verification journal
**Touch list**: native BUTTON, tooltip tool, subclass, message font, system
colors, DPI/top-right layout, callback, hidden-HWND tests
**Dependencies**: WSTATUS-1 (shared status conventions locked)
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Create a hidden `WS_EX_NOACTIVATE` native BUTTON under a supplied Surface
   host, with real text `Read-only` and no tab-stop.
2. Create/register a common-controls tooltip with the full explanatory text;
   use static UTF-16 storage and transactional partial-init unwind.
3. Subclass the button for `MA_NOACTIVATE` and safe `WM_NCDESTROY` clearing.
4. Add idempotent `set(.on/.off)`, DPI/font update, settings refresh, bounded
   top-right layout with right/top insets, and parent color/command helpers.
5. Verify command identity by HWND, ID, and `BN_CLICKED`; invoke `disable` as
   the final handler operation.
6. Add hidden offscreen tests for text, visibility, repeated on/off, tooltip,
   click callback, no activation, 96/192 DPI, undersized layout, partial init,
   callback-time deinit, and repeated teardown.

**Acceptance criteria**:

- [x] Read-only state shows exactly one native accessible button per Surface.
- [x] Repeated on/off notifications are idempotent and preserve callback state.
- [x] Tooltip explains permitted local behavior and blocked application input.
- [x] Button invocation dispatches once, never activates the owner, and permits
      callback-time teardown without post-callback access.
- [x] All metrics/font geometry scale at 100% and 200% DPI.
- [x] Every tooltip tool, subclass, HWND, font, and userdata path is released.

**Verification**:

- `zig build test -Dtest-filter="Win32 read-only overlay"`
- `zig build test -Dtest-filter="Win32 control message font"`
- `zig fmt --check src/apprt/win32/ReadonlyOverlay.zig src/apprt/win32.zig`
- `git diff --check`

All four gates passed on 2026-07-12. Hidden native tests also cover invalid
parent initialization unwind, undersized layout, repeated state, BM_CLICK,
`MA_NOACTIVATE`, and callback-time component destruction.

**Rollback**: remove the unintegrated native component/export; retain the pure
exit model.

---

## WSTATUS-3: Native child-exit banner and exact Close notification ✅

**Specs**: `core-flows.md` Flows 3–4/5–6,
`tech-plan.md` `ChildExitedOverlay.zig`
**Files**: `src/apprt/win32/ChildExitedOverlay.zig`,
`src/apprt/win32.zig`, ticket verification journal
**Touch list**: native STATIC/BUTTON, copied model, severity colors, DPI/bottom
layout, reserved inset, close callback, hidden-HWND tests
**Dependencies**: WSTATUS-2
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Create hidden native message STATIC and Close BUTTON under a supplied host,
   with nonactivating subclasses and transactional unwind.
2. On `show`, copy the child-exit value, format through `ChildExitedModel`,
   convert to UTF-16, install real control text, and reveal both controls only
   after complete state is valid.
3. Implement INFO system colors for success and HIGHLIGHT system colors for
   failure through alignment-safe HDC helpers; never rely on color alone.
4. Lay out a clamped bottom banner excluding the scrollbar right inset and
   publish its DPI-scaled reserved bottom height.
5. Validate Close by HWND, ID, and `BN_CLICKED`, suppress duplicate activation,
   then invoke the callback as the final operation.
6. Add hidden tests for success/failure/NTSTATUS text, replacement, colors,
   Close, no activation, 96/192 DPI, tiny panes, immediate/callback teardown,
   and no handles/fonts/model state after deinit.

**Acceptance criteria**:

- [x] Success and failure messages use exact model text in a real STATIC.
- [x] Failure severity is visible in text and high-contrast-safe system colors.
- [x] Close dispatches exactly once and survives callback-time owner teardown.
- [x] Reserved bottom height is zero when hidden and exact when visible.
- [x] Scrollbar gutter and tiny panes cannot produce negative/out-of-host rects.
- [x] Partial init and repeated teardown leak no native or model state.

**Verification**:

- `zig build test -Dtest-filter="Win32 child exited overlay"`
- `zig build test -Dtest-filter=ChildExitedModel`
- `zig fmt --check src/apprt/win32/ChildExitedOverlay.zig src/apprt/win32.zig`
- `git diff --check`

All four gates passed on 2026-07-12. Hidden native tests cover success,
ordinary failure, NTSTATUS text, INFO/HIGHLIGHT brushes, BM_CLICK, 96/192 DPI,
right gutter, tiny panes, callback-time destruction, and invalid-parent unwind.

**Rollback**: remove the unintegrated banner/export; retain prior tested modules.

**Failure journal**:

- The first focused compile rejected a test-local `controls` variable because
  it shadowed the component's `controls()` helper. Renamed it to
  `common_controls`; no lifetime or runtime behavior changed.

---

## WSTATUS-4: Coordinate status with search and key-state layout ✅

**Specs**: `core-flows.md` Flow 6 and coexistence edge cases,
`tech-plan.md` Existing overlay interface extensions
**Files**: `src/apprt/win32/{SearchOverlay,KeyStateOverlay,Surface}.zig`,
related hidden tests, ticket verification journal
**Touch list**: search bottom inset, top-right reservation, drag relayout callback,
key-state bottom inset, production relayout callback, zero-inset compatibility,
small-pane/DPI tests
**Dependencies**: WSTATUS-3
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Extend search layout/state with a nonnegative bottom inset; offset only
   bottom-left/bottom-right corners and preserve zero-inset geometry.
2. Add `topRightReservedHeight(dpi)` that returns occupied height only when the
   search is active in the top-right corner.
3. Extend search callbacks with `layout_changed` and dispatch it after a drag
   changes corners; update every production/hidden fixture callback.
4. Extend key-state layout with a nonnegative bottom inset applied only when
   its snapped position is bottom.
5. Add deterministic geometry tests at 96/192 DPI, zero/large inset, each
   relevant corner/position, and too-small parent dimensions.
6. Rerun existing search/key/split tests to prove no focus/query/drag regression.

**Acceptance criteria**:

- [x] Zero insets preserve all existing search/key-state behavior.
- [x] Bottom search and bottom key-state controls clear a visible banner inset.
- [x] Top-right search reports sufficient space for the read-only button.
- [x] Search drag completion requests one Surface relayout without recursion.
- [x] Insets clamp safely for panes smaller than the overlay metrics.
- [x] Existing Unicode search, drag, focus, and key-state tests remain green.

**Verification**:

- `zig build test -Dtest-filter="Win32 search"`
- `zig build test -Dtest-filter="Win32 key state"`
- `zig build test -Dtest-filter="Win32 split"`
- `zig fmt --check src/apprt/win32/SearchOverlay.zig src/apprt/win32/KeyStateOverlay.zig`
- `git diff --check`

All five gates passed on 2026-07-12. The hidden search test verifies right and
bottom reservations plus exactly one callback when a drag changes corners; the
key-state test verifies bottom-only reservation and top-position independence.

**Rollback**: pass zero insets/remove reservation callbacks and revert both
internal signature changes without affecting standalone status modules.

**Failure journal**:

- The first search geometry run expected a synthetic drag moved to `x = 0` to
  snap bottom-right. The native snap correctly classified its center as
  bottom-left; changed only the fixture expectation. Bottom-inset geometry had
  already passed.

---

## WSTATUS-5: Exact App/Surface routing, focus, and lifecycle integration ✅

**Specs**: entire locked chain; especially `core-flows.md` Flows 1–6 and
`tech-plan.md` Surface/App integration
**Files**: `src/apprt/win32/{App,Surface,Tab}.zig`, status/search/key modules as
needed for integration, `src/apprt/win32.zig`, ticket verification journal
**Touch list**: Surface fields/init/unwind/deinit, App action cases, target policy,
host layout order, DPI/settings, parent messages, callbacks, fixtures/tests
**Dependencies**: WSTATUS-4
**Effort**: medium-large (single lifetime boundary; do not split across commits)
**Parallel group**: none

**Implementation steps**:

1. Add zero-initialized status fields to Surface production and every reference
   fixture; initialize after existing core/native chrome and unwind in reverse.
2. Tear status components down before core/renderer/host ownership.
3. Route `.readonly` only to the exact Surface and remove it from discarded
   notifications; app target returns false.
4. Route `.show_child_exited` only to the exact Surface, returning false before
   native mutation for runtime zero/stale state, and true only after the banner
   is installed; remove it from unsupported actions.
5. Implement Surface setters, parent `WM_COMMAND`/color routing, DPI/settings
   refresh, and the locked layout order/reserved insets.
6. Read-only callback selects the exact Surface, performs core toggle, and
   restores renderer focus. Close callback queues exact no-confirmation close
   and performs no post-dispatch UI access.
7. Add failure-oriented integration tests for app targets, split-local state,
   repeated notifications, zero-runtime fallback, nonzero handled exit, inactive
   tab/zoom visibility, search/key coexistence, stale/closing target, exact
   queued close, focus, init failure, and final unref.
8. Run all focused Window/Surface/input/search/key/tab/split gates plus build.

**Acceptance criteria**:

- [x] App targets return false; no action guesses the active Surface.
- [x] Read-only on/off UI is exact per split and core remains authoritative.
- [x] Badge disable restores renderer focus without PTY input or sibling toggle.
- [x] Runtime zero preserves core fallback; nonzero live exits return handled.
- [x] Close requests exact Surface with no confirmation and no UAF/double close.
- [x] State survives ancestor visibility changes but dies with its Surface.
- [x] DPI/settings/layout integrate with every existing surface chrome component.
- [x] Normal renderer input/wakeup latency paths are unchanged.

**Verification**:

- `zig build test -Dtest-filter="Win32 surface status"`
- `zig build test -Dtest-filter="Win32 input"`
- `zig build test -Dtest-filter="Win32 search"`
- `zig build test -Dtest-filter="Win32 key state"`
- `zig build test -Dtest-filter="Win32 tab"`
- `zig build test -Dtest-filter="Win32 split"`
- `zig build`
- `zig fmt --check` on every changed Zig file and `git diff --check`

All integration gates passed on 2026-07-12. The status fixture is a hidden,
offscreen `WS_EX_TOOLWINDOW` and covers app-target rejection, exact Surface
routing, read-only on/off state, zero-runtime fallback, installed nonzero exit
state, combined search/read-only/key-state/child-exit layout, full renderer
bounds, parent command/color routing, repeated Close suppression, ancestor
hide/restore, settings refresh, and stale/closing rejection. A separate
thread-message test verifies the exact queued Surface address, confirmation
bit, and duplicate suppression. The broad Win32 test sweep, every focused
input decoder test, the production build, formatting, and diff checks passed.

**Rollback**: restore App unsupported/discarded cases and remove Surface-owned
status fields while leaving the three standalone tested modules available.

**Failure journal**:

- Full Surface instantiation exposed the default Zig comptime branch limit in
  the long UTF-16 tooltip literal. The literal now raises the quota only inside
  its initializer; runtime behavior and text are unchanged.
- The broad Win32 test sweep then instantiated the tooltip text self-test and
  showed that the quota block inferred a pointer-to-array. Declaring the native
  API's actual `[*:0]const u16` type restored `std.mem.span` compatibility.

---

## WSTATUS-6: Regression gates and parity completion ✅

**Specs**: entire locked spec chain
**Files**: tests, changed Win32 modules, specs, `PARITY.md`
**Touch list**: criterion audit, hidden native lifecycle matrix, formatting,
builds, full regression, parity checklist, verification/failure journal
**Dependencies**: WSTATUS-5
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Audit every brief success criterion and ticket acceptance item; add the
   smallest missing pure/hidden regression before claiming completion.
2. Run a fully hidden native matrix for simultaneous read-only/child-exit,
   button invocation, zero-runtime fallback, success/failure/NTSTATUS text,
   search/key insets, split/tab/zoom visibility, DPI/settings, exact close, and
   repeated teardown. Do not launch or manipulate foreground desktop UI.
3. Run `zig fmt --check`, `git diff --check`, status, and process audits.
4. Run all focused tests, `zig build`, `zig build -Dapp-runtime=none`, and full
   `zig build test`.
5. Check only `Child-exited and read-only overlays` in `PARITY.md` after all
   gates pass; do not check tab progress or accessibility hierarchy.
6. Mark specs/tickets implemented and verified, commit locally under the user's
   authorization, and do not push.

**Acceptance criteria**:

- [x] Failure-oriented regressions cover every previously discarded/rejected path.
- [x] Hidden native matrix leaves no HWND/font/tooltip/process behind.
- [x] No verification moves cursor, injects global input, steals focus, or opens
      a foreground Ghostty window.
- [x] `zig fmt --check` and `git diff --check` are clean.
- [x] Production and runtime-none compatibility builds pass.
- [x] All focused tests and full `zig build test` pass.
- [x] Parity/spec state reflects only verified completion.
- [x] All task changes are committed locally and nothing is pushed.

**Verification**:

- Commands above, `git status --short`, native object/process audit, and explicit
  success-criterion record under this ticket.

Completed on 2026-07-12. Focused model, component, integration, native Win32,
and input-decoder tests passed. `zig build`, `zig build -Dapp-runtime=none`,
and the full 3,126-test repository run passed (3,071 executed and 55 skipped).
`zig fmt --check`, `git diff --check`, worktree/process inspection, and the
hidden HWND teardown matrix were clean. Verification created only offscreen,
nonactivating tool windows; it launched no Ghostty application, moved no
cursor, injected no input, and called no foreground-window API.

**Rollback**: leave parity unchecked and report the first failed gate; revert to
the earliest incomplete ticket boundary without disturbing completed overlay
commits.

**Failure journal**:

- Two initial full-suite runs reached 3,070 passing tests but failed the older
  special `HWND_TOPMOST` helper assertion while the user was actively using
  the desktop; the same assertion passed immediately in isolation. The test
  now repeats the identical topmost/not-topmost transition and style assertion
  for a bounded 10 ms, preserving semantics while tolerating interactive
  window-manager races. A later broad Win32 run proved USER32 may also defer the
  z-band style of a never-shown HWND; the fixture now uses `SW_SHOWNA` while
  remaining offscreen before the same semantic assertion. Focused, broad, and
  subsequent full-suite runs passed without desktop activation.

## Quality Check

- Every ticket references locked specs, exact files/touch list, dependencies,
  detailed implementation steps, concrete acceptance criteria, commands, and
  rollback.
- Dependencies are explicit and acyclic; shared native-lifetime work is
  intentionally sequential.
- The medium-large integration ticket remains one commit because splitting
  Surface field/init/deinit/App routing across commits would create invalid
  partial ownership states.
- Pure, standalone native, layout-coordination, integration, and completion
  gates each have independent review and rollback boundaries.
- Red-team risks from every upstream spec appear in an acceptance criterion or
  failure-oriented verification step.
