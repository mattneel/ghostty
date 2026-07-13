<!-- status: implemented and verified (2026-07-13) -->
<!-- epic-slug: windows-uia-events -->
# Epic Brief: Windows UI Automation Terminal Events

## Problem

The Win32 terminal now exposes a complete read-only UI Automation Text/Text2
document, but clients learn about changes only by polling it. Screen readers
cannot reliably follow output, caret or selection movement, scrolling, resize,
or visibility changes, so the provider is queryable but not yet usable as a
live terminal.

## Actors

| Actor | Need |
|---|---|
| Screen-reader or braille client | Receive truthful, bounded change signals and query the updated Text/Text2 document. |
| Terminal user | Hear new program output without hearing their own echoed input twice. |
| Terminal/renderer threads | Mark changes without COM calls, allocation, blocking app work, or document formatting. |
| Win32 UI thread | Coalesce state, build snapshots on demand, and raise COM events against a live provider. |

## Goals

- Raise `UIA_Text_TextChangedEventId` when terminal document text changes.
- Raise `UIA_Text_TextSelectionChangedEventId` when selection or the insertion
  caret changes, including caret movement caused by program output.
- Raise `UIA_LayoutInvalidatedEventId` when the truthful visible range or its
  screen geometry changes.
- Raise polite live-output notification events containing only new readable
  terminal text for the focused, visible terminal.
- Suppress echoed user input from live-output speech, including non-ASCII text,
  without suppressing unrelated program output after a mismatch.
- Coalesce output bursts and synchronized-output transactions while preserving
  the newest complete Text/Text2 state.
- Keep provider teardown, retained COM references, and raced Surface removal
  safe; no event may call a detached owner.
- Preserve the existing no-client latency boundary: ordinary terminal output
  performs no snapshot build, UTF-16 document conversion, BSTR allocation, or
  UIA call unless a client has discovered and subscribed to UIA events.

## Non-Goals

- `ITextEditProvider`, `UIA_TextEdit_TextChangedEventId`, or fabricated
  `UiaTextEditTextChangedEventArgs`; Ghostty exposes a read-only terminal
  document, not the child shell's editable buffer.
- Speaking hidden, minimized, inactive-tab, or unfocused-pane output.
- Accessible tab/split control patterns or manual certification with Narrator,
  Accessibility Insights, JAWS, NVDA, or every Microsoft IME. Those remain
  separate parity work.
- Styling-change events, annotations, embedded image/hyperlink children,
  multi-selection, or a persistent transcript independent of retained
  scrollback.
- Foreground activation, injected input, cursor movement, or interactive app
  launches in automated tests.

## Definitions

- **Text change**: the immutable provider document differs from the last
  event baseline.
- **Caret change**: the degenerate insertion range or its active state changes.
- **Visible-range change**: the provider's visible UTF-16 range, physical rows,
  visibility, or copied screen geometry changes.
- **Live output**: newly rendered readable text attributable to child-process
  output, not user input or an arbitrary dump of the current document.
- **Event baseline**: the last coherent immutable snapshot compared by the
  provider for event decisions; it is independent of retained client ranges.

## Locked Decisions

| Concern | Decision |
|---|---|
| Threading | Producers set atomic reason bits only; the Win32 UI thread is the sole snapshot builder and UIA event raiser. |
| Subscription | Arm cheap reason collection after discovery; `IRawElementProviderAdviseEvents` establishes the per-provider subscription baseline, while the process-global fallback is used only after a query baseline exists. |
| Coalescing | One queued app-thread notification per Surface; reason bits and their latest fully published generation merge atomically until consumed. |
| Truth | Dirty reasons are hints; immutable old/new snapshots decide whether text, caret/selection, or visible layout actually changed. |
| Live speech | Use `UiaRaiseNotificationEvent(ActionCompleted, All, ..., "GhosttyTerminalTextOutput")` and expose `LiveSetting_Polite`. |
| Output extraction | Derive bounded readable UTF-16 from old/new terminal rows, handling append, overwrite, wrap, scroll, and pruning without exposing escape sequences. |
| Echo suppression | Match a bounded FIFO of UI-thread text input against live output; consume matches and clear the FIFO on divergence. |
| Hidden output | Keep Text state current but do not raise notification speech unless focused and visible. |
| Failure | Keep the prior event baseline on snapshot/OOM/race failure and retry on later activity; never publish a partial baseline. |
| Testing | Pure diff/coalescing tests, fake event sinks, and hidden `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE` native subscriptions only. |

## Success Criteria

- A subscribed UIA client receives the standard Text, selection/caret, and
  layout events and can immediately query a coherent updated range.
- Focused visible output produces one bounded, well-formed notification string;
  ANSI controls and matching keyboard echo are absent.
- Bursts, synchronized output, viewport scroll, resize/DPI, alternate-screen
  switches, selection, caret-only movement, pruning, hide/restore, and teardown
  have deterministic event outcomes.
- No listener means no snapshot, BSTR, COM event, or app-mailbox flood, and the
  renderer-wakeup latency regression remains within its existing budget.
- Targeted event/provider tests, native and compatibility builds, formatting,
  diff/process audits, and the complete native suite pass before parity is
  checked.

## Red-Team Review

- **Flood failure:** one event per byte starves input or speech. Defense:
  atomic reason coalescing and one queued UI-thread flush per Surface.
- **Lifetime failure:** UIA retains the provider while Surface teardown races an
  event. Defense: detach first, UI-thread-only flushes, provider self-reference
  during raises, and no raw Surface in retained event data.
- **Privacy/usability failure:** raw PTY bytes expose ANSI parameters or echo a
  password twice. Defense: snapshot-derived readable text and input-echo FIFO.
- **Hidden assumption:** row overlap is sufficient to isolate useful new text
  across pruning and in-place terminal rewrites. It must be proven by pure
  adversarial tests before live notifications are integrated.
- **Kill criterion:** redesign the output seam if useful live text cannot be
  derived without full-document work on the IO thread, unbounded buffering, or
  speaking whole-screen/history dumps during ordinary progress rewrites.
