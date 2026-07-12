<!-- status: implemented and verified (2026-07-12) -->
# Tickets: Native Windows Command and Key-State Overlays

Tickets are detailed and sequential. They share lifetime-sensitive App, Window,
Surface, class-registration, and action-routing code, so parallel writing would
create false independence. The user explicitly authorized commits and continued
autonomous parity execution.

## Execution Order

`WOVERLAY-1 → WOVERLAY-2 → WOVERLAY-3 → WOVERLAY-4 → WOVERLAY-5 → WOVERLAY-6`

---

## WOVERLAY-1: Owned key-state model and Windows trigger labels ✅

**Specs**: `epic-brief.md` Goals/Constraints, `core-flows.md` Flows 6–7,
`tech-plan.md` Data Model and `KeyLabel`/`KeyStateModel`
**Files**: `src/apprt/win32/{KeyLabel,KeyStateModel}.zig`,
`src/apprt/win32.zig`, planning specs
**Touch list**: presentation-only trigger formatting, owned stack/list state,
accessible text composition, exports, unit tests
**Dependencies**: none
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Add a Zig formatter for Windows modifier names, readable physical keys,
   Unicode scalars, and catch-all rejection.
2. Add an allocator-owned model for table activation stack and pending sequence.
3. Implement activate/pop/clear and append/end exactly as shared action unions.
4. Compose deterministic display text for table-only, sequence-only, and both.
5. Test common/special/numpad/Unicode triggers, ownership, order, redundant
   clears, coexistence, and deinit leak freedom.

**Acceptance criteria**:

- [x] Labels use `Win+Ctrl+Alt+Shift` order and human-readable key names.
- [x] Unicode trigger labels round-trip; catch-all is safely rejected.
- [x] Borrowed table/sequence inputs are cloned before source mutation/free.
- [x] Empty pop/end/deactivate-all operations are idempotent.
- [x] Tables and sequence coexist without clearing one another.
- [x] Allocator-backed tests report no leaks.

**Verification**:

- `zig build test -Dtest-filter=KeyLabel`
- `zig build test -Dtest-filter=KeyStateModel`
- `zig fmt` on touched Zig files

All three gates passed on 2026-07-12.

**Rollback**: remove the two unintegrated modules and exports.

---

## WOVERLAY-2: Native per-surface key-state indicator ✅

**Specs**: `core-flows.md` Flows 6–8, `tech-plan.md` `KeyStateOverlay`
**Files**: `src/apprt/win32/{KeyStateOverlay,Surface,App}.zig`,
`src/apprt/win32.zig`
**Touch list**: native STATIC subclass, surface chrome layout/DPI/lifetime,
key-sequence/table action routing, focus and drag behavior
**Dependencies**: WOVERLAY-1
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Create one hidden, nonactivating native STATIC per Surface host.
2. Apply owned message font, system text/background, real window text, and
   measured/clamped top/bottom-center layout.
3. Subclass for `MA_NOACTIVATE`, vertical capture/drag/snap, settings, and
   teardown without focus changes.
4. Route targeted `.key_sequence` and `.key_table` actions into the model;
   reject unexpected app targets.
5. Integrate Surface init unwind, child-first deinit, layout, content-scale,
   settings refresh, split/tab visibility, and inactive overlay ordering.
6. Add hidden-HWND and split-local ownership tests.

**Acceptance criteria**:

- [x] Indicator shows iff table or sequence state is nonempty.
- [x] State remains independent per split and survives inactive tab hiding.
- [x] Indicator never takes terminal focus or changes core focus state.
- [x] Vertical drag snaps between bottom-center and top-center.
- [x] 100%/200% DPI changes both font and geometry.
- [x] Partial init and repeated teardown leak no HWND/font/model/userdata.

**Verification**:

- `zig build test -Dtest-filter="Win32 key state"`
- `zig build test -Dtest-filter="Win32 split"`
- `zig build`

All three gates passed on 2026-07-12 after the failure-journal fixes below.

**Rollback**: remove App routing and Surface-owned overlay; leave pure modules.

**Failure journal**:

- Initial focused compile rejected a single-line `defer if` whose body was an
  assignment discard. The lifetime logic was correct; Zig requires a block in
  that form. Wrapped the `SelectObject` restoration in a defer block and kept
  the same GDI ownership behavior.
- The integrated build exposed that Ghostty's W3C key enum ends at F25, not
  F35. Restricted the contiguous function-key formatter to the authoritative
  enum range; this preserves exhaustive fallback behavior for later keys.
- The hidden-HWND visibility assertion initially observed the hidden parent,
  because `IsWindowVisible` includes ancestor visibility. Showed the test owner
  without activation at its offscreen coordinates so the assertion now tests
  the indicator's own show/hide state.
- The DPI comparison assumed the test process started at 96 DPI, but this
  machine's per-monitor context inherited a scaled system DPI. Set the baseline
  font explicitly to 96 before comparing it with 192, making the regression
  deterministic on high-DPI developer and CI hosts.
- The split ownership regression crashed while destroying reference-only test
  surfaces because those fixtures intentionally begin as `undefined` and did
  not initialize the newly owned overlay. Initialized the overlay in both
  Surface and Tab reference fixtures, preserving full production teardown and
  final-unref coverage.

---

## WOVERLAY-3: Owned command-palette model ✅

**Specs**: `core-flows.md` Flows 1–4, `tech-plan.md` Data Model and
`CommandPaletteModel`
**Files**: `src/apprt/win32/CommandPaletteModel.zig`,
`src/apprt/win32.zig`
**Touch list**: deep command ownership, jump payloads, Unicode folding,
sorting/filtering, selection, tests
**Dependencies**: WOVERLAY-2
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Add arena-owned command/jump entries with cloned actions and strings.
2. Precompute full Unicode case-folded search fields.
3. Implement case-insensitive colon-normalized sorting with stable jump keys.
4. Implement trimmed substring matching over title/action/description plus title
   word initials.
5. Maintain visible indexes and wrapped selection without mutating entries.
6. Test config-memory independence, Unicode expansions, zero matches, sort,
   filter, reset, wrap, and arena teardown.

**Acceptance criteria**:

- [x] Model remains valid after every source command buffer is freed.
- [x] Unicode case-insensitive filtering and word-initial matching work.
- [x] Sorting puts `Foo:` before `Foo Bar:` and is deterministic for jumps.
- [x] Empty query exposes all entries; no-match selection is null.
- [x] Up/down movement wraps and never indexes an empty list.
- [x] Reset/deinit release all action and string memory.

**Verification**:

- `zig build test -Dtest-filter=CommandPaletteModel`
- `zig fmt` on touched Zig files

Both gates passed on 2026-07-12.

**Rollback**: remove the unintegrated model and export.

---

## WOVERLAY-4: Native Window command-palette popup ✅

**Specs**: `core-flows.md` Flows 1–3/5, `tech-plan.md` Native Interaction
**Files**: `src/apprt/win32/{CommandPalette,App,Window,native}.zig`,
`src/apprt/win32.zig`
**Touch list**: popup class/ownership, native controls, ListView rows,
keyboard/mouse filtering and dismissal, DPI/font/layout, hidden-HWND tests
**Dependencies**: WOVERLAY-3
**Effort**: large
**Parallel group**: none

**Implementation steps**:

1. Register a palette host class and initialize ListView common controls.
2. Add lazy Window-owned popup creation with Unicode EDIT, close BUTTON,
   report ListView, query label, and description/empty STATIC.
3. Add transactional partial-init unwind, subclass setup, and strict deinit.
4. Populate native columns/items from the model using copied UTF-16 text.
5. Handle EDIT changes, selection notifications, Enter, Escape, arrows,
   Ctrl+P/N, Tab, close, and row activation without renderer key dispatch.
6. Position over the invoking surface, clamp to monitor work area, apply system
   fonts/colors, and process per-monitor DPI/settings.
7. Dismiss on outside activation and owner hide/minimize without foreground
   theft; restore only inside the owner foreground context.
8. Add hidden popup hierarchy, input, filtering, activation, focus, DPI, and
   teardown tests.

**Acceptance criteria**:

- [x] Popup uses native accessible controls and real row/description text.
- [x] Query accepts Unicode/IME through the standard native message path.
- [x] Keyboard navigation wraps; Enter/mouse activate; Escape/close dismiss.
- [x] No-match state is explicit and Enter is a no-op.
- [x] Query resets and current data rebuilds on each show.
- [x] Outside/external focus and owner hide/minimize never reactivate Ghostty.
- [x] DPI/settings updates replace fonts without leaks or tiny controls.

**Verification**:

- `zig build test -Dtest-filter="Win32 command palette"`
- `zig build test -Dtest-filter="Win32 native controls receive"`
- `zig build`

All three gates passed on 2026-07-12 after the failure-journal fixes below.

**Rollback**: unregister/remove the popup and Window field; retain pure model.

**Failure journal**:

- The first focused compile rejected a local `controls` array because Zig does
  not allow it to shadow the control-list helper declaration. Renamed the local
  to `focus_controls`; behavior and focus ordering are unchanged.
- Filtering caused a real `WM_CTLCOLORSTATIC` callback whose HDC handle had
  opaque low bits that violated the translated pointer alignment. Added the
  same narrow alignment-safe ABI adapter pattern already used for HWND
  sentinels, and applied it to both palette and key-state system-color paths.
- The shared HDC adapter follow-up initially omitted the `native.zig` import in
  `KeyStateOverlay.zig`. Added the direct import; no behavior changed.

---

## WOVERLAY-5: Commands, jumps, exact targeting, and lifetime hardening ✅

**Specs**: all locked specs; especially `core-flows.md` Flows 1/3/4/8
**Files**: `src/apprt/win32/{App,Window,Surface,CommandPalette}.zig`
**Touch list**: support policy, config population, shortcuts, jump metadata,
live address lookup, dispatch/focus/owner/config lifecycle, integration tests
**Dependencies**: WOVERLAY-4
**Effort**: large
**Parallel group**: none

**Implementation steps**:

1. Add an exhaustive Win32 command-action support policy and filter dead rows.
2. Collect current config commands, format action keys and shortcut labels, and
   add live title/pwd jump commands across every Window/Tab/Surface.
3. Capture the exact invoking Surface address on toggle.
4. On selection, close first, clone regular actions into temporary ownership,
   re-resolve the invoker/jump address, then dispatch/present with no post-call
   access to possibly destroyed UI.
5. Integrate owner close, tab/split removal, config replacement/reload, current
   title/pwd, settings refresh, and focus restoration.
6. Test unsupported filtering, custom/default/clear config, changed shortcuts,
   cross-window jumps, stale addresses, invoker changes, and destructive close.

**Acceptance criteria**:

- [x] Only currently performable Win32 actions are shown.
- [x] Default/custom/clear entries, descriptions, action text, and shortcuts
      match the current config at every opening.
- [x] Jump rows reflect every live surface and current title/pwd.
- [x] Commands always target the invoking surface, not later active focus.
- [x] Stale invoker/jump addresses no-op without dereference.
- [x] Closing actions cannot cause use-after-free or post-dispatch access.
- [x] Normal terminal input latency/path remains unchanged.

**Verification**:

- All focused model/native/action/Window/Surface tests.
- `zig build`
- Offscreen integration smoke for exact target, jumps, and a closing action.

Focused model/native/action/tab/host/input tests and `zig build` passed on
2026-07-12. The shipped executable opened through a configured binding,
filtered 74 live command/jump rows to one through real character input, and
executed `New Tab`, increasing the native tab count from 1 to 2. Broader split,
jump, destructive-close, and restore coverage remains in WOVERLAY-6's final
offscreen matrix.

**Rollback**: disable toggle routing and population while retaining tested UI.

**Failure journal**:

- The first shipped-executable probe successfully opened the real popup through
  a configured F1 binding and filtered `New Tab`, but an asynchronously posted
  Enter did not increase the tab count while the owner was minimized. The next
  falsification is synchronous key delivery with the owner shown offscreen,
  separating probe activation state from action-dispatch behavior.
- Synchronous Enter showed the original probe still had all 74 rows: setting
  EDIT text cross-process did not generate the in-process `EN_CHANGE` path.
  Driving real `WM_CHAR` input produced one match and Enter increased the native
  tab count from 1 to 2. No implementation fix was needed; the corrected smoke
  now exercises the same translated character path as a user.

---

## WOVERLAY-6: Regression gates and parity completion ✅

**Specs**: entire locked spec chain
**Files**: tests, changed Win32 modules, specs, `PARITY.md`
**Touch list**: failure-oriented coverage, formatting, shipped executable,
full regressions, parity checklist, verification journal
**Dependencies**: WOVERLAY-5
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Audit every acceptance and success criterion; add any missing regression.
2. Run an offscreen shipped `ghostty-gui.exe` with a configured sequence/table,
   Ctrl+Shift+P, Unicode filtering, keyboard/mouse action, split/tab independence,
   config refresh, owner minimize/restore, jump, and clean close.
3. Format changed Zig files and run diff/whitespace/status checks.
4. Run focused tests, production build, compatibility build, and full suite.
5. Check `Command palette and key-sequence overlays` in `PARITY.md` only after
   every gate passes; do not check broader accessibility or later overlay work.
6. Commit the completed goal under the user's explicit authorization.

**Acceptance criteria**:

- [x] Failure-oriented tests cover prior unsupported/discarded behavior.
- [x] Offscreen smoke leaves no Ghostty process/window behind.
- [x] `zig fmt --check` and `git diff --check` are clean.
- [x] Production and runtime-none compatibility builds pass.
- [x] All focused tests and full `zig build test` pass.
- [x] Parity checklist reflects only verified completion.
- [x] All task changes are committed and not pushed.

**Verification**:

- `zig fmt --check` on every changed Zig file and `git diff --check` passed.
- Focused `KeyLabel`, `KeyStateModel`, `CommandPaletteModel`, Win32 key-state,
  command-palette, native-control, input, tab, and split tests passed.
- `zig build` and `zig build -Dapp-runtime=none` passed.
- Full `zig build test` passed in 249.6 seconds.
- The shipped executable opened the real native palette through queued renderer
  input, performed Unicode case-fold filtering (`STRASSETEST` matching
  `StraßeTest`), activated an exact-surface command, presented and completed a
  configured key sequence, created a split, and separately executed `New Tab`
  from one filtered row. Deterministic hidden-HWND tests cover native mouse
  notification, no-match behavior, owner dismissal, DPI, and destructive
  callback teardown without taking over the interactive desktop.
- The final Win32 process check found no Ghostty process or window. All six
  overlay tickets are committed locally and nothing was pushed.

**Failure journal**:

- The first PowerShell smoke revisions used `$PID` and `$Host` as helper-local
  names, but both are read-only automatic variables. Renamed them; no product
  code was involved.
- A cross-process `SetWindowTextW` probe did not drive `EN_CHANGE`, and raw
  cross-process mouse messages did not reliably reproduce ListView
  `NM_CLICK`. Queued `WM_CHAR` exercises the real edit path; mouse activation
  remains covered by the same-process hidden native-control regression, which
  sends the authoritative notification without global input injection.
- Capturing verbose debug stderr without draining it introduced pipe
  backpressure in one harness revision. Removed that probe design and retained
  bounded, non-interactive verification.
- One production install retry encountered `AccessDenied` while the executable
  image handle from an aborted smoke was still closing. A process audit showed
  no surviving Ghostty instance, and an unchanged retry passed before the
  compatibility build and full suite.

**Rollback**: leave parity unchecked and report the first failed gate; revert to
the earliest incomplete ticket boundary.

## Quality Check

- Every ticket references locked specs, exact files/touch list, dependencies,
  detailed steps, concrete acceptance criteria, verification, and rollback.
- Dependencies are linear and acyclic because App/Window/Surface/native class
  ownership recurs across the feature; no unsafe parallel edits are declared.
- The two large integration tickets isolate native popup mechanics from action
  population/dispatch and each has its own hidden/integration verification gate.
