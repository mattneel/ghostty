<!-- status: implemented and verified (2026-07-12) -->
# Tech Plan: Native Windows Surface Status Overlays

## Architecture Overview

The shared `Surface` core remains the source of truth. Win32 only presents
targeted `.readonly` and `.show_child_exited` actions inside the already stable
per-split `Surface.host_hwnd`. Read-only and child-exit concerns use separate
native components because their layout, interaction, lifetime, and state
transitions differ.

```mermaid
graph TD
    Core[Shared Surface core]
    App[Win32 App.performAction]
    Surface[Win32 Surface]
    Host[GhosttySurfaceHost]
    RO[ReadonlyOverlay: BUTTON + tooltip]
    Exit[ChildExitedOverlay: STATIC + Close BUTTON]
    Model[ChildExitedModel]
    Search[SearchOverlay]
    Keys[KeyStateOverlay]

    Core -->|readonly on/off| App
    Core -->|show_child_exited info| App
    App -->|exact target| Surface
    Surface --> RO
    Surface --> Exit
    Exit --> Model
    RO --> Host
    Exit --> Host
    Exit -->|bottom inset| Search
    Exit -->|bottom inset| Keys
    Search -->|top-right inset| RO
```

Evidence for this ownership boundary is the existing renderer/search/scrollbar/
key-state composition in `src/apprt/win32/Surface.zig:30-210`, centralized
layout in `Surface.zig:471-510`, content-scale/settings propagation in
`Surface.zig:999-1027`, and child-first teardown in `Surface.zig:211-260`.

## Shared Contracts and Existing Behavior

- Core emits child exit data as `{ exit_code: u32, runtime_ms: u64 }` through
  `apprt.surface.Message.ChildExited`: `src/apprt/surface.zig:47-55,117-130`.
- Core marks `child_exited` before requesting native UI, falls back to terminal
  text when the runtime returns false, and retains existing abnormal/wait/close
  policy: `src/Surface.zig:1227-1305`.
- An encodable key closes an exited Surface before PTY write:
  `src/Surface.zig:2803-2811`.
- Core owns read-only state, blocks PTY writes centrally, always requires close
  confirmation while read-only, and emits `.readonly = on/off` from
  `toggle_readonly`: `src/Surface.zig:160-164,860-880,942-948,5367-5375`.
- Win32 currently discards `.readonly` and rejects `.show_child_exited`:
  `src/apprt/win32/App.zig:455-490`.
- GTK uses a top-right read-only indicator and a bottom child-exit banner with a
  Close affordance: `src/apprt/gtk/ui/1.2/surface.blp:82-104,150-154` and
  `src/apprt/gtk/ui/1.3/surface-child-exited.blp:4-18`.
- macOS uses an actionable top-right badge and a noninteractive bottom message
  with success/error styling: `macos/Sources/Ghostty/Surface View/SurfaceView.swift:120-150,1048-1130`
  and `ChildExitedMessageBar.swift:3-31`.
- Native message-font ownership and DPI replacement are already centralized in
  `src/apprt/win32/ControlFont.zig:6-74`; all new controls use it.

## Design Decisions

| Decision | Choice | Rationale | Trade-off |
|---|---|---|---|
| Component split | `ReadonlyOverlay` and `ChildExitedOverlay` | Independent visibility, layout, callbacks, and tests; small reviewable modules. | Two Surface fields instead of one aggregate. |
| Exit formatting | Pure `ChildExitedModel` | Tests severity, runtime, normal codes, and NTSTATUS-like values without HWNDs. | Adds one small module. |
| Native controls | BUTTON/STATIC plus common-controls tooltip | Real text, Invoke semantics, system font, keyboard/UIA baseline. | Win32-specific lifecycle handling. |
| Colors | INFO system colors for informational state; HIGHLIGHT system colors for failure | Legible under high contrast without owned custom brushes. | Failure is not guaranteed to be red in normal themes. |
| Launch failure | `runtime_ms == 0` returns false | Core fallback includes attempted command, separator, and detailed failure. | No native banner for an immediate launch failure. |
| Close dispatch | Existing UI-thread `requestCloseSurface(surface, false)` | Exact target, de-duplicated, avoids destroying an HWND in its child notification stack. | Close completes on the next App message turn. |
| Badge click | Select exact Surface, perform core `toggle_readonly`, restore renderer focus | Keeps core authoritative and avoids focus trapped in BUTTON chrome. | Brief internal child focus transition is possible. |
| Layout coordination | Explicit DPI-scaled reserved insets | Prevents new banner/badge from covering search/key-state controls. | Small interface extensions to existing overlay modules. |
| Verification | Pure tests, hidden offscreen HWNDs, builds/full suite; no foreground GUI automation | Deterministic CI coverage without disrupting the user's desktop. | No automated global-input smoke. |

## Non-Negotiable Invariants

- Only a `.surface` target may mutate status UI; `.app` returns false.
- The native layer never changes core `readonly`, `child_exited`,
  `wait-after-command`, abnormal threshold, or close-confirmation policy.
- No status control changes renderer bounds or terminal row/column calculation.
- All strings passed to controls are UTF-16 and remain valid for the duration
  required by the Win32 API; no borrowed temporary pointer is retained.
- A stale or closing Surface is never substituted with the active Surface.
- Close dispatch is the final callback operation on its message path.
- Subclasses, tooltip tools, HWND userdata, fonts, and child controls are torn
  down before Surface storage or its host HWND can disappear.
- No global input injection, cursor movement, `SetForegroundWindow`, or visible
  desktop automation is allowed for verification.

## Data Model

```text
ChildExitedModel {
  info: ?apprt.surface.Message.ChildExited

  Level = success | failure
  set(info)                         // value copy, idempotent replacement
  clear()
  level() ?Level                    // exit_code == 0 => success
  format(writer) bool               // full accessible banner text
  formatExitCode(writer, u32)       // decimal, or 0xXXXXXXXX for high bit
  formatRuntime(writer, u64)        // ms below 1000; seconds with ms precision
}

ReadonlyOverlay {
  instance: HINSTANCE
  parent: HWND
  button: HWND
  tooltip: HWND
  callbacks: { userdata, disable }
  font: ControlFont.Message
  enabled: bool
  dpi: UINT
  initialized: bool
}

ChildExitedOverlay {
  alloc: Allocator
  instance: HINSTANCE
  parent: HWND
  message: HWND
  close_button: HWND
  callbacks: { userdata, close }
  font: ControlFont.Message
  model: ChildExitedModel
  dpi: UINT
  initialized: bool
}

Surface additions {
  readonly_overlay: ReadonlyOverlay
  child_exited_overlay: ChildExitedOverlay
}
```

`ChildExitedModel` stores the fixed-size value directly; it owns no external
buffer. `ChildExitedOverlay` allocates only transient UTF-16 text during a
state change. Read-only toggles allocate nothing after initialization.

## Component Design

### `ChildExitedModel.zig`

- Success text: `Command succeeded. Press any key to close the terminal.`
- Failure text: `Command failed with exit code {code} after {runtime}. Press any
  key to close the terminal.`
- Exit codes below `0x80000000` are decimal. Values with the high bit set use
  uppercase `0xXXXXXXXX`, making Windows exception statuses recognizable.
- Runtime uses integer milliseconds below one second and seconds with exactly
  three fractional digits at/above one second.
- Tests cover empty/set/replace/clear, success, ordinary failure, zero/boundary/
  multi-second runtimes, and NTSTATUS-like values.

### `ReadonlyOverlay.zig`

- Create one hidden native BUTTON directly under the Surface host, labeled
  `Read-only`, with `WS_EX_NOACTIVATE`, no tab-stop, and a control subclass.
- Create a native tooltip whose text explains that selection/scrolling remain
  available while application input is blocked; register the BUTTON as its
  tool and remove/destroy it transactionally.
- Apply `ControlFont.Message`, system info colors where honored, real window
  text, `MA_NOACTIVATE`, and top-right DPI layout.
- `set(.on/.off)` is idempotent. A click routes through the Surface callback;
  the callback selects the exact Surface, toggles core state, and restores
  renderer focus only if the Surface survives.
- `layout(width, height, dpi, right_inset, top_inset)` clamps the button to the
  Surface and hides it only if disabled or no usable area remains.

### `ChildExitedOverlay.zig`

- Create a hidden native STATIC message and native Close BUTTON directly under
  the Surface host, both nonactivating and subclassed for safe teardown.
- `show(info)` copies the value into the model, encodes model text into UTF-16,
  applies it to the STATIC, and lays out the bottom banner.
- Use `COLOR_INFOBK/INFOTEXT` for success and
  `COLOR_HIGHLIGHT/HIGHLIGHTTEXT` for failure. The message text itself always
  conveys severity, so color is never the sole signal.
- `layout(width, height, dpi, right_inset)` reserves a bounded bottom row, with
  the Close button on the right and scrollbar gutter excluded.
- `reservedBottomHeight(dpi)` returns zero while hidden and otherwise includes
  banner height plus spacing for sibling chrome.
- Close notification disables repeat activation and invokes the exact Surface
  close callback as its final operation.

### `Surface.zig` integration

- Initialize both overlays only after the core Surface and existing native
  chrome are valid; add reverse-order partial-init unwind and child-first
  teardown.
- Add `setReadonly`, `showChildExited`, callbacks, DPI/settings refresh, parent
  `WM_COMMAND`, `WM_CTLCOLORSTATIC`, and `WM_CTLCOLORBTN` routing.
- `showChildExited` returns false for `runtime_ms == 0`, invalid/closing native
  state, or an inability to show native text; otherwise true.
- Relayout order:

```text
1. renderer
2. scrollbar
3. child-exit banner -> bottom_reserved
4. search(right gutter, bottom_reserved)
5. read-only(right gutter, search top-right reserved height)
6. key state(bottom_reserved)
7. inactive split overlay
```

- Close callback uses `App.requestCloseSurface(self, false)`. Read-only callback
  uses `Window.selectSurface(self)`, performs `.toggle_readonly` on core, and
  restores `focusTarget()` without accessing stale state after a destructive
  action (none is expected for this binding).

### Existing overlay interface extensions

- `SearchOverlay.layout` accepts `bottom_inset` and offsets bottom corners.
- `SearchOverlay.topRightReservedHeight(dpi)` reports occupied height only while
  active in the top-right corner.
- `SearchOverlay.Callbacks` gains `layout_changed`; finishing a drag notifies
  Surface so the read-only position is recomputed.
- `KeyStateOverlay.layout` accepts `bottom_inset` and applies it only in its
  bottom position.
- All existing hidden fixtures initialize the new callback/inset fields and
  keep their current behavior at zero inset.

### `App.zig` routing

```text
.readonly:
  app target     -> false
  surface target -> rt_surface.setReadonly(value); true

.show_child_exited:
  app target     -> false
  surface target -> rt_surface.showChildExited(value) // returns handled bool
```

Remove `.readonly` from the no-state notification bucket and
`.show_child_exited` from unsupported UI. The existing command-palette support
policy already includes `toggle_readonly`, so its row becomes observably useful
without another policy change.

## Interfaces and Compatibility

- No public config, C ABI, shared action, terminal, renderer, or schema change.
- New code is compiled only through the Win32 apprt export surface.
- Existing search/key-state native module method signatures change internally;
  all call sites and fixtures are updated in the same integration ticket.
- Upgrade/migration notes are unnecessary.

## Performance and Resource Budgets

- No per-frame allocation, timer, polling, renderer message, or PTY operation.
- Read-only notification-to-visibility path is synchronous and O(1).
- Child-exit path performs one bounded message formatting/UTF-16 conversion.
- Layout remains O(1) and must not measurably change renderer input latency.
- Each Surface adds at most one tooltip and three visible/control HWNDs plus two
  owned message-font handles (one per independently testable component).

## File Changes

### New Files

- `src/apprt/win32/ChildExitedModel.zig` — pure exit severity/text model and tests.
- `src/apprt/win32/ReadonlyOverlay.zig` — native read-only button/tooltip.
- `src/apprt/win32/ChildExitedOverlay.zig` — native exit banner/Close control.
- `docs/specs/windows-status-overlays/{epic-brief,core-flows,tech-plan,tickets}.md`
  — locked specification chain and verification journal.

### Modified Files

- `src/apprt/win32/Surface.zig` — ownership, routing callbacks, layout, DPI,
  settings, parent-message handling, teardown, fixtures.
- `src/apprt/win32/App.zig` — exact target action routing.
- `src/apprt/win32/SearchOverlay.zig` — bottom inset/top-right reservation and
  drag relayout callback.
- `src/apprt/win32/KeyStateOverlay.zig` — child-banner bottom inset.
- `src/apprt/win32/Tab.zig` — reference-only Surface fixture initialization.
- `src/apprt/win32.zig` — module exports/test discovery.
- `PARITY.md` — check only child-exited/read-only overlays after every gate.

## Milestone Sequencing

| # | Milestone | Gate |
|---|---|---|
| 1 | Exit model | Pure formatting/state tests and format check. |
| 2 | Read-only native component | Hidden HWND state/click/focus/DPI/tooltip/teardown tests. |
| 3 | Child-exit native component | Hidden HWND severity/text/Close/DPI/color/teardown tests. |
| 4 | Surface/App integration | Focused status plus existing search/key/split/tab/input tests and production build. |
| 5 | Parity completion | Compatibility build, full suite, diff/process audit, checklist and commit. |

## Testing Strategy

- **Layer 1 — pure**: exact model strings, severity, runtime and exit-code
  boundaries, repeated state changes.
- **Layer 2 — hidden native**: offscreen `WS_EX_TOOLWINDOW` owner shown with
  `SW_SHOWNA`; native text, tooltip registration, click/BM_CLICK, visibility,
  insets, 96/192 DPI, settings refresh, partial init, repeat teardown, and
  callback that deinitializes during activation.
- **Layer 3 — integration**: exact per-Surface App routing, read-only on/off,
  zero-runtime fallback, nonzero-runtime handled state, split/tab/zoom ancestor
  visibility, search/read-only and banner/key-state coexistence, queued exact
  close, and reference-fixture final-unref.
- **Layer 4 — regressions**: focused Win32 status/search/key/input/tab/split
  filters, `zig build`, `zig build -Dapp-runtime=none`, and full
  `zig build test`.
- Verification never launches a foreground Ghostty window or injects global
  desktop input.

## Risks and Mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| Close callback causes UAF | Medium | Critical | Queue exact close, final callback operation, destructive-callback regression. |
| Button traps terminal focus | Medium | High | Internal focus containment, exact Surface selection, explicit renderer focus restore. |
| New overlays overlap existing chrome | High | Medium | Reserved-inset interfaces and small-pane/corner tests. |
| Tooltip retains invalid text/tool HWND | Medium | High | Static UTF-16 text, explicit TTM_DELTOOL, child-first teardown. |
| High-DPI controls remain tiny | Medium | High | Transactional message fonts and all metrics through `ControlFont.scale`. |
| Runtime-zero banner suppresses diagnostics | Medium | High | Explicit false return before native mutation; regression test. |
| Auto-close races show/teardown | Medium | High | Idempotent state, queued close, partial-init and immediate teardown tests. |
| Existing input latency regresses | Low | Critical | No renderer key-path change; rerun focused input/wakeup tests and full suite. |

## Observability and Diagnostics

- Native creation/teardown/UTF conversion failures use the existing `.win32`
  log scope with `GetLastError` where applicable.
- No routine toggle/exit log spam; shared core already logs abnormal exits.
- Hidden tests expose real HWND text/state rather than private-only assertions.
- Failure journal entries record each verification failure and falsified
  hypothesis in `tickets.md`.

## Red-Team Review

- Ambiguity resolved: “native banner handled” means core may omit fallback text;
  therefore Win32 returns true only after real text/control state is installed.
- Failure scenario: `WM_COMMAND` IDs collide with another host child. Mitigation:
  verify both control HWND and notification code, not the ID alone.
- Failure scenario: a hidden tab reports `IsWindowVisible == false` and code
  mistakenly clears model state. Mitigation: desired visibility remains model
  state; ancestor visibility is structural only.
- Failure scenario: a search drag changes corners without Surface relayout.
  Mitigation: explicit layout-changed callback from drag completion.
- Hidden assumption: common-controls tooltip subclassing is safe under repeated
  init/deinit. Hidden native tests must falsify it before integration.
- Kill criterion: stop if correctness requires a core/ABI change, renderer-grid
  resize, or any foreground/global-input verification.
