<!-- status: WSPLIT-1 through WSPLIT-5 complete (2026-07-12) -->
# Tickets: Native Windows Split Panes

Execution is autonomous, sequential, and uncommitted. The tickets share
ownership-sensitive Win32 files, so parallel editing is intentionally avoided.

## WSPLIT-1: Pure split layout projection ✅

**Specs**: `tech-plan.md` §Data Model, §Testing Strategy
**Files**: `src/apprt/win32/SplitLayout.zig`, `src/apprt/win32.zig`
**Dependencies**: none
**Effort**: medium
**Parallel group**: none

**Implementation**:

1. Add pure rectangle, leaf, divider, and result types.
2. Recursively project a compatible split tree into integer rectangles.
3. Reserve a caller-provided divider thickness and assign rounding remainder
   deterministically without overlap.
4. Emit one full-size leaf and no dividers when zoomed.
5. Add focused tests for horizontal/vertical/nested trees, odd sizes, ratios
   0/1, zoom, and exact area/gap accounting.

**Acceptance criteria**:

- [x] No USER32/D3D dependency.
- [x] Every leaf rectangle is nonnegative and contained by its parent.
- [x] Sibling leaves plus divider exactly cover their parent axis.
- [x] Zoom emits only the target leaf over the full bounds.
- [x] Focused tests pass.

**Verification**: `zig build test -Dtest-filter=SplitLayout`

**Rollback**: remove the isolated module/export.

**Failure journal**:

- Focused test initially expected a 7/5 horizontal allocation for 13 pixels
  with a 1-pixel divider. The projector correctly reserved the divider first,
  leaving 12 pixels and producing 6/6. Corrected the stale expected geometry;
  the exact-accounting assertions remain the regression gate.

## WSPLIT-2: Reference-counted tab split ownership ✅

**Specs**: `tech-plan.md` §Surface, §Tab, §Non-Negotiable Invariants
**Files**: `src/apprt/win32/Surface.zig`, `src/apprt/win32/Tab.zig`
**Dependencies**: WSPLIT-1
**Effort**: large; implementation is split into ownership and operations below
**Parallel group**: none

**Implementation**:

1. Define `Surface.Tree` from the shared split tree.
2. Add checked UI-thread `ref`/`unref` ownership; last unref performs existing
   surface deinit and allocation destruction.
3. Give each `Tab` a dedicated child content-host HWND, then convert it from one
   owned surface to an owned tree plus non-owning active leaf.
4. Add safe iteration, lookup, handle resolution, confirmation, and render
   helpers.
5. Implement transactional new-split/tree replacement with `.split` context
   and parent font inheritance.
6. Implement goto/zoom policy, key resize, equalize, and pane removal with
   correct active successor.

**Acceptance criteria**:

- [x] Existing one-pane tabs retain behavior.
- [x] Immutable transformations preserve exact surface/HWND/core identity.
- [x] Failed allocation leaves old tree, focus, and ownership intact.
- [x] Removing a leaf releases only that leaf after survivors are owned.
- [x] Tab deinit releases every pane exactly once.
- [x] One-pane resize/equalize/zoom correctly report unperformable.

**Verification**:

- Focused shared split-tree and Win32 tab tests.
- Debug native build with allocator leak checks through `zig build test`.

**Rollback**: restore direct single-surface Tab ownership; no shared-core API
changes are involved.

**Failure journal**:

- The first native compile inferred the conditional `SWP_SHOWWINDOW` flags as
  signed while `SetWindowPos` requires `UINT`. Replaced the mixed expression
  with an explicitly typed `UINT` accumulator; no runtime behavior changed.
- The first ownership-test compile attempted to mutate a temporary tree
  iterator. Stored the iterator in a mutable local, matching the shared-tree
  iterator contract; production ownership code was unaffected.
- The ownership fixture initially assumed iterator order was visual tree order.
  Shared `SplitTree` iterates node storage order instead. The test now resolves
  leaves by stable pointer identity and unconditionally releases every tree on
  assertion failure.

## WSPLIT-3: Window layout, focus, actions, and close semantics ✅

**Specs**: `core-flows.md` flows 1–3 and 5–10
**Files**: `src/apprt/win32/Tab.zig`, `src/apprt/win32/Window.zig`,
`src/apprt/win32/App.zig`, `src/apprt/win32/Surface.zig`
**Dependencies**: WSPLIT-2
**Effort**: large; gated separately from native divider visuals
**Parallel group**: none

**Implementation**:

1. Replace one-surface loops with complete tab-tree iteration for lookup,
   render, DPI, visibility, confirmation, and teardown.
2. Have each selected tab host project `SplitLayout`, hide/occlude excluded
   panes first, then size/show visible leaves in stable z-order; Window only
   sizes/shows the active host.
3. Synchronize active pane on native focus, click, focus-follows-mouse,
   navigation, present, tab switch, and close.
4. Route new/goto/resize/equalize/zoom actions and return exact performability.
5. Separate individual pane removal from whole-tab destruction; make all
   close-tab modes aggregate over complete trees.
6. Make active pane title drive the tab item and top-level window.

**Acceptance criteria**:

- [x] Arbitrary nested leaves receive correct child rectangles.
- [x] Hidden tab/zoom/minimize panes are renderer-occluded before hiding.
- [x] Restore enables all and only structurally visible panes.
- [x] Every split binding matches shared/GTK semantics.
- [x] `close_tab` destroys all panes; pane close removes only its leaf.
- [x] Last pane/tab/window teardown remains correct and idempotent.

**Verification**:

- `zig build test -Dtest-filter=SplitLayout`
- Focused Win32 visibility/lifecycle tests.
- `zig build`

**Rollback**: revert Window/App routing and Tab tree integration together to
avoid mixing ownership models.

## WSPLIT-4: Native dividers and inactive-pane visuals ✅

**Specs**: `core-flows.md` flows 4 and 7; `tech-plan.md` design decisions
**Files**: `src/apprt/win32/Tab.zig`, `src/apprt/win32/Window.zig`,
`src/apprt/win32/Surface.zig`, `src/apprt/win32/App.zig`,
`src/apprt/win32/native.zig`
**Dependencies**: WSPLIT-3
**Effort**: medium
**Parallel group**: none

**Implementation**:

1. Paint cached divider gaps in the tab content host with configured/default
   color.
2. Add host-owned divider hit testing, directional cursor, capture/cancel handling,
   allocation-free live ratio mutation, and double-click equalize.
3. Register a noninteractive layered overlay class and create one overlay per
   surface.
4. Apply configured inactive fill/alpha only to visible inactive panes and keep
   overlay bounds/z-order synchronized.
5. Reapply visuals on focus, config reload, DPI, layout, zoom, and tab changes.

**Acceptance criteria**:

- [x] Divider drag does not recreate or refocus panes.
- [x] Capture loss safely ends drag.
- [x] Overlay never receives focus or mouse input.
- [x] Active/hidden/zoom-excluded panes never show the overlay.
- [x] Config colors/opacity and DPI-scaled divider thickness take effect.

**Verification**:

- Hidden native HWND test for layered-child support, hit transparency, z-order,
  hide/show, and divider primitives.
- Focused build/test filters.

**Rollback**: remove overlay/divider interaction while retaining keyboard split
mechanics only if the documented layered-child kill criterion is hit.

**Failure journal**:

- Native linking initially failed on `CreateSolidBrush` and `DeleteObject`
  after divider/overlay painting was added. Those APIs are provided by GDI32;
  added `gdi32` to the centralized Win32 runtime system-library set.
- The layered-child native test initially failed with a manifest-less test
  process. Windows only enables child `WS_EX_LAYERED` behavior for explicitly
  version-aware applications. Added the Windows 10 compatibility declaration
  to the shipping manifest and embedded the same resource in native tests.

## WSPLIT-5: Hardening and regression gates ✅

**Specs**: all locked split specs
**Files**: split test modules, `src/config/Config.zig`, `PARITY.md`
**Dependencies**: WSPLIT-4
**Effort**: medium
**Parallel group**: none

**Implementation**:

1. Extend hidden native coverage to nested child visibility and hide/restore.
2. Add regression tests for close successor, whole-tab close semantics, zoom
   removal, zero-area panes, extreme ratios, and repeated transformations.
3. Document Windows support for the implemented split settings.
4. Format changed files and run focused, production, compatibility, and full
   regression gates.
5. Check the parity item only after every gate passes.

**Acceptance criteria**:

- [x] Tests fail meaningfully against the prior single-surface Tab model.
- [x] No stale surface address, overlay HWND, tree reference, or renderer
  visibility survives teardown.
- [x] `zig fmt` reports no change after formatting.
- [x] Focused tests, `zig build`, `zig build -Dapp-runtime=none`, and
  `zig build test` pass.

**Verification**: commands listed above plus `git diff --check`.

**Rollback**: tests/docs can revert independently; production rollback follows
the WSPLIT-2/3 ownership boundary.

## Quality Check

- Every ticket has a concrete touch list, dependency, acceptance criteria,
  verification command, and rollback boundary.
- Dependencies are linear and acyclic because the same ownership-sensitive
  modules recur by design.
- The two large concerns are split into separate ownership and window-layout
  gates so each remains independently verifiable.

## Final Verification

Passed on native Windows on 2026-07-12:

- `zig build test -Dtest-filter=SplitLayout`
- `zig build test -Dtest-filter=SplitTree`
- `zig build test -Dtest-filter="Win32 split"`
- `zig build test -Dtest-filter="Win32 Tab"`
- `zig build test -Dtest-filter="Win32 tab container"`
- `zig build`
- `zig build -Dapp-runtime=none`
- `zig build test`
- Offscreen `ghostty-gui.exe` HWND hierarchy smoke under the shipping manifest
- `git diff --check`
