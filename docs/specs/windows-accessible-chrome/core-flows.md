<!-- status: implemented and verified (2026-07-13) -->
# Core Flows: Accessible Windows Tab and Split Controls

## Accessible Tree

The visible native and virtual controls form one logical tree. The standard tab
proxy owns the native tab items. In the standard Win32 architecture, the custom
display-page HWND is their sibling under the owner Window, and that page owns
the split fragment below it. Each tab item's `ControllerFor` property points to
its corresponding page without falsifying the raw parent/child hierarchy.

```text
Window
├── Tab control                         native provider
│   ├── Tab item: Project A             native provider
│   └── Tab item: Project B (selected)  native provider
└── Tab page: Project B                 fragment root; HWND sibling
    ├── Pane: Terminal 1                virtual pane + hosted terminal HWND
    ├── Split divider                   virtual Thumb
    └── Pane: Terminal 2                virtual pane + hosted terminal HWND
```

Only visible panes and applicable dividers appear below the selected tab page.
Each hosted terminal document is reachable exactly once.

## Flow 1: Discover and Select a Native Tab

**Actor**: UI Automation client
**Trigger**: The client discovers Ghostty's tab control or invokes selection on
a tab item.
**Preconditions**: The Window and target tab item are live.
**Postconditions**: The native tab selection and Ghostty's selected tab agree.
**Invariants**: There is exactly one selected tab item; selecting a tab never
creates a duplicate custom tab tree or steals focus into a background Window.

1. The client queries the native tab control and receives its standard
   `Selection` pattern.
2. It enumerates native tab items, each with `SelectionItem` and without an
   invented `Invoke` pattern.
3. The client selects a live tab item.
4. The native selection change enters the same application path as mouse or
   keyboard tab selection.
5. Ghostty commits selected-tab and active-pane state, updates the visible tab
   page, and then publishes accessibility state/events.
6. If the Window is foreground and focus already belongs in its terminal area,
   the selected tab's active pane receives guarded native focus. Otherwise the
   logical selection changes without foreground activation.

**Success state**: Native selection, application selection, visible page, and
the exposed selected state all identify the same tab.
**Error states**:

- A closed or replaced tab item becomes unavailable and performs no action.
- A hidden, minimized, or background Window updates selection without forcing
  native focus.
- If the standard provider lacks its required patterns, the native contract
  test fails and implementation stops for a fragment-boundary redesign; no
  duplicate fallback tree is silently added.

## Flow 2: Discover and Navigate the Selected Split Fragment

**Actors**: UI Automation client, selected tab-page fragment root

```mermaid
sequenceDiagram
    participant Client as UIA client
    participant Native as Native tab proxy
    participant Root as Selected tab-page root
    participant Snapshot as Committed split snapshot
    participant Host as Terminal host provider

    Client->>Native: Query the selected native TabItem
    Native-->>Client: Selected state + ControllerFor page
    Client->>Root: Follow relation to the visible sibling page
    Client->>Root: Navigate first/last child
    Root->>Snapshot: Resolve visible ordered nodes
    Snapshot-->>Root: Pane/divider identities and bounds
    Root-->>Client: Retained fragment provider
    Client->>Root: Navigate pane child
    Root-->>Client: Hosted terminal provider exactly once
```

**Preconditions**: The tab is selected and its page HWND is live.
**Postconditions**: The client can walk a finite, bidirectionally consistent
fragment containing every visible pane and divider.
**Invariants**: Parent, sibling, child, runtime identity, bounds, and offscreen
properties come from one committed generation; provider calls never traverse a
mutating split tree.

1. The client identifies the selected native tab item, then follows its
   `ControllerFor` relationship to the corresponding page provider. Raw tree
   navigation still reports the page as an owner-Window sibling.
2. The root resolves its first or last child from the current immutable
   snapshot.
3. Each pane exposes `Pane` semantics, a useful Unicode name, current screen
   bounds, focus state, and its hosted terminal provider.
4. Each divider exposes `Thumb` semantics and its applicable action pattern.
5. Forward and backward sibling navigation use the same ordered snapshot.
6. A zoomed page exposes only its one visible pane and no divider.

**Success state**: The logical tree matches the visible committed layout and no
terminal document appears twice.
**Error states**:

- A provider from an older structural generation returns element unavailable.
- An allocation or snapshot-publication failure leaves the last complete
  generation visible and schedules a later retry; no partial tree is exposed.
- A child HWND destroyed during a retained call returns element unavailable
  without dereferencing owner state.

## Flow 3: Focus an Exact Pane

**Actor**: UI Automation client
**Trigger**: The client calls fragment `SetFocus` on a pane.
**Preconditions**: The pane provider resolves to the same live Surface in the
current tab topology.
**Postconditions**: The application selects that Surface; native terminal focus
changes only if all existing owner-window guards permit it.
**Invariants**: An accessibility action cannot activate a background Window,
resurrect a closed Surface, or bypass canonical tab/pane bookkeeping.

1. The retained pane provider validates owner attachment, stable pane-ID
   membership in the current tree, live Surface identity, and UI-thread
   affinity. Pane identity deliberately survives structure generations.
2. It asks the Window to select the exact live Surface through the canonical
   selection path.
3. Ghostty selects the containing tab and pane, transfers zoom membership when
   the exact target was retained offscreen by zoom, and commits layout/state
   changes.
4. The existing guarded focus path checks foreground, visibility, iconic state,
   and live HWND ownership.
5. After state commits, UIA focus and selection-related signals are raised.

**Success state**: Accessible focus, active Surface, selected tab, and native
focus agree whenever native focus is permitted.
**Error states**:

- A stale Surface returns element unavailable.
- A background, hidden, or minimized owner accepts logical selection but does
  not steal foreground focus.
- Reentrant client callbacks see either the old complete snapshot or the new
  complete snapshot, never an intermediate selection.

## Flow 4: Move a Split Divider

**Actor**: UI Automation client
**Trigger**: The client calls `Transform.Move(x, y)` on a divider `Thumb`.
**Preconditions**: The divider belongs to the current topology generation and
the tab is not zoomed.
**Postconditions**: The intended live split ratio and child geometry reflect the
clamped screen-coordinate request.
**Invariants**: The action shares the mouse-drag ratio and minimum-size rules;
it cannot resize or rotate the Window and cannot mutate a replaced split node.

1. The divider validates its owner and topology generation.
2. It converts the requested physical screen coordinate into the divider's
   containing layout coordinate.
3. The existing split-resize logic clamps the coordinate to both children's
   minimum sizes and computes a ratio.
4. Ghostty commits the ratio and completes native child layout.
5. A new immutable geometry snapshot becomes current.
6. Bounds/property signals are raised after publication; the client can query
   the new pane and divider rectangles immediately.

**Success state**: The divider is at the nearest legal requested position and
the visible layout, model ratio, and UIA geometry agree.
**Error states**:

- A stale divider returns element unavailable without changing another split.
- A non-finite or otherwise invalid coordinate returns invalid argument.
- A move on a zoomed, hidden, or no-longer-movable divider returns element
  unavailable or not-supported consistently and leaves layout unchanged.
- Resize and rotate operations report that they cannot be performed.

## Flow 5: Publish Structural, Name, Focus, and Geometry Changes

**Actors**: Win32 UI thread, provider, subscribed UIA client

```mermaid
sequenceDiagram
    participant Model as Tab/split model
    participant Layout as Native layout
    participant Provider as Chrome provider
    participant Client as Subscribed UIA client

    Model->>Model: Commit selection/topology/name change
    Model->>Layout: Apply HWND visibility and geometry
    Layout-->>Model: Layout committed
    Model->>Provider: Publish immutable generation
    Provider->>Client: Raise deduplicated post-commit signals
    Client->>Provider: Query changed element
    Provider-->>Client: Return matching complete generation
```

**Preconditions**: A tab selection, split/close, zoom/restore, rename, resize,
DPI, visibility, or focus mutation occurs.
**Postconditions**: The current snapshot reflects the completed native state and
subscribers receive only applicable signals.
**Invariants**: Events are consequences, never mutation triggers; every raised
event can be followed immediately by a coherent query.

1. The application commits its model mutation.
2. Native HWND order, visibility, and physical screen geometry are updated.
3. The provider builds and atomically publishes a complete next generation.
4. It diffs old and new metadata to select structure, name, bounds, offscreen,
   focus, and selection-related signals.
5. It self-retains across each potentially reentrant raise.
6. Duplicate/no-op changes produce no event.

**Success state**: Clients converge on the latest complete state without
polling or event floods.
**Error states**:

- Publication failure preserves the prior generation and never raises an event
  for unpublished state.
- A subscriber releasing the provider during a callback cannot free an active
  raise.
- Teardown wins over queued publication and makes all retained nodes
  unavailable.

## Flow 6: Detach and Use a Retained Provider

```mermaid
stateDiagram
    [*] --> Live : provider returned to client
    Live --> Live : query, navigate, focus, or move
    Live --> Stale : topology generation replaced
    Live --> Detached : page/owner HWND destroyed
    Stale --> Detached : owner destroyed
    Stale --> Stale : calls return element unavailable
    Detached --> Detached : calls return element unavailable
    Live --> [*] : final Release
    Stale --> [*] : final Release
    Detached --> [*] : final Release
```

**Key constraints**:

- Detachment clears every raw owner/model pointer before disconnecting the UIA
  provider.
- A retained pane can be re-resolved only while its exact Surface remains in the
  current topology; a divider never crosses a topology generation.
- Final release after detachment frees provider-owned snapshots and strings but
  performs no application callback.
- Calls from the wrong thread fail safely and never marshal an unprotected raw
  owner pointer.
