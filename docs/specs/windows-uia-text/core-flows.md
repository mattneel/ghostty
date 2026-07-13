<!-- status: implemented and verified (2026-07-12) -->
# Core Flows: Windows UI Automation Text Providers

## Discovery and provider lifetime

1. A Surface creates one provider after its renderer HWND exists and retains one
   owner reference.
2. `WM_GETOBJECT` checks for `UiaRootObjectId` and returns the provider through
   `UiaReturnRawElementProvider`; every other object id follows the existing
   default/MSAA path.
3. Text/Text2 pattern requests return interfaces on the same COM identity. Range
   objects retain the provider and their immutable snapshot.
4. Surface teardown first detaches the provider, atomically making owner and HWND
   unavailable, calls `UiaDisconnectProvider`, and releases the owner reference.
5. Retained provider/range calls remain memory-safe. Snapshot-only reads may
   finish; host, geometry, selection, scrolling, and other live operations
   return `UIA_E_ELEMENTNOTAVAILABLE` after detach.

## Snapshot acquisition

1. A query asks the provider for the current immutable snapshot.
2. If its cached generation is current, the provider returns a retained cache
   reference without entering the renderer mutex.
3. Otherwise the Surface copies semantic UTF-8 text, byte-to-row/cell mapping,
   hard/soft row metadata, selection, cursor, viewport, and geometry while the
   renderer state is synchronized. No UIA API is called in that section.
4. The provider releases the renderer lock, converts the copy to UTF-16, builds
   code-unit/grapheme/logical-line/physical-row indices, and validates all
   mappings transactionally.
5. If the generation still matches, the provider publishes and caches the new
   snapshot. If it raced a terminal mutation, the stale candidate is discarded
   or returned only to the initiating read according to a bounded retry policy;
   it is never mislabeled as the current generation.
6. Snapshot allocation or conversion failure leaves the prior cache intact and
   returns a documented failure without partially publishing state.

## Document and range queries

1. `DocumentRange` returns `[0, text.len)` on one retained snapshot.
2. `GetVisibleRanges` returns no ranges when hidden/minimized, otherwise one
   range covering the first partially visible physical row through the last.
3. `GetSelection` returns the copied terminal selection; with no selection it
   returns one degenerate range at the caret. Rectangular provenance remains a
   private range flag while UIA still reports single-selection support.
4. `GetCaretRange` returns the logical cursor endpoint and reports active only
   when the live renderer is focused and available.
5. `RangeFromPoint` converts physical screen coordinates to renderer client
   coordinates, clamps to a visible cell, then chooses the nearest mapped
   grapheme endpoint. Padding, blank, continuation, and outside points have
   deterministic nearest-endpoint behavior.
6. `RangeFromChild` rejects foreign/nonexistent children and
   `RangeFromAnnotation` returns no range until those models exist.

## Range navigation

1. Ranges use half-open UTF-16 endpoints and keep them on valid boundaries.
2. Character movement follows grapheme boundaries; word movement follows the
   documented terminal Unicode word classifier; line movement follows logical
   hard-line boundaries; page movement follows viewport-sized physical rows;
   document movement selects or collapses at document bounds.
3. Unsupported Format and Paragraph requests promote to the next supported
   larger unit as required by UIA.
4. Moving one endpoint across the other collapses the opposite endpoint.
5. Compare operations require the same provider and snapshot generation.
   Foreign or cross-generation ranges return `E_INVALIDARG`.
6. `GetText(maxLength)` counts UTF-16 units but backs up rather than returning a
   lone surrogate. Searches are forward/backward and Unicode case-insensitive.
7. Attribute queries return only truthful supported constants or UIA's reserved
   not-supported/mixed values; no terminal styling is fabricated.

## Geometry and live actions

1. Bounding-rectangle queries intersect the range's mapped physical-row spans
   with the current visible client grid.
2. Cell rectangles are converted through copied DPI-aware renderer geometry and
   `ClientToScreen`, producing `VT_R8` SAFEARRAY quadruples in physical pixels.
3. Newlines have no rectangle; combining sequences share their base cell; wide
   glyphs span lead and continuation cells; wholly hidden/offscreen content
   yields an empty array.
4. `Select` and `ScrollIntoView` first require a live owner and matching current
   snapshot generation. The Surface validates copied row/cell coordinates under
   its normal synchronization before applying the action.
5. A stale generation returns a documented invalid-operation/element-unavailable
   result. It never guesses an endpoint after reflow or pruning.
6. `AddToSelection` and `RemoveFromSelection` reject multiple-selection
   semantics. `GetChildren` returns an empty `VT_UNKNOWN` SAFEARRAY.

## Required edge outcomes

| Case | Outcome |
|---|---|
| Non-UIA `WM_GETOBJECT` | Preserve existing default/MSAA behavior. |
| No UIA client/query | No full-history snapshot work on render or key input. |
| Surrogate/combining/wide glyph | Valid UTF-16 endpoints and matching cell rectangle. |
| Soft wrap | No document newline; physical row boundary remains available for geometry. |
| Hard wrap | CRLF in the document; no rectangle for newline units. |
| No terminal selection | One degenerate selection range at the caret. |
| Hidden/minimized renderer | Empty visible range/rectangles and inactive caret. |
| Range retained across reflow | Snapshot reads remain coherent; cross-generation/live actions fail. |
| Provider retained after teardown | No UAF; live operations return element unavailable. |
| Snapshot OOM | No partial cache publication or terminal mutation. |
| Native tests | Foreground HWND is unchanged; no activation, input, or cursor movement. |
