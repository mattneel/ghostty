<!-- status: WSEARCH-1 through WSEARCH-5 complete (2026-07-12) -->
# Tickets: Native Windows Search and Scrollbars

Execution is autonomous, detailed, sequential, and uncommitted. Prior user
direction selects the complete recommended behavior and continuous execution;
the same lifetime-sensitive Win32 files recur, so parallel editing is unsafe.

## Execution Order

`WSEARCH-1 → WSEARCH-2 → WSEARCH-3 → WSEARCH-4 → WSEARCH-5`

---

## WSEARCH-1: Stable surface host and shared DPI control font ✅

**Specs**: `tech-plan.md` §Architecture Overview, §Non-Negotiable Invariants,
§Surface host and `Surface`
**Files**: `src/apprt/win32/ControlFont.zig`,
`src/apprt/win32/{Surface,Tab,Window,App,native}.zig`,
`src/apprt/win32.zig`
**Touch list**: native class registration/lifecycle, Surface HWND ownership,
split host layout, focus target seam, tab/search shared message font
**Dependencies**: none
**Effort**: large
**Parallel group**: none

**Implementation steps**:

1. Extract current tab message-font creation/ownership into a reusable owned
   Zig helper with transactional replacement and DPI scaling utilities.
2. Register `GhosttySurfaceHost` alongside existing native classes.
3. Create one host per Surface before its renderer; reparent renderer and dim
   overlay beneath it while preserving `Surface.hwnd` as renderer identity.
4. Make host size/layout fill the renderer and keep the dimmer topmost.
5. Change Tab layout/hide/show to operate on hosts while retaining occlusion-
   before-hide and exact split rectangles.
6. Introduce host containment and a `Surface.focusTarget()` seam without yet
   adding search controls.
7. Update reference-only fixtures and native hierarchy tests.

**Acceptance criteria**:

- [x] Every split leaf owns exactly one host with renderer/dimmer children.
- [x] `Surface.hwnd` and D3D11 contracts are unchanged.
- [x] Terminal grid size equals full host client size.
- [x] Existing split/tab/zoom/minimize visibility and pacer ordering remain true.
- [x] Dim overlay remains topmost, layered, and input transparent.
- [x] Tab font still scales at 200% DPI through the shared owned helper.
- [x] Partial init and repeated teardown leak no HWND/font/userdata.

**Verification**:

- `zig build test -Dtest-filter="Win32 tab"`
- `zig build test -Dtest-filter="Win32 split"`
- `zig build test -Dtest-filter="Win32 surface host"`
- `zig build`

**Rollback**: restore renderer/dimmer as direct tab-content children and keep the
isolated font utility only if its existing DPI tests remain green.

**Failure journal**:

- The first production build referenced translated `HWND_BOTTOM`, whose
  MAKEINTRESOURCE-style pointer constant cannot satisfy Zig's HWND alignment.
  The existing signed insert-after helper cannot represent the positive
  unaligned sentinel either, so renderer layout now preserves creation z-order
  with `SWP_NOZORDER`; chrome is explicitly raised by its own layout.
- The first hidden-host test assumed child creation alone put the dimmer above
  the renderer. Hidden child insertion order is not that contract; the test now
  performs the same explicit top raise as production overlay layout before
  asserting z-order.

---

## WSEARCH-2: Overflow-safe native scrollbar ✅

**Specs**: `core-flows.md` flows 5–7; `tech-plan.md` §ScrollbarModel and
`Scrollbar`
**Files**: `src/apprt/win32/ScrollbarModel.zig`,
`src/apprt/win32/Scrollbar.zig`, `src/apprt/win32/Surface.zig`,
`src/apprt/win32/App.zig`, `src/apprt/win32.zig`
**Touch list**: row/range model, SCROLLBAR HWND, host `WM_VSCROLL`, scrollbar
notification/config routing, scroll-to-row callback
**Dependencies**: WSEARCH-1
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Add a pure normalized row model with wide-integer exact/proportional native
   mapping and endpoint preservation.
2. Implement line/page/top/bottom/thumb target calculation and malformed-state
   clamping.
3. Create a native vertical SCROLLBAR child with native DPI width, focus
   subclass lifecycle, and safe hidden-zero initial state.
4. Apply core updates through `SetScrollInfo`, never through the user callback.
5. Route every supported `SB_*` command, read `SIF_TRACKPOS`, de-duplicate rows,
   optimistically update position, and invoke core `scroll_to_row`.
6. Route App `.scrollbar` notifications to the exact Surface and apply
   `system|never` policy immediately on configuration refresh.
7. Add pure and hidden native tests.

**Acceptance criteria**:

- [x] Ordinary ranges round-trip every row exactly.
- [x] Totals above `INT_MAX` do not overflow and preserve exact top/bottom.
- [x] All line/page/endpoint/thumb commands clamp and dispatch the correct row.
- [x] Programmatic updates dispatch zero core actions.
- [x] Duplicate user positions dispatch once.
- [x] `never` always hides; `system` hides non-scrollable/zero-size state and
      shows a genuinely scrollable range.
- [x] Scrollbar overlays the renderer without changing columns/client size.

**Verification**:

- `zig build test -Dtest-filter=ScrollbarModel`
- `zig build test -Dtest-filter="Win32 scrollbar"`
- `zig build`

**Rollback**: remove the native adapter/action route; the pure model is isolated
and may be removed independently.

---

## WSEARCH-3: Native per-surface search overlay ✅

**Specs**: `core-flows.md` flows 1–4 and 7–8; `tech-plan.md` §SearchModel,
§SearchOverlay
**Files**: `src/apprt/win32/SearchModel.zig`,
`src/apprt/win32/SearchOverlay.zig`, `src/apprt/win32/Surface.zig`,
`src/apprt/win32/App.zig`, `src/apprt/win32/native.zig`,
`src/apprt/win32.zig`
**Touch list**: search state, native controls/class/subclasses/timer, UTF
conversion, focus containment, message translation, App search action routing
**Dependencies**: WSEARCH-2
**Effort**: large
**Parallel group**: none

**Implementation steps**:

1. Add an allocator-owned pure model for active state, persisted UTF-8 needle,
   nullable zero-based results, debounce choice, and counter formatting.
2. Register/create one custom search host with native Unicode EDIT, STATIC
   counter, and previous/next/close BUTTON children.
3. Apply owned DPI-aware system font and system-scaled layout; avoid the current
   scrollbar gutter.
4. Suppress recursive programmatic changes, translate UTF-16/UTF-8 safely, and
   dispatch exactly one immediate/debounced `.search` action.
5. Subclass controls for Enter/Shift+Enter, F3/Shift+F3, Escape, tab focus, and
   focus-entry/exit notifications; consume translated control characters.
6. Implement four-corner drag/snap, preserved query, select-all open, close/
   focus restoration, and renderer-click defocus semantics.
7. Make App key dispatch call `TranslateMessage` for non-renderer controls while
   retaining the terminal input path, then route start/end/total/selected.
8. Add pure and hidden native Unicode/key/focus/DPI/timer/teardown tests.

**Acceptance criteria**:

- [x] Empty reopen preserves/reruns query; nonempty start replaces it once.
- [x] Native Unicode typing, paste, and non-BMP seeded text reach core as UTF-8.
- [x] Empty/3+ characters are immediate; 1–2 use a resetting 300 ms timer.
- [x] Counter uses `selected + 1` and stable unknown/empty display.
- [x] Enter/F3, shifted variants, buttons, Escape, and close map correctly.
- [x] Renderer↔search focus is internal; leaving the host notifies core false;
      tab return restores the remembered target.
- [x] Overlay corner survives resize/DPI/tab changes and never overlaps a
      visible scrollbar.
- [x] Normal terminal typing latency/path is unchanged.

**Verification**:

- `zig build test -Dtest-filter=SearchModel`
- `zig build test -Dtest-filter="Win32 search"`
- `zig build test -Dtest-filter="Win32 input"`
- `zig build`

**Rollback**: remove App search routes/control class and host-owned overlay while
retaining the already verified host/scrollbar boundary.

**Failure journal**:

- The first focused compile rejected a test-local `controls` variable because
  it shadowed the overlay's `controls()` helper. Renamed the local to
  `common_controls`; no production behavior was involved.
- The first production integration compile rejected `@truncate` on signed C
  notification constants. These values are nonnegative and fit exactly, so the
  comparisons now use checked `@intCast` to the decoded high-word type.
- A repeated hidden test exposed that HWND values delivered through WPARAM are
  not guaranteed to satisfy the alignment Zig infers for the SDK's opaque
  pointer typedef. Focus and scroll messages now retain raw `usize` addresses,
  with one centralized alignment-1 `IsChild` ABI adapter; no opaque handle is
  dereferenced or force-aligned.
- The DPI font assertion initially used the test window's effective DPI as its
  baseline, which is already 192 on this monitor. The regression now explicitly
  applies 96 DPI before comparing against 192, making it monitor-independent.

---

## WSEARCH-4: Cross-surface lifecycle and integration hardening ✅

**Specs**: all locked flows; `tech-plan.md` §App, `Window`, and `Tab`, §Risks
**Files**: `src/apprt/win32/{App,Window,Tab,Surface}.zig`,
`src/apprt/action.zig`, native test modules
**Touch list**: surface-target config, multi-split/tab focus, visibility/DPI/
settings propagation, stale async notifications, action docs and native E2E
**Dependencies**: WSEARCH-3
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Distinguish app-target config replacement from surface-target chrome policy;
   propagate live refresh to every intended leaf only.
2. Harden focus transitions among renderer, search children, scrollbar, another
   split/tab, application deactivation, and restore.
3. Exercise active search/scrollbars through split resize/zoom, tab switching,
   hide/minimize/restore, settings, DPI, and Surface removal.
4. Ensure late nullable search results and renderer scrollbar notifications are
   harmless after query close, hide, or teardown.
5. Correct the stale selected-index documentation.
6. Add an offscreen full native hierarchy test with two splits/tabs and repeated
   create/destroy cycles.

**Acceptance criteria**:

- [x] Per-surface config does not overwrite application-global config.
- [x] Independent visible splits retain separate query/count/scroll positions.
- [x] Hidden/zoomed tabs retain chrome state but never revive renderer pacing.
- [x] No focus, callback, timer, subclass, font, HWND, or address survives
      Surface/Tab/Window teardown.
- [x] Existing tab and split native tests still cover the new host hierarchy.
- [x] Action documentation matches actual zero-based semantics.

**Verification**:

- All focused Win32 search/scrollbar/host/tab/split/input filters.
- `zig build`
- Offscreen `ghostty-gui.exe` hierarchy and interaction smoke without visible UI.

**Rollback**: revert integration hardening together only where host containment
and config-target semantics are coupled; documentation can revert separately.

**Failure journal**:

- The first executable smoke used `GetWindowTextW` to inspect another process's
  EDIT control; USER32 does not provide that cross-process control-text
  contract. The probe was corrected to use the marshaled system `WM_GETTEXT`
  message, after which preserved and independent split queries passed.

---

## WSEARCH-5: Regression gates and parity completion ✅

**Specs**: entire locked spec chain
**Files**: tests, `PARITY.md`, changed Win32 modules
**Touch list**: formatting, final regression, parity checklist, verification log
**Dependencies**: WSEARCH-4
**Effort**: medium
**Parallel group**: none

**Implementation steps**:

1. Walk every acceptance criterion and add any missing failure-oriented test.
2. Format only changed Zig files, then confirm formatting is stable.
3. Run focused tests, production native build, compatibility build, and full
   suite.
4. Run an offscreen shipped-executable smoke for native class hierarchy,
   search control input/count/focus, scrollbar position, DPI, and clean exit.
5. Run diff/whitespace/status checks and preserve unrelated user changes.
6. Check `Search UI and scrollbars` in `PARITY.md` only after all gates pass.

**Acceptance criteria**:

- [x] Tests fail meaningfully against the prior unsupported Win32 behavior.
- [x] `zig fmt` is stable and `git diff --check` is clean.
- [x] `zig build` and `zig build -Dapp-runtime=none` pass.
- [x] All targeted tests and `zig build test` pass.
- [x] Offscreen smoke leaves no Ghostty process/window behind.
- [x] Parity checklist reflects only verified completion.
- [x] No commit is created without a fresh explicit request.

**Verification**:

- `zig fmt` over every changed Zig source (stable on the final pass).
- `zig build` and `zig build -Dapp-runtime=none`.
- Focused Win32, search-model, scrollbar-model, input, tab, split, host, font,
  and special-HWND tests.
- Full `zig build test` suite.
- Offscreen `ghostty-gui.exe` smoke with 300 PTY rows, top-scroll command,
  asynchronous search count, preserved and split-independent queries, a second
  tab, and clean `WM_CLOSE` shutdown.
- `git diff --check`, `git status --short`, and an explicit acceptance audit.

**Rollback**: leave the parity item unchecked and report the exact failed gate;
production rollback follows the earliest incomplete ticket boundary.

## Quality Check

- Every ticket references locked specs, exact files/touch list, dependencies,
  detailed steps, concrete acceptance criteria, verification, and rollback.
- Dependencies are linear and acyclic because host/focus/action ownership shares
  the same modules; no false parallelism is declared.
- Large work is split at independently testable host, scrollbar, search,
  integration, and regression boundaries.
