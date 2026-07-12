<!-- status: implemented and verified (2026-07-12) -->
# Tech Plan: Native Windows Search and Scrollbars

## Architecture Overview

Each Win32 `Surface` gains one stable host HWND. The tab split tree positions
hosts rather than renderer HWNDs; the existing renderer HWND remains the D3D11
swap-chain/input target and fills its host. Native scrollbar/search controls and
the existing inactive overlay become host-owned chrome.

```text
App message loop/action router
└── Window (top-level HWND + tab control)
    └── Tab (content HWND + Surface.Tree)
        └── GhosttySurfaceHost                 one per split leaf
            ├── GhosttySurface                 existing D3D11 HWND
            ├── SCROLLBAR                      native vertical overlay
            ├── GhosttySearchOverlay           custom Zig host
            │   ├── EDIT                       native Unicode field
            │   ├── STATIC                     match counter
            │   └── BUTTON × 3                 up/down/close
            └── GhosttySplitOverlay            topmost transparent dimmer
```

Core contracts remain unchanged. UI callbacks invoke
`CoreSurface.performBindingAction(.search/.navigate_search/.end_search/
.scroll_to_row)`, while `App.performAction` delivers start/end, result, and
scrollbar notifications back to the exact runtime surface.

Evidence for the design:

- `src/Surface.zig:4895-4992` already owns the complete search lifecycle and
  binding actions; the apprt only supplies UI.
- `src/apprt/gtk/class/search_overlay.zig` and its template establish the
  per-surface preserved query, four-corner overlay, counter, and key behavior.
- `macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift` establishes the
  300 ms debounce for one/two-character queries.
- `src/apprt/gtk/class/surface.zig:988-1027,2430-2465` establishes row-unit
  scrollbar updates, feedback suppression, and `scroll_to_row` dispatch.
- Existing `src/apprt/win32/{Tab,Surface}.zig` already provides a stable
  per-leaf pointer and child-HWND split layout; the host changes only the native
  parent/layout boundary, not core or renderer identity.

## Design Decisions

| Decision | Choice | Rationale | Trade-off |
|---|---|---|---|
| Leaf chrome boundary | One custom host HWND per Surface | Matches GTK/macOS wrapper-per-leaf ownership and prepares later overlays/accessibility | Adds one lightweight HWND per split |
| Renderer identity | Keep `Surface.hwnd` as `GhosttySurface` | Zero D3D11/swap-chain/input ABI churn | Callers must distinguish host vs renderer HWND |
| Search controls | Native EDIT/STATIC/BUTTON hosted by Zig | Correct Unicode/IME/system accessibility primitives without C or toolkit | Native styling follows current classic-control theme |
| Search state | Pure owned `SearchModel` plus native view adapter | Deterministic lifecycle/debounce/counter tests and one source of query truth | Small synchronization layer with EDIT text |
| Scrollbar state | Pure `ScrollbarModel` plus native adapter | Safely reconciles `usize` rows with signed 32-bit USER32 ranges | Huge histories use proportional thumb positions |
| Scrollbar geometry | Overlay at host right edge | History appearance never changes terminal columns | Covers a narrow renderer strip, like macOS overlay scroller |
| Focus model | Host containment + remembered renderer/search target | Chrome interaction does not deactivate its terminal surface; tab return restores intent | Requires subclass focus notifications |
| Keyboard translation | Translate key-down for non-renderer HWNDs only | Native EDIT needs WM_CHAR/IME; terminal renderer already performs its own translation | Message loop must cheaply identify renderer HWNDs |
| DPI fonts | Shared owned system-message-font helper | Reuses and hardens the current tab DPI work; transactional replacement | One small Win32 utility module |
| Execution | Sequential, detailed, autonomous, uncommitted | Files/lifetimes overlap heavily and prior user direction requests continuous execution | No per-ticket commits without fresh permission |

## Non-Negotiable Invariants

- All host/control HWND, model, timer, focus, and action mutations occur on the
  Win32 UI thread.
- `Surface.hwnd` remains the renderer HWND for its entire initialized lifetime.
- A Surface owns its host and every chrome child; no control callback may
  outlive the Surface allocation.
- Host/control teardown precedes core/surface destruction where callbacks could
  otherwise reenter core; every subclass/timer/userdata link is removed.
- Programmatic `SetWindowTextW` and `SetScrollInfo` never generate a duplicate
  core action.
- Search queries are UTF-8 in the model/core and UTF-16 only at USER32 calls.
- Result indices remain zero-based internally and add one only for display.
- Scroll mapping clamps invalid state, never overflows, and maps exact top and
  bottom endpoints.
- Only hosts structurally visible in the active shown tab can be
  renderer-visible; occlusion still occurs before native hiding.
- Failed host/chrome creation leaves no partial native object or registered
  Surface behind.

## Data Model

```text
ControlFont.Message {
  handle: HFONT?
  update(dpi, controls[])       // create/apply/swap/delete transactionally
  deinit()
}

SearchModel {
  needle: ArrayListUnmanaged(u8) // owned UTF-8, preserved while hidden
  active: bool
  total: ?usize
  selected: ?usize              // zero-based
  begin(allocator, initial) -> { query_changed, should_dispatch }
  replaceOwnedNeedle(allocator, []u8)
  end()                         // hide/reset results, preserve needle
  debounceMilliseconds() -> 0|300
  formatCounter(buffer) -> []const u8
}

SearchOverlay {
  allocator, instance, parent_host
  hwnd, edit, counter, previous, next, close: HWND?
  font: ControlFont.Message
  model: SearchModel
  callbacks: { search, navigate, end, focus_changed }
  corner: top_left|top_right|bottom_left|bottom_right
  preferred_focus: bool
  setting_text: bool
  drag: ?{ pointer_origin, window_origin }
  right_inset: i32
}

ScrollbarModel {
  state: { total, offset, len }
  native: { minimum, maximum, page, position }
  maxOffset(), rowToNative(), nativeToRow()
  targetFor(command, track_position) -> ?usize
}

Scrollbar {
  parent_host, hwnd: HWND?
  model: ScrollbarModel
  callbacks: { scroll_to_row, focus_changed }
  enabled: bool
  last_sent_row: ?usize
  update(core_state), setEnabled(), layout(), handleScroll()
}

Surface additions {
  host_hwnd: HWND?
  search_overlay: SearchOverlay
  scrollbar: Scrollbar
  focus_target: renderer|search
}
```

## Component Responsibilities

### Surface host and `Surface`

- Register/create `GhosttySurfaceHost` as the split-tree native child.
- Create the renderer, search, scrollbar, and inactive overlay beneath it.
- Fill the host with the renderer, then layer scrollbar/search/dimmer in stable
  z-order without changing renderer client dimensions.
- Route host `WM_VSCROLL`, size, show, focus, and destruction messages.
- Expose `focusTarget`, `containsHwnd`, `refreshConfiguration`, and
  `refreshSystemSettings` helpers.
- Treat renderer/control focus transitions inside the host as one focused core
  surface; notify false only when focus leaves the host.

### `SearchModel`

- Own the persisted UTF-8 query and nullable result state.
- Decide start/reopen replacement and debounce policy in pure code.
- Produce stable `0/0`, `-/total`, or `selected+1/total` text.
- Reset result display on query changes/end without erasing the query.

### `SearchOverlay`

- Own all native search HWNDs, subclasses, timer, font, layout, drag state, and
  UTF conversion.
- Suppress `EN_CHANGE` during programmatic assignments and explicitly schedule
  one search afterward.
- Intercept Enter/Shift+Enter, F3/Shift+F3, Escape, and tab traversal; consume
  their translated character messages.
- Notify Surface on control focus entry/exit and keep the requested focus target.
- Snap drag completion to a corner and relayout around the scrollbar inset.

### `ScrollbarModel` and `Scrollbar`

- Normalize core row state and map it to `SCROLLINFO` exactly when possible,
  proportionally above Win32 capacity using wide integer math.
- Translate every supported `SB_*` command, using `SIF_TRACKPOS` for the thumb.
- Suppress duplicate rows and optimistically advance native state.
- Apply config visibility and DPI system width without changing renderer size.

### `App`, `Window`, and `Tab`

- `App` routes the five search/scrollbar actions and distinguishes app-target
  config replacement from surface-target chrome refresh.
- `App.dispatchMessage` skips `TranslateMessage` only for renderer HWND
  key-downs, retaining Ghostty's low-latency terminal input path while enabling
  standard control text input.
- `Window` focuses each Surface's remembered target and propagates DPI/settings
  and config refresh to every leaf.
- `Tab` positions/shows/hides host HWNDs, keeping occlusion order and split
  geometry unchanged.

## Interfaces and Compatibility

- No public C API, terminal, renderer, config schema, or binding change.
- Existing `Surface.hwnd` meaning remains compatible with D3D11 and core apprt
  calls; new `host_hwnd` is Win32-internal.
- Correct the stale internal action documentation to state that
  `search_selected` is zero-based.
- `scrollbar=system|never` retains its existing config syntax/default.
- Windows 10/11 system APIs already in the centralized native dependency set
  are sufficient; no new third-party package or helper language.

## File Changes

### New files

- `src/apprt/win32/ControlFont.zig` — owned DPI-aware system message font.
- `src/apprt/win32/SearchModel.zig` — pure search presentation state/tests.
- `src/apprt/win32/SearchOverlay.zig` — native find overlay and hidden HWND tests.
- `src/apprt/win32/ScrollbarModel.zig` — pure row/native mapping and command tests.
- `src/apprt/win32/Scrollbar.zig` — native vertical scrollbar adapter/tests.

### Modified files

- `src/apprt/win32/Surface.zig` — host ownership/layout, chrome callbacks, focus
  containment, per-surface config/DPI/settings integration.
- `src/apprt/win32/Tab.zig` — position and hide/show hosts instead of renderer
  HWNDs; retain split/occlusion semantics.
- `src/apprt/win32/Window.zig` — shared font utility, search-aware focus, chrome
  refresh propagation, host-aware native tests.
- `src/apprt/win32/App.zig` — class lifecycle, action/config routing, selective
  character translation, renderer HWND lookup.
- `src/apprt/win32/native.zig` — host/search class names.
- `src/apprt/win32.zig` — export new modules for test discovery.
- `src/apprt/action.zig` — correct selected-index documentation.
- `PARITY.md` — check only after all gates pass.

## Performance and Resource Budget

- Normal terminal key-down remains on the existing direct translation path;
  renderer HWND lookup is bounded by the small number of open surfaces and can
  use direct tree iteration without allocation.
- Native edit display is immediate; only core search submission is debounced.
- Scrollbar commands allocate nothing and dispatch at most once per changed row.
- Layout and DPI/settings refresh allocate only when replacing an HFONT or
  programmatic query conversion requires it.
- Each split adds one host, one scrollbar, and search controls; no renderer,
  thread, or timer exists for hidden/inactive search beyond a dormant HWND set.

## Diagnostics

- Existing `.win32` logs cover class/control creation, UTF conversion, timer,
  focus, scroll mapping, action, and HWND layout failures.
- Assertions guard UI-thread ownership, initialized host/child relationships,
  and active callback lifetime.
- Pure model tests localize counter/debounce/range/overflow errors without UI.
- Hidden native tests inspect actual parentage, fonts, visibility, focus, text,
  commands, and teardown without displaying windows.

## Milestone Sequencing

| # | Milestone | Gate |
|---|---|---|
| 1 | Host + shared font boundary | Existing split/tab/DPI tests and build pass |
| 2 | Scrollbar model/native adapter | Pure overflow/command and hidden control tests pass |
| 3 | Search model/native overlay | Unicode/debounce/focus/key/DPI hidden tests pass |
| 4 | Action/config/message integration | End-to-end targeted Win32 tests and offscreen executable smoke pass |
| 5 | Regression/parity | Format, both builds, full suite, diff checks pass |

## Testing Strategy

- **Pure tests**: query persistence/start/debounce/counter; scrollbar clamp,
  ordinary exact mapping, huge-range scaling, endpoint round trips, every
  command, and duplicate suppression decisions.
- **Native hidden-HWND tests**: host hierarchy/z-order, renderer size stability,
  native EDIT Unicode/change/timer/key behavior, focus containment, scaled
  message fonts/layout, scrollbar visibility/SCROLLINFO, config toggles, and
  repeated teardown.
- **Integration tests**: App action routing, selective key translation, split/
  tab/zoom/hide/restore host behavior, and renderer visibility invariants.
- **Regression gates**: focused filters, `zig build`,
  `zig build -Dapp-runtime=none`, `zig build test`, offscreen executable smoke,
  and `git diff --check`.

## Risks and Mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---:|---:|---|
| Host refactor breaks D3D sizing/visibility | Medium | Critical | Preserve renderer HWND, transactional parent hierarchy, run split/pacer regressions after milestone 1 |
| Native EDIT receives no characters | High without fix | High | Selective `TranslateMessage` helper plus native text-input regression |
| Focus gets stuck or terminal remains falsely active | Medium | High | Host containment checks on both renderer and subclass focus transitions |
| Programmatic edit double-submits | Medium | Medium | Suppression flag plus model callback-count tests |
| Scrollbar overflows/truncates thumb | Medium | High | Pure wide-integer model and endpoint/`INT_MAX` tests |
| Async search result briefly stale | Medium | Low | Reset display on query change/end; accept core as eventual authority like existing apprts |
| Control/font callback survives Surface | Low | Critical | Strict teardown order, subclass removal, timer kill, cleared userdata, allocator tests |
| Dim overlay loses topmost/input-transparent behavior | Medium | High | Host z-order hidden test and unchanged overlay hit-test contract |

## Red-Team Lock Review

- The most failure-prone boundary is host introduction, so it is isolated and
  verified before search/scrollbar logic.
- No pattern claim relies on a hypothetical abstraction; shared core, GTK,
  macOS, and existing Win32 files above are concrete references.
- The plan deliberately includes message translation and surface-target config,
  which are required for a working native control rather than optional cleanup.
- Kill criterion remains renderer-HWND instability; any discovery requiring it
  must stop execution and revise the locked specs.
