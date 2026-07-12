<!-- status: locked for implementation (2026-07-12) -->
# Technical Plan: Native Windows Focus and Accessibility Hierarchy

## Modules

- `FocusModel.zig`: pure stable-address state machine. It accepts owner
  eligibility and actual native Surface focus and returns ordered, deduplicated
  blur/focus transitions.
- `Accessibility.zig`: Windows property-service ownership, UTF-8/UTF-16
  conversion, semantic HWND annotation, cleanup, and WinEvent helpers.
- Existing `Window`, `Tab`, and `Surface`: own the focus model, classify HWND
  ancestry, apply transitions to core Surfaces, and refresh semantic hierarchy.
- Existing popup/native chrome modules: publish exact focus boundaries and
  purpose-specific accessible labels without replacing standard controls.

## Focus invariants

- Model state contains integer identity only.
- `Window` is the only code that turns model transitions into core callbacks.
- Focus-gain callbacks select the exact Surface before core notification.
- `focusActive` requires foreground equality, visible/non-iconic owner, selected
  live Surface, and structural visibility.
- A destination HWND is trusted only after `IsWindow` and live ancestry checks.
- Destruction reconciles the model before freeing Surface ownership.

## Accessibility invariants

- No hand-written parallel MSAA tree and no fake terminal Document role.
- Standard controls retain native providers/default actions.
- Property-service values are copied by Windows and cleared during teardown.
- Every semantic string is Unicode and generated transactionally.
- Events follow completed state changes and never run under renderer locks.
- Later Text/Text2 work gets its own refcounted immutable provider/snapshot seam.

## Verification

- Exhaustive pure focus transition tests.
- Hidden native ancestry/restoration/owner-state tests with no activation.
- Direct accessible-object/property tests for Unicode names and standard roles.
- In-process event-hook tests only if deterministic and noninterfering.
- Targeted Win32/focus/accessibility/input/tab/split tests, `zig build`,
  `zig build -Dapp-runtime=none`, then full `zig build test`.

