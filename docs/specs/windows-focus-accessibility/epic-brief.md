<!-- status: locked for implementation (2026-07-12) -->
<!-- epic-slug: windows-focus-accessibility -->
# Epic Brief: Native Windows Focus and Accessibility Hierarchy

## Problem

The Win32 runtime has the right physical HWND ownership graph, but focus state is
reported from several independent window procedures and modeless popups restore
raw HWNDs without validating current tab/pane ownership. Background, hidden, or
minimized Windows can consequently attempt to focus a renderer. The custom tab,
pane, renderer, and decorative HWNDs also have no semantic accessibility
contract, leaving the otherwise useful native-control tree unnamed and noisy.

## Goals

- Keep selected/active Surface identity separate from actual terminal focus.
- Report core focus exactly once at Window/Surface focus-boundary transitions.
- Never focus a renderer from a hidden, minimized, background, or stale owner.
- Restore popup focus only to a currently live, visible target in the same
  Window, using stable Surface identity as the authority.
- Expose a semantic Window -> tab -> pane -> terminal HWND hierarchy while
  preserving standard Windows accessibility proxies for native controls.
- Give native glyph-only, query, progress, scrollbar, and status controls useful
  accessible names and announce structural/name/focus changes after mutation.
- Exclude decorative split overlays from accessibility views.
- Verify through pure tests and hidden offscreen, nonactivating native fixtures.

## Non-Goals

- UI Automation Text/Text2, terminal document ranges, caret/selection,
  visible-range, or live-output events.
- TSF text-store, composition, reconversion, or candidate-window work.
- Virtual split nodes/dividers or a complete accessible tab/split action model.
- Narrator, Accessibility Insights, or third-party screen-reader certification.
- Foreground-window manipulation, cursor movement, injected input, or desktop
  automation in tests.

## Locked Decisions

| Concern | Decision |
|---|---|
| Durable action target | `Tab.active_surface`; chrome/popup focus does not rewrite it. |
| Logical terminal focus | True only when native focus is within that Surface and the owner Window is foreground, visible, and non-iconic. |
| Focus state | One pure Window-owned model emits deduplicated blur/focus transitions by stable Surface address. |
| Popup restoration | Re-resolve the exact invoking Surface; captured child HWND is only a preference and must still be its descendant. |
| Accessibility baseline | Keep standard HWND MSAA/UIA proxies and annotate them through Windows accessibility property services. |
| Terminal role | Pane for now; promote to Document only with Text/Text2 support. |
| Decorative UI | Mark noninteractive overlays as not control/content elements. |
| Test desktop policy | Offscreen `WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`, `SW_SHOWNA` only when visibility semantics require it. |

## Success Criteria

- Internal renderer/search/scrollbar/status focus moves do not blur the core.
- Cross-Surface focus blurs the old Surface and focuses the new Surface once.
- Hide, minimize, deactivate, close, and stale targets cannot leave or create a
  logically focused terminal.
- Tab/split operations in background Windows never steal native focus.
- Popup dismissal cannot focus a reused or unrelated HWND.
- Custom hierarchy nodes and native controls expose stable Unicode names, and
  accessible events are sent only after the corresponding state change.
- Teardown clears annotations and focus state without COM/HWND lifetime leaks.
- Focused tests, compatibility build, production build, and full suite pass
  before the parity item is checked.

