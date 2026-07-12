<!-- status: specified (2026-07-12) -->
# Tickets: Native Windows TSF Text Input

## WTSF-1: UTF-16 ACP model

- [ ] Add allocator-backed buffer, selection, and composition state.
- [ ] Implement surrogate-safe query, replace, and insert transitions.
- [ ] Produce explicit preedit, commit, cancel, and idle outcomes.
- [ ] Cover surrogate pairs, combining marks, ACP `-1`, and truncation.
- [ ] Pass focused pure tests and commit.

## WTSF-2: Manager and document lifecycle

- [ ] Add Windows SDK/link declarations and App-owned thread manager.
- [ ] Create one document/context/store per Surface and associate its renderer.
- [ ] Make store lifetime COM-safe and Surface detachment idempotent.
- [ ] Cover partial initialization, detach, and App shutdown order.
- [ ] Pass hidden lifecycle tests and commit.

## WTSF-3: `ITextStoreACP` contract

- [ ] Implement advise/unadvise and documented lock scheduling.
- [ ] Implement status, query, text, selection, insertion, and notification APIs.
- [ ] Implement window/screen/caret geometry and coalesced layout changes.
- [ ] Return documented HRESULTs for unsupported/unlocked/detached operations.
- [ ] Pass pure contract and hidden COM tests and commit.

## WTSF-4: Composition and reconversion integration

- [ ] Connect composition sink start/update/end to model and core preedit.
- [ ] Clear then commit completed text through an unidentified key event.
- [ ] Cancel safely on focus loss, hide, teardown, and invalid context.
- [ ] Refresh an idle store from copied terminal selection for reconversion.
- [ ] Prevent duplicate `WM_CHAR` commits and selection/composition corruption.
- [ ] Pass focused integration tests and commit.

## WTSF-5: Regression and parity completion

- [ ] Audit every success criterion and non-goal boundary.
- [ ] Run focused, compatibility, production, full-suite, formatting, diff, and process gates.
- [ ] Mark specs verified and check only the TSF composition parity item.
- [ ] Commit locally; do not push.
