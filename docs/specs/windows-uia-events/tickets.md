<!-- status: implemented and verified (2026-07-13) -->
# Tickets: Windows UI Automation Terminal Events

## Execution Order

All tickets are dependency-ordered because the cross-thread state, semantic
delta model, provider delivery, and native integration share lifecycle
contracts. Execution is autonomous under the user's standing direction.

## WUIAE-1: Typed atomic dirty reasons and one-wake handoff

**Status**: implemented and verified (2026-07-12)

**Specs**: epic brief Goals/Locked Decisions; tech plan Data Model, Threading

**Touch list**: `src/AccessibilityEvent.zig`, `src/renderer/State.zig`,
`src/renderer/Thread.zig`, `src/apprt/surface.zig`, `src/Surface.zig`,
`src/termio/Termio.zig`

**Dependencies**: none

**Effort**: medium

**Implementation**:

1. Add pointer-free packed reasons and a single-word atomic coalescer with
   generation, arm/disarm, mark, queue-claim, consume, and restore operations.
2. Classify existing generation bumps as text, selection/caret, visible/layout,
   and child output without adding allocation or terminal traversal.
3. After coherent renderer updates, claim at most one Surface app message.
   Restore visibility and error paths must not strand the queued bit.
4. Consume the word on the app thread and invoke an optional apprt Surface hook;
   non-Windows runtimes retain current behavior without platform dependencies.

**Acceptance criteria**:

- [x] Generation remains monotonic and preserves current snapshot staleness.
- [x] Reason bits merge and one queued bit prevents mailbox flooding.
- [x] A producer racing UI-thread consume cannot lose its reason or wake.
- [x] Disarmed state performs no Surface message scheduling.
- [x] One output buffer performs bounded atomics only; no per-cell work.
- [x] Hidden output remains pending and restore schedules a coherent flush.
- [x] Pure state/race tests and existing accessibility-generation tests pass.

**Verification**:

- `zig build test -Dtest-filter="accessibility event"`
- `zig build test -Dtest-filter="renderer wakeup"`
- `zig fmt --check` on the touch list
- `zig build`

Implemented by the dependency checkpoint immediately following the locked epic
specification. Verification passed with 77/77 accessibility-event tests, 72/72
accessibility-text tests, 71/71 renderer-wakeup tests, direct concurrent state
tests, formatting, diff validation, and the native build.

**Rollback**: revert the ticket commit to restore the scalar generation; it has
no persisted format or public API.

## WUIAE-2: Pure semantic delta, bounded output, and echo model

**Status**: implemented and verified (2026-07-12)

**Specs**: core flows Semantic event flush, Live child-process output; tech
plan Snapshot Delta and Output Extraction

**Touch list**: `src/apprt/win32/UiaTextEvents.zig`,
`src/apprt/win32/UiaTextSnapshot.zig`

**Dependencies**: WUIAE-1

**Effort**: medium

**Implementation**:

1. Compare immutable snapshots for exact text, selection/caret/activity, and
   visible-range/geometry deltas.
2. Implement append, row-overlap after scroll/prune, and bounded replacement
   extraction without returning whole history on ambiguous rewrites.
3. Preserve valid UTF-16/grapheme/CRLF boundaries and authored text while
   omitting synthetic padding and control/whitespace-only notifications.
4. Add a bounded UTF-16 input-echo FIFO with Unicode exact matching and ASCII
   case-insensitive matching, deterministic mismatch clearing, and strict caps.

**Acceptance criteria**:

- [x] Each standard event boolean is driven by semantic old/new values.
- [x] Append, overwrite, soft/hard wrap, scroll, prune, alternate-screen,
  empty document, and geometry-only cases are covered.
- [x] Output is well-formed UTF-16, at most 16 Ki units, and never a history
  dump when row alignment is ambiguous.
- [x] Matching ASCII/Unicode input echo is removed; mismatch preserves output.
- [x] Allocation failures leave inputs/baselines owned and unchanged.
- [x] Pure tests pass without creating an HWND.

**Verification**:

- `zig build test -Dtest-filter="UIA text events"`
- `zig build test -Dtest-filter="UIA text snapshot"`
- `zig fmt --check src/apprt/win32/UiaTextEvents.zig`

The normal Win32 test graph imports this pure module. Verification passed with
90/90 UIA-text-event tests and 80/80 UIA-text-snapshot tests. Independent
adversarial review additionally verified linear row matching, strong authored
overlap anchors, bounded single-row rewrites, complete-row truncation,
grapheme-safe partial echo suppression, and transactional allocation failure.

**Rollback**: revert the isolated pure-model commit; no provider integration
depends on it until WUIAE-3.

## WUIAE-3: Provider listener gate and event delivery

**Status**: implemented and verified (2026-07-12)

**Specs**: epic brief Event Mapping/Locked Decisions; tech plan Event Mapping,
Threading and Ownership Invariants

**Touch list**: `src/AccessibilityEvent.zig`, `src/Surface.zig`,
`src/apprt/win32/UiaTextEvents.zig`, `src/apprt/win32/UiaTextProvider.zig`,
`src/os/windows/c.zig`, provider fake-COM tests

**Dependencies**: WUIAE-2

**Effort**: medium

**Implementation**:

1. Add an injectable event sink for client-listener checks, automation raises,
   and notification raises; production delegates to UIAutomationCore.
2. Arm event observation on exact UIA provider discovery without constructing a
   snapshot, establish the first event baseline synchronously through
   `IRawElementProviderAdviseEvents`, and expose `LiveSetting_Polite`.
3. Retain old/current snapshots, compute one delta, publish current cache and
   event baseline transactionally, then raise standard events in deterministic
   Text, selection/caret, layout, notification order.
4. Record UI-thread input echo and gate notification speech on live focused,
   visible, attached state.
5. Stamp consumed reason batches with their fully-published generation so a
   post-consume mutation cannot be absorbed into the older event baseline.
6. Disarm and release all subscription/baseline/echo ownership during
   idempotent detach.

**Acceptance criteria**:

- [x] No listener returns before snapshot/BSTR/event callbacks.
- [x] Re-entrant event queries observe the current cached snapshot.
- [x] Exact event IDs and notification kind/processing/activity are emitted.
- [x] Bare TextEditTextChanged is never raised.
- [x] Hidden/unfocused output raises no notification speech.
- [x] Retained provider/range, repeated detach, raise-time AddRef, OOM, and
  snapshot-race paths cannot touch a freed owner or publish a partial baseline.
- [x] Fake-sink tests cover all event combinations and ownership edges.

**Verification**:

- `zig build test -Dtest-filter="UIA text provider events"`
- `zig build test -Dtest-filter="UIA text provider"`
- `zig fmt --check src/apprt/win32/UiaTextProvider.zig`
- `zig build`

The provider now exposes the canonical event-advice COM interface, primes a
coherent pre-event snapshot without requiring `DocumentRange`, treats advised
counts as authoritative, and rejects snapshots newer than the consumed reason
generation. Verification passed with 84/84 broad provider tests, 72/72 focused
provider-event tests, 91/91 pure event-model tests, 80/80 atomic accessibility
event tests, formatting/diff validation, and the 87/87-step native build.

**Rollback**: revert provider event state/sink while retaining the pure model;
Text/Text2 query behavior is unchanged.

## WUIAE-4: Win32 lifecycle integration and hidden native subscriptions

**Status**: implemented and verified (2026-07-13)

**Specs**: all core flows; tech plan Architecture, Testing Strategy

**Touch list**: `docs/specs/windows-uia-events/core-flows.md`,
`docs/specs/windows-uia-events/tech-plan.md`,
`docs/specs/windows-uia-events/tickets.md`, `src/Surface.zig`,
`src/apprt/win32/App.zig`, `src/apprt/win32/Surface.zig`,
`src/apprt/win32/UiaTextProvider.zig`, `src/apprt/win32/Window.zig`,
`src/os/windows/c.zig`, `src/renderer/Thread.zig`,
`src/renderer/generic.zig`, `src/renderer/message.zig`,
`src/termio/Termio.zig`,
`src/termio/Thread.zig`, `src/termio/mailbox.zig`,
`src/termio/message.zig`, `src/termio/stream_handler.zig`, hidden native tests

**Dependencies**: WUIAE-3

**Effort**: medium

**Implementation**:

1. Connect core event consume to the provider on the UI thread. Native
   focus/visibility/layout transitions suppress speech immediately and
   coalesce snapshot work to one gated end-of-turn flush.
2. Prepare an owned echo value before transferring semantic text, then commit
   it only if that exact IO-mailbox request is accepted. Make rejected and
   shutdown message ownership explicit for every allocated termio message.
3. Subscribe hidden native UIA handlers to a no-activate HWND hosting the real
   provider through `WM_GETOBJECT` and verify text, caret/selection, layout,
   and notification delivery with a bounded STA message pump rather than
   desktop automation.
4. Cover queued flush plus detach/destruction, hide/output/restore,
   synchronized bursts, re-entrant activity/subscription changes, and exact
   foreground-window preservation.
5. Run the no-client and coalesced-burst regressions beside the existing
   renderer-wakeup latency gate.

**Acceptance criteria**:

- [x] Every event raise occurs on the provider's creating UI thread.
- [x] Hidden native clients receive the standard events and query new ranges.
- [x] Hide/minimize suppresses speech and restore produces truthful layout.
- [x] One output burst queues at most one app message/notification.
- [x] Queued work after Surface removal is dropped without UAF or leaked refs.
- [x] Tests never activate a window, inject input, move the cursor, or launch
  Ghostty interactively; the hidden test HWND never becomes foreground.
- [x] Focused and broad Win32 tests pass against the final diff.

**Verification**:

- `zig build test -Dtest-filter="accessibility event" --summary all`
- `zig build test -Dtest-filter="UIA text provider native subscriptions receive exact terminal events" --summary all`
- `zig build test -Dtest-filter="UIA text provider" --summary all`
- `zig build test -Dtest-filter="Win32 accessibility event mailbox drops a removed Surface" --summary all`
- `zig build test -Dtest-filter="accessibility input echo commits only after accepted write" --summary all`
- `zig build test -Dapp-runtime=none -Dtest-filter="accessibility input echo commits only after accepted write" --summary all`
- `zig build test -Dtest-filter="termio mailbox" --summary all`
- `zig build test -Dapp-runtime=none -Dtest-filter="termio mailbox" --summary all`
- `zig build test -Dtest-filter="config publication prepares before commit and preserves ownership" --summary all`
- `zig build test -Dtest-filter="renderer search message ownership survives interrupted publication" --summary all`
- `zig build test -Dtest-filter="renderer visibility hide and restore survive interrupted publication" --summary all`
- `zig build test -Dtest-filter="renderer publication completes before font grid key commit" --summary all`
- `zig build test -Dtest-filter="renderer mailbox" --summary all`
- `zig build test -Dapp-runtime=none -Dtest-filter="renderer mailbox" --summary all`
- `zig build test -Dtest-filter="renderer message deinit releases unprocessed owned allocations" --summary all`
- `zig build test -Dtest-filter="renderer hidden synchronized-output wake preserves hide and restore batches" --summary all`
- `zig build test -Dtest-filter="renderer wakeup" --summary all`
- `zig build test -Dtest-filter="Win32 surface" --summary all`
- `zig build --summary all`

Core input sends now record only successfully queued, well-formed textual input
for echo suppression, with transactional paste allocation, explicit rejected-
message destruction, and synchronized-output deferral. Native focus,
visibility, window-position, size, and DPI paths publish activity after
state-specific native handling, with window-position changes ordered after
`DefWindowProcW`, then coalesce snapshot work to one end-of-turn flush on the
provider's UI thread. A hidden offscreen no-activate fixture uses real
`IUIAutomation5` subscriptions to verify exact Text, selection, layout, and
notification callbacks, immediate post-callback `DocumentRange` queries,
advice teardown, bounded post-removal quiescence, COM refcounts, and an
assertion that its own HWND never becomes foreground.

Final verification passed the 70/70 exact native-subscription, 93/93 broad
provider, and 83/84 accessibility-event filters, with one expected platform
skip. Exact native/runtime-none semantic-echo runs passed 70/70 and 68/68;
Termio mailbox runs passed 75/75 and 73/73; config-transaction runs passed
70/70 and 68/68; and renderer mailbox runs passed 71/71 and 69/69. The
renderer ownership seam passed 70/70, the broad renderer sweep passed 117/117,
and the native executable build passed all 87 steps. Formatting, diff
validation, and the post-test process audit were clean.

**Failure journal**:

- The original broad filters matched dependency tests and could report green
  without running the intended Win32 cases. Verification now pairs broad
  sweeps and `--summary all` with exact seam filters for hidden native
  subscriptions, stale Surface-mailbox cleanup, mailbox ownership, semantic
  echo acceptance, and derived-config publication.
- Geometry messages synchronously consumed events, causing full terminal-text
  capture during live move/resize. The native hook now closes speech activity
  immediately but defers and coalesces snapshot work; a pure burst/disarm/
  re-entrant scheduling regression locks in the boundary.
- Echo was recorded before a mailbox transfer that could reject an owned
  request, and two later fallible paths retained stale `errdefer` ownership.
  Mailbox sends now consume ownership and return acceptance; allocated writes
  and configs are destroyed on rejection/drain, and semantic echo commits only
  after acceptance with rejected/accepted seam tests.
- A coalesced IO wake could run a handler that failed and return with later
  accepted messages still queued, while config publication ignored rejection
  and could update only one worker. Mailbox drains now isolate handler errors
  and continue, and all derived config and font state is prepared up front;
  Termio must accept before live Surface state commits, while font-grid
  publication remains ordered before the renderer config. Exact preparation-
  failure/rejection/commit/retry regressions cover the boundary.
- Renderer-side handler failure and shutdown had the same stranded-ownership
  risk. Its drain now continues after the first error, teardown destroys every
  queued owned payload, and config installation consumes ownership on both
  early- and late-error paths.
- Surface producers also treated an interrupted renderer `.forever` wait as
  accepted. One retry-until-accepted boundary now preserves search-arena
  ownership, commits font keys only after mailbox acceptance, and keeps
  hide/restore visibility messages ordered. The accepted font transition owns
  the previous grid reference, so renderer shutdown releases the old key while
  Surface retains the new key even if the message is never processed.
- A native flush deferred by synchronized output released its queue claim, but
  an invisible renderer returned before reclaiming it after DEC 2026 ended.
  Hidden render wakes now publish accessibility work before skipping GPU frame
  rebuilds, with a hide/end-sync/restore generation regression.
- Standard UIA callbacks could hide a Surface or churn subscriptions before an
  already-decided notification/later event. The final speech raise rechecks
  activity, while independently owned per-event baselines and epochs preserve
  replacement boundaries without cancelling unaffected event kinds. Dedicated
  fake-sink regressions exercise activity changes, between-batch subscription
  starts, pre-publication churn, and churn during a standard raise.
- Native exact assertions ran before late callbacks were proven quiet, while
  failure cleanup could expose stack-backed COM state or swallow `WM_QUIT`.
  Handlers and records are heap-backed, removal is followed by a bounded quiet
  interval, exact checks run afterward, quit is reposted after teardown, and
  cleanup destroys state only after both final COM reference counts reach zero.
- Hidden native tests originally froze the process-global foreground HWND,
  making unrelated user focus changes look like activation failures. They now
  assert the real invariant at each boundary: their own no-activate HWND never
  becomes foreground.

**Rollback**: revert native hook/subscriptions first, leaving provider query
support and prior Text/Text2 parity intact.

## WUIAE-5: Regression and parity completion

**Status**: implemented and verified (2026-07-13)

**Specs**: epic brief Success Criteria; tech plan Testing Strategy

**Touch list**: four epic docs, `PARITY.md`, any fixture initialization exposed
by the full suite

**Dependencies**: WUIAE-4

**Effort**: small

**Implementation**:

1. Red-team every standard event, notification payload, listener gate,
   coalescing race, lifecycle edge, no-client budget, and native
   non-interference rule.
2. Run focused event/UIA/Win32 tests, native and runtime-none builds/tests,
   formatting/diff/process audits, and `zig build test --summary all`.
3. Mark this epic implemented/verified and check only caret/selection/
   visible-range/live-output events in parity. Leave accessible tab/split
   controls and manual assistive-technology certification unchecked.
4. Commit locally; do not push.

**Acceptance criteria**:

- [x] All earlier ticket criteria and epic success criteria are evidenced.
- [x] Native/compatibility builds and complete native tests pass.
- [x] No test Ghostty/zig/build process remains.
- [x] Specs and parity make no manual Narrator/JAWS/NVDA certification claim.
- [x] Worktree is clean after local commits.

**Verification**:

- `zig build`
- `zig build -Dapp-runtime=none`
- `zig build test -Dapp-runtime=none --summary all`
- `zig build test --summary all`
- `zig fmt --check` for every touched Zig file
- `git diff --check`, `git status`, and full relevant process-table audit

The native application build passed all 87 steps and the runtime-none build
passed all 70 steps. The complete native Win32/D3D11 test graph passed 3,240
tests with 56 platform skips out of 3,296 total; the complete runtime-none
graph passed 3,038 tests with the same 56 skips out of 3,094 total. Focused
WUIAE-4 results are recorded above. Formatting, diff validation, and the final
process audit were clean, and no interactive Ghostty process was launched.

**Rollback**: revert the dependency-ordered WUIAE commits; no schema, config, or
public ABI migration is involved.
