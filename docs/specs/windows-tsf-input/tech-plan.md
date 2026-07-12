<!-- status: implemented and verified (2026-07-12) -->
# Technical Plan: Native Windows TSF Text Input

## Modules

- `TsfModel.zig`: allocator-backed pure UTF-16 ACP buffer, selection,
  composition range, surrogate-safe replacement, and preedit/commit outcomes.
- `TsfManager.zig`: App-owned thread-manager activation and Surface document
  creation/association boundary.
- `TsfTextStore.zig`: refcounted `ITextStoreACP` and
  `ITfContextOwnerCompositionSink` implementation, lock scheduler, sink
  notification, ACP marshaling, and geometry delegation.
- Existing `App` and `Surface`: lifecycle ownership, selection snapshot refresh,
  focus/layout notification, UTF conversion, preedit, and commit callbacks.

## Ownership invariants

- All TSF creation, mutation, callbacks, and release occur on the Win32 UI STA.
- App outlives every Surface TSF document and thread-manager deactivation is last.
- COM reference count owns only the store allocation, never the Surface.
- `detach` is idempotent, nulls the owner before releasing document objects, and
  every callback tolerates a detached owner.
- Context/document manager do not remain pushed/associated after Surface HWND
  teardown begins.

## Text-store invariants

- ACP indexes and `TS_SELECTION_ACP` values count UTF-16 units.
- Stored UTF-16 is always well-formed; no edit leaves an unpaired surrogate.
- Read methods require a read lock; mutations require a write lock.
- `RequestLock` never recursively invokes `OnLockGranted`.
- At most one deferred lock is queued; compatible flags are merged without
  losing a requested write upgrade.
- `GetText` honors plain-text/output capacities independently, supports
  query-only calls, and reports the next ACP exactly.
- `QueryInsert`/insert APIs return the actual accepted range and do not mutate on
  validation failure.
- Application-originated snapshot/layout notifications respect `dwMask` and
  occur after mutation. TSF-originated insert/set calls are not echoed back to
  the sink; their method outputs already report the exact result.

## Input invariants

- TSF composition commits never use the clipboard or `textCallback`.
- Existing translated physical keys remain visible to core unless TSF/Windows
  consumes them as `VK_PROCESSKEY`.
- Existing `WM_CHAR` remains the fallback for ordinary translated text; TSF
  completion must not cause a second commit on that path.
- Core preedit is explicitly cleared on every terminal composition outcome.
- Selection snapshot refresh is copied and cannot retain terminal grid memory.

## Geometry invariants

- TSF receives physical screen pixels and the renderer HWND, never logical
  top-level coordinates.
- Rectangle conversion is centralized and testable independently from live IME
  UI; failure returns the documented TSF error rather than stale coordinates.
- Layout notifications are edge-triggered by cached geometry changes.

## Verification

- Exhaustive pure ACP/model tests including non-BMP and combining input.
- Pure lock scheduler, detach, notification-mask, and geometry conversion tests.
- Hidden COM lifecycle/interface/query tests using offscreen nonactivating HWNDs.
- No test selects a foreground window, sends global input, or launches Ghostty.
- Targeted TSF/input/Win32 tests, `zig build`,
  `zig build -Dapp-runtime=none`, then complete `zig build test`.
