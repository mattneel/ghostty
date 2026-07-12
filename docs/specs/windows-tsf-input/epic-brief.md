<!-- status: implemented and verified (2026-07-12) -->
<!-- epic-slug: windows-tsf-input -->
# Epic Brief: Native Windows TSF Text Input

## Problem

The Win32 runtime accepts translated key messages and committed `WM_CHAR` text,
but it does not expose a Text Services Framework document. Microsoft and
third-party input processors therefore have no reliable composition text,
candidate position, selection, or reconversion contract for terminal Surfaces.

## Goals

- Own one TSF thread manager for the Win32 UI apartment and one independent
  document/context/text store for every live terminal Surface.
- Implement the required `ITextStoreACP` lock, text, selection, sink, window,
  and geometry contracts using UTF-16 ACP offsets.
- Render active composition through the core preedit seam and commit completed
  composition through the same unidentified-key contract as GTK and macOS.
- Position candidates from the terminal caret/preedit rectangle in physical
  screen pixels and publish layout changes only when geometry changes.
- Make selected terminal text available as a bounded reconversion snapshot
  without falsely presenting remote terminal output as a locally editable
  document.
- Tear down or hide a Surface without retaining Zig ownership from COM or
  leaving rendered preedit text behind.
- Verify pure state transitions and hidden, offscreen, nonactivating native
  lifecycle/COM behavior without interacting with the foreground desktop.

## Non-Goals

- UI Automation Text/Text2 providers, terminal document ranges, visible-range,
  caret, selection, or live-output accessibility events.
- Modeling shell input state or arbitrary terminal scrollback as editable TSF
  text; a terminal and its child process are separate processes.
- Handwriting, touch-keyboard invocation, speech, emoji-panel, or input-panel
  UI implementation outside the standard TSF contracts.
- Manual certification of every Microsoft/third-party IME; that remains in the
  dedicated Windows parity test matrix.
- Foreground-window manipulation, cursor movement, injected input, or desktop
  automation in tests.

## Locked Decisions

| Concern | Decision |
|---|---|
| Manager lifetime | `App` activates one `ITfThreadMgr` after STA COM initialization and deactivates it after every Surface document is detached. |
| Store lifetime | A refcounted store is Surface-owned but COM-safe; detach clears its owner before native/core teardown. |
| Document content | Active composition text, or a copied terminal-selection snapshot for reconversion; never synthetic scrollback/edit history. |
| ACP units | UTF-16 code units, with ranges clamped at valid code-point boundaries where an operation would split a surrogate pair. |
| Locking | Calls requiring a lock reject unlocked access; reentrant read-to-write upgrades are queued asynchronously and granted after the current callback returns. |
| Preedit | Every active-composition mutation replaces core preedit; empty/cancel/end explicitly clears it. |
| Commit | Completed composition uses an unidentified press key event carrying UTF-8, matching GTK/macOS semantics. |
| Ordinary input | Existing physical-key and non-IME committed-text paths remain authoritative outside TSF composition. |
| Geometry | Renderer client caret/preedit bounds are converted to physical screen pixels at the Win32 adapter. |
| Tests | Pure tests plus offscreen `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE` fixtures; no focus/activation/input injection. |

## Success Criteria

- TSF can read/write text and selection only under the correct lock and receives
  deferred reentrant write locks in the documented order.
- Surrogate pairs, combining marks, replacements, buffer truncation, query-only
  calls, and `acpEnd == -1` have deterministic ACP behavior.
- Composition start/update/end/cancel produces exact preedit-clear-commit order
  with no duplicate `WM_CHAR` commit.
- Focus association, selection refresh, layout changes, hide, close, and App
  shutdown cannot call a detached Surface or strand preedit state.
- Candidate rectangles track caret/preedit and DPI changes in screen pixels.
- Focused tests, compatibility build, production build, and full suite pass
  before the parity item is checked.
