<!-- status: implemented and verified (2026-07-12) -->
# Core Flows: Native Windows Split Panes

## Flow 1: Create a split

**Actor**: terminal user
**Trigger**: `new_split` in one pane
**Preconditions**: the target pane belongs to a live selected tab
**Postconditions**: the tab contains one additional focused pane
**Invariants**: existing panes and processes retain identity; failure leaves the
old layout and focus unchanged

1. Resolve the target pane and its position in the tab.
2. Create a terminal using split inheritance rules.
3. Divide the target rectangle 50/50 in the requested direction.
4. Make the new pane active, recalculate layout, and focus it.
5. Update dimming, titles, size callbacks, and renderer visibility.

## Flow 2: Navigate panes

**Actor**: keyboard user
**Trigger**: previous, next, left, right, up, or down navigation
**Preconditions**: the target tab has a valid active pane
**Postconditions**: focus moves when a destination exists

1. Resolve sequential navigation with wrapped in-order traversal, or spatial
   navigation with the nearest pane in the direction and wrapped edges.
2. If the destination is the same pane, report no action.
3. Apply zoom policy:
   - default: leave zoom before moving;
   - `split-preserve-zoom=navigation`: keep zoom and move it to the destination.
4. Focus the destination and update active title/dimming.

## Flow 3: Resize with a binding

**Actor**: keyboard user
**Trigger**: `resize_split:<direction>,<amount>`
**Preconditions**: the tab contains a split and has nonzero content dimensions
**Postconditions**: the nearest matching ancestor divider has a new clamped
ratio

1. Convert the pixel amount into a signed fraction of the full content width or
   height.
2. Find the nearest ancestor split with the matching axis.
3. Scale the delta to that ancestor's portion of the layout.
4. Clamp its ratio to the supported range and relayout all visible panes.
5. Report no action when there is no split, the amount is zero, dimensions are
   zero, or no matching ancestor exists.

## Flow 4: Resize with the mouse

**Actor**: mouse user
**Trigger**: drag a visible divider
**Preconditions**: the selected tab is not zoomed and the pointer hits a divider
**Postconditions**: the divider follows the pointer without recreating panes

1. Show the horizontal or vertical resize cursor on hover.
2. Capture the pointer on primary-button down.
3. Convert pointer motion inside the divider's parent rectangle to a clamped
   ratio and apply it in place.
4. Relayout and repaint continuously.
5. Release capture on button up, cancellation, or capture loss.
6. On divider double-click, equalize the whole tab.

## Flow 5: Equalize

**Actor**: terminal or mouse user
**Trigger**: `equalize_splits` or divider double-click
**Preconditions**: the tab contains at least two panes
**Postconditions**: sibling ratios reflect the relative pane weights on their
axis

1. Recalculate every split ratio from subtree weights.
2. Preserve pane identity, active pane, and the established zoom state.
3. Relayout and repaint.

## Flow 6: Toggle zoom

**Actor**: terminal user
**Trigger**: `toggle_split_zoom`
**Preconditions**: the tab contains at least two panes
**Postconditions**: either only the active pane fills the content rectangle or
the full split layout is restored

1. If unzoomed, mark the active pane as zoomed.
2. If zoomed, clear zoom.
3. Hide and renderer-occlude panes excluded by the new layout before showing
   and sizing the destination layout.
4. Restore keyboard focus to the active pane.

## Flow 7: Focus by mouse

**Actor**: mouse user
**Trigger**: click a pane, or hover when `focus-follows-mouse=true`
**Preconditions**: the window and tab are active and the pane is visible
**Postconditions**: the pane becomes active and receives keyboard input

1. Move native focus to the child pane.
2. Record it as the tab's active pane.
3. Update terminal focus callbacks, active title, and inactive-pane overlays.
4. Preserve the original mouse event for terminal applications.

## Flow 8: Close one pane

**Actor**: pane process or terminal user
**Trigger**: surface-close request or process exit
**Preconditions**: the pane still exists in the tab
**Postconditions**: the pane is removed, or the tab closes if it was final

1. Confirm only when the pane's close policy requires it.
2. If siblings remain, choose the previous pane, falling forward to the next
   for the first pane; closing an inactive pane preserves current focus.
3. Replace the tree without the target, then release the removed pane only
   after the replacement owns every surviving pane.
4. Relayout and focus the successor.
5. If no pane remains, close the tab; if no tab remains, close the window.

## Flow 9: Close a tab or window

Tab close operates on complete tabs, not active panes:

1. Snapshot the target tab set for `this`, `other`, or `right`.
2. Confirm against all processes contained by each tab.
3. Destroy accepted tabs and all of their pane trees.
4. Preserve the selected target for `other`/`right`; close the window if empty.

Window close confirms once against every pane, then destroys all tabs/trees.

## Flow 10: Visibility and layout transitions

- Selecting a tab hides and occludes every pane in the previous tab before
  laying out the selected tab.
- Minimize/hide marks every pane renderer-invisible; restore enables only panes
  that are structurally visible.
- DPI/resize recalculates tab content, divider thickness, pane rectangles, and
  size/content-scale callbacks.
- Zero-area panes are hidden and occluded rather than presented with invalid
  swap-chain dimensions.
- Inactive visible panes receive a noninteractive configured dim overlay;
  the active pane never does.

## Required Edge Cases

- One-pane resize/equalize/zoom are unperformable.
- Deeply nested mixed-axis layouts navigate and resize the correct ancestor.
- Ratios at zero/one produce no negative rectangles or HWND overlap.
- Split creation while zoomed resets zoom.
- Removing the zoomed pane clears zoom; removing another pane preserves it.
- A queued close for an already removed pane is ignored by address lookup.
- Overlay HWNDs never receive keyboard or mouse input.
- Parent hide/minimize during a paced frame cannot strand any pane renderer.

## Red-Team Lock Review

- Ambiguous terms are defined in the epic brief; close-tab and close-pane are
  explicitly separate flows.
- Principal failures are lifetime loss during immutable replacement, incorrect
  visibility during tab/zoom transitions, and ratio/rounding corruption.
- The flow assumes all structural mutations occur on the Win32 UI thread.
- Stop if a flow requires renderer-thread mutation of tree or HWND state.
