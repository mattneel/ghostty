<!-- status: locked (2026-07-12) -->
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

**Specs**: all core flows; tech plan Architecture, Testing Strategy

**Touch list**: `src/apprt/win32/Surface.zig`,
`src/apprt/win32/UiaTextProvider.zig`, hidden native tests

**Dependencies**: WUIAE-3

**Effort**: medium

**Implementation**:

1. Connect core event consume to the provider on the UI thread and immediately
   flush native focus/visibility/layout transitions that need no renderer frame.
2. Record text input before sending it to the terminal for echo suppression.
3. Subscribe hidden native UIA handlers to a no-activate renderer fixture and
   verify text, caret/selection, layout, and notification delivery with event
   handles rather than desktop automation.
4. Cover queued flush plus detach/destruction, hide/output/restore,
   synchronized bursts, and exact foreground-window preservation.
5. Add no-client/coalesced-burst latency regressions beside the existing
   renderer-wakeup gate.

**Acceptance criteria**:

- [ ] Every event raise occurs on the provider's creating UI thread.
- [ ] Hidden native clients receive the standard events and query new ranges.
- [ ] Hide/minimize suppresses speech and restore produces truthful layout.
- [ ] One output burst queues at most one app message/notification.
- [ ] Queued work after Surface removal is dropped without UAF or leaked refs.
- [ ] Tests never activate a window, inject input, move the cursor, or launch
  Ghostty interactively; foreground HWND is unchanged.
- [ ] Focused and broad Win32 tests pass.

**Verification**:

- `zig build test -Dtest-filter="UIA event"`
- `zig build test -Dtest-filter="Win32 UIA"`
- `zig build test -Dtest-filter="renderer wakeup"`
- `zig build test -Dtest-filter="Win32 surface"`
- `zig build`

**Rollback**: revert native hook/subscriptions first, leaving provider query
support and prior Text/Text2 parity intact.

## WUIAE-5: Regression and parity completion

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

- [ ] All earlier ticket criteria and epic success criteria are evidenced.
- [ ] Native/compatibility builds and complete native tests pass.
- [ ] No test Ghostty/zig/build process remains.
- [ ] Specs and parity make no manual Narrator/JAWS/NVDA certification claim.
- [ ] Worktree is clean after local commits.

**Verification**:

- `zig build`
- `zig build -Dapp-runtime=none`
- `zig build test -Dapp-runtime=none --summary all`
- `zig build test --summary all`
- `zig fmt --check` for every touched Zig file
- `git diff --check`, `git status`, and full relevant process-table audit

**Rollback**: revert the dependency-ordered WUIAE commits; no schema, config, or
public ABI migration is involved.
