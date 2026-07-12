<!-- status: implemented and verified (2026-07-12) -->
# Core Flows: Native Windows Search and Scrollbars

## Flow 1: Open or reopen search

**Actor**: terminal user
**Trigger**: find binding or search-selection binding
**Preconditions**: the target surface is alive
**Postconditions**: that surface's find overlay is visible and its field owns focus
**Invariants**: no search thread starts until a nonempty query is dispatched

1. Resolve the exact target surface, including an inactive split if explicitly
   targeted.
2. Show its find overlay in the remembered corner.
3. For an empty start request, preserve the prior field contents; for a seeded
   request, replace them with the supplied selection.
4. Select all field text and focus the field.
5. If the overlay was newly opened, dispatch the preserved/replacement query
   according to debounce rules so reopening resumes search.

```text
┌──────────────────────────────────────── terminal surface ─┐
│                         ┌────────────────────────────────┐ │
│                         │ [ Find…             ] 0/0 ↑ ↓ ×│ │
│                         └────────────────────────────────┘ │
│                                                          │
│ terminal content                                         ▐│ scrollbar
└──────────────────────────────────────────────────────────┴┘
```

## Flow 2: Edit the query and receive results

**Actor**: search user and asynchronous search worker
**Trigger**: Unicode field contents change
**Preconditions**: the overlay is active
**Postconditions**: core searches for the latest dispatched query and UI shows
the latest delivered total/selection
**Invariants**: one programmatic replacement dispatches exactly once; native
control edits remain responsive while a short query is debounced

1. Reflect typed/pasted text in the native field immediately.
2. Reset stale displayed result state for the new query.
3. Dispatch empty or three-plus-character text immediately.
4. For one or two Unicode code points, replace the prior timer and dispatch
   after 300 ms of inactivity.
5. Core creates/updates/stops its search worker from the dispatched text.
6. As nullable total and zero-based selection notifications arrive, update the
   counter as `selected + 1 / total`; unknown/empty state is `0/0`.
7. Ignore no-op UI assignments so they do not recursively create another edit.

## Flow 3: Navigate matches

**Actor**: search user
**Trigger**: Enter, Shift+Enter, F3/Shift+F3, or arrow button
**Preconditions**: search UI is active; core may or may not have a search worker
**Postconditions**: core selects the next/previous match when performable

1. Enter/F3/up invokes Ghostty's `next` navigation.
2. Shift+Enter/Shift+F3/down invokes `previous` navigation.
3. Core retains its existing wrap and search-order semantics.
4. The field remains focused and selected/total notifications refresh the count.
5. If no active query/match exists, consume only the find-control gesture and
   leave terminal contents unchanged.

## Flow 4: Move, defocus, or end search

**Actor**: keyboard or mouse user
**Trigger**: overlay drag, terminal click, Escape, or close button
**Preconditions**: the surface exists
**Postconditions**: placement/focus/search state matches the requested action
**Invariants**: moving focus within one surface host never marks that surface
unfocused; leaving the host does

- Dragging overlay background tracks the pointer and snaps to the nearest of
  four corners on release, then remains there across resize/DPI/tab changes.
- Clicking terminal content moves input focus to the renderer but leaves the
  active search UI and query visible.
- Reinvoking find focuses and selects the field again.
- Escape/close asks core to end search; the apprt hides the overlay even when
  no worker existed, preserves its query for reopen, and restores renderer focus.
- Switching tab/pane/window preserves the last focus target within each surface;
  returning must not automatically steal focus from the find field or renderer.

## Flow 5: Synchronize scrollbar state from core

**Actors**: renderer/core and native surface chrome
**Trigger**: terminal scrollbar notification
**Preconditions**: the surface host may be visible or hidden
**Postconditions**: native scrollbar range, page, and position represent the
terminal viewport
**Invariants**: programmatic native updates never emit `scroll_to_row`

1. Clamp malformed/transient state so offset and length cannot exceed total.
2. If total fits Win32's range, map rows exactly.
3. If it exceeds signed 32-bit capacity, scale position/page proportionally
   while preserving exact top and bottom endpoints.
4. Update native range/page/position without treating that update as user input.
5. Show only when policy is `system`, dimensions are valid, and total exceeds
   the viewport; otherwise hide.

## Flow 6: Scroll with the native control

**Actor**: mouse or keyboard user
**Trigger**: scrollbar line/page/endpoint/thumb command
**Preconditions**: the scrollbar is visible and its surface is alive
**Postconditions**: core viewport moves to the requested terminal row

1. Resolve line up/down by one row, page up/down by one viewport, and top/bottom
   by exact endpoint.
2. For thumb movement, read the full native tracking position rather than the
   truncated message word and map it back to terminal rows.
3. Clamp to `0...total-len`, suppress duplicates, and invoke `scroll_to_row`.
4. Optimistically update native position for responsive repeated gestures.
5. Accept the next core notification as authoritative and reconcile if needed.

## Flow 7: Layout, visibility, DPI, and configuration transitions

- Each split leaf's host is positioned by split layout; its renderer fills the
  host while search and scrollbar overlay it.
- Search avoids the visible scrollbar gutter and both use DPI-scaled system
  fonts/metrics.
- Inactive-pane dimming remains above all leaf chrome and remains input
  transparent.
- Hidden tabs, zoom-excluded panes, minimized/hidden windows, and zero-area
  leaves hide their hosts and renderer-occlude before the transition.
- Restore reveals only structurally visible hosts, with prior search state and
  scrollbar position intact.
- `scrollbar=never` hides immediately on per-surface or app config refresh;
  `system` reevaluates current range without waiting for another renderer frame.
- A settings or per-monitor DPI change replaces owned fonts only after the new
  font exists, relayouts controls, and safely releases the old font.

## Flow 8: Teardown

1. Stop search debounce timers and remove native subclasses.
2. Destroy search and scrollbar controls while callbacks still reference a live
   surface.
3. Stop/deinitialize core search and renderer state.
4. Destroy renderer/overlay children and finally the surface host.
5. Clear every HWND userdata slot before releasing the owning allocation.

## Required Edge Cases

- Empty query with no prior worker, and close with no prior worker.
- One/two-code-point query replaced before its timer fires.
- Non-BMP Unicode input, IME composition, paste, and programmatic seeded text.
- Async total/selection reset while closing or changing query.
- Selected notification before/after total notification.
- Total `0`, total equal to viewport, zero viewport, offset beyond valid maximum,
  and total above `INT_MAX`.
- Continuous thumb tracking while core notifications arrive.
- Search active in multiple visible splits and hidden tabs independently.
- Focus transitions renderer ↔ edit ↔ buttons ↔ another surface ↔ application.
- Host creation failure and repeated teardown leave no HWND, timer, font, or
  subclass pointing at freed memory.

## Red-Team Lock Review

- Flow conflicts were resolved in favor of per-surface state and shared core
  actions; no window-global search state is introduced.
- The terminal key path deliberately bypasses character translation, while
  native edit controls require it. Message dispatch must distinguish them.
- Search result numbering is explicitly zero-based internally despite a stale
  action comment claiming otherwise.
- Stop if native child composition requires changing the renderer HWND; that
  violates the locked brief and needs re-planning.
