<!-- status: implementation in progress (2026-07-12) -->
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

- [ ] Replace independent raw-HWND fallback with a shared Window validation seam.
- [ ] Re-resolve invoking Surface and validate captured child ancestry.
- [ ] Cover all three modeless popups, stale targets, owner loss, and teardown.
- [ ] Pass popup/Window focus regressions and commit.

## WFA-3: Accessibility foundation and semantic hierarchy

- [ ] Add SDK/link plumbing and dedicated annotation/event helpers.
- [ ] Name Window tab/pane/terminal nodes from live effective state.
- [ ] Exclude decorative split overlays.
- [ ] Refresh after title/tab/split/selection/zoom mutations.
- [ ] Add hidden accessible-object/name/lifecycle tests and commit.

## WFA-4: Native control semantics

- [ ] Name query fields, glyph buttons, lists, progress, scrollbars, and status controls.
- [ ] Preserve standard control roles/default actions and terminal Tab semantics.
- [ ] Add name/state/focus event coverage where deterministic.
- [ ] Pass focused component tests and commit.

## WFA-5: Regression and parity completion

- [ ] Audit every success criterion and non-goal boundary.
- [ ] Run focused, compatibility, production, full-suite, formatting, diff, and process gates.
- [ ] Mark specs verified and check only `Correct focus and accessibility hierarchy`.
- [ ] Commit locally; do not push.
