<!-- status: specified (2026-07-12) -->
# Tickets: Native Windows TSF Text Input

## WTSF-1: UTF-16 ACP model

- [x] Add allocator-backed buffer, selection, and composition state.
- [x] Implement surrogate-safe query, replace, and insert transitions.
- [x] Produce explicit preedit, commit, cancel, and idle outcomes.
- [x] Cover surrogate pairs, combining marks, ACP `-1`, and truncation.
- [x] Pass focused pure tests and commit.

Implemented on 2026-07-12. `TsfModel` owns only copied UTF-16 and ACP-local
selection/composition ranges. Replacements allocate before mutation, reject
malformed UTF-16 and surrogate-splitting ranges, adjust the active composition,
and collapse selection to the accepted insertion end. Focused pure tests cover
snapshot selection, truncating and query-only reads, insertion queries,
replace/delete, non-BMP and combining text, commit-once, cancellation, and an
injected allocation failure without creating or activating any native window.

## WTSF-2: Manager and document lifecycle

- [x] Add Windows SDK/link declarations and App-owned thread manager.
- [x] Create one document/context/store per Surface and associate its renderer.
- [x] Make store lifetime COM-safe and Surface detachment idempotent.
- [x] Cover partial initialization, detach, and App shutdown order.
- [x] Pass hidden lifecycle tests and commit.

Implemented on 2026-07-12. App activates one TSF thread manager inside its STA
COM lifetime. Each live Surface now owns an independently refcounted ACP store,
document manager, and pushed context associated with the renderer HWND. Teardown
first clears composition and detaches all Surface callbacks, restores the prior
HWND association, pops the context on its creating thread, releases document
objects, and only then releases the owner reference. Partial initialization uses
the same reverse-order unwind. Real COM tests activate/deactivate the manager and
associate/repeatedly detach a hidden offscreen `WS_EX_NOACTIVATE` tool window
while asserting that the user's foreground window never changes.

## WTSF-3: `ITextStoreACP` contract

- [x] Implement advise/unadvise and documented lock scheduling.
- [x] Implement status, query, text, selection, insertion, and notification APIs.
- [x] Implement window/screen/caret geometry and coalesced layout changes.
- [x] Return documented HRESULTs for unsupported/unlocked/detached operations.
- [x] Pass pure contract and hidden COM tests and commit.

Implemented on 2026-07-12. The refcounted store implements every
`ITextStoreACP` slot and one identity-correct advised sink. Read and write calls
enforce document locks; a reentrant synchronous request is rejected and the
required asynchronous read-to-write upgrade is granted after the first callback
unwinds without nesting. Text, runs, selection, query-only/no-query insertion,
attributes, embedded-object rejection, and application-originated notification
masks follow the SDK contract. TSF-originated mutations are not incorrectly
echoed to its sink. Candidate and renderer extents use physical screen pixels;
layout events are edge-triggered by geometry. Pure fake-sink tests and an
offscreen `SW_SHOWNA`/`WS_EX_NOACTIVATE` extent test pass without changing the
foreground window.

## WTSF-4: Composition and reconversion integration

- [x] Connect composition sink start/update/end to model and core preedit.
- [x] Clear then commit completed text through an unidentified key event.
- [x] Cancel safely on focus loss, hide, teardown, and invalid context.
- [x] Refresh an idle store from copied terminal selection for reconversion.
- [x] Prevent duplicate `WM_CHAR` commits and selection/composition corruption.
- [x] Pass focused integration tests and commit.

Implemented on 2026-07-12. Renderer keydown/keyup messages now go through the
active `ITfKeystrokeMgr` before dispatch or `ToUnicodeEx`; eaten messages reach
neither fallback, while ordinary and system-key paths retain their existing
behavior. Composition changes publish copied UTF-16 as core UTF-8 preedit only
after the TSF lock callback unwinds. Completion explicitly clears preedit, then
sends one modifier-free unidentified key event, never paste semantics. Direct
writes are deferred until the outer lock proves no composition start followed;
partial commits, omitted starts, duplicate ends, cancellation, and non-BMP text
have ordering regressions. Focus loss, structural hide, consumed Ghostty
bindings, and teardown clear the model and terminate TSF composition state.
Idle stores refresh from an owned copy of exact terminal selection for bounded
reconversion; scrollback is never represented as editable text.

## WTSF-5: Regression and parity completion

- [ ] Audit every success criterion and non-goal boundary.
- [ ] Run focused, compatibility, production, full-suite, formatting, diff, and process gates.
- [ ] Mark specs verified and check only the TSF composition parity item.
- [ ] Commit locally; do not push.
