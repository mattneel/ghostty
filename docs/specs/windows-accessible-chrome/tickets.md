<!-- status: implemented and verified (2026-07-13) -->
# Tickets: Accessible Windows Tab and Split Controls

## Execution Order

Tickets are dependency ordered and committed separately. T2 and T3 form
parallel group A after T1. All later tickets are sequential because they share
provider or production-integration files.

---

## WUIAC-1: Extract Safe Native UIA Test Fixtures ✅

**Specs**: `tech-plan.md` §Evidence and Project-Native Patterns, §Testing Strategy
**Files**: `src/apprt/win32/UiaTestFixtures.zig`,
`src/apprt/win32/UiaTextProvider.zig`, `src/apprt/win32.zig`,
`src/os/windows/c.zig`
**Touch list**: test-only HWND fixture, bounded message pump, handler lifetime,
COM client creation, SDK compile probes
**Dependencies**: None
**Effort**: Medium
**Parallel group**: —

**Description**:

Extract the proven offscreen/no-activate HWND, foreground-invariance, bounded
message-pump, UIAutomation client, and quiescent handler-cleanup utilities from
the text-provider tests. Preserve all existing production behavior and test
coverage. Compile-probe every fragment, HwndOverride, Transform, tree-walker,
SAFEARRAY, and event declaration required by later tickets.

**Implementation Steps**:

1. Move only reusable test helpers and synchronized callback storage into a
   test-only Zig module; keep production UIA text code unchanged.
2. Give every fixture deterministic `deinit`, bounded pumping, `WM_QUIT`
   preservation, and the existing late-callback/UAF safety rule.
3. Add foreground snapshot/assert helpers and make hidden window creation use
   `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE` at offscreen coordinates.
4. Update existing text-provider native tests to consume the shared helpers.
5. Add central SDK probes for all interfaces/constants named in the tech plan.

**Acceptance Criteria**:

- [x] Existing UIA text/event native tests retain identical assertions.
- [x] The shared fixture never calls `ShowWindow`, `SetFocus`, foreground APIs,
  input injection, or cursor APIs.
- [x] Every wait/pump is bounded and preserves a received `WM_QUIT`.
- [x] Handler teardown proves quiescence and zero final references, or retains
  backing storage on an already-failing unsafe cleanup path.
- [x] Required SDK interfaces/constants compile from the central `c.zig` import.
- [x] Formatting and targeted text-provider tests pass with `--summary all`.

**Verification**:

- `zig build test -Dtest-filter="UIA text provider" --summary all`
- `zig build test -Dtest-filter="UIA native hidden window" --summary all`
- `zig build -Dapp-runtime=none --summary all`
- Foreground/process audit; no `ghostty.exe` process.

**Rollback**: Revert the ticket commit; no production state or schema changes.

---

## WUIAC-2: Prove and Harden the Native Tab Proxy Contract ✅

**Specs**: `epic-brief.md` §Locked Decisions, `tech-plan.md` §Native Tab
Selection Contract
**Files**: `src/apprt/win32/Accessibility.zig`,
`src/apprt/win32/Window.zig`
**Touch list**: explicit accessible targets, native child annotations/events,
ComCtl32 v6 client proof, UIA-to-model tab reconciliation
**Dependencies**: WUIAC-1
**Effort**: Medium
**Parallel group**: A (with WUIAC-3)

**Description**:

Prove the exact native `Tab`/`TabItem` UIA contract under Ghostty's production
ComCtl32 v6 activation context. Generalize accessibility metadata/event helpers
to target an HWND/object/child identity so names, cleanup, and selection/state
signals apply to actual 1-based tab-item children while dynamic selected state
remains owned by the native proxy. If `SelectionItem.Select`
changes only the native index, reconcile it idempotently into the canonical
Window model/page path after the subclass default procedure.

**Implementation Steps**:

1. Introduce `Accessibility.Target` and retain current HWND convenience APIs.
2. Annotate and clear real tab item children around insertion, deletion,
   rebuild, and reorder; stop assigning tab-item semantics to `Tab.hwnd`.
3. Add a hidden v6 `SysTabControl32` client fixture with two Unicode items and
   sibling page HWNDs.
4. Prove Selection, SelectionItem, single/required selection, no Invoke,
   SelectionContainer, control types, and raw sibling parentage.
5. Call the second item's `Select` and prove both `TCM_GETCURSEL` and the
   production-equivalent selected model/page change.
6. If required, add post-`DefSubclassProc` reconciliation with an equality
   short-circuit so internal `TCM_SETCURSEL` remains idempotent.

**Acceptance Criteria**:

- [x] Native tab control exposes `Tab` + Selection; items expose `TabItem` +
  SelectionItem and no Invoke.
- [x] Selection is required, single, and reports exactly the selected item.
- [x] UIA selection cannot leave native index and Ghostty model/page divergent.
- [x] Unicode names and selection events target actual tab-item child IDs.
- [x] Reorder/delete clears old child annotations before indices shift.
- [x] Hidden test foreground HWND is unchanged across all pattern calls.

**Verification**:

- `zig build test -Dtest-filter="SysTabControl32 UIA" --summary all`
- `zig build test -Dtest-filter="Win32 accessibility" --summary all`
- `zig build test -Dtest-filter="Win32 tab" --summary all`

**Rollback**: Revert the ticket commit; the prior native proxy remains intact.

---

## WUIAC-3: Build the Immutable Chrome Hierarchy Model ✅

**Specs**: `core-flows.md` Flows 2, 5, and 6; `tech-plan.md` §Data Model,
§`UiaChromeModel.zig`
**Files**: `src/apprt/win32/UiaChromeModel.zig`, `src/apprt/win32.zig`
**Touch list**: owned snapshot, node IDs, visual tree, navigation, point hit,
geometry, diffs, OOM tests
**Dependencies**: WUIAC-1
**Effort**: Medium
**Parallel group**: A (with WUIAC-2)

**Description**:

Implement the pure, immutable accessibility projection independently of COM and
live `Tab` pointers. Model nested split Groups, stable Pane nodes, generation-
scoped divider Thumbs, physical geometry, visual ordering, zoom membership,
focus lookup, and post-publication diffs.

**Implementation Steps**:

1. Define owned source/snapshot/root/node/target/diff types and ref-counted
   shared snapshot storage.
2. Build deterministic recursive order: left/top subtree, divider, right/bottom
   subtree; never use split-tree backing-array order for pane numbering.
3. Implement all five Navigate directions, root point-hit, focused pane, node
   lookup, and runtime-ID components.
4. Preserve Pane IDs across geometry/topology/zoom changes. Scope split/divider
   IDs to structural generation and reject stale targets.
5. Keep zoom-hidden live panes resolvable/offscreen while omitting them and old
   dividers from the current navigable graph.
6. Diff structure, name, bounds, offscreen, and focus properties transactionally.

**Acceptance Criteria**:

- [x] Nested horizontal/vertical layouts navigate bidirectionally in visual
  order with correct parents and null boundaries.
- [x] Pane numbering matches `SplitLayout` visual order under adversarial splits.
- [x] Point hit prefers the exact divider rectangle, then deepest pane/group.
- [x] Pane runtime IDs remain stable; removed/stale divider IDs never alias.
- [x] Zoom/restore membership and offscreen retention match the locked contract.
- [x] Negative origins, zero rectangles, Unicode names, overflow, and every
  allocation-failure index are covered without leaks or partial publication.

**Verification**:

- `zig build test -Dtest-filter="UIA chrome model" --summary all`
- `zig build test -Dtest-filter="SplitLayout" --summary all`
- `zig build -Dapp-runtime=none --summary all`

**Rollback**: Revert the ticket commit; the module is not yet production-wired.

---

## WUIAC-4: Implement the Detachable Fragment Provider Core ✅

**Specs**: `core-flows.md` Flows 2 and 6; `tech-plan.md` §`UiaChromeProvider.zig`,
§Non-Negotiable Invariants
**Files**: `src/apprt/win32/UiaChromeProvider.zig`, `src/apprt/win32.zig`
**Touch list**: root/child COM identity, properties, navigation, host providers,
HwndOverride, lifetime and failure tests
**Dependencies**: WUIAC-3
**Effort**: Medium
**Parallel group**: —

**Description**:

Implement ref-counted page-root and child-element COM objects over immutable
snapshots. Complete Simple/Fragment/FragmentRoot navigation and properties,
host-provider composition, HwndOverride, detachment, retained references, and
deterministic error/output ownership. Do not implement actions or events yet.

**Implementation Steps**:

1. Implement canonical IUnknown and provider interfaces with project-native Zig
   vtables and `ServerSideProvider | UseComThreading`.
2. Resolve every query from the current shared snapshot by scalar node ID.
3. Return root host provider for `Tab.hwnd`; return null for pure virtual nodes;
   couple Pane placeholders to exact `Surface.host_hwnd` host providers.
4. Implement HwndOverride for exact host HWNDs and null for renderer/unknown
   descendants.
5. Implement WM_GETOBJECT handling, point/focus lookup, runtime IDs, bounds,
   embedded-root output, and fragment-root returns.
6. Detach callbacks/snapshot/HWND, disconnect the root, and let retained child
   refs own only the detached provider allocation.

**Acceptance Criteria**:

- [x] QI across each object's interfaces has one canonical IUnknown identity.
- [x] Every successful interface/provider output owns exactly one reference.
- [x] Unknown patterns/interfaces return null/`E_NOINTERFACE` as appropriate.
- [x] Navigation/properties/point/focus match the immutable model.
- [x] Each hosted terminal HWND is overridden by exactly its Pane provider.
- [x] Held root/child/host references after detach return element unavailable
  and all objects reach zero refs after client release.
- [x] E_POINTER and allocation-failure sweeps initialize outputs and leak nothing.

**Verification**:

- `zig build test -Dtest-filter="UIA chrome provider" --summary all`
- `zig build test -Dtest-filter="UIA chrome lifetime" --summary all`
- `zig build -Dapp-runtime=none --summary all`

**Rollback**: Revert the ticket commit; no production HWND owns the provider yet.

---

## WUIAC-5: Add Exact Pane Focus and Divider Transform Actions ✅

**Specs**: `core-flows.md` Flows 3 and 4; `tech-plan.md` §Design Decisions,
§`UiaChromeProvider.zig`, §`Tab.zig` and `Window.zig`
**Files**: `src/apprt/win32/UiaChromeProvider.zig`,
`src/apprt/win32/Tab.zig`
**Touch list**: detachable action callbacks, Pane SetFocus, Thumb Transform,
specific-divider ratio seam, validation/reentrancy tests
**Dependencies**: WUIAC-4
**Effort**: Medium
**Parallel group**: —

**Description**:

Expose only standards-correct visible actions: Pane Fragment.SetFocus and
divider Thumb/Transform.Move. Add the detachable scalar action boundary that
WUIAC-6 will wire through stable production IDs to `Window.selectSurface`, and
factor the current mouse-drag math into an exact-generation/exact-handle divider
operation. Do not add Pane SelectionItem, divider RangeValue, TabItem Invoke,
or invisible command buttons.

**Implementation Steps**:

1. Add detachable callbacks accepting only pane ID or the complete scalar
   divider key: generation, divider ID, handle index, and structural orientation.
2. Make Pane SetFocus call the exact pane-ID callback, advertise
   `ProviderOwnsSetFocus`, and leave native focus eligibility to the production
   adapter added in WUIAC-6.
3. Implement ITransformProvider only for divider nodes: CanMove true,
   CanResize/CanRotate false.
4. Interpret Move as physical screen top-left, validate finite coordinates,
   convert to the correct axis/client coordinate, share centered drag/clamp
   math, carry the complete scalar key through the provider, validate live
   visibility/generation/handle/orientation at the Tab seam, preserve generation
   for geometry-only replacements, and commit layout. WUIAC-6 resolves the
   stable divider ID.
5. Self-retain and revalidate after any external callback/reentrant action.

**Acceptance Criteria**:

- [x] Pane SetFocus calls only the exact live pane callback once.
- [x] Stale/removed pane and divider actions return element unavailable and call
  no owner callback.
- [x] Offscreen Pane SetFocus invokes the logical-selection callback without
  foreground activation; WUIAC-6 owns the live Window selection and focus-guard
  integration proof.
- [x] Divider Move changes only its nested split, shares mouse clamp/layout, and
  rejects NaN/infinity/old generations.
- [x] Divider exposes Transform and no RangeValue/Invoke; Resize/Rotate cannot
  be performed.
- [x] Reentrant removal/detach during action cannot use freed owner state.

**Verification**:

- `zig build test -Dtest-filter="UIA chrome action" --summary all`
- `zig build test -Dtest-filter="Win32 Tab" --summary all`
- `zig build test -Dtest-filter="focus" --summary all`

**Rollback**: Revert the ticket commit; provider queries remain read-only.

---

## WUIAC-6: Integrate Page Providers and ControllerFor ✅

**Specs**: `epic-brief.md` §Locked Decisions; `tech-plan.md` §Architecture
Overview, §`Accessibility.zig`, §`Tab.zig` and `Window.zig`
**Files**: `src/apprt/win32/Accessibility.zig`, `src/apprt/win32/App.zig`,
`src/apprt/win32/UiaChromeProvider.zig`,
`src/apprt/win32/UiaTestFixtures.zig`, `src/apprt/win32/Surface.zig`,
`src/apprt/win32/Tab.zig`, `src/apprt/win32/Window.zig`
**Touch list**: stable production IDs, action adapters, provider ownership,
WM_GETOBJECT, snapshot publication, relation arrays, reorder/teardown ordering
**Dependencies**: WUIAC-2, WUIAC-5
**Effort**: Medium
**Parallel group**: —

**Description**:

Wire one provider and its action callbacks into every Tab lifecycle, construct
snapshots from the live authoritative tree/layout only after native layout
commits, and connect each native TabItem to its page with `ControllerFor`.
Consume the proven capability
selection: direct annotation when accepted, the cached `IAccPropServer`
fallback after `E_INVALIDARG`, or an honest sibling Pane if both documented
paths reject the property. Preserve the native annotation/provider ownership
contract when enabling the relation in production.

**Implementation Steps**:

1. Assign process-monotonic pane/provider/node IDs; never expose a pointer as a
   runtime ID or action key.
2. Build action adapters that re-resolve the current stable pane/divider ID.
   A divider adapter must validate divider ID, generation, handle index, and
   orientation before calling `Tab.moveDividerExact`; pane focus routes through
   `Window.selectSurface` and its existing native-focus guards. An already
   selected, successfully resolved pane is an idempotent success even when
   `selectSurface` reports that no state changed.
3. Create the page provider after the page/tree is initialized; route
   WM_GETOBJECT; detach/release before tree/HWND destruction and on NCDESTROY.
4. Build snapshot source from recursive tree plus committed `SplitLayout`,
   copied titles, exact host HWNDs, physical screen origin, focus, visibility,
   and zoom.
5. Consume `setControllerFor(Target, page_simple)`, whose one-time direct probe
   selects direct, server, or unsupported relation handling for the runtime.
6. Extend the hidden relation proof through production publication, local-array
   destruction, reorder/reapply, clear/detach, and zero retained refs.
7. Clear all child relations before delete/reindex/provider detach, then reapply
   only after native items and page providers stabilize.

**Acceptance Criteria**:

- [x] ElementFromHandle on every page returns its Pane fragment root.
- [x] Each native TabItem ControllerFor contains exactly its page element and
  follows reorder without stale cross-links.
- [x] VariantClear/local SAFEARRAY destruction does not remove the annotation;
  ClearHwndProps releases the retained provider reference.
- [x] Raw parent remains the owner Window sibling, never the TabItem.
- [x] Snapshot ordering/geometry/name/focus/zoom match committed production
  state and each renderer Text provider appears exactly once.
- [x] Production action adapters reject stale pane/divider IDs and validate the
  divider's full scalar key before mutation.
- [x] Unexpected HWND destruction and ordinary teardown are idempotent and leak
  no provider/Surface/annotation references.

**Verification**:

- `zig build test -Dtest-filter="UIA ControllerFor" --summary all`
- `zig build test -Dtest-filter="UIA chrome native" --summary all`
- `zig build test -Dtest-filter="Win32 tab container" --summary all`
- `zig build --summary all`
- `zig build -Dapp-runtime=none --summary all`

**Rollback**: Revert the ticket commit; cleanup ordering is contained in the
same commit and leaves the prior annotated HWND hierarchy.

---

## WUIAC-7: Publish Exact Chrome Events ✅

**Specs**: `core-flows.md` Flow 5; `tech-plan.md` §Event Mapping
**Files**: `src/apprt/win32/UiaChromeModel.zig`,
`src/apprt/win32/UiaChromeProvider.zig`, `src/apprt/win32/Tab.zig`,
`src/apprt/win32/Window.zig`
**Touch list**: snapshot diff, listener/advice gate, structure/property raises,
post-commit hooks, reentrant lifetime tests
**Dependencies**: WUIAC-6
**Effort**: Medium
**Parallel group**: —

**Description**:

Add exact, post-publication structure and property event delivery for the page
fragment without duplicating native tab or renderer focus events. Coalesce
no-op layout churn, preserve the last complete snapshot on failure, and make
every raise safe under detach/removal/reentrant query.

**Implementation Steps**:

1. Add an injectable event sink for clients-listening, structure, property, and
   automation raises plus test allocation/cleanup hooks.
2. Diff old/new immutable snapshots only after full native layout and
   publication.
3. Raise ChildrenInvalidated for topology/zoom membership, exact name/bounds/
   offscreen property changes for retained nodes, and only truthful focus
   signals not already owned by native renderer focus.
4. Self-retain each sender/provider across raises and revalidate attachment,
   revision, and node identity after reentrant calls.
5. Gate all event work when no client is listening/advised and prove ordinary
   layout/typing paths allocate no COM event data.

**Acceptance Criteria**:

- [x] Reentrant event query observes the newly published complete snapshot.
- [x] Add/remove/zoom/restore/name/resize/DPI changes produce exact deduplicated
  sender/event/property values.
- [x] Native tab selection and renderer focus events are not raised twice.
- [x] Sink failure, snapshot OOM, detach during raise, and child removal retain
  valid baselines and balanced refs.
- [x] No-listener changes allocate no BSTR/SAFEARRAY/child provider and raise no
  event.
- [x] Hidden native subscriptions quiesce with exact handler reference cleanup.

**Verification**:

- `zig build test -Dtest-filter="UIA chrome event" --summary all`
- `zig build test -Dtest-filter="UIA chrome native" --summary all`
- Existing renderer-wakeup latency filter with `--summary all`.

**Rollback**: Revert the ticket commit; provider query/action behavior remains.

---

## WUIAC-8: Complete Native Parity Gates ✅

**Specs**: all locked specs; `tech-plan.md` §Testing Strategy
**Files**: `PARITY.md`, `docs/specs/windows-accessible-chrome/*.md`, and only
fixes required by failed gates
**Touch list**: end-to-end native matrix, full regression suites, parity status
**Dependencies**: WUIAC-7
**Effort**: Medium
**Parallel group**: —

**Description**:

Run the complete deterministic native matrix and project gates, fix any defects
within the locked design, mark the artifacts implemented/verified, and check
only the accessible tab/split-control parity item. Manual assistive-technology
certification remains unchecked and separate.

**Acceptance Criteria**:

- [x] Native v6 tab patterns, ControllerFor, page fragment navigation,
  HwndOverride/Text2 uniqueness, pane focus, divider Transform, events, zoom,
  DPI, retained teardown, and foreground invariance all pass.
- [x] `zig fmt .` changes nothing after final formatting.
- [x] Native and compatibility builds pass.
- [x] Complete native and compatibility suites report zero failures using
  `--summary all`.
- [x] Diff audit contains no debug shortcuts, C shim, null cursor/resource
  placeholders, fake accessibility controls, or unrelated user changes.
- [x] No Ghostty process is launched or left running.
- [x] Only `PARITY.md` accessible tab/split controls is checked; manual AT/IME
  certification remains unchecked.
- [x] Spec status headers say implemented and verified with the completion date.

**Verification**:

- `zig fmt .`
- `zig build --summary all`
- `zig build -Dapp-runtime=none --summary all`
- `zig build test --summary all`
- `zig build test -Dapp-runtime=none --summary all`
- `git diff --check`; `git status --short`; process audit.

Completed on 2026-07-13. The focused native matrix passed the v6 tab,
ControllerFor, fragment composition/lifetime, real pane-focus and divider-Move,
96/144/192-DPI geometry, chrome-event, and renderer-wakeup regressions. The
broad `UIA chrome` filter passed all 109 tests. The native application build
passed all 87 steps and the runtime-none compatibility build passed all 70.
The complete native suite passed 3,296 tests with 56 platform skips out of
3,352 total in 238.7 seconds; the complete compatibility suite passed 3,038
tests with the same 56 skips out of 3,094 total in 226.3 seconds. Both reported
zero failures using `--summary all`.

`zig fmt .` produced no changes, `git diff --check` was clean, and the final
process audit was empty. Native fixtures were hidden or offscreen,
nonactivating, and fixture-local; verification launched no Ghostty application,
moved no cursor, injected no input, manipulated no unrelated desktop window,
and left no Ghostty, test, Zig, or build process running.

**Rollback**: Revert only the final parity/spec commit if gates were recorded
incorrectly; implementation commits remain independently revertible.
