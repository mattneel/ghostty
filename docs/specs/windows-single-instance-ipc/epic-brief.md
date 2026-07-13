<!-- status: locked (2026-07-13) -->
<!-- epic-slug: windows-single-instance-ipc -->
# Epic Brief: Secure Windows Single-Instance IPC

## Problem

Ghostty's native Windows runtime always starts a separate GUI process and its
static `performIpc` entry point always reports failure. As a result,
`ghostty +new-window` cannot ask an existing Windows instance to create a
window, an ordinary second desktop launch does not join the existing instance,
and Windows does not match the single-instance behavior users receive from the
GTK application runtime.

This is not only a missing transport. A forwarded new-window request can carry
a command, working directory, and title, so accepting it across the wrong user
or privilege boundary could execute code with authority the caller does not
have. Simultaneous launches, stalled clients, process shutdown, quoted paths,
and elevated versus non-elevated instances all have to be correct before the
feature can be called parity.

## Who Is Affected

- Windows users who launch Ghostty repeatedly from Start, Explorer, shortcuts,
  `cmd`, PowerShell, or another terminal.
- Scripts and users invoking `ghostty +new-window`, including commands and
  working directories containing spaces, Unicode, or empty arguments.
- Developers running debug and release builds side by side under the default
  identity or using a custom application class to select an exact shared
  identity.
- Administrators who sometimes run Ghostty elevated and must not expose that
  process to commands from an ordinary desktop process.

## Actors

| Actor | Responsibility |
|---|---|
| Primary Ghostty instance | Owns the instance endpoint and performs accepted requests on its UI thread |
| Secondary ordinary launch | Either becomes primary or forwards exactly one initial-window request and exits |
| Static IPC client | Sends an explicit `+` action and waits for the performed result |
| Windows user/session | Defines the account and interactive logon boundary for an instance |
| Elevated or restricted process | Remains isolated from a caller at a different integrity level |

## Goals

1. Make an ordinary eligible second Windows launch create exactly one window
   in the existing matching instance and then exit without constructing its
   own UI.
2. Make `ghostty +new-window` synchronously forward the exact parsed request to
   the matching instance and report success only after that UI action finishes.
3. Preserve argument boundaries, null versus populated command state, absolute
   working directory, optional title, Unicode, quotes, and paths such as
   `C:\Program Files\...` without rebuilding or whitespace-splitting a command
   string.
4. Isolate endpoints by interactive logon, process security identity, and the
   effective instance identity: a valid custom class exactly, otherwise the
   build-specific default application ID.
5. Reject malformed, incompatible, oversized, unauthorized, remote, stalled,
   or shutdown-time requests within a bounded interval and leave the next
   request usable.
6. Keep all application/window mutation on the Win32 UI thread and finish IPC
   shutdown before any referenced application state is destroyed.
7. Match existing project configuration conventions while leaving Linux,
   macOS, embedded, and runtime-none behavior unchanged.
8. Prove startup arbitration, transport, parsing, dispatch, failure, and
   teardown with deterministic tests that create no Ghostty window, steal no
   focus, inject no input, and do not require an idle desktop.

## Success Criteria

- Concurrent eligible starts deterministically elect one primary and forward
  one acknowledged initial-window request for every secondary, with no lost or
  duplicate request.
- A static `+new-window` client returns true only after the primary completes
  the requested action; valid unsupported actions return false; transport,
  protocol, authorization, timeout, and action failures are distinguishable.
- Matching logon, token, and effective instance identities can communicate;
  unequal security identities or effective IDs cannot collide or cross-route.
  Debug and release defaults remain distinct, while the same explicit custom
  class intentionally names the same instance across build modes.
- Requests are bounded and versioned, reject every malformed length/tag/text
  case, survive partial I/O and disconnects, and never reinterpret serialized
  bytes as native Zig layout.
- Shutdown cancels blocked connection/I/O/action waits, joins the listener, and
  releases every handle and request without dispatching into deinitialized UI
  ownership.
- Existing launcher wait/detach, stdout/stderr, exit-code, and Ctrl+C behavior
  remains intact.
- Focused IPC filters, native and compatibility builds, complete native and
  compatibility test suites, formatting, diff, status, and process audits pass.
- Only the named-pipe single-instance item is checked in `PARITY.md`; quick
  terminal and other Windows platform items remain unchecked.

## Non-Goals

- Implementing the quick-terminal window, global hotkey, positioning, or
  autohide policy. The protocol may reserve its existing generic IPC action,
  but Windows continues to report it unsupported until that parity epic.
- Cross-machine, network, service, cross-user, cross-logon, or cross-integrity
  control of a Ghostty instance.
- A public or permanently stable third-party IPC API. Compatibility is required
  between matching Ghostty clients and servers only.
- Replacing the existing console launcher, shell command parser, process-tree
  cleanup, terminal protocol, or renderer architecture.
- Forcing foreground activation when Windows denies it, or testing foreground
  transfer by manipulating the user's live desktop.
- Making configuration reload rebind the identity of an already running
  process.

## Constraints

- Implementation stays in project-native Zig and the centralized Windows SDK
  bindings; no C shim, helper executable, hidden fake control, null resource,
  or external IPC dependency is introduced.
- The instance boundary is established before the first window is queued.
- Client/server waits and message sizes are finite even when the peer is buggy
  or malicious within the same account boundary.
- A worker may own transport state but may not read or mutate live Window,
  Surface, Tab, configuration, COM, TSF, renderer, or terminal state.
- Runtime-none continues to compile and test without pulling the Win32 app
  transport into the compatibility runtime.
- Automated verification must remain safe while the user actively operates the
  same machine.

## Definitions

- **Effective instance identity**: a valid configured application class exactly,
  otherwise the compile-time default application ID. Debug/safe and release
  defaults differ; an explicit custom class replaces that default.
- **Primary**: the process that atomically owns the endpoint and runs the UI.
- **Secondary**: an eligible ordinary GUI launch that forwards its requested
  initial window to the primary and exits.
- **Static IPC client**: a `ghostty +...` command handled before application
  construction.
- **Logon boundary**: the Windows interactive-logon security identity, not a
  display name or username string.
- **Integrity boundary**: the Windows mandatory integrity level of the process
  token; different levels intentionally use different endpoints.
- **Acknowledged**: the primary UI thread has completed the requested action
  and the client has received its result, not merely that bytes were accepted.
- **Detect mode**: project configuration chooses single-instance behavior from
  launch context instead of forcing it on or off.

## Assumptions and Validation

| Item | Type | Validation |
|---|---|---|
| The existing application `class` is the user-facing instance namespace on Windows as it is for GTK | Assumption | Preserve GTK validation and exact custom-class replacement semantics in config/parser tests |
| Explicit command/config launches should remain independently runnable in detect mode | Assumption | Match existing GTK detect intent and lock exact cases in flow tests |
| Same-logon, same-integrity processes are one acceptable trust boundary | Assumption | Token/DACL inspection tests and Windows security review |
| Foreground permission transfer is best-effort and separate from request success | Assumption | Injected hook tests; no live desktop activation test |
| The current launcher can preserve secondary and static-client exit semantics | Assumption | Launcher unit/process-boundary audit without launching the GUI |

## Red-Team Review and Stop Conditions

- If a lower-integrity or different-logon process can cause an elevated or
  unrelated Ghostty process to execute a forwarded command, stop and redesign
  the identity and authorization boundary.
- If simultaneous launches can both become UI primaries or can acknowledge a
  window that is later lost, stop and redesign election before integration.
- If listener shutdown cannot cancel and join without touching deinitialized
  application ownership, stop before enabling the listener in production.
- If exact argv/cwd/title behavior requires platform-specific command-string
  reconstruction or changes GTK semantics, factor a shared pure interpretation
  boundary before proceeding.
- Hidden assumption under attack: owning a predictable endpoint name does not
  authenticate a peer. Endpoint isolation, explicit access control, protocol
  validation, and bounded behavior must all hold independently.
