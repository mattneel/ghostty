<!-- status: implemented and verified (2026-07-13) -->
# Core Flows: Windows UI Automation Terminal Events

## Provider discovery and event arming

1. A UIA client discovers the renderer element through `WM_GETOBJECT` and may
   subscribe to terminal events.
2. Discovery atomically arms event observation for that Surface; it does not
   build a document or raise an event. When the client registers a supported
   handler, `IRawElementProviderAdviseEvents::AdviseEventAdded` synchronously
   establishes the coherent pre-event baseline before registration completes.
3. Until discovery, terminal mutations update the normal accessibility
   generation but perform no event-queue or snapshot work.
4. Positive per-provider advise counts are authoritative. Without one, the UI
   thread uses the process-global listener check only when an ordinary client
   query has already established a baseline; otherwise it disarms before
   snapshot construction rather than treating the first mutation as baseline.

## Mutation and cross-thread coalescing

1. A terminal, selection, viewport, geometry, focus, or visibility mutation
   increments the accessibility generation and atomically ORs its reason bits.
2. The producer does not call UIA, allocate, format terminal history, or wait
   for the UI thread.
3. At the next coherent renderer/app handoff, one producer atomically claims
   the queued bit and posts one Surface event-flush message.
4. Further mutations merge into the same pending word. They do not enqueue more
   messages while the queued bit is set.
5. The app thread atomically consumes reasons and queued ownership while
   retaining the armed bit and latest generation watermark. A mutation racing
   after that CAS observes no queued bit and can schedule the next flush, so no
   wake is lost. The provider rejects any snapshot newer than the consumed
   boundary, restores the older batch, and later retries the merged reasons
   without absorbing a mutation.
6. Before consuming, the app thread holds the renderer mutex. If synchronized-
   output mode began after the queue claim, it cancels that stale claim but
   retains the reasons until the completed coherent frame can claim and flush
   them again. Native geometry/focus/visibility transitions set one per-Surface
   pending bit and one app-wide gate; the app thread consumes them once at the
   end of the current message batch. Any older mailbox message then observes an
   empty batch.

```mermaid
stateDiagram-v2
    [*] --> Dormant
    Dormant --> Armed : provider discovered
    Armed --> Pending : mutation(reason)
    Pending --> Queued : renderer/app claims queue
    Queued --> Flushing : UI thread consumes word
    Flushing --> Armed : events raised or no semantic delta
    Flushing --> Pending : concurrent mutation
    Armed --> Dormant : no clients listening
    Pending --> Detached : Surface teardown
    Queued --> Detached : Surface teardown
    Armed --> Detached : Surface teardown
    Detached --> [*]
```

## Semantic event flush

1. The UI thread retains the provider and its previous immutable event
   baseline, then requests one current coherent snapshot.
2. Dirty reasons limit comparisons, but old/new snapshot values decide which
   events are truthful:
   - changed UTF-16 document: TextChanged;
   - changed selection, caret endpoint, or caret activity: TextSelectionChanged;
   - changed visible range, visible rows, physical geometry, or visibility:
     LayoutInvalidated.
3. The current snapshot becomes the event baseline only after comparison and
   any required output text have been constructed successfully.
4. Events are raised after snapshot construction, with no terminal/renderer
   mutex held. Re-entrant client queries receive the new cached snapshot.
5. If construction fails or the generation races twice, no partial baseline is
   installed and later activity retries from the last coherent baseline.
6. Each supported advised event kind owns an independent snapshot baseline and
   per-slot subscription epoch. Its first subscription starts at the coherent
   current document without absorbing changes still owed to other event kinds.
   Re-entrant advice churn replaces only that event kind's boundary; unaffected
   standard events and notifications can still finish their truthful part of
   the batch.

## Caret and selection changes

1. Keyboard input, child output, mouse selection, selection actions, reset, or
   reflow may mark caret/selection dirty.
2. The flush compares both terminal selection provenance and the degenerate
   caret range. A caret-only move still raises TextSelectionChanged as required
   by the UIA Text contract.
3. Focus, hide, or minimize changes the caret's active state. That transition
   is observable even when its UTF-16 endpoint is unchanged.
4. Repeated marks that leave endpoint, selection, and active state unchanged
   coalesce to no event.

## Visible range and geometry changes

1. Scroll, resize/reflow, DPI, padding, split/tab layout, hide/minimize, and
   restore mark visible layout dirty.
2. The flush compares the exact range/physical-row set and copied physical
   geometry used by `GetVisibleRanges` and bounding rectangles.
3. A semantic change raises LayoutInvalidated. A move message that leaves the
   screen rectangle unchanged does not.
4. Hidden/minimized state produces an empty visible range and inactive caret;
   restore produces one layout event after coherent visible geometry returns.
5. Win32 focus, show/hide, size, position, and DPI transitions invalidate after
   their state-specific native handling; window-position changes do so after
   `DefWindowProcW`. Focus/visibility closes live speech synchronously, while
   snapshot work coalesces to one provider-UI-thread flush at the end of the
   current app turn instead of rescanning terminal history in each window
   message. It does not wait for an unrelated renderer frame.

## Live child-process output

1. Child-process output marks text, caret, viewport, and live-output reasons;
   synchronized-output mode may defer the flush until the completed frame.
2. The flush aligns old/new physical rows and extracts only newly inserted or
   rewritten readable UTF-16. It handles simple append, soft/hard wrap, tail
   overlap after pruning, and bounded in-place rewrites.
3. The extractor removes synthetic spatial padding, control-only content, and
   empty/whitespace-only results, and caps one notification payload.
4. A bounded FIFO records user text sent to the terminal. Matching leading
   output consumes the FIFO and is omitted; the first mismatch clears stale
   echo state so unrelated output is not suppressed.
   Only well-formed textual UTF-8 that was successfully queued is recorded;
   encoded control/key sequences are excluded. Multi-request pastes allocate
   all parts first and commit only the normalized content request after that
   request is accepted by the IO mailbox.
5. If readable text remains and the renderer is focused, visible, and attached,
   the provider raises one polite ActionCompleted/All notification with the
   stable activity id `GhosttyTerminalTextOutput`.
6. TextChanged is independent of notification speech: hidden/unfocused output
   may update the Text document without announcing a live notification.

## Teardown and stale queued work

1. Surface teardown detaches the provider on the UI thread before native/core
   state is destroyed and clears event observation.
2. A queued app message is validated against the live Surface registry before
   dispatch. If the Surface is gone, it is dropped.
3. A retained provider or range can outlive teardown, but event flushes see the
   detached state and perform no callbacks or UIA raises.
4. UIA's temporary AddRef during event delivery cannot resurrect Surface
   ownership; it retains only the provider allocation. The Win32 app and event
   hook take a separate native Surface reference across every re-entrant raise.

## Required edge outcomes

| Case | Outcome |
|---|---|
| No discovered/listening UIA client | Generation only; no event snapshot, BSTR, COM call, or message flood. |
| Output burst | One queued flush; standard events reflect newest snapshot; at most one bounded live notification. |
| Caret moves without document change | TextSelectionChanged only. |
| Selection changes without caret movement | TextSelectionChanged only. |
| Scroll/DPI/resize without text change | LayoutInvalidated only. |
| ANSI-only output | No live notification and no escape parameters spoken. |
| Matching command/password echo | Echo removed; later unmatched output remains speakable. |
| Hidden or inactive pane output | No notification speech; document remains queryable. |
| Scrollback pruning plus append | Announce bounded new tail, never the entire retained document. |
| Snapshot OOM/race | Preserve prior baseline; no partial or stale event. |
| Surface destroyed with queued flush | Drop safely; no provider callback into freed ownership. |
