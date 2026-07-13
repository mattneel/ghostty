<!-- status: implemented and verified (2026-07-13) -->
# Technical Plan: Windows UI Automation Terminal Events

## Architecture Overview

The existing accessibility generation becomes a typed, atomic dirty/event
coalescer in renderer state. Core and IO producers continue to mutate terminal
state under the existing renderer mutex, but record only reason bits. The
renderer thread, which already observes coherent frame state and owns a Surface
app mailbox, claims at most one pending flush and sends it to the app thread.

The core Surface consumes the pending word on the app thread and, only for an
apprt that implements the event hook, passes it to the native Surface. The
Win32 provider checks subscriptions, acquires old/new immutable snapshots,
computes semantic deltas and readable output, publishes the new baseline, then
raises UIA events with no terminal lock held.

Native focus, visibility, geometry, and DPI transitions use the same consume
path after their state-specific native handling; window-position changes mark
after `DefWindowProcW`. Inactivity suppresses speech immediately, while a tiny
per-Surface pending bit and app-wide gate coalesce snapshot work to the end of
the current Win32 turn. A queue claim that reaches the app thread during
synchronized output is released without consuming its reasons so the completed
coherent frame owns the retry.

```mermaid
graph LR
    IO[IO/parser thread] -->|generation + reason bits| RS[renderer.State]
    Core[core/UI mutations] -->|generation + reason bits| RS
    Render[renderer thread] -->|claim one queued bit| RS
    Render -->|Surface mailbox message| App[Win32 app thread]
    App -->|consume reasons| Provider[UiaTextProvider]
    Provider -->|old/new immutable snapshots| Diff[UiaTextEvents]
    Provider -->|UiaRaiseAutomationEvent| UIA[UI Automation clients]
    Provider -->|UiaRaiseNotificationEvent| UIA
```

## Evidence and Prior Art

- The current provider already requires UI-thread callbacks and detaches before
  HWND/core teardown in `src/apprt/win32/UiaTextProvider.zig`.
- `src/renderer/Thread.zig` owns both `renderer.State` and the app mailbox, so it
  is the existing safe worker-to-app handoff after `updateFrame`.
- `src/termio/Termio.zig` already marks one accessibility generation per output
  buffer, establishing the bounded producer seam.
- Microsoft requires TextChanged when a Text document changes and
  TextSelectionChanged whenever selection or the insertion caret moves.
- Windows Terminal raises TextChanged, uses TextSelectionChanged for its
  separate cursor signal, avoids bare TextEditTextChanged events, and emits
  sanitized `ActionCompleted`/`All` notifications with a stable terminal-output
  activity id. Ghostty follows those semantics without copying its XAML layer.

## Data Model

```text
AccessibilityEvent.Reasons (packed u8)
  text       document content may have changed
  selection selection or caret may have changed
  visible   visible range/rows/geometry may have changed
  output    child output may contain speakable new text

AccessibilityEvent.State
  generation: atomic u64  existing snapshot validity counter
  pending:    atomic u64  reason/armed/queued bits plus a 56-bit event-generation watermark
  armed:      packed bit  provider was discovered and event work is allowed

UiaTextEvents.Delta
  text_changed:      bool
  selection_changed: bool
  visible_changed:   bool
  output:            []u16 (bounded, owned by one flush)

UiaTextProvider event state
  event_baseline: ?*Snapshot.Shared  provider-local listener-fallback baseline
  fallback_epoch: u64               provider-local fallback lifetime
  echo_fifo:       bounded owned UTF-16 queue
  event_sink:      production UIA calls or fake test callbacks
  event_subscriptions:
    text/selection/layout/notification:
      count + per-slot subscription epoch + independently owned snapshot baseline

Win32 native flush state
  Surface: armed + pending bits
  App:     pending + active gates
```

`pending` is one atomic word. Producers CAS-merge reasons and the latest fully
published snapshot generation. The renderer claims the queue by atomically
adding `queued` only when `armed` and reasons are present. The UI thread
CAS-replaces the reasons and queued ownership with the armed bit plus retained
generation watermark; a producer racing after the CAS sees no queued bit and
can schedule another flush. The consumed generation prevents a newer raced
snapshot from advancing the older batch's baseline. This avoids both the
classic separate-flag lost-wakeup race and whole-baseline absorption of a
post-consume mutation.

## Event Mapping

| Semantic delta | Provider event |
|---|---|
| UTF-16 document changed | `UIA_Text_TextChangedEventId` |
| Selection, caret endpoint, or caret activity changed | `UIA_Text_TextSelectionChangedEventId` |
| Visible range/rows/physical geometry/visibility changed | `UIA_LayoutInvalidatedEventId` |
| Readable focused visible child output remains after echo suppression | `UiaRaiseNotificationEvent(ActionCompleted, All, display, GhosttyTerminalTextOutput)` |

The provider reports `UIA_LiveSettingPropertyId = LiveSetting_Polite`. It does
not raise TextEditTextChanged because Ghostty does not implement TextEdit or
the required change payload.

## Snapshot Delta and Output Extraction

`UiaTextEvents.zig` compares immutable snapshots only:

1. Direct equality decides text, selection/caret, and visible/layout changes.
2. Output extraction first handles prefix append.
3. It then aligns the largest old-row suffix with a new-row prefix to handle
   scroll/prune shifts and announces only rows after the overlap.
4. Otherwise it uses bounded common-prefix/common-suffix replacement and never
   falls back to the entire document.
5. It omits synthetic padding and trims control/whitespace-only payloads while
   preserving authored spaces, CRLF, graphemes, and valid surrogate pairs.
6. One payload is capped at 16 Ki UTF-16 units, backing up to a valid grapheme
   boundary and preferring the most recent complete rows.

The provider records UI-thread text input into a 4 Ki UTF-16 FIFO. Live output
consumes matching leading units (ASCII compared case-insensitively, other text
exactly). A mismatch clears the FIFO before emitting the unmatched output.

## Threading and Ownership Invariants

- Mutation producers never call UIA, allocate event data, or traverse terminal
  pages; they perform the existing generation increment plus one atomic OR.
- Only the renderer thread claims a core-originated flush. Native layout/focus
  transitions schedule one end-of-turn UI-thread consume without synchronously
  building a document in `WndProc`.
- A synchronized-output transaction may release an already queued claim, but
  it retains the merged reasons and schedules them after coherent completion.
- Only the provider's creating UI thread builds event snapshots, modifies its
  event baseline/echo FIFO, and invokes UIA functions.
- Event snapshot construction follows the existing page-at-a-time lock/copy
  boundary and never calls UIA while a renderer mutex is held.
- Baseline and cached query snapshots own independent references. Installing a
  baseline cannot invalidate a retained range or cache reference.
- A flush retains both the provider allocation and the native Surface through
  all raises. `UiaRaiseAutomationEvent` may also temporarily AddRef the
  provider, but that COM reference alone does not retain Surface ownership.
- Each supported advised event kind owns its own baseline and per-slot
  subscription-lifetime epoch. A zero-to-one transition primes that kind at the
  coherent current document without advancing other kinds that may still owe
  an event. An outer batch publishes and raises only for slots whose epoch still
  matches after external callbacks, so re-entrant churn cannot regress a
  replacement boundary or cancel truthful delivery to unaffected slots.
- Detach disarms events, clears baseline/echo state, and makes queued messages
  harmless before HWND/core destruction.
- Input echo is prepared into owned UTF-16 before transferring a request and
  committed only if the IO mailbox accepts that exact semantic write. Rejected
  writes release ownership without publishing echo; encoded control/key
  sequences never enter the textual FIFO.
- Losing focus or visibility immediately suppresses notifications. Becoming
  active does not clear suppression until a coherent active snapshot baseline
  is published, so hide/output/restore cannot announce stale hidden output.

## Performance and Resource Budgets

- No discovered client: no app message, snapshot, BSTR, UIA call, or per-cell
  output capture; only bounded atomics already adjacent to generation updates.
- Discovered but no subscribed client: one cheap listener check disarms event
  work before snapshot construction.
- No active notification subscription and no provider-local query baseline for
  the process-global listener fallback: semantic input skips UTF-8 validation,
  UTF-16 conversion, and echo storage.
- At most one queued core event flush, one native end-of-turn pending bit per
  Surface, and one notification payload per coalesced burst. An app-wide gate
  keeps the ordinary no-client loop from scanning Surfaces.
- Output/echo allocations are capped at 16 Ki/4 Ki UTF-16 units.
- Cached query behavior and the existing renderer-wakeup latency gate must not
  regress; a dedicated no-client event gate proves no snapshot callback occurs.

## File Changes

### New files

- `src/AccessibilityEvent.zig` — pointer-free reason bits and atomic coalescer
  with lost-wakeup/concurrency tests.
- `src/apprt/win32/UiaTextEvents.zig` — pure snapshot comparison, row overlap,
  bounded output extraction, and echo suppression.
- `docs/specs/windows-uia-events/*` — locked epic artifacts and ticket record.

### Modified files

- `src/renderer/State.zig` — replace scalar generation with event-aware state.
- `src/renderer/Thread.zig`, `src/renderer/generic.zig`, and
  `src/renderer/message.zig` — claim and queue one app-thread flush after a
  coherent frame/restore update, consume config ownership on every path, and
  drain owned messages during handler failure and renderer shutdown.
- `src/apprt/surface.zig` — add the internal coalesced Surface message.
- `src/Surface.zig`, `src/termio/Termio.zig`, `src/termio/mailbox.zig`,
  `src/termio/message.zig`, `src/termio/Thread.zig`, and
  `src/termio/stream_handler.zig` — classify/consume dirty reasons and make
  accepted-message ownership explicit at the input-echo send seam.
- `src/apprt/win32/UiaTextProvider.zig` — event baseline, listener gate, live
  property, event sink, raises, input echo, and detach cleanup.
- `src/apprt/win32/App.zig` — gated native end-of-turn flushing plus a stale
  queued-Surface removal regression through the real core app-mailbox drain.
- `src/apprt/win32/Surface.zig` — provider arming/flush callbacks and native
  focus/visibility/layout reason marking.
- `src/apprt/win32/Window.zig` — order `WM_WINDOWPOSCHANGED` accessibility
  invalidation after `DefWindowProcW`.
- `src/os/windows/c.zig` — compile-probe the required UI Automation client,
  event-handler, notification, and text-pattern interfaces.
- `PARITY.md` — check only the event/live-output item after all gates pass.

## Milestone Sequencing

| # | Milestone | Gate |
|---:|---|---|
| 1 | Atomic reason/coalescing core | Exhaustive state-machine and raced-producer tests; no lost wake. |
| 2 | Pure semantic delta/output model | Unicode, wrap, overwrite, prune, bounds, and echo tests pass. |
| 3 | Provider event delivery | Fake-sink COM/lifetime tests and listener/no-client gates pass. |
| 4 | Renderer/Win32 integration | Hidden native subscriptions receive correct events without foreground interference. |
| 5 | Parity completion | Focused, native, compatibility, full, format/diff/process gates pass. |

## Testing Strategy

- **Pure:** reason merging, queue claim/consume races, snapshot equality,
  caret-active changes, row overlap, pruning, in-place rewrite, Unicode and
  surrogate truncation, whitespace/control suppression, echo match/mismatch,
  and allocation failure.
- **Fake sink:** exact event ordering/IDs, listener false short-circuit, cache
  publication before re-entrant query, notification kind/processing/activity,
  activity changes and subscription churn during a raise, retained provider,
  repeated detach, and failed snapshot retry.
- **Hidden native:** subscribe with a UIA client to an offscreen no-activate
  HWND that hosts the real provider through `WM_GETOBJECT`; trigger
  deterministic provider callbacks; wait on test events without activating,
  focusing, moving the pointer, or injecting input; query `DocumentRange` from
  the real client after callbacks, remove every handler, pump a bounded quiet
  interval, then verify exact delivery and refcount teardown. The pump captures
  and reposts `WM_QUIT` after teardown rather than swallowing it. Failure
  cleanup keeps callback storage alive unless UIAutomationCore is proven
  quiescent and both final handler reference counts reach zero.
- **Performance:** output burst coalesces to one Surface message; no-client path
  invokes zero snapshot/event callbacks; renderer-wakeup latency stays bounded.
- **Regression:** UIA filters, broad Win32 filters, native/compatibility builds,
  full native suite with `--summary all`, formatting, diff, and process audit.

## Risks and Mitigations

| Risk | Impact | Mitigation |
|---|---:|---|
| Global listener check is true because of another app | Medium | Event work remains armed only after this provider is discovered; semantic coalescing still bounds work. |
| Output rewrite cannot be isolated | High | Bounded replacement only; never announce the full document; adversarial pure tests are a release gate. |
| Renderer/app queue race loses reasons | Critical | Single atomic word for reasons plus queued ownership; concurrency test repeats the swap race. |
| Re-entrant UIA query observes old state | High | Build/cache current snapshot before raising; no renderer lock during raise. |
| Event after detach reaches freed Surface | Critical | UI-thread detach/disarm, registry validation, provider and native-Surface retains, fake teardown test. |
| Re-entrant advise churn crosses subscription boundary | High | Per-event baselines and epochs are revalidated across every external allocation and raise. |
| Notification flood harms screen-reader usability | High | One coalesced payload, `All` processing so keyboard speech can interrupt, focused-visible gate, strict cap. |

## Red-Team Lock Review

- Ambiguous “visible-range event” is defined as LayoutInvalidated on the exact
  range/row/geometry values returned by the provider, not an invented event.
- Three primary failure classes are lost wakeups, stale/re-entrant snapshot
  publication, and harmful whole-history/echo speech.
- The hidden assumption and kill criterion from the epic brief remain active
  until the pure output extractor passes pruning/rewrite tests.
- No implementation may add raw PTY buffering or UIA calls to the IO parse
  critical section to satisfy live output.
