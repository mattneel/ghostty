<!-- status: implemented and verified (2026-07-12) -->
<!-- epic-slug: windows-tab-state -->
# Epic Brief: Native Windows Tab State and Overview

## Problem

The shared core already emits terminal titles, explicit tab-title overrides,
title-prompt actions, and ConEmu progress reports, but the native Windows
runtime implements only the basic terminal-title notification. It rejects tab
title and title-prompt actions, discards progress, leaves OSC 9;3 parsed but
undispatched, and has no tab overview. Users therefore lose state that the GTK
and macOS frontends present, and commands exposed by the Windows command palette
can report success without producing the expected UI.

## Who Is Affected

- Users with enough tabs or splits that the native tab strip no longer provides
  a useful overview.
- Users and terminal applications that set tab titles through bindings or OSC
  9;3 and expect the title to survive split focus changes.
- Users who rename a surface or tab interactively and need an accessible,
  keyboard-operable native prompt.
- Users of build tools, package managers, and other terminal applications that
  report determinate, indeterminate, paused, or failed progress.
- High-DPI, high-contrast, keyboard-only, and assistive-technology users who
  need real Windows controls with system metrics and text.

## Goals

- Match the existing frontend title precedence: tab override, surface override,
  terminal/config title, then `Ghostty`; preserve the existing zoom marker.
- Keep terminal/config, surface override, and tab override state independently
  owned and lifetime-safe; never retain borrowed action or OSC memory.
- Route title, tab-title, prompt, progress, and overview actions to the exact
  originating Surface; app targets must return false instead of guessing.
- Dispatch ConEmu OSC 9;3 through the shared `set_tab_title` action, including
  empty-title reset semantics.
- Add a modeless, Window-owned native title editor for both surface and tab
  prompts, with exact-target re-resolution at commit time.
- Present per-Surface progress through a native progress control, gated by
  `progress-style`, with correct state mapping and 15-second stale-report expiry.
- Add a Window-owned native tab overview that preserves tab order, filters by
  title/location, identifies the active tab, activates exact tabs, creates tabs,
  and closes exact tabs through existing queued lifetime-safe paths.
- Keep tab-strip, window-title, command-palette, clipboard, overview, split,
  DPI/settings, hide/minimize/restore, and teardown behavior consistent.
- Add deterministic pure and hidden-native tests, then pass focused,
  compatibility, production, and full-suite gates before checking parity.

## Non-Goals

- Taskbar progress, error/paused taskbar state, attention flashing, thumbnail
  toolbars, jump lists, or Windows shell integration; those remain a separate
  parity item.
- Tab colors, pinned tabs, drag-to-detach, session restoration, or changing the
  existing native tab-strip structure.
- Replacing the command palette or merging the overview into it.
- Changing the public C ABI, title escape-sequence parsing, title-report query
  semantics, core tab/split ownership, or terminal grid dimensions.
- Broad UI Automation Text/Text2 support or the complete accessibility tree.
- Adding OpenGL UI, renderer-drawn chrome, C, or C++.

## Constraints and Design Decisions

| Decision | Choice | Rationale |
|---|---|---|
| Title ownership | Raw terminal/config title and optional surface override on Surface; optional tab override on Tab | Matches state lifetime and GTK precedence through split focus changes. |
| Borrowed input | Copy before releasing old owned state | Actions and OSC payloads are borrowed and may disappear immediately after dispatch. |
| Title reporting | `getTitle` remains raw terminal/config; native UI uses an explicit effective-title helper | Terminal title-report behavior must not begin reporting frontend-only overrides. |
| Empty semantics | Empty `set_tab_title` clears the tab override; whitespace is retained; blank prompt commit clears the selected override | Matches GTK and OSC reset behavior without trimming intentional titles. |
| Prompt UI | One modeless native editor per Window, targeted by stored Surface/Tab address | Supports keyboard use without blocking the UI thread or retaining object pointers. |
| Progress ownership | One native progress component per Surface host | Progress follows the exact split and can coexist independently in one tab. |
| Progress expiry | Restart a 15-second UI-thread timer after every non-remove report | Matches GTK/macOS stale-report behavior. |
| Overview ownership | One native modeless overview per Window plus a pure snapshot/filter model | Window owns ordered tabs; copied snapshot state prevents pointer lifetime bugs. |
| Overview ordering | Preserve current Window tab order; never relevance-sort | Overview is navigation, not a command search result list. |
| Destructive actions | Queue exact-address close as the final callback operation | Existing lifetime policy avoids use-after-free and sibling-tab mistakes. |
| Desktop verification | Pure models and hidden offscreen `WS_EX_TOOLWINDOW` fixtures shown with `SW_SHOWNA` only | Tests must not steal focus or interfere with the user's active desktop. |

## Definitions

- **Raw title**: the latest terminal/config title stored for title reporting.
- **Surface override**: frontend-owned title entered by `prompt_title=surface`.
- **Tab override**: frontend-owned title set by `set_tab_title`, OSC 9;3, or
  `prompt_title=tab`.
- **Effective title**: first available value in the locked precedence chain.
- **Progress state**: remove, normal set, error, indeterminate, or pause, with an
  optional value clamped to 0–100.
- **Tab overview**: a modeless Window-owned native popup built from a copied
  ordered tab snapshot and exact stable addresses.

## Success Criteria

- Title values are copied transactionally and allocation failure never destroys
  the previous valid state.
- Tab overrides survive split focus changes and clear only on explicit empty
  reset, while surface overrides remain local to their exact split.
- Tab strip, window caption, command palette, clipboard, and overview use the
  same effective title; terminal title reporting continues to use raw title.
- OSC 9;3 sets and resets the containing tab title through the normal action
  pipeline, with no Win32-specific parser path.
- Surface/tab prompts are modeless, accessible, DPI-aware, cancel safely, and
  commit only if the original exact target remains live.
- Progress states map to native normal/error/paused/marquee presentation, obey
  configuration, expire after 15 seconds, and never resize the terminal grid.
- Overview filter/navigation/new/activate/close behavior is exact, ordered,
  keyboard-operable, DPI-aware, and safe across live tab mutation.
- Owner hiding, minimizing, restoring, DPI/settings changes, and teardown leave
  no stale timer, font, HWND, userdata, borrowed slice, or object address.
- Focused tests, `zig build`, `zig build -Dapp-runtime=none`, and full
  `zig build test` pass; only then is the matching parity item checked.

## Assumptions and Unknowns

| Item | Type | Validation |
|---|---|---|
| Native common-controls progress and list-view classes are available | Assumption | Existing common-control initialization plus hidden creation tests must prove both. |
| Surface and Tab addresses remain unique while registered | Assumption | Resolve through current Window/App collections immediately before every mutation. |
| A tab location can be queried from its active Surface on refresh | Assumption | Treat unavailable/invalid working directories as empty detail, not an overview failure. |
| Progress reports arrive on the UI dispatch path | Assumption | Use the same Window timer/message ownership patterns as existing Win32 components. |

## Red-Team Review

- **Failure scenario 1**: a tab-title action retains core-owned bytes after the
  callback returns. Mitigation: allocate replacement first, install it
  synchronously, and test poisoning/replacement and allocator failure.
- **Failure scenario 2**: a modeless prompt commits after its Surface or Tab was
  closed. Mitigation: store integer identity only, re-resolve at commit time,
  no-op if stale, and make close/destruction clear editor state.
- **Failure scenario 3**: a progress timer fires after the Surface host is
  destroyed. Mitigation: Surface-owned cancellation before host teardown and a
  generation/idempotence guard in hidden callback-time destruction tests.
- **Failure scenario 4**: overview activation or deletion targets a different tab
  after filtering or reorder. Mitigation: rows carry copied stable tab addresses;
  resolve and act on that exact identity, never a filtered index alone.
- **Failure scenario 5**: overview and command palette compete for focus or
  remain visible over a hidden owner. Mitigation: mutual exclusion, owner-state
  close handling, and conditional renderer-focus restoration.
- **Hidden assumption**: small Surface hosts can always fit a progress bar.
  Validate clamped nonnegative layout and hide when no useful width remains.
- **Kill criterion**: stop and re-scope if implementation requires changing the
  terminal grid, adding foreground/global-input automation, or weakening exact
  target/lifetime guarantees.
