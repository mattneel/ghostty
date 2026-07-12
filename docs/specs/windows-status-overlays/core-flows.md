<!-- status: implemented and verified (2026-07-12) -->
# Core Flows: Native Windows Surface Status Overlays

## Flow 1: Enable read-only mode

**Actor**: terminal user
**Trigger**: `toggle_readonly` from a binding or command palette
**Preconditions**: the target Surface is alive
**Postconditions**: core read-only state is on and that Surface alone shows a
native read-only button
**Invariants**: the action targets the invoking Surface; terminal grid geometry
and renderer focus remain unchanged

1. The user invokes `toggle_readonly` for one Surface.
2. Core changes its owned read-only state from off to on.
3. Core notifies the application runtime with target Surface and value `on`.
4. The runtime updates only that Surface's native indicator.
5. The button appears at the DPI-scaled top-right status position.
6. Keybindings, selection, copy, and scrolling remain usable; data that would
   otherwise be written to the PTY remains blocked by core.

**Success state**: a visible native button says “Read-only” and the application
cannot silently appear frozen.
**Error states**: an app target or stale/closing Surface returns unhandled; the
runtime never applies read-only UI to a different active Surface.

## Flow 2: Disable read-only mode

**Actor**: terminal user or assistive technology
**Trigger**: invoke the read-only button, or invoke `toggle_readonly` again
**Preconditions**: the exact Surface remains alive and read-only is on
**Postconditions**: core read-only state and native indicator are both off;
renderer focus is restored
**Invariants**: invoking the native control sends no text/key/mouse data to the
PTY and does not toggle a sibling split

1. If the user invokes the native button, the Window first selects its exact
   Surface without targeting whichever split was previously active.
2. The runtime asks that Surface's core to perform `toggle_readonly`.
3. Core changes its state from on to off and emits a targeted `readonly = off`
   notification.
4. The runtime hides the button idempotently.
5. If the Surface still exists, focus returns to its renderer.

**Success state**: terminal input resumes normally on the exact Surface.
**Error states**: if the Surface becomes stale before dispatch, nothing is
dereferenced; if core rejects the action, the indicator remains truthful.

## Flow 3: Present a child-process exit

**Actors**: child-process monitor, shared core, native runtime, terminal user
**Trigger**: the child process exits
**Preconditions**: core receives exit code and runtime for a registered Surface
**Postconditions**: either a native banner or the detailed core terminal
fallback explains the exit; existing close policy continues
**Invariants**: the runtime does not change abnormal-exit classification,
`wait-after-command`, confirmation, or any-key close policy

```mermaid
sequenceDiagram
    participant IO as Child monitor
    participant Core as Surface core
    participant Win as Win32 runtime
    participant UI as Surface status UI

    IO->>Core: child exited(code, runtime)
    Core->>Core: mark child_exited; classify policy
    Core->>Win: show_child_exited(target, info)
    alt runtime is zero
        Win-->>Core: false
        Core->>Core: write detailed command failure to terminal
    else target is alive
        Win->>UI: show success/failure banner
        Win-->>Core: true
    else stale/closing target or native failure
        Win-->>Core: false/error
        Core->>Core: write fallback terminal message
    end
    Core->>Core: wait or close according to existing policy
```

1. Core marks the Surface's child as exited before notifying the runtime.
2. A zero runtime returns unhandled, preserving core's attempted-command and
   launch-error detail in terminal history.
3. A nonzero runtime on a live Surface shows a bottom native banner:
   - Exit code zero: “Command succeeded. Press any key to close the terminal.”
   - Nonzero exit: “Command failed with exit code … after …. Press any key to
     close the terminal.”
   - NTSTATUS-like high-bit values use an eight-digit hexadecimal code.
4. Core continues its current policy:
   - Abnormal failures remain open.
   - `wait-after-command = true` remains open.
   - Otherwise the Surface closes immediately after presentation.

**Success state**: status is visible only while the policy keeps the Surface
alive, with real accessible text and clear severity.
**Error states**: formatting/allocation/native-control errors return control to
the existing terminal fallback; no exit information is silently lost.

## Flow 4: Close an exited Surface

**Actor**: terminal user
**Triggers**: an encodable renderer key, native Close button, or another normal
surface-close action
**Preconditions**: core has marked the child as exited
**Postconditions**: the exact Surface is destroyed without active-process
confirmation; its tab/window successor follows existing hierarchy policy
**Invariants**: closing one split cannot close a sibling except through existing
single-surface tab/window semantics

1. Renderer-key path: core encodes the key, observes `child_exited`, and closes
   before writing bytes to a nonexistent PTY.
2. Native-button path: the banner disables repeat activation and queues a close
   for its exact Surface on the UI thread.
3. Surface destruction tears down status controls before renderer/host HWNDs
   and clears native userdata/subclasses.
4. If another split or tab survives, existing focus selection chooses it.

**Success state**: no stale banner/control/process remains.
**Error states**: duplicate close requests are idempotent; a stale address is a
no-op; no code touches overlay state after destructive dispatch.

## Flow 5: Preserve split-local state through visibility changes

**Actors**: Window/Tab/Split hierarchy and terminal user
**Triggers**: tab switch, split focus, split zoom, owner minimize/hide/restore
**Preconditions**: one or more Surfaces have status state
**Postconditions**: each Surface retains its own desired state; only structurally
visible native controls are effectively visible
**Invariants**: no notification is retargeted to the active split

1. An inactive tab or zoom-hidden split hides its ancestor Surface host, making
   descendant status controls effectively invisible without clearing state.
2. Restoring that tab/split/owner makes the same controls visible again.
3. Closing another split or changing active focus does not move the state.
4. Read-only and child-exit state can coexist on one Surface.

## Flow 6: Reflow status chrome

**Actors**: Surface host and Windows settings/DPI system
**Triggers**: resize, DPI transition, settings/theme change, scrollbar policy,
search position change, or status visibility change
**Postconditions**: all status and existing surface chrome fit the current host
without changing terminal rows/columns
**Invariants**: controls remain native, nonmodal, and bounded within the Surface

1. Child-exit banner reserves a bottom inset excluding any visible scrollbar.
2. Bottom-positioned search/key-state chrome lays out above that inset.
3. A top-right read-only button lays out below a top-right search overlay.
4. Undersized panes clamp controls and hide only controls with no usable area.
5. Font and metric updates occur transactionally at the new DPI.
6. Settings changes refresh colors/fonts without clearing status.

## Lifecycle State Machines

```mermaid
stateDiagram-v2
    [*] --> Writable
    Writable --> ReadOnly : readonly(on)
    ReadOnly --> Writable : readonly(off)
    ReadOnly --> Writable : native button -> core toggle -> readonly(off)
    Writable --> [*] : Surface teardown
    ReadOnly --> [*] : Surface teardown
```

```mermaid
stateDiagram-v2
    [*] --> Running
    Running --> LaunchFallback : child exit(runtime=0)
    Running --> ExitedVisible : child exit(runtime>0), policy waits
    Running --> Closing : child exit(runtime>0), policy auto-closes
    LaunchFallback --> Closing : encodable key / close action
    ExitedVisible --> Closing : encodable key / Close
    Closing --> [*] : exact Surface teardown
```

## Edge Cases and Required Outcomes

| Case | Required outcome |
|---|---|
| Repeated `readonly = on/off` | Idempotent native visibility; no duplicate controls. |
| Read-only plus pending key sequence | Both indicators remain visible and independently clear. |
| Read-only plus active top-right search | Read-only button moves below search; search focus is unchanged. |
| Child exit plus bottom-positioned search/key state | Existing overlays move above the banner's reserved inset. |
| Exit code `0xC0000005` | Failure banner shows the hexadecimal status, not a confusing unsigned decimal. |
| Runtime zero | Runtime returns unhandled so detailed core fallback is retained. |
| Auto-close immediately follows show | Destruction is safe even if the banner was visible for one message turn. |
| Status action targets app | Return false; never guess a Surface. |
| Surface closes during callback | No post-dispatch pointer/control access. |
| Partial native initialization failure | Transactional unwind leaves no HWND, font, tooltip, subclass, or userdata. |

## Red-Team Review

- Ambiguous term resolved: “Close” always means the exact Surface, with existing
  hierarchy behavior determining whether its tab/window also disappears.
- Failure scenario: an offscreen/inactive Surface receives status. Required
  outcome: state is retained under its hidden host and appears on activation.
- Failure scenario: tooltip or Close control outlives its owner. Required
  outcome: child-first teardown and cleared userdata/subclasses.
- Failure scenario: a relayout callback recursively triggers another relayout.
  Required outcome: layout is synchronous, idempotent, and never dispatches
  model actions.
- Hidden assumption: Windows delivers child-exit notification on the UI-owned
  App action path; validate through targeted integration tests.
- Stop condition: do not implement global hooks, cursor movement, foreground
  activation, or terminal-grid resizing to verify or position these controls.
