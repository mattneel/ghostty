<!-- status: locked (2026-07-13) -->
# Technical Plan: Secure Windows Single-Instance IPC

## Architecture Overview

The native Windows runtime will use one authenticated, byte-mode named pipe per
effective instance identity. Configuration loading happens before election.
An eligible process atomically creates the sole pipe handle with
`FILE_FLAG_FIRST_PIPE_INSTANCE`; the winner becomes the UI primary, while a
loser validates the kernel-reported owner and sends one acknowledged request.
The pipe handle remains open for the primary's entire lifetime and is reused
serially with `DisconnectNamedPipe`/`ConnectNamedPipe`.

Static `+new-window` calls remain usable before `CoreApp` or the runtime exists.
They compute the default or explicit target identity, connect as a client, send
an explicitly encoded request, and map the server's terminal response to the
existing `performIpc` contract. The worker thread owns transport and immutable
request data only. It posts a ref-counted request address to the existing
Win32 UI thread, where the canonical window/surface construction path applies
the parsed overrides and completes the request.

```mermaid
graph LR
    Config[Config load and eligibility]
    Identity[Token + effective ID]
    Claim[Atomic sole pipe claim]
    Client[Bounded authenticated client]
    Server[Serialized listener worker]
    Pending[Ref-counted immutable request]
    UI[Win32 UI message queue]
    Window[Canonical Window / Surface init]

    Config --> Identity
    Identity --> Claim
    Claim -->|won| Server
    Claim -->|owned| Client
    Client --> Server
    Server --> Pending
    Pending --> UI
    UI --> Window
    Window --> Pending
    Pending --> Server
    Server --> Client
```

## Evidence and Project-Native Patterns

- `src/main_ghostty.zig:64-71` executes static CLI actions before constructing
  `CoreApp` or `apprt.App`; the Windows client cannot require runtime state.
- `src/main_windows_launcher.zig:40-59` intentionally detaches an ordinary GUI
  launch but waits for `+` actions and propagates their output/status. Ordinary
  forwarding failures therefore use the existing GUI startup error path, while
  explicit `+new-window` can reliably return exit code 1.
- `src/apprt/win32/App.zig:54-107` currently initializes COM/accessibility/TSF
  and queues a first window unconditionally. Election must occur after config
  load but before those primary-only resources and before the startup mailbox
  action.
- `src/apprt/win32/App.zig:184-218` owns the UI message loop and
  `PostThreadMessageW` dispatch boundary already used by close requests. IPC
  adds one distinct `WM_APP` message without creating a hidden window.
- `src/apprt/win32/App.zig:693-705` is the canonical first-window construction
  and presentation path. IPC reuses it and does not build a parallel frontend.
- `src/apprt/win32/Surface.zig:217-227` clones the finalized application config
  immediately before `CoreSurface.init`; command and working-directory
  overrides must be applied at this seam.
- `src/apprt/win32/Surface.zig:574-576` is the canonical frontend title
  override seam and is applied before presenting the new IPC window.
- `src/apprt/gtk/class/application.zig:325-335` defines established identity
  behavior: a valid custom `class` exactly replaces the build default; otherwise
  Debug/ReleaseSafe use `com.mitchellh.ghostty-debug` and release modes use
  `com.mitchellh.ghostty`.
- `src/apprt/gtk/class/application.zig:1698-1808` currently interprets remote
  new-window arguments. That interpretation becomes a shared pure helper so
  Windows and GTK cannot drift.
- `src/cli/new_window.zig:196-215` already sends an absolute caller working
  directory and exact argv elements. Its `home`/`inherit` branches need to be
  normalized instead of being misclassified as no explicit directory.
- `src/apprt/ipc.zig` already defines the stable target/action contract,
  including null versus nonempty `new_window.arguments`; the wire format is an
  internal serialization of that contract, never its native Zig or C layout.
- `src/os/windows/c.zig` is the authoritative Windows SDK import. Security and
  pipe APIs are compile-probed there, and `advapi32` joins the existing native
  system libraries in `src/build/SharedDeps.zig`; no C shim is introduced.

## Locked Design Decisions

| Concern | Decision | Reason |
|---|---|---|
| Transport | One local byte-mode named pipe | Native, cancellable, securable, and available before the UI runtime |
| Endpoint path | `\\.\pipe\ghostty-ipc-<64 lowercase hex SHA-256>` | Flat desktop pipe namespace; opaque hash prevents path injection and case-insensitive name collisions |
| Protocol version | Stable endpoint namespace; version only in every frame | An incompatible upgrade must report incompatibility, not create two "single" primaries |
| Server instances | Exactly one permanently live handle, `nMaxInstances=1` | Avoids `FILE_CREATE_PIPE_INSTANCE` rights and removes the close/recreate squatting gap |
| Concurrency | One serialized client transaction | Small implementation surface; all phases are bounded so a peer cannot block forever |
| Authentication | Protected logon-SID DACL + exact bilateral token validation | A predictable name and successful open do not authenticate either peer |
| Unsupported tokens | Restricted and AppContainer tokens fail closed | Their two-pass access policy needs a separately designed identity/ACL contract |
| Election failure | Retry only before a request can have been performed; otherwise fail closed | Prevents duplicate windows and split-brain fallback |
| UI dispatch | Ref-counted request posted to the UI thread | Worker never touches live application/window state; timeout and teardown cannot free queued storage |
| New-window parsing | Shared pure parser over exact argv elements | Preserves boundaries and keeps GTK/Windows behavior aligned |
| Acknowledgement | Respond after the UI action terminates | Stronger than current GTK fire-and-forget behavior and required for reliable Windows CLI status |
| Foreground | Best-effort grant only to the validated server PID | Request success does not depend on Windows foreground policy |
| Quick terminal | Encode the existing action but return `unsupported` | Keeps the protocol extensible without pretending quick-terminal parity exists |

## Security and Trust Model

### Process security identity

`IpcSecurity.SecurityIdentity` owns copies of all variable-length token data and
records:

```text
user_sid
logon_sid
integrity_sid
session_id
elevation_type
is_elevated
ui_access
is_restricted
is_app_container
```

The current-process value is queried with `TOKEN_QUERY`. `TokenLogonSid` is
preferred, with the unique `SE_GROUP_LOGON_ID` token group as a checked
fallback. SIDs are copied before token-information buffers are freed and are
compared with `EqualSid`, never usernames or display strings. Restricted or
AppContainer identities are rejected before claim/connect.

The effective instance ID is a valid explicit custom class exactly, otherwise
the compile-time default application ID. It is not augmented with a build
suffix after a custom class is chosen. `Target.detect` always uses the
compile-time default and never loads user configuration; an explicit target
must pass the same GApplication/DBus application-ID grammar used by GTK.

The endpoint digest is SHA-256 over a stable namespace tag and canonical
length-prefixed binary fields: user SID, logon SID, integrity SID, session ID,
elevation fields, UIAccess, and effective instance ID. The protocol version is
not part of the digest. The digest is collision/path hygiene, not a credential.

### Security descriptor

The server creates a self-relative or absolute descriptor with:

- Owner: current `TokenUser` SID.
- Protected, non-inheriting DACL.
- Current logon SID allow ACE with exactly
  `FILE_READ_DATA | FILE_WRITE_DATA | SYNCHRONIZE` (`0x00100003`).
- `OWNER RIGHTS` (`S-1-3-4`) allow ACE with `READ_CONTROL` only, suppressing
  the owner's otherwise implicit `WRITE_DAC` grant.
- No account-SID, Everyone, Administrators, Creator Owner, generic, all-access,
  or null-DACL entry.
- Mandatory-label SACL at the exact current integrity SID with
  `SYSTEM_MANDATORY_LABEL_NO_READ_UP | SYSTEM_MANDATORY_LABEL_NO_WRITE_UP`.
- `SECURITY_ATTRIBUTES.bInheritHandle = FALSE`.

Neither the DACL nor the client open request may contain `GENERIC_WRITE`,
`FILE_GENERIC_WRITE`, or bit `0x4`: `FILE_APPEND_DATA` aliases
`FILE_CREATE_PIPE_INSTANCE` for named pipes.

The server handle uses:

```text
PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE
PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS
nMaxInstances = 1
```

The client asks for only `0x00100003` and adds:

```text
FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT |
SECURITY_IDENTIFICATION | SECURITY_EFFECTIVE_ONLY
```

### Bilateral peer validation

Before reading a request, the server obtains the kernel-reported client PID and
session, queries that process token, then calls `ImpersonateNamedPipeClient`,
queries the identification token, and unconditionally calls `RevertToSelf`.
Both observations must exactly match the primary identity.

Before writing a request, the client obtains the kernel-reported server PID and
session, opens it with `PROCESS_QUERY_LIMITED_INFORMATION`, queries its token,
and requires exact equality. PID values from the wire are never accepted. Only
after validation may an ordinary secondary call an injected/default
`AllowSetForegroundWindow(validated_server_pid)` hook.

Exact equality covers user/logon/integrity SIDs, session, elevation state and
type, UIAccess, and supported restriction state. Name squatting by a different
identity produces an endpoint-conflict diagnostic and no request or fallback
window. A malicious process with the exact same validated token identity is an
accepted same-trust-boundary denial/spoofing risk; eliminating it requires a
separate random protected rendezvous/authentication design.

The design follows Microsoft's primary documentation for
[named-pipe security](https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-security-and-access-rights),
[CreateNamedPipeW](https://learn.microsoft.com/en-us/windows/win32/api/namedpipeapi/nf-namedpipeapi-createnamedpipew),
[token information](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ne-winnt-token_information_class),
[named-pipe impersonation](https://learn.microsoft.com/en-us/windows/win32/ipc/impersonating-a-named-pipe-client),
[mandatory integrity control](https://learn.microsoft.com/en-us/windows/win32/secauthz/mandatory-integrity-control),
and [CancelIoEx](https://learn.microsoft.com/en-us/windows/win32/api/ioapiset/nf-ioapiset-cancelioex).

## Protocol V1

Every integer is unsigned little-endian. Encoding and decoding append/read
individual fields; no packed/extern/native struct is copied to the pipe. The
32-byte envelope, magic, version, header-size, payload-size, and request-ID
locations are the stable framing prefix across protocol revisions. This lets a
server inspect a nonzero request ID and return a correlated `incompatible`
response without parsing an unknown version's action or payload.

### Request header: 32 bytes

| Offset | Size | Field | V1 rule |
|---:|---:|---|---|
| 0 | 8 | magic | ASCII `GHOSTIPC` |
| 8 | 2 | version | `1` |
| 10 | 2 | header size | `32` |
| 12 | 2 | action | `1=new_window`, `2=toggle_quick_terminal` |
| 14 | 2 | flags | zero |
| 16 | 4 | payload size | at most 262,144 minus header |
| 20 | 8 | request ID | nonzero, client-generated |
| 28 | 4 | reserved | zero |

### Response header: 32 bytes

| Offset | Size | Field | V1 rule |
|---:|---:|---|---|
| 0 | 8 | magic | ASCII `GHOSTIPR` |
| 8 | 2 | version | `1` |
| 10 | 2 | header size | `32` |
| 12 | 2 | status | terminal status below |
| 14 | 2 | flags | zero |
| 16 | 4 | payload size | zero in V1 |
| 20 | 8 | request ID | exact request correlation |
| 28 | 4 | reserved | zero |

V1 statuses are explicitly `1=performed`, `2=unsupported`,
`3=invalid_request`, `4=incompatible`, `5=shutting_down`,
`6=action_failed`, and `7=timed_out`; zero and all other values are invalid.
Only `performed` maps to `true`; only `unsupported` maps to `false`. Every
other status emits a specific diagnostic and returns `error.IPCFailed`.

### `new_window` payload

The first `u32` is an argument count. `0xFFFFFFFF` represents null command
arguments. Zero is invalid because the public contract forbids a non-null empty
list. Counts `1...4096` are followed by that many `u32 byte_length + bytes`
entries. Individual arguments may be empty, but may not exceed 131,072 bytes,
contain NUL, or be invalid UTF-8. The complete frame may not exceed 262,144
bytes. Unused bytes inside the declared payload, arithmetic overflow,
truncation, unknown fields, and allocation-limit failure are rejected. Because
the pipe is byte-mode, bytes a peer sends after one complete declared frame are
not race-free "trailing" data; the server handles exactly one request and
disconnects the client, discarding any such bytes so they cannot become a later
request.

`toggle_quick_terminal` has a zero-length payload and receives `unsupported`
until that feature is implemented. Unknown action tags receive
`invalid_request`. A mismatched version receives `incompatible` without
attempting to parse that version's payload.

Request IDs provide response correlation only. They are generated from the
project's cryptographic random source with zero retried, injectable in tests,
and are never treated as authentication or replay protection.

## Data Model and Ownership

```text
IpcProtocol.OwnedRequest
  alloc
  request_id: u64
  action: union { new_window: ?[][:0]u8, toggle_quick_terminal }

IpcSecurity.SecurityIdentity
  owned SID bytes + scalar token fields

IpcSecurity.Endpoint
  security_identity
  effective_id: owned UTF-8
  pipe_name: owned UTF-16Z
  security_descriptor/ACL storage

Ipc.PendingRequest
  ref_count: atomic usize
  mutex
  phase: queued | performing | terminal
  result: optional protocol status
  completion_event: manual-reset HANDLE
  owned_request

Ipc.Server
  sole pipe HANDLE
  stop_event HANDLE
  thread: optional std.Thread
  UI thread ID
  listener state: claimed | running | stopping | stopped | failed

App.role
  nonunique
  primary: Ipc.Server
  secondary
```

The listener creates `PendingRequest` with one worker reference and takes a
second reference before a successful `PostThreadMessageW`. The UI handler uses
only the posted object, transitions `queued -> performing` under its mutex,
performs the action synchronously, completes it exactly once, signals the
event, and releases the UI reference. If a transaction times out while still
queued, the worker marks it terminal and the later UI handler skips the action.
If timeout occurs after `performing`, the client receives an indeterminate
timeout but the allocation remains alive until the UI returns; the client never
replays it.

On shutdown, the UI thread first marks IPC stopping and signals the server.
The worker cancels/drains pending overlapped operations, completes transport
waits, and exits without dereferencing `App`. The UI thread joins it, then
removes every still-queued IPC message and releases its UI reference before
destroying Window, Config, accessibility, TSF, or COM state. No worker may hold
a `Window`, `Surface`, `Tab`, `Config`, Core object, COM pointer, or borrowed
argv slice.

## Transport State Machines

### Atomic claim and client recovery

1. Construct and secure the endpoint from the current identity.
2. Call `CreateNamedPipeW` once with first-instance semantics.
3. Success returns a claimed, not-yet-threaded primary server.
4. `ERROR_ACCESS_DENIED`/existing-name state enters client connection; it does
   not establish that the owner is legitimate.
5. Connect and validate the server within the same absolute client deadline.
6. If the owner disappears before the complete request is committed, retry the
   atomic claim with bounded 25-200 ms backoff.
7. Once the complete request may have been accepted/performed, any disconnect,
   timeout, or malformed response is terminal and never triggers replay,
   re-election, or a local window.
8. Identity mismatch, incompatible protocol, or persistent endpoint conflict
   fails closed immediately.

### Server transaction

```text
connect on permanent handle
  -> validate peer before reading
  -> read exact header with overlapped I/O
  -> validate header and bounded payload length
  -> read exact payload
  -> decode immutable request
  -> post/wait for UI result (or resolve unsupported)
  -> write exact correlated response
  -> DisconnectNamedPipe
  -> reconnect on the same handle
```

Synchronous completion, `ERROR_IO_PENDING`, and the valid
`ERROR_PIPE_CONNECTED` connect race are distinct success paths. Every timeout
or stop calls `CancelIoEx(handle, &overlapped)` and drains completion with
`GetOverlappedResultEx` before freeing the event, `OVERLAPPED`, or buffer.
`ERROR_NOT_FOUND` after cancellation is treated as a completion race and its
result is retrieved. `WaitNamedPipeW` is a bounded hint only; `CreateFileW` is
retried within the same deadline. The code never uses `NMPWAIT_WAIT_FOREVER`
or `FlushFileBuffers`.

The default absolute client transaction deadline is 10 seconds. Server-side
accepted-client work uses the same 10-second budget from acceptance through
response; idle accept is checked against the stop event in bounded 250 ms
slices. Time and wait functions are injectable so timeout, owner-death, and
backoff tests complete deterministically without sleeping for production
intervals.

## Configuration and Identity Semantics

Add `windows-single-instance = true|false|detect`, default `detect`, using a
shared `SingleInstance` enum while retaining `GtkSingleInstance` as a source
alias if needed. Keep the GTK key unchanged.

Win32 detect resolves true only when `TERM_PROGRAM` is absent/empty and
`std.os.argv.len == 1`. Any argument or nonempty `TERM_PROGRAM` resolves false.
Explicit true/false overrides the heuristic. This uses a dedicated helper and
does not change `probableCliEnvironment()`, whose Windows behavior also controls
shell and working-directory defaults. Manual `-e` parsing forces both GTK and
Windows single-instance fields false.

The `class` documentation is broadened to GTK and native Windows. A valid class
is the exact effective ID. An invalid configured class logs a warning and falls
back to the build default. An invalid explicit `+new-window --class` prints a
diagnostic and returns `IPCFailed`. The live endpoint is not rebound on config
reload.

After config load:

- resolved false -> role `nonunique`, no shared endpoint, normal local UI;
- resolved true + claim won -> role `primary`, start listener before queuing
  one ordinary initial window;
- resolved true + matching owner -> send a null-arguments new-window request,
  role `secondary`, and return from `run()` without COM/TSF/accessibility,
  class registration, listener, or local window.

An explicit-true ordinary launch still forwards only a plain window and ignores
that secondary process's config overrides, matching GTK activation semantics.
The Windows `initial-window` option remains out of scope because it is currently
documented as Linux/macOS-only.

## Shared New-Window Interpretation

`apprt.ipc.parseNewWindowArguments` becomes the sole pure interpretation of a
non-null argv list for GTK and Win32:

- after `-e`, every remaining element is one direct command argument;
- `--command=` uses `Config.Command.parseCLI`;
- last recognized `--working-directory=` and `--title=` values win;
- unknown configuration elements are ignored;
- empty direct arguments, Unicode, quotes, backslashes, and path spaces remain
  opaque elements and are never joined/split by the transport;
- a bare terminal `-e` is an invalid request rather than silently reverting to
  configured shell behavior.

The `+new-window` producer resolves `--working-directory=inherit` to its own
absolute current directory and `home` to its own absolute home directory,
marks either as explicitly supplied, and therefore does not prepend a second
working-directory element. This fixes the existing GTK last-value bug rather
than copying it into Windows.

Win32 clones the application config through `apprt.surface.newConfig`, then
clones the parsed command and explicit path into that per-surface arena before
`CoreSurface.init`. The explicit IPC directory wins over focused-surface
inheritance. After initialization, title is applied through
`Surface.setTitleOverride` before `Window.present`. Ordinary/null requests use
the existing defaults. GTK consumes the same parsed override value through its
existing `Action.newWindow` path.

## Diagnostics and Return Contract

`App.performIpc` writes one concise specific stderr line for invalid target,
unavailable instance, endpoint identity conflict, access denial, timeout,
incompatible/malformed protocol, shutdown, or action failure, then returns
`error.IPCFailed`. A correlated `performed` response returns true and
`unsupported` returns false so existing CLI unsupported wording remains valid.

For ordinary launches, a successful secondary returns without UI. Failure is
an `App.init` error handled by the existing GUI-process startup logger/message
box; the already-detached console launcher cannot propagate that later status.
Adding a launcher/GUI startup handshake is explicitly not hidden inside this
epic.

Production logs contain endpoint state and Windows error/status names, but
never raw command arguments, titles, working directories, SID text, security
descriptor bytes, or payload contents.

## File Changes

### New files

- `src/apprt/instance_id.zig` — dependency-light default/effective application
  ID and GApplication/DBus grammar validation shared by runtime and GTK build
  tooling without importing Config or transport code.
- `src/apprt/win32/IpcProtocol.zig` — explicit V1 codec, limits, owned request,
  response mapping, and complete-frame golden/boundary tests.
- `src/apprt/win32/IpcSecurity.zig` — token identity, effective endpoint name,
  protected descriptor, peer validation, and native ACL/token tests.
- `src/apprt/win32/Ipc.zig` — atomic claim, cancellable client/server transport,
  ref-counted UI request, listener lifetime, and native pipe tests.
- `src/apprt/win32/IpcTestFixtures.zig` — test-only unique endpoint IDs,
  bounded no-HWND dispatch pump, fake clock/hooks, and handle/process audits.
- `docs/specs/windows-single-instance-ipc/*` — locked planning, tickets, and
  verification journal.

### Modified files

- `src/apprt/ipc.zig` — parsed new-window override model/parser/tests and the
  existing target/action contract.
- `src/apprt/gtk/build/info.zig` — alias the shared build-default identity.
- `src/apprt/gtk/class/application.zig` — consume shared identity validation and
  new-window parser without changing GTK activation transport.
- `src/cli/new_window.zig` — normalize `home`/`inherit`, document Windows
  support, and retain exact argv boundaries.
- `src/config/Config.zig` — Windows option/docs/detect finalization and `-e`
  override; preserve existing GTK compatibility key.
- `src/apprt/win32/App.zig` — role/election lifecycle, IPC message dispatch,
  UI action completion, static client, and stop/join/drain ordering.
- `src/apprt/win32/Window.zig`, `Tab.zig`, `Surface.zig` — pass one first-surface
  override through canonical construction and apply it before core init/present.
- `src/apprt/win32.zig` — native module/test exports.
- `src/os/windows/c.zig` — centralized pipe/token/security compile probes.
- `src/build/SharedDeps.zig` — link `advapi32` for the native runtime.
- `PARITY.md` — check only named-pipe single-instance IPC after final gates.

Runtime-none imports only shared pure parser/identity code. It does not import
Win32 transport or link Windows libraries.

## Testing Strategy

### Pure protocol and parsing

- Golden exact request/response bytes and endian-independent round trips.
- Null versus nonempty arguments; empty elements; Unicode; quotes;
  backslashes; `Program Files`; `-e`; last-option-wins.
- Every header/payload byte boundary truncated; trailing bytes; invalid
  UTF-8/NUL; count/length overflow; exact maximums and maximum+1.
- Allocation-failure sweeps leave no partial owned request.
- Shared GTK/Win32 parser fixtures return identical overrides.
- `home`/`inherit` producer normalization emits exactly one absolute directory.

### Native security and transport (no GUI)

- Query/copy/compare current supported token identity and generate deterministic
  distinct names for every changed identity component/effective ID.
- Inspect the actual pipe DACL/SACL/owner: protected, exact two allow ACEs,
  exact mandatory label, no generic/instance-creation right, noninheriting.
- Same-identity bilateral validation succeeds; injected PID/session/token,
  restricted, AppContainer, integrity, logon, elevation, and UIAccess mismatches
  fail before payload transmission.
- Atomic concurrent claims produce exactly one primary; owner death before
  request commit permits one re-election; mismatch/ambiguous commit never does.
- The same sole server handle accepts multiple sequential valid clients after
  malformed, partial, stalled, disconnected, and action-failed clients.
- Exact transport helpers survive one-byte and other partial reads/writes in
  both synchronous and overlapped-completion paths.
- Stop cancels connect/read/write/UI wait, joins the worker, drains completion,
  and reaches zero handles/request refs.

### UI integration without HWNDs

- A test-only thread message queue receives exact pending-request addresses;
  no HWND, `ShowWindow`, focus API, cursor API, or input injection is used.
- Queue/post failure, queued timeout, performing timeout, late completion,
  response disconnect, stop/join/drain, and exactly-once completion are proven.
- A production-equivalent fake new-window callback proves exact command/cwd/
  title values and one action per request without constructing Ghostty UI.
- Primary/nonunique/secondary role tests prove only the first two can enter
  primary runtime setup and only primary/nonunique queue local work.
- Foreground grant is an injected fake asserting only the validated PID; native
  tests never call `AllowSetForegroundWindow` against the user's desktop.

### Required commands

```text
zig build test -Dtest-filter="IPC new window overrides" --summary all
zig build test -Dtest-filter="Win32 IPC protocol" --summary all
zig build test -Dtest-filter="Win32 IPC security" --summary all
zig build test -Dtest-filter="Win32 IPC transport" --summary all
zig build test -Dtest-filter="Win32 IPC dispatch" --summary all
zig build test -Dtest-filter="Win32 single instance" --summary all
zig build --summary all
zig build -Dapp-runtime=none --summary all
zig build test --summary all
zig build test -Dapp-runtime=none --summary all
zig fmt .
git diff --check
```

Every command is run directly and reported from `--summary all`. Before each
commit/final report, audit `zig.exe`, `anyzig.exe`, `ghostty.exe`, and
`ghostty-test.exe`; automated tests must leave none behind.

## Milestones and Rollback Boundaries

1. Shared semantics and V1 codec, not production-wired.
2. Security identity/descriptor with native inspection, not production-wired.
3. Cancellable client/server and election with no UI state.
4. Shared configuration/new-window override plumbing.
5. Win32 role, UI dispatch, and full startup/shutdown integration.
6. Adversarial native matrix, complete gates, docs/parity completion.

Each milestone is one reviewable commit and can be reverted without data
migration or persistent state. No endpoint is enabled in production until the
security, transport, and lifecycle milestones are present together.

## Risk Register and Stop Conditions

| Risk | Mitigation / stop condition |
|---|---|
| Predictable-name squatting | First-instance atomicity plus bilateral token validation; mismatched owner fails closed. Exact same-token malicious squatting is documented trust-boundary risk. |
| Privilege crossing | Exact logon/user/integrity/elevation/UIAccess validation, protected DACL, mandatory label. Stop if any mismatched token reaches decode or dispatch. |
| Duplicate window after timeout | Request-commit boundary and no replay after ambiguity. Stop if any branch can both forward and fall back locally. |
| Queued request UAF/leak | Two-reference posted-request contract plus stop/join/drain. Stop if listener can outlive App or a queued ref survives teardown. |
| One-client head-of-line blocking | Single absolute deadline, overlapped cancellation, permanent handle recovery. Stop if malformed/stalled client prevents a later valid client. |
| Upgrade incompatibility | Stable endpoint plus explicit frame version/status. Never put protocol version in the endpoint identity. |
| Custom-class behavior drift | Shared effective-ID helper; explicit class replaces build default exactly. |
| GTK behavior regression | Shared parser golden tests and GTK targeted tests; transport remains DBus. |
| User desktop interference | No production executable launch in tests; no HWND/focus/input/cursor automation; foreground is injected. |
| Ordinary launcher status gap | Use existing GUI startup error path; do not claim console propagation without a separate handshake epic. |

Red-team completion requires malformed input at every boundary, owner death at
every election/request phase, cancellation at every overlapped phase, and late
UI completion after timeout/shutdown. Any lower-integrity, different-logon, or
mismatched-token command dispatch; any second primary for one effective
identity; any permanent pipe-handle replacement between clients; or any UI
access from the listener is a release-blocking design failure.
