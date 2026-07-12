<!-- status: implemented and verified (2026-07-12) -->
# Tickets: Native Windows Focus and Accessibility Hierarchy

## WFA-1: Focus model and owner gating

- [x] Add pure stable-identity transition model and exhaustive table tests.
- [x] Centralize Surface/native-child focus reporting through Window.
- [x] Gate `focusActive` against foreground, visibility, iconic, and structural state.
- [x] Reconcile activation, show/hide, minimize/restore, and destruction.
- [x] Pass focused focus/input/tab/split regressions and commit.

Implemented on 2026-07-12. `FocusModel` owns only integer Surface identities and
emits ordered, deduplicated blur/focus transitions. Renderer, search, and
scrollbar focus now cross one Window seam; owner activation, hide, minimize,
Surface removal, Tab removal, and Window teardown reconcile the same state.
`focusActive` and `Surface.focusTarget` reject non-foreground, hidden, iconic,
inactive, or structurally occluded targets. The pure model, broad hidden Win32,
input, split, and Tab filters passed without launching or activating Ghostty.

## WFA-2: Exact popup focus restoration

- [x] Replace independent raw-HWND fallback with a shared Window validation seam.
- [x] Re-resolve invoking Surface and validate captured child ancestry.
- [x] Cover all three modeless popups, stale targets, owner loss, and teardown.
- [x] Pass popup/Window focus regressions and commit.

Implemented on 2026-07-12. Command palette, title editor, and tab overview now
delegate restoration to one Window callback carrying the exact invoking Surface
identity. The Window re-resolves that Surface, requires it to remain selected
and focus-eligible, and accepts a captured child HWND only while it is live,
visible, and still inside the exact Surface host. There is no bare-owner or
current-tab fallback. The pure stale/foreign-child policy and all three hidden
popup suites passed without activating a foreground window.

## WFA-3: Accessibility foundation and semantic hierarchy

- [x] Add SDK/link plumbing and dedicated annotation/event helpers.
- [x] Name Window tab/pane/terminal nodes from live effective state.
- [x] Exclude decorative split overlays.
- [x] Refresh after title/tab/split/selection/zoom mutations.
- [x] Add hidden accessible-object/name/lifecycle tests and commit.

Implemented on 2026-07-12. App owns one system `IAccPropServices` instance for
the lifetime of its UI COM apartment and releases it after all Windows/HWNDs.
The physical HWND graph now exposes ordered Unicode tab, terminal-pane, and
terminal-content names, grouping/pane roles, selected/focused/offscreen state,
and post-mutation name/reorder/selection/state events. Renderer nodes remain
panes until the separate Text/Text2 work can truthfully expose Documents.
Decorative split overlays are explicitly inaccessible. Pure label/state tests,
a hidden real `AccessibleObjectFromWindow` Unicode name/role round trip,
production link, ownership regression, and the broad hidden Win32 suite passed.

## WFA-4: Native control semantics

- [x] Name query fields, glyph buttons, lists, progress, scrollbars, and status controls.
- [x] Preserve standard control roles/default actions and terminal Tab semantics.
- [x] Add name/state/focus event coverage where deterministic.
- [x] Pass focused component tests and commit.

Implemented on 2026-07-12. Search input/navigation/close, terminal scrollbar,
progress, read-only action, child-exit close, command palette, title editor, and
tab overview now retain their standard Win32 proxy roles/actions while exposing
purposeful names instead of glyphs or blank labels. Progress descriptions track
the existing non-color-only summary. Accessibility-driven focus on read-only
and child-exit controls now crosses the same Surface focus authority as search
and scrollbars. Annotation cleanup precedes HWND teardown. Hidden component
tests passed, including real `IAccessible` reads of lazy popup control names;
ordinary terminal Tab traversal and `TCS_FOCUSNEVER` remain unchanged.

## WFA-5: Regression and parity completion

- [x] Audit every success criterion and non-goal boundary.
- [x] Run focused, compatibility, production, full-suite, formatting, diff, and process gates.
- [x] Mark specs verified and check only `Correct focus and accessibility hierarchy`.
- [x] Commit locally; do not push.

Completed on 2026-07-12. The pure focus/restore models, real accessibility
property-service/`IAccessible` tests, lazy popup labels, status controls, broad
hidden Win32 suite, input, split, and Tab filters passed. `zig build`,
`zig build -Dapp-runtime=none`, and the complete `zig build test` repository
suite passed; the final full run completed in 314.3 seconds while the machine
was in normal use. Formatting, diff, worktree, and process audits were clean.

Verification used only pure tests and offscreen `WS_EX_TOOLWINDOW` fixtures;
where native visibility semantics were required they used `SW_SHOWNA`. No test
called a foreground-window API, activated Ghostty, moved the cursor, injected
input, or left a Ghostty process running. UIA Text/Text2, TSF, caret/selection/
live-output events, accessible split actions, manual screen-reader testing, and
high-contrast theming remain explicitly unchecked in their own parity items.
