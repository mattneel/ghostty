<!-- status: locked for implementation (2026-07-12) -->
# Core Flows: Native Windows Focus and Accessibility Hierarchy

## Native focus transition

1. A renderer or focusable child reports gained/lost focus with its exact
   Surface and destination HWND.
2. Window classifies the destination against live Surface-host ancestry.
3. A move within one Surface produces no core transition. A cross-Surface move
   produces old false, then new true. A popup/external/null destination clears
   logical focus but retains `Tab.active_surface`.
4. A focus gain selects that exact live Surface, then becomes logical focus only
   if the top-level owner is foreground, visible, and non-iconic.
5. The model suppresses duplicate notifications and never stores object pointers.

## Owner state transition

1. Activation, show/hide, minimize/restore, and teardown reconcile Window state.
2. Becoming ineligible emits one blur for the currently focused Surface.
3. Becoming eligible does not guess: actual native child focus or an explicit,
   validated focus request establishes the focused Surface.
4. `focusActive` refuses background/hidden/iconic owners and structurally hidden
   Surfaces before calling `SetFocus`.

## Modeless popup restoration

1. Popup opening records exact invoking Surface identity and an optional current
   child HWND preference.
2. Hiding first removes popup visibility, then asks Window to restore only when
   dismissal permits it and the owner is still foreground/visible/non-iconic.
3. Window re-resolves the invoking Surface, requires it to remain selected and
   effectively visible, and accepts the child HWND only if it is still inside
   that Surface host. Otherwise it uses the Surface's current focus target.
4. Owner hide/minimize/deactivation and teardown dismiss without restoration.

## Accessibility hierarchy refresh

1. Window mutation builds names from current copied/effective title state and
   ordered live pane position.
2. Tab host is a named group; each Surface host is a named terminal pane; the
   renderer is named terminal content. Native child controls keep their native
   roles and receive explicit purpose names where visible text is ambiguous.
3. Decorative overlays are annotated out of control/content views.
4. Name, reorder, selection, and focus events are announced after state changes.
5. Closing begins by detaching/clearing annotation state; late accessibility
   requests receive standard unavailable/default behavior without dereferencing
   destroyed Zig ownership.

## Required edge outcomes

| Case | Outcome |
|---|---|
| Renderer -> search EDIT in same Surface | No core blur. |
| Search EDIT -> renderer in same Surface | No duplicate core focus. |
| Surface A -> Surface B | A false, B true, exact order. |
| Renderer -> popup | Surface false; active target unchanged. |
| Background tab/split mutation | No `SetFocus`. |
| Owner hidden/minimized/deactivated | One blur; no restore. |
| Captured HWND reused outside invoking Surface | Reject and use validated Surface target. |
| Active Surface destroyed | Blur old identity; successor focuses only if owner is eligible. |
| Title/split order changes | Refresh semantic names, then send event. |
| Decorative overlay queried | Not a control/content element. |

