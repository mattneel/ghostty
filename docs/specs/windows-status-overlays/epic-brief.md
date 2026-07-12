<!-- status: implemented and verified (2026-07-12) -->
<!-- epic-slug: windows-status-overlays -->
# Epic Brief: Native Windows Surface Status Overlays

## Problem

The shared core already owns read-only semantics and child-process exit policy,
but the native Windows runtime does not present either state. Read-only changes
are silently discarded, so a terminal can stop accepting application input
without explaining why. Child-exit notifications are rejected, forcing core to
draw fallback text into terminal history instead of presenting stable native
status UI like the GTK and macOS frontends.

## Who Is Affected

- Users who intentionally enable read-only mode through a binding or the
  command palette and need persistent, per-split confirmation.
- Users whose shell or one-shot command exits and need to understand whether it
  succeeded, failed, or is waiting for them to close the surface.
- Keyboard, mouse, high-DPI, high-contrast, and assistive-technology users who
  need real native text and controls rather than renderer-only decoration.
- Users with several tabs or splits, where status must stay attached to the
  exact surface that produced it.

## Goals

- Present read-only state on the exact native Surface while core state is on,
  and remove it immediately when core state turns off.
- Make the read-only indicator a native, accessible affordance that can disable
  read-only mode without leaving keyboard focus trapped in surface chrome.
- Present a native bottom banner for child exits with success/failure semantics,
  useful exit/runtime detail, an explicit Close action, and the shared core's
  existing “press any encodable key to close” behavior.
- Preserve the core's detailed terminal fallback for zero-runtime launch
  failures, where the attempted command is more useful than a generic banner.
- Keep both states independent per split and correct across tab selection,
  split zoom, owner hide/minimize/restore, DPI changes, settings changes, and
  teardown.
- Use Windows system fonts/colors and real control text so the UI remains
  legible at 100–300% DPI and in high-contrast themes.
- Add deterministic pure and hidden-native regressions, then pass focused,
  compatibility, production, and full-suite gates before checking parity.

## Non-Goals

- Changing the shared core's read-only enforcement, close confirmation, child
  exit classification, `wait-after-command`, or any-key close semantics.
- Replacing detailed zero-runtime launch-error output with a native dialog.
- Implementing tab progress, taskbar progress, notifications, tab overview,
  terminal UI Automation Text/Text2, or the broader accessibility hierarchy.
- Adding a renderer-drawn, OpenGL, Direct3D, C, or C++ UI path.
- Adding general Win32 localization infrastructure in this epic.

## Constraints and Design Decisions

| Decision | Choice | Rationale |
|---|---|---|
| Ownership | One read-only overlay and one child-exit overlay per Surface host | State follows the exact split through tabs, zoom, and reordering. |
| Controls | Native Unicode BUTTON/STATIC controls | Preserves system font, accessibility text, high contrast, and Windows conventions. |
| Read-only interaction | Native button plus explanatory tooltip; click disables and restores renderer focus | Matches macOS's actionable badge while retaining GTK's persistent status. |
| Child-exit interaction | Bottom banner plus Close button; renderer keys still flow to core | Adds GTK's explicit close affordance without changing shared any-key behavior. |
| Immediate launch failure | Return unhandled when runtime is zero | Core fallback includes attempted command and exact diagnostic detail. |
| Destructive close | Route through the existing UI-thread close request | Avoids post-callback access to a Surface that may be destroyed. |
| Desktop verification | Hidden HWNDs and non-interactive process/build checks only | Verification must not move the user's cursor, steal focus, or show foreground UI. |

## Definitions

- **Read-only**: core Surface mode that blocks PTY writes while retaining local
  selection, scrolling, and binding handling.
- **Child exit**: the terminal's hosted process has terminated and core has
  supplied an exit code plus runtime.
- **Launch failure**: child-exit data with a zero runtime, treated as needing the
  core's detailed terminal fallback.
- **Status overlay**: Surface-owned native chrome that reports state without
  changing terminal grid geometry.

## Success Criteria

- Read-only on/off notifications target only their source split and are visible
  through real native control text.
- Clicking/invoking the read-only button disables the mode and returns focus to
  the renderer without emitting PTY input.
- Nonzero-runtime child exits show deterministic success/failure text; Close and
  an encodable renderer key both close the exact Surface without confirmation.
- Zero-runtime child exits return false to core and never suppress detailed
  fallback diagnostics.
- Read-only, child-exit, search, key-state, scrollbar, and inactive-split chrome
  coexist without resizing the terminal grid or hiding one another.
- DPI/settings updates replace fonts and recompute layout without leaking GDI
  objects, HWNDs, tooltip state, callbacks, or stale userdata.
- Focused tests, `zig build`, `zig build -Dapp-runtime=none`, and full
  `zig build test` pass; only then is the matching parity item checked.

## Assumptions and Unknowns

| Item | Type | Validation |
|---|---|---|
| Windows exit codes are authoritative | Assumption | Core already branches on nonzero codes for non-Darwin targets; cover normal and NTSTATUS-like values. |
| Surface-host native controls remain the correct ownership boundary | Assumption | Existing search, scrollbar, key-state, split, DPI, and teardown tests establish it. |
| A tooltip is available through the initialized common-controls runtime | Assumption | Hidden HWND creation/teardown test must prove it on native Windows CI. |
| Exit banners may coexist briefly with automatic close | Assumption | Exercise `wait-after-command` policy through core-focused tests and lifetime-safe native callbacks. |

## Red-Team Review

- **Failure scenario 1**: a Close callback destroys the Surface while its control
  procedure continues. Mitigation: queue exact-address close and make callback
  dispatch the final operation on that message path.
- **Failure scenario 2**: clicking the read-only badge moves focus into chrome,
  so later keystrokes never reach the terminal. Mitigation: treat chrome focus
  as internal and explicitly restore the selected renderer after toggling off.
- **Failure scenario 3**: bottom or top-right status controls cover search/key
  overlays on a small split. Mitigation: publish and consume DPI-scaled reserved
  insets during Surface-host layout and test undersized panes.
- **Hidden assumption**: a child-exit action can arrive only while the target
  Surface remains registered. Validate exact target lookup and stale/closing
  no-op behavior at the App/Surface boundary.
- **Kill criterion**: stop and re-scope if native controls require changing core
  terminal grid dimensions or introducing global input/foreground automation.
