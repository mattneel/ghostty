<!-- status: implemented and verified (2026-07-13) -->
<!-- epic-slug: windows-accessible-chrome -->
# Epic Brief: Accessible Windows Tab and Split Controls

## Problem

The Win32 runtime exposes named native HWNDs and a complete terminal Text/Text2
document, but its custom split page still has no coherent UI Automation fragment
or action model. Standard clients can discover the native tab control, yet they
cannot navigate the selected tab's pane topology, focus an exact pane through an
accessible action, or identify and move a split divider. Screen readers, voice
control, switch access, and braille clients therefore receive an incomplete and
sometimes misleading representation of the terminal chrome.

## Actors

| Actor | Need |
|---|---|
| Screen-reader, voice-control, switch-access, or braille client | Navigate the visible tab and split hierarchy, identify the active terminal pane, and operate supported controls through standard UIA patterns. |
| Terminal user | Have accessible actions use the same tab, pane, focus, and split-ratio paths as mouse and keyboard actions. |
| Standard Win32 tab proxy | Retain native `Tab`/`TabItem` selection semantics without a duplicate custom tree. |
| Win32 UI thread | Publish coherent topology and geometry, service provider calls, and raise events only after committed state changes. |
| Retained UIA provider | Remain safe after tab closure, Surface removal, split replacement, HWND destruction, or client reentrancy. |

## Goals

- Preserve the common-control tab provider and prove that it exposes standard
  `Selection` and `SelectionItem` behavior for selecting a live tab.
- Expose each custom tab-page HWND as one coherent UIA fragment containing its
  visible terminal panes and movable split dividers in deterministic visual
  order. Preserve the standard Win32 sibling relationship between the native
  tab control and its display-page HWNDs.
- Let a pane's fragment `SetFocus` select that exact live Surface through the
  existing canonical tab/pane selection and guarded native-focus path.
- Expose each movable divider as a `Thumb` supporting the applicable
  `Transform` move operation, backed by the existing split ratio, clamping, and
  layout logic.
- Report stable Unicode names, parent/sibling navigation, bounds, offscreen
  state, focus state, and HWND ancestry from one committed snapshot.
- Raise structure, focus, name, bounds, and selection-related UIA signals only
  after the underlying model or native control has committed the change.
- Make stale retained providers fail safely and predictably after topology or
  owner teardown, including reentrant client calls during event delivery.
- Verify the contract with pure provider tests and hidden, offscreen,
  nonactivating native fixtures that never manipulate the user's foreground
  window, pointer, or keyboard.

## Non-Goals

- Replacing the standard common-control tab provider with a parallel custom tab
  tree.
- Fabricating invisible accessibility-only controls for close, reorder, new
  tab, new split, or other commands that have no corresponding visible control.
- Terminal Text/Text2 document semantics or live terminal events; those are
  already separate completed parity work.
- A custom MSAA tree, drag-and-drop tab reordering, or new visual chrome.
- Manual certification with Narrator, Accessibility Insights, JAWS, NVDA,
  voice-control products, braille hardware, or every Microsoft IME; that remains
  a separate parity gate.
- Foreground activation, injected input, cursor movement, or interactive app
  launches in automated tests.

## Locked Decisions

| Concern | Decision |
|---|---|
| Native tabs | Preserve and test the standard tab-control proxy: `Tab` owns `Selection`; `TabItem` owns `SelectionItem` and never fabricates `Invoke`. |
| Tab/page composition | The common control and page HWNDs remain siblings, matching the standard Win32 tab architecture. Each native tab-item child is annotated with `ControllerFor` pointing to its page provider, the documented relationship when a page cannot be hosted as a `TabItem` child. Probe direct value annotation once; when Windows rejects the relation array with `E_INVALIDARG`, use a retained `IAccPropServer` callback without replacing the native proxy. |
| Split tree | Each custom tab page is a fragment root; visible pane leaves and movable dividers are its accessible descendants. |
| Pane semantics | A pane is a `Pane` control. Its focus state and `SetFocus` express the active pane; it does not misuse `SelectionItem`. |
| Divider semantics | A movable divider is a `Thumb` with `Transform.Move`; resize and rotate remain unavailable. |
| HWND composition | Reparent each terminal host HWND under its pane fragment through the supported HWND-override provider seam, avoiding duplicate sibling terminals. |
| Truth source | UIA navigation and properties read one immutable, UI-thread-published snapshot of committed topology, visibility, ordering, and screen geometry. |
| Identity | Surface identity remains the durable leaf key. Divider identity is topology-generation scoped and becomes unavailable after structural replacement. |
| Actions | UIA actions call the same canonical selection/focus and ratio/clamping paths used by existing native interactions. |
| Zoom | A zoomed tab exposes only the visible pane and no inactive dividers; restoring publishes a new structure snapshot. |
| Lifetime | Providers are ref-counted, UI-thread-affine, detachable, and return `UIA_E_ELEMENTNOTAVAILABLE` when their owner or generation is stale. |
| Testing | Use pure snapshots/fakes plus hidden `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE` native client fixtures; never disturb the interactive desktop. |

## Success Criteria

- A UIA client can select every live native tab and observe exactly one selected
  `TabItem`, without a duplicate custom tab hierarchy.
- From a native tab item's `ControllerFor` relationship, a client can reach its
  sibling page provider; from the selected, visible page it can navigate every
  visible pane and divider in deterministic order and reach each hosted
  terminal document once.
- Calling `SetFocus` on a pane selects the exact Surface and focuses it only when
  the owner Window passes the existing visibility, activation, and liveness
  guards.
- Moving a divider through `Transform` changes the intended live split ratio,
  obeys the same minimum-size constraints as mouse dragging, and publishes
  updated bounds after layout commits.
- Split, close, tab selection, zoom, restore, rename, DPI, resize, and teardown
  produce coherent provider state and appropriately deduplicated events.
- Retained pane, divider, root, and HWND-override providers cannot dereference
  freed Tab, Surface, split-tree, or HWND state.
- Targeted provider/native tests, compatibility and native builds, formatting,
  diff/process audits, and the complete native suite pass before parity is
  checked.

## Red-Team Review

- **Duplicate-tree failure:** custom providers repeat the native tab or terminal
  HWND, or claim a page is a native `TabItem` child when the proxy cannot expose
  that relationship. Defense: retain the system tab proxy, preserve canonical
  sibling page HWNDs, and use the documented HWND-override seam only inside the
  page fragment for terminal hosts.
- **Stale-divider failure:** immutable split replacement leaves a retained
  provider pointing at a recycled tree handle. Defense: generation-scoped
  divider identity and deterministic element-unavailable failure.
- **Focus-steal failure:** an AT action activates a hidden, minimized, inactive,
  or stale Window. Defense: route through the existing guarded focus path and
  test background/minimized rejection without foreground manipulation.
- **Geometry failure:** provider bounds mix logical and physical pixels across
  DPI changes. Defense: snapshot committed screen-pixel rectangles after native
  layout and assert DPI transitions in hidden native fixtures.
- **Hidden assumption:** the native common-control proxy remains complete when
  Ghostty annotates tab items through accessibility property services. Prove
  exact `Selection`/`SelectionItem` client behavior before adding any fallback.
- **Kill criterion:** redesign the fragment boundary if terminal child HWNDs
  cannot be represented exactly once beneath pane fragments without replacing
  the standard tab proxy or creating an accessibility-only shadow UI.

## References

- [UI Automation support for the Tab control type](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-supporttabcontroltype)
- [UI Automation support for the TabItem control type](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-supporttabitemcontroltype)
- [UI Automation control-pattern mapping](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-controlpatternmapping)
- [UI Automation support for the Pane control type](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-supportpanecontroltype)
- [UI Automation support for the Thumb control type](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-supportthumbcontroltype)
- [Implementing the Transform control pattern](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-implementingtransform)
- [Server-side UI Automation provider overview](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-serversideprovider)
- [`IRawElementProviderHwndOverride::GetOverrideProviderForHwnd`](https://learn.microsoft.com/en-us/windows/win32/api/uiautomationcore/nf-uiautomationcore-irawelementproviderhwndoverride-getoverrideproviderforhwnd)
- [`UiaReturnRawElementProvider`](https://learn.microsoft.com/en-us/windows/win32/api/uiautomationcoreapi/nf-uiautomationcoreapi-uiareturnrawelementprovider)
