<!-- status: implemented and verified (2026-07-12) -->
# Tech Plan: Native Windows Command and Key-State Overlays

## Architecture Overview

The command palette is one lazily materialized owned popup per native Window.
The key-state indicator is one nonactivating native child per Surface host.
Both reuse the native message-font and lifecycle patterns established by search.

```text
App action router / live-address resolver
├── Window HWND
│   ├── tabs and active SplitTree
│   └── owned GhosttyCommandPalette WS_POPUP
│       ├── STATIC query label
│       ├── EDIT Unicode query
│       ├── BUTTON close
│       ├── SysListView32 result table
│       └── STATIC selected description / empty state
└── Tab content
    └── GhosttySurfaceHost (one per split)
        ├── GhosttySurface D3D11 renderer
        ├── scrollbar / search chrome
        ├── STATIC key-state indicator (subclassed, nonactivating)
        └── inactive split overlay
```

## Design Decisions

| Decision | Choice | Rationale | Trade-off |
|---|---|---|---|
| Popup form | Owned `WS_POPUP | WS_BORDER`, `WS_EX_TOOLWINDOW | WS_EX_CONTROLPARENT` | Native activation/dismissal and UIA hierarchy | Requires explicit owner hide/focus handling. |
| Result control | Report-style `SysListView32` with native item text | Accessible rows, scrolling, selection, high contrast | Multi-line rich rows are intentionally avoided. |
| Model ownership | Arena-cloned actions/strings plus reusable visible-index list | Config replacement and deferred messages cannot invalidate data | Rebuild allocates on each open. |
| Surface identity | Store integer address, re-resolve through App | No raw pointer dereference after close | Stale actions become safe no-ops. |
| Action dispatch | Clone selected action, close, resolve, execute | Destructive actions cannot invalidate callback state | Small temporary allocation per activation. |
| Filtering | Precomputed full Unicode case folds; substring + title initials | Correct Unicode and platform-behavior superset | Additional model memory. |
| Key labels | Dedicated Win32 Zig formatter | Windows names and no GTK dependency | Maintains a small key-name mapping/fallback. |
| Indicator | Native STATIC with subclass drag handling | System font/colors and accessible text with minimal HWNDs | Less visual ornament than custom keycaps. |

## Non-Negotiable Invariants

- All retained config actions, titles, descriptions, shortcuts, table names, and
  trigger labels are owned by their model.
- No stored address is converted to `*Surface` without a current App tree lookup.
- Palette closes before action execution and makes no access after dispatch.
- Popup text input never enters `Surface.handleKey`; renderer key-down behavior
  and latency remain unchanged.
- The indicator never calls `SetFocus` and returns `MA_NOACTIVATE`.
- `Surface.hwnd` remains the D3D renderer identity; no renderer ABI changes.
- Fonts remain alive until every native control is detached/destroyed.
- Subclasses and HWND userdata are removed before backing Zig storage is freed.
- App unregisters the palette class only after every Window/popup is destroyed.

## Data Model

```text
KeyLabel
  format(writer, input.Trigger) -> bool
    modifiers: Win, Ctrl, Alt, Shift
    key: readable physical name | Unicode scalar | reject catch_all

KeyStateModel
  tables:  ArrayList(owned UTF-8 table names)
  sequence: ArrayList(owned UTF-8 trigger labels)
  activateTable / deactivateTable / deactivateAllTables
  appendSequence / endSequence
  format(writer) -> visible accessible indicator text

CommandPaletteModel
  arena: ArenaAllocator
  entries: ArrayList(Entry)                 // arena-owned
  visible: ArrayList(usize)                 // entry indexes
  selected: ?usize                          // index within visible

Entry
  title: []const u8
  action_key: []const u8
  description: []const u8
  shortcut: []const u8
  folded_title/action/description: []const u21
  sort_key: usize
  payload: union {
    command: input.Binding.Action           // deep clone
    jump: usize                             // surface address only
  }

CommandPalette
  owner: HWND
  hwnd/edit/list/description/close: HWND
  invoking_surface: usize
  restore_focus: HWND
  model: CommandPaletteModel
  font: ControlFont.Message
  dpi: UINT
  visible/setting_query/initialized: bool
  callbacks: populate + activate + focus/dismiss seams
```

## Component Responsibilities

### `KeyLabel.zig`

Pure Win32 presentation formatting for shared triggers. Handle letters, digits,
function/arrow/navigation/numpad keys explicitly and title-case a stable W3C
enum fallback. Encode Unicode scalars directly and return false for catch-all.

### `KeyStateModel.zig`

Own stack/sequence strings and implement exact union semantics. Formatting must
preserve table activation order, sequence trigger order, coexistence, and safe
redundant clears. Unit tests cover ownership by mutating source buffers.

### `KeyStateOverlay.zig`

Create a hidden native STATIC under `Surface.host_hwnd`, subclass it for
nonactivating vertical drag and teardown, apply system message font, set real
window text, measure/clamp at current DPI, and show only when model has state.

### `CommandPaletteModel.zig`

Deep-clone commands into an arena, precompute Unicode folds, add jump metadata,
sort, filter, select, and wrap navigation without HWND dependencies. The model
survives palette dismissal and resets immediately before the next population.

### `CommandPalette.zig`

Lazily create the owned popup and native controls. Populate through callbacks on
each show, write native ListView rows/columns, intercept query/list keys with
subclasses, process `EN_CHANGE`/ListView notification activation, manage
selection description, close on activation loss, and process per-monitor DPI.

### `Window.zig`

Own the palette, toggle it for an exact Surface, populate current app commands
and jumps, handle activate callbacks with close-before-execute discipline, hide
on owner minimize/hide, refresh settings, and deinitialize before Window HWND.

### `Surface.zig` and `App.zig`

Surface owns/routs the key-state overlay and exposes the existing preferred
focus/present seams. App routes the three apprt actions, supplies live address
resolution across all Window/Tab trees, and defines the explicit Win32 command
support policy shared with palette population.

## Action Support Policy

Include commands handled by shared CoreSurface or the current Win32 App. Exclude
current Win32 gaps such as tab overview, window-decoration toggle, quick
terminal, background opacity, window navigation, reset-window-size, inspector,
GTK inspector, prompt titles, secure input, on-screen keyboard, updates,
undo/redo, and palette recursion. Keep this policy exhaustive by switching on
the action union tag so new actions require an explicit decision.

## Native Interaction Details

- Initialize `ICC_LISTVIEW_CLASSES` in App class registration.
- Use control IDs and `WM_COMMAND` for EDIT change/close; use `WM_NOTIFY` for
  ListView selection and activation.
- Edit/list subclasses handle Escape, Enter, Up/Down, Ctrl+P/Ctrl+N, Tab, and
  suppress duplicate `WM_CHAR` for handled keys.
- Set `LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER | LVS_EX_LABELTIP` and retain
  real title/action/shortcut item text.
- Position over the invoking Surface in screen coordinates and clamp to the
  monitor work area. Use `WM_DPICHANGED` suggested geometry transactionally.
- `WM_ACTIVATE` with `WA_INACTIVE` dismisses. Restore only if the owner/popup is
  still foreground; never reactivate Ghostty after external app focus.
- Owner `WM_SIZE(SIZE_MINIMIZED)`, `WM_SHOWWINDOW(false)`, and teardown hide or
  destroy the popup without restoring focus.

## File Changes

### New files

- `src/apprt/win32/KeyLabel.zig`
- `src/apprt/win32/KeyStateModel.zig`
- `src/apprt/win32/KeyStateOverlay.zig`
- `src/apprt/win32/CommandPaletteModel.zig`
- `src/apprt/win32/CommandPalette.zig`
- `docs/specs/windows-command-overlays/{epic-brief,core-flows,tech-plan,tickets}.md`

### Modified files

- `src/apprt/win32.zig` — export native overlay/model modules.
- `src/apprt/win32/native.zig` — palette class name and macro-safe helpers.
- `src/apprt/win32/App.zig` — class registration, actions, support policy,
  live-address lookup, common controls.
- `src/apprt/win32/Window.zig` — palette ownership/population/activation and
  owner lifecycle integration.
- `src/apprt/win32/Surface.zig` — key-state ownership, layout/DPI/actions.
- `PARITY.md` — check only after every regression gate passes.

## Milestone Sequencing

| # | Milestone | Gate |
|---|---|---|
| 1 | Pure state/label foundation | ownership, Unicode label, stack, sequence tests |
| 2 | Native key-state indicator | hidden HWND, drag, focus, DPI, split-local tests |
| 3 | Owned palette model | config clone, sort, filter, selection, stale address tests |
| 4 | Native popup | control hierarchy and keyboard/mouse interaction tests |
| 5 | App integration/hardening | exact target, jumps, destructive actions, owner/config/focus tests |
| 6 | Parity gate | shipped exe, builds, focused/full suite, clean diff/process |

## Testing Strategy

- Unit: label formatting, borrowed-name ownership, stack/sequence operations,
  Unicode folding/initials, sorting, filtering, selection wrapping, action clone.
- Hidden native HWND: classes, child hierarchy, item text, EDIT translation,
  keyboard/mouse activation, accessibility text, drag/snap, DPI/settings,
  focus loss, minimize/hide, partial teardown.
- Ownership/integration: independent split state, exact invoking target, stale
  jump/invoker no-op, destructive close action, config reload, tab/window close.
- Offscreen executable: Ctrl+Shift+P, Unicode query, action and jump execution,
  configured sequence/table indicator, split/tab switching, clean `WM_CLOSE`.
- Regression: `zig build`, compatibility build, focused filters, and full tests.

## Risks and Mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| Action destroys callback owner | High | Critical | close, clone, resolve, dispatch, no post-access |
| Borrowed config/table memory retained | Medium | Critical | deep-owned model and stack |
| Popup steals foreground on external loss | Medium | High | foreground-gated restoration |
| ListView macro/type translation mismatch | Medium | Medium | narrow Zig helpers and hidden-HWND tests |
| Unicode filtering differs by locale | Medium | Medium | deterministic full Unicode case folding |
| Overlay covers search/scrollbar | Low | Medium | center-only indicator; popup is separate owned window |
| Renderer latency/input regresses | Low | Critical | unchanged renderer branch plus E2E latency-sensitive path |

## Red-Team Result

- Ambiguous “key-sequence overlay” is defined to include the coexisting key-table
  stack because both shared action streams and both frontends do so.
- The most dangerous hidden assumption—active surface equals invoking surface—is
  explicitly rejected; invocation is address-stable and re-resolved.
- Stop if activation cannot be made no-access-after-dispatch or if native rows
  lose accessible text. Either requires redesign before parity can be claimed.
