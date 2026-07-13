<!-- status: locked (2026-07-13) -->
# Tickets: Secure Windows Single-Instance IPC

## Execution Order

Tickets are dependency ordered and committed separately. WIPC-2 and WIPC-4
form parallel group A after WIPC-1 because security code and config/GTK
consumers do not overlap. WIPC-3 and WIPC-5 form parallel group B after their
respective prerequisites. WIPC-6 is the only production-enablement commit and
depends on every lower layer. WIPC-7 freezes the final parity evidence.

---

## WIPC-1: Define Shared Request Semantics and Protocol V1 ✅

**Specs**: `epic-brief.md` Goals 2-5; `core-flows.md` Flows 1 and 5;
`tech-plan.md` §Protocol V1, §Shared New-Window Interpretation
**Files**: `src/apprt/instance_id.zig`, `src/apprt/ipc.zig`,
`src/apprt/win32/IpcProtocol.zig`, `src/apprt/win32.zig`,
`docs/specs/windows-single-instance-ipc/*.md`
**Touch list**: effective/default application ID, application-ID grammar,
shared new-window parser/model, explicit frame codec, protocol limits/golden
tests, locked planning artifacts
**Dependencies**: None
**Effort**: Medium
**Parallel group**: —

**Description**:

Establish the platform-neutral instance/request semantics and an allocation-safe
V1 byte codec before any native handle or UI integration exists. Preserve
custom-class replacement semantics and exact argv boundaries. Never serialize a
native Zig/C layout.

**Implementation Steps**:

1. Add one shared compile-time default application ID using the build mode and
   existing bundle ID, plus an application-ID validator matching the grammar
   accepted by GApplication/DBus.
2. Add a helper that selects a valid explicit class exactly or the default ID;
   expose separate strict-target and warn/fallback call patterns for later
   consumers without loading configuration for `Target.detect`.
3. Define owned/borrowed `NewWindowOverrides` and a pure parser for exact argv
   elements: `-e`, `--command=`, working directory, title, last-value-wins,
   unknown-value ignore, and invalid bare `-e`.
4. Implement the 32-byte request/response headers and new-window payload with
   explicit little-endian field appends/reads and the exact locked limits.
5. Add exhaustive golden, boundary, truncation, UTF-8/NUL, overflow,
   request-correlation, and allocator-failure tests. Partial transport I/O is
   owned by WIPC-3 rather than simulated inside the complete-frame codec.
6. Export/import the protocol in the native test root without making
   runtime-none import Win32 SDK code.

**Edge Cases**:

| Case | Required result |
|---|---|
| Explicit class under Debug/Release | Exact same effective ID; no appended suffix |
| No class under Debug/Release | Build-specific default IDs differ |
| Null arguments | Count sentinel `0xFFFFFFFF`; no override |
| Non-null zero arguments | Reject |
| Empty individual argument after `-e` | Preserve as a zero-length element |
| Unknown action tag | `invalid_request`, never reinterpret |
| Recognized quick-terminal action | Valid zero-payload request; later server returns unsupported |
| Version mismatch | Decode header enough to report incompatible; do not parse payload |

**Acceptance Criteria**:

- [x] Custom class exactly replaces the default and invalid classes are
  distinguishable from absent classes.
- [x] Shared parser preserves empty/Unicode/quoted/backslash/space-containing
  argv and produces the same command/cwd/title semantics as locked flows.
- [x] Exact golden bytes are stable and independent of pointer width/alignment.
- [x] Every malformed length/tag/text/reserved/declared-payload/truncated case
  fails without allocation leaks or partial output.
- [x] Maximum valid frame/argument/count cases pass and maximum+1 cases fail.
- [x] Runtime-none remains buildable and its tests do not import Win32 transport.
- [x] Planning artifacts are internally consistent and locked.

**Verification**:

- `zig build test -Dtest-filter="IPC new window overrides" --summary all`
- `zig build test -Dtest-filter="Win32 IPC protocol" --summary all`
- `zig build -Dapp-runtime=none --summary all`
- `zig fmt .`; `git diff --check`; process audit

Completed 2026-07-13. Fresh post-reboot evidence: protocol **50/50 steps,
75/75 tests**; native parser **50/50, 74/74**; runtime-none parser **50/50,
72/72**; identity **50/50, 69/69**; native build **87/87 steps**; runtime-none
build **70/70 steps**. Exact-file formatting passed, the independent ticket
review found no code/ownership/import-boundary blockers after its documentation
ownership correction, and the final process audit was empty.

**Rollback**: Revert the ticket commit; no endpoint or production behavior is
enabled.

---

## WIPC-2: Build the Exact Windows Security Boundary

**Specs**: `core-flows.md` Flow 8; `tech-plan.md` §Security and Trust Model
**Files**: `src/apprt/win32/IpcSecurity.zig`, `src/apprt/win32.zig`,
`src/os/windows/c.zig`, `src/build/SharedDeps.zig`
**Touch list**: token queries/copies, identity equality/digest, UTF-16 pipe name,
protected DACL, mandatory label, peer validation, SDK probes, advapi32 link
**Dependencies**: WIPC-1
**Effort**: Medium
**Parallel group**: A (with WIPC-4)

**Description**:

Implement and natively inspect the complete Windows identity and access-control
boundary before writing transport code. Treat a predictable endpoint name only
as routing and require exact bilateral peer identity.

**Implementation Steps**:

1. Query/copy `TokenUser`, logon SID, integrity SID, session, elevation type/
   state, UIAccess, restriction, and AppContainer state with deterministic
   cleanup and checked variable-length buffers.
2. Reject restricted/AppContainer tokens and compare supported identities with
   `EqualSid` plus exact scalar fields.
3. Hash canonical length-prefixed identity/effective-ID fields into the stable
   flat endpoint path; exclude the frame protocol version.
4. Build the owner, protected DACL, OWNER RIGHTS ACE, and exact mandatory-label
   SACL using owned buffers and noninheriting `SECURITY_ATTRIBUTES`.
5. Implement process-token and impersonation-token validation from kernel-
   reported named-pipe PID/session values, always reverting impersonation.
6. Compile-probe every token/security/pipe declaration centrally and link
   `advapi32` through the native build dependency path.
7. Create a uniquely named test pipe, retrieve its actual security descriptor,
   and inspect every owner/DACL/SACL/control bit and ACE mask.

**Edge Cases**:

| Case | Required result |
|---|---|
| Missing/duplicate logon SID group | Fail closed |
| SID buffer truncation or invalid SID | Fail without retaining source buffer |
| Different integrity/elevation/UIAccess/session | Distinct endpoint and peer mismatch |
| Same custom ID across build modes | Same effective-ID component |
| Restricted/AppContainer token | Unsupported before claim/connect |
| Generic write or bit `0x4` in any client ACE/open mask | Test failure |
| Peer PID exits/reuses during query | Validation failure; no payload |

**Acceptance Criteria**:

- [ ] Current supported token identity round-trips through owned copies and
  equality; every changed component is unequal.
- [ ] Endpoint names are flat, bounded, deterministic lowercase hashes and
  cannot contain custom-class path text.
- [ ] Actual descriptor owner, protected control, two DACL allow ACEs, access
  masks, mandatory label, and no-inherit state match the locked design exactly.
- [ ] No Everyone/account/admin/generic/all-access/create-instance grant exists.
- [ ] Same-identity client/server validation succeeds and every injected
  mismatch fails before request parsing.
- [ ] All handles, token buffers, ACL/descriptor storage, and impersonation
  state are balanced under every injected failure.

**Verification**:

- `zig build test -Dtest-filter="Win32 IPC security" --summary all`
- `zig build --summary all`
- `zig build -Dapp-runtime=none --summary all`
- `zig fmt .`; `git diff --check`; process audit

**Rollback**: Revert the ticket commit; security code is not yet production-
wired and creates only uniquely named test objects.

---

## WIPC-3: Implement Cancellable Pipe Transport and Election

**Specs**: `core-flows.md` Flows 2, 3, 5, and 7; `tech-plan.md` §Transport State
Machines, §Data Model and Ownership
**Files**: `src/apprt/win32/Ipc.zig`,
`src/apprt/win32/IpcTestFixtures.zig`, `src/apprt/win32.zig`
**Touch list**: sole-handle claim, overlapped exact I/O, absolute deadlines,
peer validation, serialized server, client response mapping, re-election,
request refs/completion, cancellation and native fixtures
**Dependencies**: WIPC-2
**Effort**: Medium
**Parallel group**: B (with WIPC-5 after WIPC-4)

**Description**:

Implement the full transport below application state. It may post an immutable
pending request to an injected thread-message target, but it may not know or
touch `App`, Window, Surface, Config, COM, TSF, renderer, or terminal state.

**Implementation Steps**:

1. Implement the atomic first-instance claim with exactly one always-live,
   overlapped server handle and `nMaxInstances=1`.
2. Implement cancellable connect/read/write helpers covering synchronous,
   pending, connected-race, partial, cancellation-race, and peer-disconnect
   outcomes under one injected absolute deadline.
3. Implement client connection retries and bounded backoff; validate the server
   before writing, correlate one response, and expose whether request commit is
   still replay-safe or indeterminate.
4. Implement the sequential listener loop: reconnect on the same handle,
   validate before read, decode, post a ref-counted request, wait/result,
   respond, disconnect, and recover for the next client.
5. Implement `PendingRequest` phase/result/ref lifetime so queued timeout skips
   action, performing timeout retains storage, and completion is exactly once.
6. Implement stop signaling, `CancelIoEx` + completion drain, worker join, and
   test-visible queued-reference draining without closing/recreating between
   clients.
7. Add native, unique-name, no-HWND fixtures for concurrent claims, sequential
   clients, malformed/stalled/disconnected peers, partial I/O, action timeout,
   owner death, and cancellation at every state.

**Edge Cases**:

| Phase | Required result |
|---|---|
| `ConnectNamedPipe` returns `ERROR_PIPE_CONNECTED` | Treat as connected and validate |
| Cancel returns `ERROR_NOT_FOUND` | Retrieve completion; do not free early |
| Owner vanishes before complete request commit | Re-attempt atomic claim within same deadline |
| Response lost after performed action | Indeterminate failure; never replay |
| Malformed/stalled client | Bounded failure, same handle accepts next valid client |
| Sole handle unrecoverable | Listener fails closed; never silently rebind |
| Stop with posted UI ref | Worker exits; caller drains exact message/ref after join |

**Acceptance Criteria**:

- [ ] Concurrent claims yield exactly one primary and no observational
  check-then-create election gap.
- [ ] Pipe creation/open flags and access masks exactly match the security plan.
- [ ] All I/O is overlapped, exact, partial-safe, deadline-bound, cancellable,
  and drains completion before freeing state.
- [ ] The server reuses one handle for every sequential client and later valid
  clients survive every earlier adversarial case.
- [ ] Replay occurs only before full request commitment; no ambiguous failure
  can produce a second action or local-primary fallback.
- [ ] Pending request timeout/late completion/stop reaches one terminal result
  and zero references without UAF.
- [ ] Tests create no HWND, process, foreground change, input, or cursor motion.

**Verification**:

- `zig build test -Dtest-filter="Win32 IPC transport" --summary all`
- `zig build test -Dtest-filter="Win32 IPC election" --summary all`
- `zig build test -Dtest-filter="Win32 IPC lifetime" --summary all`
- `zig build --summary all`
- `zig fmt .`; `git diff --check`; process audit

**Rollback**: Revert the ticket commit; App still never claims or connects to
the transport.

---

## WIPC-4: Add Windows Configuration and Shared GTK/CLI Semantics

**Specs**: `core-flows.md` Flows 1 and 4; `tech-plan.md` §Configuration and
Identity Semantics, §Shared New-Window Interpretation
**Files**: `src/config/Config.zig`, `src/cli/new_window.zig`,
`src/apprt/gtk/build/info.zig`, `src/apprt/gtk/class/application.zig`
**Touch list**: windows-single-instance option/detect, class docs/validation,
`-e` forcing, home/inherit normalization, shared GTK parser consumption,
CLI support text/tests
**Dependencies**: WIPC-1
**Effort**: Medium
**Parallel group**: A (with WIPC-2)

**Description**:

Expose the project-conventional Windows option and make all producers/GTK
consumers use the shared semantics. Fix the existing `home`/`inherit` double-
directory behavior instead of preserving it as accidental parity.

**Implementation Steps**:

1. Add a shared `SingleInstance` tri-state type (with source alias as needed),
   `windows-single-instance=detect` default, and Windows/class documentation.
2. Resolve Win32 detect from only nonempty `TERM_PROGRAM` or `argv.len > 1`;
   leave the generic Windows `probableCliEnvironment()` return unchanged.
3. Make manual `-e` force both GTK and Windows single-instance false and add
   explicit true/false/detect/config-replay tests.
4. Normalize explicit `--working-directory=home|inherit` to one absolute
   producer path, mark it seen, and prove no default cwd is prepended.
5. Alias GTK's default application ID and class validation to the shared helper.
6. Replace GTK's local remote-argument loop with the shared pure parser and
   preserve existing DBus action/override behavior.
7. Update `+new-window` help/docs to include native Windows while retaining the
   GTK DBus-specific qualification.

**Edge Cases**:

| Launch | Detect result |
|---|---|
| No args, empty/absent TERM_PROGRAM | true |
| Any arg | false |
| Nonempty TERM_PROGRAM | false |
| Explicit true with args/TERM_PROGRAM | true |
| Explicit false with desktop-like launch | false |
| `-e` after explicit true | false for both platform fields |

**Acceptance Criteria**:

- [ ] Windows config parsing, defaults, detection, replay, and `-e` behavior are
  covered without changing shell/working-directory heuristics.
- [ ] `class` has one validation/default implementation and exact custom-class
  replacement semantics on both GTK and Windows.
- [ ] `home` and `inherit` emit exactly one absolute directory before IPC.
- [ ] GTK new-window command/cwd/title fixtures remain behaviorally identical,
  except the locked fix for `home`/`inherit`.
- [ ] Unknown config elements stay ignored and exact `-e` argv boundaries stay
  intact.
- [ ] Native and runtime-none builds compile with no GTK dependency leak.

**Verification**:

- `zig build test -Dtest-filter="windows-single-instance" --summary all`
- `zig build test -Dtest-filter="IPC new window overrides" --summary all`
- `zig build test -Dtest-filter="new-window" --summary all`
- `zig build --summary all`
- `zig build -Dapp-runtime=none --summary all`
- `zig fmt .`; `git diff --check`; process audit

**Rollback**: Revert the ticket commit; protocol/security modules remain inert.

---

## WIPC-5: Wire Exact UI Dispatch and First-Surface Overrides

**Specs**: `core-flows.md` Flow 6; `tech-plan.md` §Data Model and Ownership,
§Shared New-Window Interpretation
**Files**: `src/apprt/win32/App.zig`, `src/apprt/win32/Window.zig`,
`src/apprt/win32/Tab.zig`, `src/apprt/win32/Surface.zig`
**Touch list**: distinct IPC thread message, UI request handler, exact
completion, new-window override path, per-surface config mutation, title before
present, queued-ref drain tests
**Dependencies**: WIPC-1, WIPC-4
**Effort**: Medium
**Parallel group**: B (with WIPC-3)

**Description**:

Add the application-side action seam without enabling a listener. Route one
owned immutable request through the real UI message dispatch and canonical
Window/Tab/Surface construction path, while keeping transport ownership out of
frontend objects.

**Implementation Steps**:

1. Reserve a distinct `WM_APP` thread message and handle only exact posted
   `PendingRequest` identities.
2. Transition queued requests to performing, parse their owned action, call a
   canonical `newWindowWithOverrides`, publish one terminal status, signal, and
   release the UI reference under every success/error/shutdown path.
3. Keep existing `newWindow`/`Window.newTab` callers as no-override wrappers and
   add one first-surface override seam through Window -> Tab -> Surface.
4. Apply command/working-directory to the cloned surface config after
   inheritance and before `CoreSurface.init`; apply title override after
   surface init and before initial presentation.
5. Add drain logic for posted-but-unhandled requests after worker join and make
   late timed-out requests skip action.
6. Prove dispatch/state transitions and exact override values through fakes and
   uninitialized production structs; do not create an HWND or Window in tests.

**Edge Cases**:

| Case | Required result |
|---|---|
| Post fails | Worker-only failure; no UI ref leak |
| Timeout while queued | UI later skips action and releases ref |
| Timeout while performing | Action may finish once; allocation retained; no replay |
| Window/surface init error | `action_failed`, primary remains running |
| Explicit cwd with focused surface | Explicit IPC cwd wins |
| Empty title value | Existing clear/default title semantics |
| Shutdown with queued messages | Join then remove exact IPC messages and release refs |

**Acceptance Criteria**:

- [ ] Worker-facing callback/post boundary carries no live App/UI pointer or
  borrowed string.
- [ ] Only the UI thread interprets overrides or mutates application/window
  state.
- [ ] Every dispatch branch completes/signals/releases exactly once and late
  queued work cannot run after shutdown.
- [ ] Command argv, explicit cwd, and title reach the first surface exactly and
  at the required pre-init/pre-present seams.
- [ ] Existing local new-window/tab/split behavior remains unchanged through
  no-override wrappers.
- [ ] Tests create no HWND, Ghostty process, foreground change, input, or cursor
  movement.

**Verification**:

- `zig build test -Dtest-filter="Win32 IPC dispatch" --summary all`
- `zig build test -Dtest-filter="Win32 IPC overrides" --summary all`
- `zig build test -Dtest-filter="Win32 surface" --summary all`
- `zig build --summary all`
- `zig fmt .`; `git diff --check`; process audit

**Rollback**: Revert the ticket commit; transport remains test-only and no
startup role changes exist.

---

## WIPC-6: Enable Primary, Secondary, and Static Client Lifecycles

**Specs**: `epic-brief.md` Goals 1-8; `core-flows.md` Flows 1-4 and 7;
`tech-plan.md` §Architecture Overview, §Configuration and Identity Semantics,
§Diagnostics and Return Contract
**Files**: `src/apprt/win32/App.zig`, `src/apprt/win32/Ipc.zig`,
`src/apprt/win32/IpcTestFixtures.zig`, `src/cli/new_window.zig`
**Touch list**: App role/election, primary-only initialization, listener start,
secondary forwarding/no-op run, static performIpc, foreground hook, startup
errors, stop/join/drain ordering, end-to-end native tests
**Dependencies**: WIPC-2, WIPC-3, WIPC-5
**Effort**: Medium
**Parallel group**: —

**Description**:

Integrate every proven lower layer into the Win32 App lifecycle. This is the
only ticket that enables the canonical endpoint in production.

**Implementation Steps**:

1. After config load, construct the effective endpoint and classify App as
   nonunique, primary, or successful secondary before COM/TSF/accessibility or
   initial UI work.
2. For a primary, create the UI message queue, start/confirm the listener, then
   queue exactly one existing startup new-window action.
3. For an ordinary secondary, validate/grant best-effort foreground permission
   to only the server PID, send one null-arguments request, initialize no UI
   subsystems, and make `run()` return without class/window registration.
4. Keep nonunique launches entirely outside the canonical endpoint and retain
   today's local first-window behavior.
5. Implement static `performIpc` target validation, endpoint/client request,
   response mapping, exact diagnostics, true/false/error contract, and no-DBus-
   style auto-spawn when absent.
6. Stop accepting, cancel/join the listener, drain exact queued request refs,
   then destroy windows/config/accessibility/TSF/COM; cover every init errdefer.
7. Add no-HWND end-to-end tests for concurrent startup roles, ordinary
   forwarding, static requests, foreground-PID injection, failure mapping, and
   teardown.

**Edge Cases**:

| Case | Required result |
|---|---|
| Listener start fails after claim | Abort before first window; release endpoint |
| Owner dies before secondary commit | Bounded re-election may become primary |
| Owner mismatch/incompatible/ambiguous response | Startup error; never local fallback |
| Explicit `+new-window`, no server | Specific IPCFailed diagnostic/exit 1 |
| Quick-terminal valid request | `performIpc` false; existing unsupported output |
| Secondary terminate | Only config/identity resources deinit; no primary teardown assumptions |
| Last window closes with active client | Stop/cancel/join before window/config/COM destruction |

**Acceptance Criteria**:

- [ ] Eligible simultaneous launches produce one primary and one acknowledged
  window action per secondary, with no duplicate/local secondary window.
- [ ] Nonunique launches neither claim nor connect to the canonical endpoint.
- [ ] A secondary registers no window class and initializes no accessibility,
  TSF, COM UI apartment, listener, or local surface.
- [ ] Static `+new-window` returns success only after performed UI completion;
  all failure/status mappings and diagnostics are exact.
- [ ] Foreground permission is best-effort and receives only the validated PID;
  tests use an injected fake and never touch live foreground state.
- [ ] Every startup failure and normal shutdown leaves zero server/client/
  thread/request/handle/process state.
- [ ] Launcher wait/detach behavior is unchanged and accurately documented.

**Verification**:

- `zig build test -Dtest-filter="Win32 single instance" --summary all`
- `zig build test -Dtest-filter="Win32 IPC end to end" --summary all`
- `zig build test -Dtest-filter="Win32 IPC lifetime" --summary all`
- `zig build --summary all`
- `zig build -Dapp-runtime=none --summary all`
- `zig fmt .`; `git diff --check`; process audit

**Rollback**: Revert the ticket commit to disable production endpoint usage;
lower-level modules remain isolated and testable.

---

## WIPC-7: Complete Adversarial Native Parity Gates

**Specs**: all locked Windows single-instance IPC specs;
`tech-plan.md` §Testing Strategy, §Risk Register and Stop Conditions
**Files**: `PARITY.md`, `docs/specs/windows-single-instance-ipc/*.md`, and only
implementation fixes required by failed locked gates
**Touch list**: adversarial native matrix, full regression suites, docs/status,
parity checkbox, final process/diff audits
**Dependencies**: WIPC-6
**Effort**: Medium
**Parallel group**: —

**Description**:

Freeze the full deterministic evidence, repair any defect within the locked
design, mark the specs implemented/verified, and check only the named-pipe
single-instance parity item.

**Implementation Steps**:

1. Run every focused protocol/parser/security/transport/election/dispatch/
   lifecycle filter with `--summary all` and record exact step/test totals.
2. Add a table-driven final matrix covering malformed byte boundaries, partial
   I/O, every cancellation phase, identity mismatch, concurrent election,
   owner death, ambiguous response, sequential recovery, and shutdown.
3. Run formatter, native/runtime-none builds, and complete native/runtime-none
   test suites; fix only defects within this epic.
4. Audit diff for generic pipe rights, close/recreate gaps, raw layout writes,
   command logging, C shims, helper executables, UI automation, debug shortcuts,
   null native resources, or unrelated user changes.
5. Audit processes after every gate group and before commit; leave no Zig,
   Ghostty, or test process.
6. Check only `PARITY.md` named-pipe single-instance IPC and update all artifact
   status headers/journal with exact evidence.

**Acceptance Criteria**:

- [ ] Complete adversarial matrix passes and proves recovery of the same server
  handle after every recoverable malformed/stalled/disconnected client.
- [ ] Native and compatibility builds pass with exact `--summary all` totals.
- [ ] Complete native and compatibility suites report zero failures with exact
  passed/skipped totals.
- [ ] `zig fmt .` leaves no change and `git diff --check` is clean.
- [ ] No test launches Ghostty, creates a visible HWND, changes foreground,
  injects input, moves the cursor, or interferes with unrelated desktop state.
- [ ] Final process audit is empty.
- [ ] Only named-pipe single-instance IPC is newly checked in `PARITY.md`; quick
  terminal and all unrelated parity items remain unchanged.
- [ ] Spec headers say implemented and verified with the completion date and
  ticket checklists contain exact evidence.

**Verification**:

- Every focused command listed in `tech-plan.md` with `--summary all`
- `zig fmt .`
- `zig build --summary all`
- `zig build -Dapp-runtime=none --summary all`
- `zig build test --summary all`
- `zig build test -Dapp-runtime=none --summary all`
- `git diff --check`; `git status --short`; exact process audit

**Rollback**: Revert only the final parity/spec commit if evidence was recorded
incorrectly; implementation commits remain independently revertible.
