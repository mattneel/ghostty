<!-- status: implemented and verified (2026-07-12) -->
<!-- epic-slug: windows-command-overlays -->
# Epic Brief: Native Windows Command and Key-State Overlays

## Problem

The native Windows runtime rejects `toggle_command_palette` and discards the
key-sequence and key-table notifications produced by the shared core. Windows
users therefore cannot discover or execute configured commands through
Ghostty's command palette and receive no indication that input is currently
being interpreted as a multi-key sequence or through an active key table.

This is the next unchecked application-architecture item in `PARITY.md`. The
stable per-surface host from the search/scrollbar work is now available for the
surface-local key-state indicator, while each native Window is the established
owner for a searchable command launcher.

## Who Is Affected

- Windows users who rely on Ctrl+Shift+P for action discovery and execution.
- Users with custom `command-palette-entry` configuration.
- Users navigating many surfaces who rely on cross-window jump commands.
- Users with leader-key sequences or named key tables who need visible state.
- Keyboard, high-DPI, high-contrast, Unicode, IME, and assistive-technology
  users who need real native controls rather than renderer-drawn pixels.

## Goals

- Implement a searchable native command palette using configured/default
  Ghostty commands, supported-action filtering, shortcut labels, descriptions,
  and live cross-window surface jump entries.
- Execute a selected command against the exact surface that opened the palette,
  even if focus or the active tab changes while the palette is visible.
- Close the palette before executing an action and remain safe when the action
  closes its surface, tab, window, or the application.
- Implement one nonactivating key-state indicator per surface that displays the
  active key-table stack and pending key sequence independently for every split.
- Match shared stack/sequence semantics and support keyboard, mouse, Unicode,
  per-monitor DPI, system-theme, focus-loss, config-reload, and teardown paths.
- Preserve the renderer's direct, low-latency input path while native EDIT
  controls continue through normal Win32 character/IME translation.

## Non-Goals

- The terminal inspector; it is a separate ImGui diagnostic feature.
- Command-palette update/install entries while Windows update handling remains
  unsupported.
- The child-exited, read-only, tab-overview, or title/progress overlays.
- Claiming the broader terminal UI Automation/accessibility parity item; this
  work provides native accessible controls but not a terminal Text provider.
- Replacing shared keybinding, command, key-table, or sequence semantics.

## Constraints

- Use Zig and native Win32 controls; do not introduce a C UI shim, OpenGL UI,
  or renderer-owned text editor.
- Use `input.Command`, `input.Binding.Action`, `apprt.action.KeySequence`, and
  `apprt.action.KeyTable` as the authoritative contracts.
- Clone borrowed table names and command action data before retaining them.
- Re-resolve stored surface addresses before every deferred activation.
- Use the shared owned `ControlFont.Message` and system colors at current DPI.
- Maintain strict child/subclass/font/model teardown before owner storage dies.
- Execution is autonomous and detailed, following the user's established
  direction to implement all recommended behavior without per-stage pauses.

## Design Decisions

| Decision | Choice | Rationale |
|---|---|---|
| Palette meaning | Searchable action launcher | Ghostty exposes inspector separately. |
| Palette owner | One lazy native popup per Window | Matches GTK/window semantics and cross-surface command discovery. |
| Invocation target | Exact opening Surface address | Avoids GTK's documented active-surface ambiguity. |
| Results UI | Native Unicode EDIT + report ListView + STATIC description | Retains IME, system selection, scrolling, and an accessible item hierarchy. |
| Key-state owner | One nonactivating native indicator per Surface host | State is independent per split in core and both established frontends. |
| Key-state contents | Active table stack and pending sequence | Both are one coherent input-mode indicator on GTK and macOS. |
| Filtering | Unicode case-folded title/action/description plus word initials | Covers GTK substring/action search and macOS initials behavior. |
| Unsupported entries | Omit actions the Win32 runtime cannot perform | A command launcher must not advertise dead actions. |

## Success Criteria

- Ctrl+Shift+P opens a native palette for the invoking surface and focuses its
  Unicode query field.
- Filtering, wrapped keyboard navigation, mouse activation, Escape, Enter,
  Ctrl+P/Ctrl+N, empty/no-match behavior, and query reset all work.
- Default/custom configuration, shortcut labels, descriptions, and live
  cross-window surface jump entries appear and execute correctly.
- Closing actions cannot cause use-after-free, stale surface dispatch, or focus
  restoration into a destroyed HWND.
- Key-table activate/deactivate/deactivate-all and sequence trigger/end produce
  the correct surface-local indicator and tolerate redundant end/pop events.
- The indicator is bottom-center by default, draggable to top-center, never
  steals terminal focus, and remains independent across splits/tabs.
- 100%, 200%, DPI transitions, settings refresh, owner minimize/hide/close,
  config reload, and partial initialization are covered by regression tests.
- Native production/compatibility builds, focused tests, the full suite, and an
  offscreen shipped-executable smoke pass with no process/window left behind.

## Definitions

- **Command palette**: searchable launcher for `input.Command` actions and
  dynamic surface-jump entries.
- **Key sequence**: pending ordered triggers reported as `trigger` values until
  the core reports `end`.
- **Key table**: named binding set on a per-surface activation stack.
- **Invoking surface**: exact surface target that requested the palette.
- **Close-before-execute**: make the palette noninteractive and restore focus
  before dispatching a selected action that may destroy UI ownership.

## Assumptions and Red-Team Audit

- Assumption: a native owned popup is preferable to a renderer overlay on
  Windows. This is validated by the need for Unicode EDIT/ListView behavior,
  system colors, standard accessibility, and window-scoped command discovery.
- Failure scenario: a config reload frees an action while the palette retains
  it. Mitigation: clone actions and strings into an owned model on every show.
- Failure scenario: an action closes the invoking surface/window during its
  callback. Mitigation: close first, clone into temporary storage, re-resolve
  addresses, dispatch, and never touch the source afterward.
- Failure scenario: a key-table name outlives the synchronous apprt action.
  Mitigation: clone on activation and own/free the stack per surface.
- Failure scenario: popup input leaks through the renderer and duplicates or
  types into the terminal. Mitigation: native control HWNDs remain on the
  existing `TranslateMessage` path and are never passed to renderer key logic.
- Hidden assumption: active tables and sequences can coexist. Both current
  frontends explicitly render both, so the indicator must preserve both lists.
- Kill criterion: stop and re-scope if the native popup cannot maintain an
  accessible result hierarchy without owner-drawn rows; do not silently ship a
  renderer-drawn or inaccessible substitute.
