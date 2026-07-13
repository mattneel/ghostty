<!-- status: implemented and verified (2026-07-13) -->
# Technical Plan: Accessible Windows Tab and Split Controls

## Architecture Overview

Ghostty keeps the mature ComCtl32 v6 provider for `SysTabControl32`. The native
`Tab`/`TabItem` proxy continues to own Selection/SelectionItem behavior. Direct
annotation targets each native tab-item child and adds `ControllerFor` pointing
to the corresponding Ghostty page provider. The page remains an HWND sibling,
which is the standard Win32 tab architecture; the relationship does not alter
raw tree parentage.

Each `Tab.hwnd` owns one detachable server-side UIA fragment root. Its immutable
snapshot projects the existing split tree and committed pixel layout into
nested split groups, pane repositioning placeholders, and divider thumbs. The
root's HWND-override interface couples each pane placeholder to its existing
`Surface.host_hwnd`, so the renderer's Text/Text2 document and native child
controls remain reachable exactly once.

```mermaid
graph TD
    Window[Window HWND host provider]
    Tabs[SysTabControl32 native provider]
    Item[Native TabItem]
    Page[Tab HWND fragment root / Pane]
    Model[Immutable UIA chrome snapshot]
    Group[Virtual split Group]
    Divider[Virtual Thumb + Transform]
    Pane[Pane repositioning provider]
    Host[Surface host HWND provider]
    Text[Renderer Document + Text/Text2]

    Window --> Tabs
    Tabs --> Item
    Window --> Page
    Item -. ControllerFor .-> Page
    Page --> Model
    Model --> Group
    Group --> Pane
    Group --> Divider
    Pane -. HwndOverride .-> Host
    Host --> Text
```

## Evidence and Project-Native Patterns

- `src/apprt/win32/Window.zig:91-122` creates a real
  `SysTabControl32 | TCS_FOCUSNEVER` and subclasses it without replacing its
  default provider.
- `src/apprt/win32/Tab.zig:47-86` creates every page as an owner-Window sibling,
  while `Window.zig:1334-1376` positions the selected page in the tab display
  rectangle. This matches Microsoft's canonical Win32 sibling-page model.
- `src/apprt/win32/SplitLayout.zig:54-98` already projects the authoritative
  immutable tree into visual depth-first leaf and divider rectangles;
  `Tab.zig:386-464` publishes those rectangles to native HWNDs.
- `src/apprt/win32/Tab.zig:466-474` proves tree handles are replacement-local,
  while survivor Surface references remain valid. Provider identity therefore
  cannot be a bare tree handle.
- `src/apprt/win32/Window.zig:652-663` is the canonical exact-Surface selection
  path and `Window.zig:1264-1266` applies existing focus eligibility guards.
- `src/apprt/win32/Tab.zig:518-551` contains the exact-divider ratio and layout
  path used by mouse dragging. UIA movement must share a factored version of
  that path, not the active-pane-relative `Tab.resize` action.
- `src/apprt/win32/UiaTextProvider.zig:239-292` and `898-933` establish the
  project-native Zig COM pattern: ref-counted provider, UI-thread owner,
  `WM_GETOBJECT`, idempotent detach, `UiaReturnRawElementProvider(..., null)`,
  and `UiaDisconnectProvider` before owner teardown.
- `src/apprt/win32/Surface.zig:1316-1335` routes `WM_GETOBJECT` and defensively
  detaches during `WM_NCDESTROY`; `Tab` will use the same lifecycle ordering.
- `src/apprt/win32/Accessibility.zig:87-171` already owns the
  `IAccPropServices` direct-annotation boundary, but hardcodes
  `OBJID_CLIENT/CHILDID_SELF`; this is the seam to generalize for native tab
  item children and `ControllerFor`.
- `src/apprt/win32/UiaTextProvider.zig:2480-2514` and `2677-3005` provide the
  hidden nonactivating HWND/client-test precedent and bounded COM cleanup.
- Microsoft's TabItem contract prescribes `ControllerFor` when its associated
  page cannot be hosted as a child. The native proof found that direct value
  annotation accepts the UIA property GUID but rejects its relation array with
  `E_INVALIDARG`; server annotation accepts the same property and supplies the
  array on demand. HWND override remains the supported way to reposition hosted
  child HWNDs inside a custom fragment.

## Design Decisions

| Decision | Choice | Rationale | Trade-off |
|---|---|---|---|
| Native tabs | Preserve ComCtl32 v6 `Tab`/`TabItem` providers | Correct Selection/SelectionItem behavior, compatibility, localization, and events already belong to Windows | The sibling page needs an explicit relation and its own provider |
| Tab/page relation | Probe direct `ControllerFor` value annotation once, then use a retained `IAccPropServer` callback when the relation array returns `E_INVALIDARG` | Preserves the documented relation and native TabItem proxy on the verified Windows runtime | Requires strict server/provider, SAFEARRAY/VARIANT, and reorder-cleanup ownership |
| Page provider | One fragment root per `Tab.hwnd` | The page is the actual custom-control/teardown boundary | Inactive page providers remain discoverable but offscreen |
| Split hierarchy | Nested `Group` nodes with left/top subtree, divider, right/bottom subtree | Preserves topology and deterministic visual order | Adds raw/control-view nodes beyond a flat pane list |
| Pane integration | Pane fragment is an HWND repositioning placeholder for `Surface.host_hwnd` and advertises `ProviderOptions_OverrideProvider` | Avoids duplicate host/renderer elements and preserves native controls/Text2 | Requires exact HwndOverride, provider-option, and host-provider behavior |
| Pane action | Fragment `SetFocus` advertises `ProviderOwnsSetFocus` and calls exact-pane `Window.selectSurface` through a stable-ID adapter | Reuses selection, active-pane bookkeeping, and focus guards without UIAutomationCore focusing the owner first | Background owners change logical selection without native focus |
| Divider semantics | `Thumb` with required `Transform.Move`; no RangeValue, Invoke, Resize, or Rotate | Matches Microsoft's Thumb/control-pattern mapping and the visible draggable control | Some clients expose Transform less prominently than RangeValue |
| Move coordinates | Treat `Move(x,y)` as the requested divider top-left in physical screen pixels; use only the divider's movement axis | Matches Transform coordinates and the existing pixel layout | Callers must query current bounds to make relative moves |
| Split ratio | Reuse current mouse-drag clamp and `resizeInPlace` path; geometry-only resize/equalize preserve structure generation | UIA and pointer operations cannot disagree or invalidate stable divider identity for a bounds-only change | Windows' current 0–100% clamp differs from macOS' accessibility-only increments |
| Zoom | Navigation exposes only the visible pane and no divider; other live panes remain retained/offscreen for stable identity | Truthful visible tree without losing durable pane IDs | Structure changes on zoom/restore |
| Events | Publish/diff immutable snapshots, then raise exact structure/property signals with self-retention | Reentrant clients immediately query coherent state | More bookkeeping than coarse `NotifyWinEvent` reorder signals |
| Threading | STA-owned providers with `ServerSideProvider | UseComThreading`; all callbacks assert/re-enter the creating UI thread | Matches the existing provider and documented COM apartment routing | No provider call may retain an unprotected live owner across a UIA call |

## Non-Negotiable Invariants

- The native tab proxy is never shadowed or duplicated, and `TabItem` never
  gains an `Invoke` pattern.
- Raw UIA parentage remains `Window -> tab control` and `Window -> page`; only
  `ControllerFor` associates a native item with its sibling page.
- `ControllerFor` is cleared before native item deletion/reindexing or page
  detach, then rebuilt only after both item and page providers are stable.
- A snapshot contains scalar IDs, copied strings, rectangles, and HWND values;
  it owns no `Tab`, `Window`, `Surface`, split-tree, or layout pointer.
- Provider actions pass only scalar IDs to detachable callbacks. Pane actions
  pass pane ID; divider actions pass divider ID, generation, handle index, and
  structural orientation. The production adapter re-resolves every field from
  current live state before mutation.
- Page root, child, HwndOverride, and pattern interfaces share canonical COM
  identity within their owning object and obey one-reference-per-output rules.
- Every provider entry point initializes output parameters deterministically,
  checks detachment/staleness, and returns `UIA_E_ELEMENTNOTAVAILABLE` without
  touching owner state when invalid.
- No UIA function is called while tree/layout mutation is in progress. Snapshot
  publication follows completed HWND layout; event raises follow publication.
- Bounds are physical screen pixels from `ClientToScreen`/native rectangles.
  Per-monitor DPI is never multiplied a second time.
- Automated tests never show/activate a foreground window, call `SetFocus`, move
  the pointer, synthesize input, or launch Ghostty.

## Data Model

```text
ChromeSnapshot.Shared
  ref_count: atomic ULONG
  value:     ChromeSnapshot

ChromeSnapshot
  alloc:                Allocator
  provider_id:          u64
  revision:             u64       // every published metadata/geometry change
  structure_generation: u64       // topology/zoom boundary, never geometry-only
  root:                 Root
  nodes:                []Node     // immutable, visual depth-first order
  children:             []u32      // immutable child-index ranges

Root
  name:          []u16
  automation_id: []u16
  hwnd:          usize
  bounds:        UiaRect
  offscreen:     bool
  children:      Range

Node
  id:            u64              // process-monotonic; never an address
  kind:          enum { split_group, pane, divider }
  parent:        ParentIndex
  siblings:      { previous: ?u32, next: ?u32 }
  children:      Range
  name:          []u16
  automation_id: []u16
  bounds:        UiaRect
  offscreen:     bool
  enabled:       bool
  target:        union {
    split_group: { generation: u64, handle_index: u32, orientation }
    pane:        { pane_id: u64, host_hwnd: usize, active: bool, focused: bool }
    divider:     { generation: u64, handle_index: u32, orientation,
                   containing_bounds, thickness }
  }

ChromeProvider
  simple/fragment/root/hwnd_override/advise interfaces
  ref_count:       atomic ULONG
  alloc:           Allocator
  ui_thread_id:    DWORD
  hwnd:            HWND
  provider_id:     u64
  current:         ?*ChromeSnapshot.Shared
  callbacks:       detachable ActionCallbacks
  event_sink:      production UIA calls or fake tests
  detached:        bool

ChromeElement
  simple/fragment/transform interfaces
  ref_count: atomic ULONG
  owner:     *ChromeProvider       // one retained COM reference
  node_id:   u64
  kind:      NodeKind
```

Pane IDs and provider IDs come from a process-monotonic allocator and are never
reused. A pane ID stays stable through split, reorder, resize, zoom, and restore.
Split-group and divider IDs are stable only within a structure generation.
Runtime IDs are SAFEARRAYs containing `UiaAppendRuntimeId`, provider ID, kind,
and node ID components. The hosted root returns no custom runtime ID so its HWND
host remains authoritative.

## Component Responsibilities

### `UiaChromeModel.zig`

Own pure snapshot construction, visual/topological ordering, navigation,
point-hit testing, focused-pane lookup, runtime-ID components, snapshot diffs,
and copied physical geometry. Split groups and terminal panes are control and
content elements; divider thumbs are control-only elements. Hidden
zoom panes remain resolvable as offscreen retained elements but are omitted from
the root's navigable child graph; dividers from an old view generation are
unavailable.

### `UiaChromeProvider.zig`

Implement `IRawElementProviderSimple`, `IRawElementProviderFragment`,
`IRawElementProviderFragmentRoot`, `IRawElementProviderHwndOverride`, and
`IRawElementProviderAdviseEvents` on the page root. Child objects implement
Simple/Fragment; only divider objects expose `ITransformProvider`.

The page root's host provider comes from `UiaHostProviderFromHwnd(Tab.hwnd)`.
Split/divider elements return no host provider. Pane repositioning elements
advertise `ProviderOptions_OverrideProvider`, return the host provider for their
exact `Surface.host_hwnd`, and the root's HwndOverride returns that same pane
element for the exact host HWND only. The renderer and its native siblings
remain children of the host provider.

`Navigate`, `ElementProviderFromPoint`, `GetFocus`, `GetRuntimeId`, bounds,
properties, and pattern lookup resolve only the current immutable snapshot.
Each returned child is a ref-counted ID wrapper; it never owns a live Zig model
pointer. Pane SetFocus and divider Transform.Move copy only scalar action keys,
drop the snapshot, self-retain across the external callback, and revalidate
identity afterward. The fragment root advertises `ProviderOwnsSetFocus` so UIA
does not activate a hidden/background owner before logical pane selection.
Divider Orientation describes the visible bar, perpendicular to the structural
split orientation. Detach clears callbacks/current state before disconnecting
the root.

### `Accessibility.zig`

Generalize annotations/events around an explicit target:

```text
Target { hwnd, object_id = OBJID_CLIENT, child_id = CHILDID_SELF }
```

Existing HWND helpers remain convenience wrappers. Tab-item names, events, and
cleanup use 1-based native child IDs; dynamic selected state remains owned by
the native proxy. `setControllerFor` builds `SAFEARRAY(VT_UNKNOWN)` containing
one page simple-provider pointer and first probes `SetHwndProp` with
`ControllerFor_Property_GUID`. The verified runtime returns `E_INVALIDARG`, so
the helper caches that capability and registers an immutable `IAccPropServer`
with `SetHwndPropServer`. Its callback returns a fresh one-element relation
array on demand. The annotation service retains the server, the server retains
the page provider, and `ClearHwndProps` releases both; every local VARIANT and
SAFEARRAY remains caller-owned and is cleared deterministically.

### `Tab.zig` and `Window.zig`

`Tab` owns the page provider reference, stable pane IDs, and the monotonic
structure generation. It handles `WM_GETOBJECT`, detaches defensively on
`WM_NCDESTROY`, and refreshes the snapshot only after layout/state commits.
Unexpected page-HWND loss clears the native relation and fails closed for that
page. Unexpected hosted-Surface HWND loss also fails closed, but a later
complete live layout may recreate the provider with the same stable provider ID
and a newer revision. A new exact-divider method validates
generation/handle/orientation, converts the screen top-left coordinate to the
existing centered drag coordinate, calls `resizeInPlace`, completes layout, and
publishes geometry.

`Window` supplies detachable callbacks for exact pane selection and current
focus eligibility. Its WUIAC-6 adapter re-resolves stable pane/divider IDs and
validates the complete divider scalar key before calling `Tab.moveDividerExact`.
After pane-ID resolution, an already-selected `Window.selectSurface` no-op is
success rather than element-unavailable; absence is decided by resolution.
It targets actual tab-item children for annotations/events, rebuilds
`ControllerFor` relationships after item operations, and reconciles a UIA-driven
native tab selection with the same `activateChange` path used by mouse/keyboard
selection.

## Native Tab Selection Contract

The first implementation gate is a hidden ComCtl32 v6 client proof. It must
verify Tab/TabItem control types, Selection/SelectionItem, single required
selection, Unicode names, no Invoke, ControllerFor, and raw sibling page
parentage. It also calls the second TabItem's `SelectionItem.Select` and asserts
both `TCM_GETCURSEL` and the production-equivalent model/page callback changed.

`TCM_SETCURSEL` does not itself promise `TCN_SELCHANGE`. If the v6 proxy changes
only the native index, `tabControlProc` will reconcile post-message selection
idempotently after `DefSubclassProc`. Internal `activateChange` calls are safe
because the model already matches; the helper does nothing on equality. No
replacement/custom native tab provider is permitted.

## Event Mapping

| Committed delta | Signal |
|---|---|
| Split add/remove, zoom/restore, visible membership change | `UiaRaiseStructureChangedEvent(..., ChildrenInvalidated, ...)` on the page root |
| Page/split-group/pane name | `UIA_NamePropertyId` property change |
| Page/split-group/pane/divider screen rectangle | `UIA_BoundingRectanglePropertyId` property change |
| Visibility/zoom membership | `UIA_IsOffscreenPropertyId` property change where the retained element remains valid |
| Logical/native pane focus transition | Focus/property signal only for the element that truthfully owns focus; never duplicate the renderer's native focus event |
| Native tab selection | Native proxy SelectionItem events plus correctly targeted legacy selection notification; no custom duplicate |

The provider self-retains around every raise and revalidates attachment and
revision afterward. Event-sink fakes cover listener gates, failures, reentrant
query, reentrant detach, and removal. Snapshot allocation/publication failure
retains the previous complete state and raises nothing for the failed revision.

## Performance and Resource Budgets

- No UIA discovery/listener: ordinary layout still builds the existing
  `SplitLayout`; no child COM object, SAFEARRAY, BSTR, or event is allocated.
- Snapshot refresh is O(live split nodes), UI-thread-only, and coalesced by
  value diff. Geometry-only divider drag reuses IDs and never rebuilds terminal
  text snapshots.
- Navigation/query allocates at most one small child-provider object and its
  requested COM output. Strings live in the shared snapshot.
- Direct annotation is rebuilt only when tab items/providers change, not per
  frame or per divider pixel.
- Event raises occur only when `UiaClientsAreListening` or exact advice says
  useful clients exist, and no no-client renderer-wakeup latency gate may
  regress.

## File Changes

### New files

- `src/apprt/win32/UiaChromeModel.zig` — immutable hierarchy/geometry model,
  stable IDs, navigation, hit testing, diffs, and pure tests.
- `src/apprt/win32/UiaChromeProvider.zig` — detachable COM fragment/action/event
  implementation and fake/native tests.
- `src/apprt/win32/UiaTestFixtures.zig` — test-only hidden HWND, COM client,
  bounded pump, handler lifetime, and foreground-invariance helpers extracted
  from existing UIA tests.
- `docs/specs/windows-accessible-chrome/*` — locked artifacts and ticket record.

### Modified files

- `src/apprt/win32.zig` — export/import the new modules for tests.
- `src/apprt/win32/App.zig` — initialize accessibility identity in partial
  Surface fixtures that intentionally bypass native construction.
- `src/os/windows/c.zig` — compile-probe fragment, HwndOverride, Transform,
  client walker/pattern, SAFEARRAY, property/structure event APIs and constants.
- `src/apprt/win32/Accessibility.zig` — explicit object/child targets,
  ControllerFor array annotation, targeted cleanup/events, and native proof.
- `src/apprt/win32/UiaTextProvider.zig` — consume shared native UIA test fixtures
  without changing production text-provider behavior.
- `src/apprt/win32/UiaTestFixtures.zig` — keep hidden-window foreground checks
  local to the fixture HWND so concurrent desktop use cannot make them flaky.
- `src/apprt/win32/Surface.zig` — one process-unique pane accessibility ID and
  a read-only focus/host identity seam.
- `src/apprt/win32/Tab.zig` — provider ownership/WM_GETOBJECT, snapshot source,
  exact divider action, structural generation, post-layout publication, and a
  coalesced one-UI-turn retry after failed complete capture/publication.
- `src/apprt/win32/Window.zig` — native item annotation/reconciliation,
  ControllerFor lifecycle, canonical pane-action callbacks, and exact events.
- `PARITY.md` — check only “Accessible tab and split controls” after all gates.

## Milestone Sequencing

| # | Milestone | Gate |
|---:|---|---|
| 1 | Native tab proxy contract and test fixtures | Hidden v6 client proves exact patterns, selection-to-model behavior, sibling parentage, ControllerFor viability, ref cleanup, and foreground invariance |
| 2 | Immutable chrome model | Pure nested order/navigation/zoom/ID/geometry/diff/OOM tests pass |
| 3 | Fragment COM core | Direct fake-owner identity/property/navigation/refcount/detach/stale/reentrancy tests pass |
| 4 | Pane and divider actions | Exact-ID focus and Transform.Move tests prove canonical callbacks, validation, and no wrong-divider mutation |
| 5 | Native HWND composition and events | Hidden UIA walker sees each terminal once, actions hit only fake callbacks, exact events arrive, and retained providers quiesce |
| 6 | Production integration and parity | Targeted/native/compatibility/full suites, formatting, diff/process audits pass before parity is checked |

## Testing Strategy

- **Pure model:** nested horizontal/vertical order, all Navigate directions,
  point boundaries, visual pane numbering, zoom membership/offscreen retention,
  stable pane IDs, stale divider generations, runtime-ID uniqueness, negative
  monitor origins, zero bounds, and allocation-failure sweeps.
- **Direct COM:** every QI/pattern/property output and E_POINTER path, canonical
  IUnknown, one AddRef per output, root/child host providers, HwndOverride,
  Transform capabilities/errors, SAFEARRAY ownership, held child/pattern after
  detach, reentrant removal, and final zero-reference accounting.
- **Hidden native tabs:** production manifest activation context; Tab with two
  TabItems; Selection/SelectionItem and no Invoke; Unicode child names;
  `SelectionItem.Select` updates native and model/page state; ControllerFor
  survives local VariantClear, follows reorder, and clears without leaks.
- **Hidden native fragment:** offscreen `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`
  owner with a natively visible child hierarchy, shown only at the offscreen
  fixture coordinates; raw/control navigation; page/Group/Pane/Thumb types; one
  renderer Text provider; Transform action through fake callback;
  property/structure subscriptions; retained client elements after detach.
- **DPI/geometry:** 96/144/192-DPI physical rectangles, negative screen origin,
  divider edges, resize, zoom/restore, and no double scaling.
- **Desktop safety:** every native fixture asserts that its own HWND never
  becomes foreground and never shows an onscreen window, activates, focuses,
  injects input, or moves the cursor. A test that requires native visible-child
  enumeration first proves its nonactivating tool window intersects no monitor.
- **Final gates:** focused filters with `--summary all`, native and
  `-Dapp-runtime=none` builds, complete native and compatibility suites,
  `zig fmt`, diff checks, and process audit.

## Risks and Mitigations

| Risk | Impact | Mitigation |
|---|---:|---|
| Native UIA Select changes only TCM state | Critical | Hidden first-ticket proof; post-`DefSubclassProc` idempotent model reconciliation if required |
| ControllerFor direct value rejects relation array | High | Native proof confirmed `E_INVALIDARG`; the cached `IAccPropServer` fallback proves exact page identity, reorder, and retained-reference cleanup, while a runtime rejecting both paths keeps the honest sibling Pane without replacing native tabs |
| HwndOverride duplicates or hides renderer Text provider | Critical | Provider-option assertions plus native raw/control walks that require every reachable Text/Text2 provider exactly once across zoom and restore |
| Reused tree handle moves wrong nested divider | Critical | Structure generation + exact handle validation; never use active-pane-relative resize |
| Retained COM child outlives Tab/Surface | Critical | Child retains detached provider context only; IDs and owned snapshot data; synchronous detach/disconnect before owner/HWND destruction |
| UIA callback reenters close/reorder during raise | High | Publish first, self-retain, release all live owner state before raise, revalidate revision afterward |
| DPI coordinates are scaled twice | High | Physical ClientToScreen/native rectangles only; 96/144/192 and negative-origin tests |
| Pane ordering follows backing-array order | High | Snapshot uses recursive/`SplitLayout` visual order; adversarial nested split test |
| Event or object churn affects typing/rendering | High | Listener gate, immutable diff, no terminal snapshot work, renderer latency regression |

## Red-Team Lock Review

- The implementation will not add SelectionItem to panes, RangeValue to
  dividers, Invoke to TabItems, or invisible close/reorder/split buttons merely
  to make actions discoverable.
- A custom fragment cannot lie about native sibling parentage; ControllerFor is
  the only tab/page association added.
- A retained old divider cannot become a different divider after immutable tree
  compaction. It becomes unavailable across a structural generation.
- If native HwndOverride cannot preserve each hosted terminal exactly once, the
  fragment boundary is redesigned before production integration rather than
  shipping a shadow accessibility tree.
