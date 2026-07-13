<!-- status: implemented and verified (2026-07-12) -->
# Technical Plan: Windows UI Automation Text Providers

## Modules

- `UiaTextSnapshot.zig`: pure owned UTF-16 document, mapping/index generation,
  range boundary helpers, viewport/selection/caret data, and copied geometry.
- `UiaTextRange.zig`: refcounted `ITextRangeProvider` implementation over one
  provider and immutable snapshot.
- `UiaTextProvider.zig`: refcounted `IRawElementProviderSimple`,
  `ITextProvider`, and `ITextProvider2` implementation, snapshot cache, detach,
  host provider, pattern/property dispatch, and Surface action boundary.
- Existing Win32 `Surface`: renderer `WM_GETOBJECT`, provider ownership,
  synchronized terminal-copy seam, current-generation validation, physical
  geometry conversion, selection, and viewport actions.
- Existing `Window` accessibility annotations: promote only the renderer's role
  from Pane to Document after the truthful UIA Text provider is available.

## Build and SDK boundary

- Include `UIAutomationCore.h` through the existing Win32 C translation unit.
- Link `uiautomationcore` only for the native Win32 application runtime.
- Keep GUID/interface constants local where Zig translation does not expose a
  stable symbol, following the TSF implementation's COM precedent.
- Provider options are `ProviderOptions_ServerSideProvider`; do not claim
  `UseComThreading` because Surface actions are UI-apartment-bound.

## Ownership invariants

- Surface owns one provider reference; every range owns a provider and snapshot
  reference; provider cache owns at most one current snapshot reference.
- Canonical `IUnknown` identity is shared by the provider's three interfaces.
- Atomic COM reference counts own allocations only, never renderer/core state.
- `detach` is idempotent and clears action callbacks/HWND before disconnecting
  and before any Surface/native destruction.
- Snapshot and range destructors require no live Surface and release only owned
  allocations/references.
- UIA calls never occur while the renderer mutex is held.

## Snapshot invariants

- Text is always well-formed UTF-16 and all public endpoints count code units.
- Every grapheme span maps to copied physical row/cell data; newline spans are
  explicitly marked and do not borrow a terminal pointer.
- Soft wraps affect physical-row metadata but not logical document text. Hard
  breaks are represented as CRLF with one logical-line transition.
- Authored whitespace is preserved and unwritten trailing cells are omitted.
- Selection, caret, viewport, grid/cell/padding values, visibility, and terminal
  generation are sampled atomically with the mapped UTF-8 source.
- Construction is transactional and publishes only after complete validation.
- The no-query render/input path performs only bounded dirty-generation updates,
  never document formatting or UTF conversion.

## Range invariants

- Internal ranges are half-open and normalized to valid grapheme/code-point
  boundaries after every operation.
- Required Character and Document units are complete; Word, Line, and Page are
  natively supported; unsupported units promote according to UIA rules.
- Old ranges are immutable snapshot views. Comparisons require identical
  provider and snapshot generation; live actions also require the provider's
  current generation.
- BSTR, SAFEARRAY, VARIANT, and interface outputs follow COM ownership rules on
  success and leave deterministic empty/null outputs on failure.
- Bounding rectangles contain only clipped visible physical-row intersections
  in screen pixels.

## Action invariants

- Provider callbacks marshal no raw Zig pointers through COM. The detachable
  owner seam is invoked only on the creating Win32 UI thread.
- Selection endpoints are translated from snapshot mappings to copied terminal
  coordinates and validated again against the same generation under the
  renderer mutex.
- Scroll actions target copied physical/logical row identity and reject pruning
  or reflow races rather than scrolling an unrelated row.
- No action changes native focus, foreground activation, cursor position, or
  global input state.

## Performance plan

- Introduce an explicit terminal accessibility generation bumped by document,
  reflow, screen switch, selection, caret, viewport, and relevant layout state.
- Cache one immutable snapshot per provider and return it for unchanged queries.
- Use a two-phase builder: copy formatter output and scalar terminal state under
  synchronization, then perform UTF-8-to-UTF-16 conversion/indexing unlocked.
- Bound rebuild retries and retain the previous valid cache on allocation error.
- Add a regression ensuring inactive UIA support does not add document-copy work
  to renderer wakeups, plus repeated cached-query coverage under machine load.

## Verification

- Pure snapshot/range tests for ASCII, surrogate pairs, emoji, combining marks,
  variation selectors, wide cells, authored/unwritten spaces, soft/hard wraps,
  grapheme/word/line/page movement, endpoint crossing, search, truncation,
  linear/rectangular selection, clipping, reflow, pruning, and OOM.
- Direct fake-owner COM tests for identity, reference counts, pattern/property
  dispatch, BSTR/VARIANT/SAFEARRAY ownership, detach, stale generations, and
  action validation.
- Hidden native tests for `WM_GETOBJECT`, host provider, Text/Text2 discovery,
  document/visible/selection/caret ranges, and offscreen physical rectangles.
- Every native fixture asserts the foreground HWND is unchanged and performs no
  activation, foreground call, global input, cursor movement, or app launch.
- Targeted UIA/Win32 tests, native production build,
  `zig build -Dapp-runtime=none`, formatting/diff audits, then `zig build test`.
