<!-- status: implemented and verified (2026-07-12) -->
# Tech Plan: Native Windows Split Panes

## Architecture Overview

The existing Win32 hierarchy gains a native content-host HWND per tab, and a
`Tab` replaces its single owned `Surface` with Ghostty's shared immutable
`datastruct.SplitTree(Surface)`. Each leaf remains one stable child HWND, core
surface, process, and D3D11 swap chain. The tab host owns pane layout, divider
painting/input, overlays, and structural visibility; `Window` only places and
shows the selected host beneath the native tab control.

```text
App
└── Window (top-level HWND, tab control, divider input/paint)
    └── Tab (content-host HWND + immutable Surface.Tree + active leaf)
        └── content-host HWND (divider paint/input/capture)
            ├── Split(horizontal, ratio)
            │   ├── Surface child HWND + optional dim overlay
            │   └── Split(vertical, ratio)
            │       ├── Surface child HWND + optional dim overlay
            │       └── Surface child HWND + optional dim overlay
            └── zoomed leaf handle (optional)
```

Evidence for the chosen behavior:

- `src/datastruct/split_tree.zig` already implements reference-counted leaves,
  split/remove, wrapped sequential and spatial navigation, resize, equalize,
  zoom migration, and extensive tests.
- `src/apprt/gtk/class/split_tree.zig` converts resize pixels using full widget
  dimensions, selects previous-then-next on close, applies navigation zoom
  policy, and rebuilds view hierarchy without recreating surfaces.
- `macos/Sources/Features/Splits/TerminalSplitTreeView.swift` provides the
  reference for continuous divider resizing and noninteractive inactive-pane
  overlays.
- The completed Win32 tab container already supplies stable tab identity and
  child-HWND D3D11 isolation in `src/apprt/win32/{Window,Tab,Surface}.zig`.

## Design Decisions

| Decision | Choice | Rationale | Trade-off |
|---|---|---|---|
| Tree model | `datastruct.SplitTree(Surface)` | One authoritative Ghostty algorithm and existing test corpus | Requires explicit Win32 leaf reference counting |
| Surface identity | Intrusive UI-thread refcount on `Surface` | Immutable tree versions can share the exact HWND/core/process object | Lifetime rules become non-negotiable |
| Geometry | New pure `SplitLayout.zig` projection | Deterministic rounding/zoom/divider tests without USER32 | A small adapter mirrors tree recursion |
| Native host | One child content HWND per `Tab` | One stable owner for divider paint/input, tab visibility, future accessibility, and pane children | Adds one lightweight HWND per tab |
| Divider UI | Reserved host-client gaps painted/dragged by `Tab` | Native cursor/capture behavior without a second toolkit or tab-control ambiguity | Tab owns transient divider hit state |
| Inactive dimming | Noninteractive layered child overlay per surface | Matches macOS/GTK configuration without changing renderer contracts | One lightweight HWND per surface |
| Tree mutation | Immutable replacement except live divider `resizeInPlace` | Matches shared-tree design; in-place drag avoids allocation per mouse event | Drag cancellation retains last ratio, like native splitters |
| Close semantics | Pane close removes a leaf; tab close destroys an entire tree | Prevents the active split from redefining `close_tab` | Requires separate close paths |

## Non-Negotiable Invariants

- All tree, HWND, focus, and layout mutations occur on the Win32 UI thread.
- A tree leaf owns exactly one reference to a stable `Surface`.
- A surface is deinitialized/destroyed only when its last tree/creator reference
  is released.
- Replacements acquire references to all surviving leaves before the old tree
  is deinitialized.
- A tab with content always has exactly one active leaf that belongs to its
  tree.
- `close_tab` never degrades into close-active-pane.
- Only structurally visible panes in the selected, shown, non-minimized window
  may be renderer-visible.
- Overlay HWNDs are never focusable or hit-testable.
- No negative/overlapping rectangles are emitted after ratio rounding.

## Data Model

```text
Surface {
  app: *App
  window: *Window
  hwnd: HWND
  overlay_hwnd: HWND
  ref_count: usize              // UI thread only; creator/tree ownership
  ...existing core/renderer/input state
}

Tab {
  window: *Window
  hwnd: HWND                      // content host, child of Window
  tree: Surface.Tree            // owns all leaf references
  active_surface: *Surface      // non-owning pointer into tree
  split_layout: ?SplitLayout.Result
  split_drag: ?{ handle, divider }
}

SplitLayout.Rect {
  x: i32, y: i32, width: i32, height: i32
}

SplitLayout.Leaf {
  handle: Surface.Tree.Node.Handle
  rect: Rect
}

SplitLayout.Divider {
  handle: Surface.Tree.Node.Handle
  layout: horizontal | vertical
  rect: Rect                    // painted/hit-tested divider gap
  bounds: Rect                  // parent split bounds for drag ratio
}

SplitLayout.Result {
  leaves: []Leaf
  dividers: []Divider
  deinit(Allocator)
}

```

## Component Responsibilities

### `Surface`

- Expose `Tree = datastruct.SplitTree(Surface)` plus `ref`/`unref` required by
  the shared tree.
- Create its terminal and transparent layered dim-overlay HWNDs as children of
  the owning tab's content host.
- Route native focus and mouse entry to `Window` so the tab's active leaf stays
  synchronized.
- Paint the overlay from current `unfocused-split-fill`/background and apply
  `1 - unfocused-split-opacity` as layered alpha.

### `Tab`

- Own the tree and active-leaf pointer.
- Own/register its content-host HWND, cached layout, divider painting, hit
  testing, pointer capture, and drag state.
- Create initial/split surfaces with correct `.window`, `.tab`, or `.split`
  context and parent font size.
- Resolve handles by surface identity.
- Perform split, goto, resize, equalize, zoom, remove, iteration, confirmation,
  and aggregate render operations.
- Replace trees transactionally and retain active identity.
- Project/show/size its leaf and overlay children from the pure layout result.

### `SplitLayout`

- Recursively project ratios into integer rectangles.
- Reserve DPI-scaled divider gaps with deterministic remainder assignment.
- Emit only the zoomed leaf when zoomed.
- Be pure and exhaustively tested for nesting, ratio boundaries, odd pixels,
  zoom, and full area accounting.

### `Window`

- Hide/occlude the previous tab host, place the selected host in the content
  rectangle, then let that tab project its panes.
- Distinguish surface removal from whole-tab removal.
- Update active pane/title/focus/overlay state on click, hover, navigation,
  present, tab selection, and close.
- Iterate every leaf for render, DPI, visibility, lookup, confirmation, and
  teardown behavior.

### `App`

- Route the five split actions to the target surface's tab/window.
- Remove those actions from the unsupported block.
- Keep the existing queued individual-surface close mechanism; tab/window close
  remain aggregate UI-thread operations.

## File Changes

### New files

- `src/apprt/win32/SplitLayout.zig` — pure tree-to-pixel projection and tests.

### Modified files

- `src/apprt/win32/Surface.zig` — tree leaf refcount, overlay HWND, focus/mouse
  routing, overlay paint/hit behavior.
- `src/apprt/win32/Tab.zig` — content-host HWND, replace single surface with
  tree, split operations, layout, divider paint/input/capture.
- `src/apprt/win32/Window.zig` — multi-leaf iteration/layout, divider UI,
  close-path separation, focus/title/visibility coordination.
- `src/apprt/win32/App.zig` — split action routing plus tab-host/overlay class
  lifecycle.
- `src/apprt/win32/native.zig` — tab-host/overlay class names and COLORREF helper
  if SDK macros do not translate.
- `src/apprt/win32.zig` — export the split layout module for test discovery.
- `src/config/Config.zig` — document Windows support for split-specific visual
  and focus settings where platform support is currently unstated/limited.
- `PARITY.md` — check the item only after every verification gate passes.

## Interaction and Compatibility

- No terminal-core, renderer, shared-tree, or public C API change is required.
- Existing tabs with one pane behave identically; the tab bar remains unaware
  of tree depth except that its title follows the active pane.
- Existing config and binding names are reused without migration.
- Common Controls and D3D11 dependencies remain unchanged.

## Performance and Resource Budget

- Tree mutations are proportional to node count; practical split trees are
  small and use the existing arena implementation.
- Divider drag performs no allocation and should stay within one UI-frame
  budget.
- Layout allocates at most one leaf/divider record per tree node and reuses the
  window cache where practical.
- Each pane adds one transparent overlay HWND only when the platform runtime is
  Win32; it has no renderer or backing process.

## Diagnostics

- Log failed surface creation, tree mutation, overlay setup, HWND positioning,
  and native capture operations in the existing `.win32` scope.
- Assertions guard refcount underflow, active-leaf membership, handle validity,
  and UI-thread ownership assumptions.
- Pure layout diagrams/model tests localize geometry failures without GPU/UI
  involvement.

## Milestone Sequencing

| # | Milestone | Gate |
|---|---|---|
| 1 | Pure layout projection | Focused geometry/zoom/divider tests pass |
| 2 | Tree ownership | One-pane tab and immutable split/remove lifetime tests/build pass |
| 3 | Split actions/layout | Creation, goto, resize, equalize, zoom, pane close tests pass |
| 4 | Native interaction/visuals | Hidden HWND divider/overlay/focus tests pass |
| 5 | Regression | Format, both builds, focused tests, full suite pass |

## Testing Strategy

- **Pure unit tests**: `SplitLayout` rectangle accounting, shared tree action
  mapping, close successor, zoom visibility, and extreme ratios.
- **Shared model tests**: retain the existing comprehensive
  `datastruct.SplitTree` suite as the semantic oracle.
- **Native hidden-window tests**: sibling child/overlay z-order, noninteractive
  hit testing, visibility across hide/show, divider cursor/capture primitives.
- **Regression gates**: targeted filters, `zig build`,
  `zig build -Dapp-runtime=none`, and full `zig build test`.

## Risks and Mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---:|---:|---|
| Refcount error frees a live HWND/core surface | Medium | Critical | Transactional tree replacement, underflow assertions, focused lifetime tests |
| Overlay intercepts terminal input | Medium | High | `WS_EX_TRANSPARENT/NOACTIVATE`, `HTTRANSPARENT`, native hit test |
| Child HWND z-order covers divider/tab UI | Medium | High | Dedicated clipped tab host, explicit `SetWindowPos` ordering, hidden native regression |
| Hide/zoom transition revives inactive pacer | Medium | Critical | Occlude before hide; restore from structural visibility only |
| Integer rounding creates seams/overlap | Medium | Medium | Pure full-area accounting tests and deterministic remainder |
| Closing tab only removes active split | Medium | High | Separate `destroySurface`/`destroyTab` methods and aggregate tests |
| Nested resize targets wrong divider | Low | High | Delegate key resize selection to shared tree and cover mixed-axis cases |

## Red-Team Lock Review

- Three primary failure classes are lifetime/refcount corruption,
  visibility/pacing corruption, and close-path semantic confusion.
- Hidden assumption: layered child windows compose reliably on supported
  Windows 10/11 versions; the native hidden test is the validation gate.
- Kill criterion: failure of transparent child overlays does not justify
  renderer hacks; drop only the dim overlay into a follow-up while retaining
  correct split mechanics, and document that deviation explicitly.
