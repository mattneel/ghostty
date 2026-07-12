<!-- status: implemented and verified (2026-07-12) -->
# Core Flows: Native Windows Command and Key-State Overlays

## Flow 1: Open or toggle the command palette

**Actor**: terminal user
**Trigger**: `toggle_command_palette`, normally Ctrl+Shift+P
**Preconditions**: the target surface and owning window are alive
**Postconditions**: a palette built from current app state is visible and its
query field has focus
**Invariants**: the exact invoking surface address is retained; renderer input
is not used for palette text

1. Resolve the apprt target to a native Surface and Window.
2. If that Window's palette is visible, close it and restore the invoking
   surface when still valid.
3. Otherwise reset the owned model and collect:
   - every Win32-supported default/custom `command-palette-entry`;
   - the current configured shortcut, if any;
   - one `Focus: …` entry for every live surface in every native window.
4. Sort commands case-insensitively with colon normalization and stable jump
   tie-breaking.
5. Clear the previous query, select the first row, place the popup over the
   invoking surface/owner work area, show it, and focus/select the query field.

```text
┌──────────────────────────────────────────────────────────────┐
│ Command: [ Execute a command…                         ] [×] │
├───────────────────────────────┬──────────────┬───────────────┤
│ New Tab                       │ new_tab      │ Ctrl+Shift+T  │
│ Focus: build                  │              │               │
│ Split: Right                  │ new_split…   │               │
├──────────────────────────────────────────────────────────────┤
│ Open a new tab in the current window.                        │
└──────────────────────────────────────────────────────────────┘
```

## Flow 2: Filter and navigate results

**Actor**: palette user
**Trigger**: query edit or navigation key
**Preconditions**: palette is visible
**Postconditions**: visible rows and description match the current selection
**Invariants**: filtering never mutates the source entries or their payloads

1. Translate native EDIT input normally, including Unicode and IME commits.
2. Trim surrounding whitespace and case-fold the query.
3. Match title, formatted action key, or description by substring; also allow
   word-initial matching for titles.
4. Rebuild native rows with owned UTF-16 copies and select the first match.
5. Up/Down and Ctrl+P/Ctrl+N wrap through matches.
6. Selection changes update the accessible description/status control.
7. With zero matches, show an explicit `No matching commands` state and make
   Enter a no-op.

## Flow 3: Execute a command

**Actor**: palette user
**Trigger**: Enter or row activation
**Preconditions**: a regular command is selected
**Postconditions**: the command is offered to the exact invoking CoreSurface
**Invariants**: no palette/Window/Surface storage is touched after a destructive
action can run

1. Copy the selected payload and invoking surface address.
2. Make the palette noninteractive and close it before action dispatch.
3. Clone the action into temporary owned storage.
4. Re-resolve the invoking address through the App's live Window/Tab trees.
5. If still live, invoke `CoreSurface.performBindingAction` synchronously.
6. Release temporary action storage without touching the invoking Surface.
7. If the surface disappeared before step 4, safely do nothing.

## Flow 4: Jump to another surface

**Actor**: palette user
**Trigger**: activation of a `Focus: …` entry
**Preconditions**: a jump row is selected
**Postconditions**: the target window/tab/split is presented when still live
**Invariants**: raw Surface pointers are not retained across message turns

1. Close the palette.
2. Re-resolve the stored address against all current native surfaces.
3. If live, select its tab and split, present its owner Window, and focus it.
4. If stale, no-op without dereferencing the address.

## Flow 5: Dismiss or lose ownership

**Actor**: user, owner Window, or operating system
**Triggers**: Escape, close button, repeat toggle, outside activation, owner
hide/minimize/close, or external app activation
**Postconditions**: popup is hidden and input cannot reach it
**Invariants**: focus is restored only when doing so cannot steal foreground
activation from another application

1. Mark the palette hidden before attempting restoration.
2. If dismissal remains inside the owner foreground context and the invoking
   surface still exists, restore that surface's preferred focus target.
3. If another application is foreground, hide without activating Ghostty.
4. Owner destruction removes control subclasses/userdata, destroys the popup,
   deinitializes fonts/models, then frees Window storage.

## Flow 6: Update pending key sequence

**Actor**: shared CoreSurface
**Trigger**: `.key_sequence.trigger` or `.key_sequence.end`
**Preconditions**: target Surface is live
**Postconditions**: that surface's indicator accurately reflects the sequence
**Invariants**: sequence state is independent from key-table state

1. On `trigger`, format it as a Windows-readable label (`Win+Ctrl+…`) and append
   an owned copy when representable.
2. On `end`, free and clear all pending sequence labels; repeated end is safe.
3. Rebuild the indicator text and show it if either sequence or table state is
   nonempty; otherwise hide it.
4. Never move focus from the renderer/search/palette.

## Flow 7: Update key-table stack

**Actor**: shared CoreSurface
**Trigger**: activate, deactivate, or deactivate-all
**Preconditions**: target Surface is live
**Postconditions**: the displayed stack matches core notification order
**Invariants**: borrowed activation names are cloned before return

1. Activate clones and pushes the table name.
2. Deactivate pops and frees only the most recent table; an empty pop is safe.
3. Deactivate-all frees and clears the entire stack; repeats are safe.
4. Render table names in activation order separated by ` > `.
5. When tables and sequence coexist, render both with a clear separator and a
   pending marker for the sequence.

## Flow 8: Move, resize, switch, and refresh

**Actor**: terminal user or Windows
**Triggers**: vertical drag, surface resize, DPI/settings change, tab/split
switch, config reload
**Postconditions**: overlay geometry/state remains correct and owned

1. The key-state indicator starts bottom-center.
2. A vertical drag tracks without activation and snaps to top-center or
   bottom-center based on its final center.
3. Surface layout and DPI/settings callbacks recalculate font and geometry.
4. Inactive tabs inherit hidden state from their parent without losing their
   independent table/sequence model; restoration shows the current state.
5. Config replacement clears core sequence/table state through existing core
   contracts; resulting end/deactivate notifications update the indicator.
6. The command palette rebuilds on every show, so reloads, title/pwd changes,
   new/closed surfaces, and shortcut changes cannot leave stale rows.

## Edge and Error States

- Empty command configuration: show jump entries; if no entries exist, show the
  explicit empty state and allow Escape/close.
- Unsupported custom action: omit it rather than presenting a dead row.
- Invalid UTF-8 from configuration: reject the affected row without corrupting
  the rest of the palette.
- Allocation/control creation failure: keep the palette hidden, tear down any
  partial children, return false/error, and leave the terminal usable.
- Invoking or jump surface closes while visible: live-address resolution turns
  activation/restoration into a safe no-op.
- Closing action destroys the popup owner: callback performs no post-dispatch
  access.
- Tiny surface/work area: clamp popup/indicator to usable positive dimensions;
  hide only when no usable area exists.
- Sequence trigger `catch_all`: omit an unrepresentable label without corrupting
  prior sequence state.
