<!-- status: implementation in progress (2026-07-12) -->
# Tickets: Native Windows Focus and Accessibility Hierarchy

## WFA-1: Focus model and owner gating

- [ ] Add pure stable-identity transition model and exhaustive table tests.
- [ ] Centralize Surface/native-child focus reporting through Window.
- [ ] Gate `focusActive` against foreground, visibility, iconic, and structural state.
- [ ] Reconcile activation, show/hide, minimize/restore, and destruction.
- [ ] Pass focused focus/input/tab/split regressions and commit.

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

