<!-- status: locked (2026-07-13) -->
# Core Flows: Secure Windows Single-Instance IPC

## Global Invariants

- No request crosses the complete process-token or effective-instance identity
  boundary. The effective ID is a valid custom class exactly, otherwise the
  build-specific default application ID.
- Receiving bytes never implies success. A request is acknowledged as successful
  only after the primary UI thread completes the requested action.
- The transport worker never creates a window or reads/mutates live UI,
  terminal, renderer, COM, TSF, or configuration state.
- Every frame, field, wait, retry, and allocation is bounded.
- A malformed, unauthorized, stalled, disconnected, or failed request cannot
  poison the endpoint for a later valid client.
- A secondary process does not queue or construct a local window.
- A primary owns the endpoint before its first window is queued.
- Shutdown finishes transport cancellation and joins the listener before
  application-owned state is destroyed.
- Automated verification never launches Ghostty, creates a visible HWND,
  changes foreground ownership, injects input, or moves the cursor.

## Flow 1: Explicit `+new-window` Request

**Actor**: Static IPC client

**Trigger**: A user or script runs `ghostty +new-window`, optionally with a
command, title, target class, or working directory.

**Preconditions**:

- A matching primary instance is accepting requests.
- The client has the same validated process-token and effective-instance
  identity.

```mermaid
sequenceDiagram
    participant CLI as Static IPC client
    participant Endpoint as Matching endpoint
    participant Worker as Primary transport worker
    participant UI as Primary UI thread

    CLI->>CLI: Preserve parsed argv and absolute cwd
    CLI->>Endpoint: Connect within deadline
    Endpoint-->>CLI: Matching authenticated server
    CLI->>Worker: Versioned bounded request
    Worker->>Worker: Read exactly and validate
    Worker->>UI: Submit owned action request
    UI->>UI: Interpret overrides and create window
    UI-->>Worker: Performed result
    Worker-->>CLI: Versioned response
    CLI-->>CLI: Return true only for performed success
```

**Success state**:

- Exactly one new window is created by the matching primary.
- Every command argument, empty argument, quote, Unicode code point, working
  directory, and optional title has the same meaning it had at CLI parsing.
- The client exits successfully after receiving the performed result.

**Error states**:

- No matching server: fail within a bounded interval with an unavailable
  diagnostic; do not silently start an unrelated process.
- Access denied or identity mismatch: fail as authorization/target mismatch;
  do not retry against another integrity or logon endpoint.
- Unsupported action: return false without treating the protocol as broken.
- Invalid/incompatible frame, timeout, disconnect, shutdown, or UI action
  failure: return a specific IPC failure; never report success on mere receipt.
- Response is lost after the UI action completes: the client reports an
  indeterminate transport failure and never automatically replays the action.

## Flow 2: Eligible Ordinary Launch Becomes Primary

**Actor**: First ordinary GUI launch

**Trigger**: A normal Windows launch whose configuration selects
single-instance behavior.

```mermaid
sequenceDiagram
    participant Process as New Ghostty process
    participant Election as Instance election
    participant Listener as Listener worker
    participant UI as Win32 UI thread

    Process->>Process: Resolve identity and eligibility
    Process->>Election: Atomically claim first endpoint instance
    Election-->>Process: Primary ownership
    Process->>UI: Create message queue
    Process->>Listener: Start accepting requests
    Listener-->>Process: Ready or initialization failure
    Process->>UI: Queue initial new-window action
    UI->>UI: Create and present first window
```

**Success state**: The process owns one accepting endpoint before it creates its
first UI window and remains the matching primary until orderly shutdown.

**Error states**:

- Identity/security/listener initialization failure aborts startup before a
  window is queued.
- If another process wins the endpoint between discovery and claim, this
  process follows Flow 3 instead of becoming a second primary.

## Flow 3: Eligible Ordinary Launch Becomes Secondary

**Actor**: Concurrent or later ordinary GUI launch

**Trigger**: Election discovers that a matching primary owns the endpoint.

```mermaid
sequenceDiagram
    participant Secondary as New process
    participant Election as Instance election
    participant Primary as Primary transport
    participant UI as Primary UI thread

    Secondary->>Election: Attempt atomic endpoint claim
    Election-->>Secondary: Matching endpoint already owned
    Secondary->>Primary: Connect/retry within startup deadline
    Secondary->>Primary: Initial new-window request
    Primary->>UI: Submit owned request
    UI-->>Primary: Window action result
    Primary-->>Secondary: Acknowledged response
    Secondary->>Secondary: Return without local UI construction
```

**Success state**: The primary creates exactly one requested window and the
secondary exits without starting a listener, registering UI classes, or
creating a local window.

**Concurrent-start recovery**:

1. If the apparent primary disappears before connection, retry election.
2. If this process then atomically claims the endpoint, continue as Flow 2.
3. If another process owns it, retry the acknowledged request within the same
   overall deadline.
4. Never fall back to an uncoordinated second primary after an authorization,
   protocol, or persistent timeout failure.

**Foreground behavior**: The secondary may grant the matching primary a
best-effort Windows foreground permission before sending. Failure to grant
permission does not change request success and never permits another process.

## Flow 4: Nonunique Ordinary Launch

**Actor**: Ordinary GUI launch explicitly or contextually excluded from
single-instance behavior

**Trigger**: Configuration is false, or detect mode classifies the launch as
nonunique because it carries explicit terminal/configuration intent.

1. Resolve configuration and classify the launch before endpoint election.
2. Do not claim, connect to, or publish a shared endpoint.
3. Initialize the Win32 runtime normally.
4. Queue and create exactly one local initial window.

**Success state**: The process behaves like today's independent Windows
instance and cannot accidentally receive a later static IPC request.

**Invariant**: An explicit command launch never forwards code into a preexisting
process merely because detect mode is enabled.

## Flow 5: Request Validation and Recovery

**Actors**: Client, primary transport worker

```mermaid
stateDiagram-v2
    [*] --> Connecting
    Connecting --> ReadingHeader : accepted
    Connecting --> Failed : connect deadline / denied
    ReadingHeader --> ReadingPayload : valid magic/version/tag/length
    ReadingHeader --> Rejected : malformed or oversized
    ReadingPayload --> Validated : exact complete payload
    ReadingPayload --> Rejected : truncation / invalid text / invalid fields
    Validated --> WaitingForUI : request submitted
    WaitingForUI --> Responding : performed / unsupported / failed
    WaitingForUI --> Responding : stopping / deadline
    Responding --> Complete : exact response written
    Responding --> Failed : disconnect / write deadline
    Rejected --> Complete : error response when possible
    Failed --> Complete
    Complete --> [*]
```

After every Complete state, the primary calls `DisconnectNamedPipe` and issues
the next overlapped `ConnectNamedPipe` on the same still-open sole server
handle. It never closes and recreates the endpoint between clients. If that
handle becomes unrecoverable, the listener stops and fails closed. No frame
data, request ID, result, wait object, or partial buffer is reused by the next
client.

**Adversarial cases**:

- Unknown action, version, response, or reserved field.
- Length overflow, oversized payload, unused bytes inside the declared payload,
  or a truncated field. Bytes sent after one declared byte-mode frame are
  discarded when that sole client is disconnected and cannot become another
  request.
- Null versus invalid empty command state.
- Embedded NUL, invalid UTF-8, too many arguments, or overlong argument.
- One-byte partial reads/writes and peer disconnect at every boundary.
- Client connects but never writes; UI accepts but never completes; client
  disappears before response.

## Flow 6: UI-Thread Dispatch

**Actors**: Transport worker, Win32 UI thread

1. The worker finishes validation and owns an immutable request plus completion
   state.
2. The worker submits only that request identity through the Win32 message
   queue.
3. If submission fails or shutdown has begun, the worker completes the request
   as unavailable without touching UI state.
4. The UI thread revalidates application liveness, interprets request values,
   and performs the action through the canonical application/window path.
5. The UI thread stores exactly one terminal result and signals completion.
6. The worker serializes that result and releases the request after the response
   attempt.

**Reentrancy and lifetime invariants**:

- A timed-out worker cannot free a request that the UI thread may still use.
- A late UI completion cannot signal or mutate recycled request storage.
- An action error is returned to the client and does not terminate the primary
  message loop.
- The UI thread never waits for the transport worker while holding application
  state needed by request completion or shutdown.

## Flow 7: Primary Shutdown

**Actor**: Primary instance

**Trigger**: Last-window exit, explicit quit, initialization rollback, or
unexpected endpoint failure.

```mermaid
sequenceDiagram
    participant UI as UI thread
    participant Worker as Transport worker
    participant Request as In-flight request

    UI->>Worker: Mark stopping and signal stop
    Worker->>Request: Complete pending transport wait as shutting down
    Worker->>Worker: Cancel accept/read/write and disconnect
    UI->>Worker: Join
    Worker-->>UI: All handles and request refs released
    UI->>UI: Destroy windows, config, COM, TSF, and runtime state
```

**Success state**: No listener, client, wait, request, Zig/build/test, or Ghostty
process is left behind, and no queued IPC message can dispatch after application
ownership is invalid.

## Flow 8: Identity Separation

For the same executable invocation, endpoint selection uses the tuple:

```text
(validated process-token identity, effective instance identity)
```

- Equal tuples discover one another.
- Any unequal component selects a distinct endpoint.
- Custom class text is treated as identity data, never as a literal pipe path.
- The effective instance identity is the valid custom class exactly, or the
  compile-time default ID when no valid custom class is configured.
- Debug/safe defaults do not route into the release default. The same explicit
  custom class intentionally replaces either default and can target the same
  instance across build modes, matching GTK.
- Changing class or single-instance configuration after startup does not rename
  or rebind the live endpoint.

## Red-Team Flow Review

- **Failure scenario 1**: two processes observe no server simultaneously. The
  flow requires an atomic first-instance claim; observation alone never elects
  a primary.
- **Failure scenario 2**: a client sends a command to an elevated primary. The
  identity tuple and access check separate integrity levels before parsing or
  dispatch.
- **Failure scenario 3**: a client times out while the UI request is queued.
  Owned request state and single terminal completion prevent use-after-free and
  blind automatic replay.
- **Ambiguous term resolved**: “single instance” means one process per complete
  identity tuple when enabled, not one system-wide Ghostty process.
- **Hidden assumption**: a normal secondary can disappear after its request is
  performed but before response. This is an indeterminate client error, not a
  reason to duplicate the window.
- **Stop condition**: if any error path can create a local secondary window
  after a primary may already have performed the request, startup integration
  must not ship.
