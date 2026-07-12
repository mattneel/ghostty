<!-- status: implemented and verified (2026-07-12) -->
# Core Flows: Native Windows TSF Text Input

## App and Surface lifecycle

1. `App` initializes an STA COM apartment, creates/activates `ITfThreadMgr`, and
   retains the returned client id.
2. Each Surface creates a refcounted text store, document manager, and context;
   pushes the context and associates the renderer HWND with that document.
3. Native focus continues through the existing Window focus authority. TSF
   focus association selects the corresponding document without bypassing it.
4. Surface detach first terminates/clears active composition and nulls the store
   owner, then disassociates, pops, and releases TSF interfaces.
5. App deactivates/releases the thread manager after all Surfaces are destroyed,
   before uninitializing COM.

## Lock request

1. A synchronous request made while unlocked is granted immediately by calling
   the advised sink's `OnLockGranted`; store methods observe the active flags.
2. A request made reentrantly while a lock is active cannot nest another grant.
3. A read-to-write upgrade with `TS_LF_SYNC` fails synchronously. An asynchronous
   upgrade is queued, the current callback returns, then the write grant runs.
4. Methods requiring read or write access return `TF_E_NOLOCK` when the active
   lock is absent or insufficient. Sink advise/unadvise is identity-checked.

## Composition update and completion

1. Composition start marks the current TSF range as composition-owned.
2. `SetText`/`InsertTextAtSelection` applies a UTF-16 replacement and selection
   update in the pure model. ACP outputs describe the post-replacement range.
3. While composition is active, each mutation converts the composition slice to
   UTF-8 and replaces core preedit. No bytes are sent to the PTY yet.
4. Composition end snapshots the final composition text, explicitly clears
   preedit, clears the TSF composition buffer, then sends nonempty UTF-8 through
   one unidentified press key event with `composing = false`.
5. Cancellation, focus loss, hide, and teardown explicitly clear preedit and
   discard the pending composition without a synthetic text commit.

## Selection and reconversion

1. A terminal selection transition copies selected UTF-8 from core, converts it
   to UTF-16, and refreshes the store only when no active composition owns it.
2. The complete copied selection is selected in the TSF snapshot. TSF can query
   or replace that bounded value for reconversion.
3. No surrounding scrollback or guessed shell-edit buffer is exposed. Clearing
   the terminal selection clears the reconversion snapshot when idle.
4. Text/selection changes notify the advised sink after state mutation and only
   for the sink's requested event mask.

## Candidate geometry

1. The Surface samples core `imePoint` and renderer client bounds on the UI
   thread without holding a COM callback across renderer locks.
2. Logical core coordinates are converted using the Surface content scale;
   client points are converted to screen coordinates with `ClientToScreen`.
3. `GetTextExt` returns caret/preedit bounds and a clipped flag. `GetScreenExt`
   returns renderer screen bounds; `GetWnd` returns the renderer HWND.
4. Resize, DPI, renderer layout, and composition-width changes compare against
   cached geometry and coalesce `TS_LC_CHANGE` notification when it changed.

## Required edge outcomes

| Case | Outcome |
|---|---|
| Read/write store call without lock | `TF_E_NOLOCK`; no mutation. |
| Reentrant async read -> write request | One queued write grant after read callback returns. |
| Replacement crosses surrogate half | Clamp/reject without creating invalid UTF-16. |
| Composition mutation | Replace preedit only; no PTY commit. |
| Composition end with text | Clear preedit, then one unidentified-key commit. |
| Composition cancel/Surface detach | Clear preedit; no commit or owner callback afterward. |
| Selection changes during composition | Do not overwrite composition-owned buffer. |
| Hidden/minimized Surface | No desktop activation; geometry reports clipped/unavailable as appropriate. |
| DPI/resize change | Next geometry query and layout notification use updated physical pixels. |
