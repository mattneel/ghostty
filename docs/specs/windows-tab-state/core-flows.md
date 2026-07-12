<!-- status: implemented and verified (2026-07-12) -->
# Core Flows: Native Windows Tab State and Overview

## Flow 1: Terminal/config title update

1. Shared core emits `.set_title` with a borrowed, sentinel-terminated UTF-8
   title and an exact Surface target.
2. App rejects `.app`; for `.surface`, it resolves that exact native Surface.
3. Surface allocates/copies the replacement before freeing its previous raw
   title. On allocation failure, the previous title and all visible labels stay
   unchanged and the error propagates.
4. Surface notifies its containing Window.
5. If it is active in its Tab, the tab strip and any visible overview snapshot
   are refreshed. If that Tab is selected, the window caption is refreshed too.
6. `getTitle()` continues returning the raw title for terminal title queries;
   native presentation calls `effectiveTitle()`.

## Flow 2: Tab-title set or OSC 9;3

1. A binding/core caller emits `.set_tab_title`, or the terminal stream converts
   parsed `conemu_change_tab_title` into the same action.
2. App accepts only an exact Surface target, then resolves its containing Tab.
3. Tab copies a nonempty title transactionally. An empty title clears the
   override. No trimming occurs, so whitespace-only titles remain intentional.
4. Tab strip, selected window caption, command palette, and visible overview
   refresh from the unified effective-title helper.
5. Changing active split later does not discard the Tab-owned override.
6. A stale Surface or Surface without a containing Tab returns false and changes
   no other Tab.

## Flow 3: Prompt for surface or tab title

1. `.prompt_title` arrives for an exact Surface and a mode of `.surface` or
   `.tab`; `.app` returns false.
2. Window resolves the requested ownership target and copies its current
   override text into the title editor. If another title edit is open, the same
   component is retargeted only after its previous state is cleanly dismissed.
3. The modeless native popup presents a label, EDIT, OK, and Cancel using the
   current DPI/system message font. The owner remains responsive.
4. Enter/OK copies current UTF-16 text to UTF-8, re-resolves the stored exact
   address, and installs or clears only that override. Escape/Cancel makes no
   mutation.
5. After dismissal, focus returns to the renderer only if the owner and original
   selected target are still live/visible and the dismissal was user-driven.
6. Closing the target, hiding/minimizing the owner, opening the command palette
   or overview, or tearing down the Window dismisses without mutation or focus
   theft.

## Flow 4: Progress report lifecycle

1. Shared core emits `.progress_report` to an exact Surface.
2. App rejects `.app`; Surface first checks `progress-style`.
3. If disabled or state is remove, Surface cancels the stale timer, clears the
   model, hides the native progress control, and reports handled for a live
   exact Surface.
4. Otherwise the model clamps any value to 0–100 and maps:
   - set with value: determinate, `PBST_NORMAL`;
   - error with value: determinate, `PBST_ERROR`;
   - set/error without value: marquee with matching state;
   - indeterminate: normal marquee;
   - pause: non-marquee `PBST_PAUSED`, updating position only when supplied.
5. The native control becomes visible at the top of that Surface host, excluding
   the scrollbar gutter and other locked insets, without changing renderer/grid
   bounds.
6. Surface restarts a 15-second UI-thread expiry timer. Expiry hides/clears the
   state only if the same Surface/component generation remains live.
7. A later report cancels/restarts the timer; teardown always cancels it first.

## Flow 5: Open and filter tab overview

1. `.toggle_tab_overview` arrives for an exact Surface; `.app` returns false.
2. Window closes the command palette and title editor, or toggles an already
   visible overview closed.
3. Window builds a copied snapshot in current tab order. Each entry contains
   exact Tab address, effective title, optional active-Surface location/progress
   detail, original order, and active state.
4. The model selects the active Tab and applies the current Unicode case-folded
   filter over title and location without reordering matching rows.
5. Native EDIT/ListView/STATIC/BUTTON controls show the model using current DPI,
   system font/colors, and real accessible text. `SW_SHOWNA`/owned popup rules
   avoid activating unrelated applications.
6. Query changes rebuild only filtered indices/row text and preserve an exact
   selected address when it still matches; otherwise select active/first match.

## Flow 6: Activate, create, or close from overview

### Activate

1. Enter, double-click, or explicit activation obtains the selected row's exact
   copied Tab address.
2. Window re-resolves that Tab in its live ordered collection.
3. If live, Window selects it, dismisses overview, and focuses its active
   renderer. If stale, refresh/no-op without selecting a neighbor.

### Create

1. New Tab or Ctrl+T captures the current exact active Surface context.
2. Overview dismisses, then routes through the existing new-tab action path.
3. No new process/window creation logic is duplicated in the overview.

### Close

1. Close Tab, Delete, or Ctrl+W obtains the selected exact Tab address.
2. Window re-resolves it and queues the existing exact tab/surface close path.
3. The destructive dispatch is the final operation in that callback.
4. A later UI refresh rebuilds the snapshot; a stale address never closes the
   row now occupying its old index.

## Flow 7: Live refresh and title consumers

The following events request an idempotent overview/title refresh when relevant:

- raw Surface title replacement;
- surface/tab override set or clear;
- active split change;
- tab insert, removal, move, selection, or zoom change;
- current working directory change when available;
- progress update/expiry when overview detail exposes it;
- DPI, system font/color, or configuration refresh.

The effective-title consumer matrix is locked as follows:

| Consumer | Title source |
|---|---|
| Terminal title report / `getTitle()` | Raw terminal/config title |
| Native tab item | Tab override, then active Surface effective title, then `Ghostty` |
| Native window caption | Selected Tab effective title |
| Command palette tab/split labels | Same effective helper for their target |
| Copy title to clipboard | Exact Surface effective title |
| Tab overview | Same effective Tab helper |

## Flow 8: DPI, settings, hide/minimize, and teardown

1. Window/Surface forwards DPI and settings changes to title editor, progress,
   and overview before relayout.
2. Components create replacement fonts first, apply them to every child, then
   release old GDI objects.
3. Owner hide/minimize dismisses modeless Window popups without restoring focus.
   Progress state remains owned and is laid out correctly after restore; its
   timer continues to enforce the same 15-second lifetime.
4. Surface teardown cancels progress timer/control state before destroying the
   Surface host or core pointer.
5. Window teardown dismisses overview/title editor before Tabs, command palette,
   owner HWND, callbacks, and application registration.

## Edge Cases and Required Outcomes

| Edge case | Required outcome |
|---|---|
| Allocation fails while replacing a title | Previous title and UI remain valid. |
| Empty tab title | Clear override and reveal lower-precedence title. |
| Whitespace-only tab title | Preserve it exactly. |
| Prompt target closes before OK | Dismiss/no-op; never retarget active tab. |
| Progress value above 100 | Clamp to 100. |
| Pause without value | Preserve last determinate position, stop marquee, show paused. |
| `progress-style=false` during visible progress | Hide/cancel immediately on refresh. |
| Two split surfaces report progress | Each Surface retains independent state. |
| Filtered tab closes/reorders | Exact address re-resolution; no index-based mutation. |
| Zero overview matches | Empty-state text; New Tab/Close popup remain usable. |
| Command palette opens while overview/editor visible | Dismiss other Window popup first. |
| Owner hides/minimizes | Dismiss popups without foreground/focus calls. |
| Tiny host/high DPI | Clamp controls inside owner; never negative-wrap geometry. |
| Full verification while user works | No foreground Ghostty, cursor/input injection, or desktop activation. |
