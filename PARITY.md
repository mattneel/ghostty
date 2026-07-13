# Windows parity TODO

The Windows port is now a credible single-window terminal, and the D3D11 renderer already covers most core rendering features. It is not yet a full Ghostty application: the largest remaining work is the native Windows app shell, not terminal emulation.



“Parity” should mean shared Ghostty behavior plus Windows-native equivalents—not copying GTK-only or macOS-only integrations literally.



## Priority roadmap



| Priority | Work | Why |

|---|---|---|

| P0 | Correctness, native CI, process handling | Required before broader development is safe |

| P1 | Window/tab/split architecture | Foundation for most missing user-facing features |

| P1 | TSF IME and UI Automation | Required for international input and accessibility |

| P1 | Windows shell and OS integration | Makes it a proper Windows daily driver |

| P1/P2 | D3D11 compositor and rendering parity | Transparency, tearing, validation, performance |

| P2 | Packaging, signing, release infrastructure | Required for an actual supported release |



### 1. Finish the correctness foundation



There is another serious race beyond the typing-latency bug: minimizing or hiding during a paced frame can leave the frame pacer waiting forever. The pacer waits in [FramePacer.zig](C:/src/ghostty/src/renderer/d3d11/FramePacer.zig:178), while an invisible renderer returns early in [Thread.zig](C:/src/ghostty/src/renderer/Thread.zig:526) before reaching the completion callback in [Direct3D11.zig](C:/src/ghostty/src/renderer/Direct3D11.zig:252).



The initial hardening work should include:



- [x] Fix that minimize/hide pacing race and add a restore regression test.

- [x] Add an end-to-end renderer-wakeup latency test for the bug we just fixed.

- [x] Run native Win32/D3D11 in CI. The Windows workflow now tests both the production Win32/D3D11 backend and the runtime-none/OpenGL compatibility backend: [test.yml](C:/src/ghostty/.github/workflows/test.yml:1392).

- [x] Replace direct-child `TerminateProcess` cleanup with Windows Job Objects so the entire shell/process tree is cleaned up.

- [x] Parse configured Windows commands with Microsoft CRT rules and serialize argv correctly for `CreateProcessW`, including quoted paths, empty arguments, embedded quotes, trailing backslashes, and Unicode.

- [x] Correct Windows TERM/terminfo handling: never advertise the packaged source as a compiled database, use the portable `xterm-256color` fallback for native/WSL children, preserve explicit overrides, and only export `TERMINFO` after verifying a compiled entry.

- [x] Ship `ghostty.exe` as a console-subsystem launcher beside `ghostty-gui.exe`, with synchronous CLI forwarding, exact exit-code/redirection behavior, detached GUI launches, and inherited Ctrl+C handling in both `cmd.exe` and PowerShell.



### 2. Build the proper application architecture



This is the largest piece.



The native runtime now owns a real `Window -> Tab -> SplitTree(Surface)`
hierarchy. Each pane owns a stable child host HWND containing its independent
D3D11 renderer HWND and native per-surface chrome, while the remaining
dispatcher gaps are higher-level UI and platform integration features.



The appropriate architecture is:



```text

App

└── Window HWND

    ├── Tab bar / window UI

    └── Active Tab

        └── Split tree

            └── Surface host HWNDs

                ├── D3D11 renderer child HWND

                └── Native per-surface chrome

```



Each terminal surface can retain its own D3D11 swap chain. That preserves the renderer work while enabling:



- [x] Real tabs and tab navigation/reordering: the Win32 runtime now owns a
  `Window -> Tab -> Surface` hierarchy, renders each terminal through its own
  child HWND/D3D11 swap chain, and supports native tab selection, cyclic
  navigation, keyboard and mouse reordering, all close modes, title updates,
  focus/occlusion handoff, and `window-show-tab-bar`/new-tab-position settings.

- [x] Splits, resizing, equalization and zoom: tabs now own the shared immutable
  split tree with stable refcounted surfaces; all directional creation and
  wrapped navigation, pixel resizing, equalization, zoom preservation, pane
  close versus whole-tab close, focus-follows-mouse, native DPI-aware divider
  drag, inactive-pane dimming, and minimize/tab/zoom occlusion transitions are
  implemented and covered by pure, ownership, hidden-HWND, and full regression
  tests.

- [x] Search UI and scrollbars: every split now has an independent native,
  DPI-aware search overlay and system scrollbar. Search preserves Unicode
  queries, supports seeded/debounced search and keyboard or button navigation,
  tracks asynchronous match counts, and remembers a draggable corner. The
  scrollbar follows terminal history without changing the renderer's grid and
  safely maps histories larger than the Win32 integer range.

- [x] Command palette and key-sequence overlays: each Window now owns a native,
  Unicode-searchable command launcher populated from current config commands,
  shortcuts, and live surface jumps with exact-target and destructive-action
  lifetime safety. Each split independently presents its active key-table stack
  and pending sequence in a DPI-aware, nonactivating native indicator.

- [x] Child-exited and read-only overlays

- [x] Tab titles, progress state and tab overview

- [x] Correct focus and accessibility hierarchy



The content-host boundary now gives later IME, accessibility, search, and
transparency work a stable native hierarchy to extend.



### 3. Implement essential Windows input and accessibility



The Win32 runtime now has per-Surface TSF composition, preedit, candidate
geometry, selection-based reconversion, and terminal UI Automation Text/Text2
providers. Terminal text, caret/selection, visible-range, and live-output UIA
events are implemented and covered by pure, ownership, hidden-HWND, and full
native/runtime-none regression tests. Manual assistive-technology/IME
certification remains outstanding.



Required:



- [x] TSF text-store integration for IMEs, marked text, candidate positioning and reconversion.

- [x] UI Automation `Text`/`Text2` providers.

- [x] Caret, selection, visible-range and live-output events.

- [x] Accessible tab and split controls.

- [ ] Testing with Microsoft IMEs, Narrator, Accessibility Insights and common third-party screen readers.



Without this, it cannot reasonably be called parity for international or accessible use.



### 4. Complete Windows platform behavior



The next group makes Ghostty feel native:



- [ ] Per-user named-pipe single-instance IPC; `performIpc` currently always fails: [App.zig](C:/src/ghostty/src/apprt/win32/App.zig:375).

- [ ] Quick terminal using a global hotkey, monitor-aware positioning and focus/autohide policy.

- [ ] PowerShell 5.1/7 integration, plus sensible cmd, WSL, Git Bash/MSYS2, Cygwin and Nushell behavior. Current detection only recognizes Unix-style shell names: [shell_integration.zig](C:/src/ghostty/src/termio/shell_integration.zig:136).

- [ ] Windows toast notifications and command-finished notifications.

- [ ] Taskbar progress, error/paused state and attention flashing.

- [ ] System dark mode, high contrast, DWM titlebar treatment and decoration toggling.

- [ ] Rich clipboard support through `CF_HTML`; currently only `CF_UNICODETEXT` is handled: [Surface.zig](C:/src/ghostty/src/apprt/win32/Surface.zig:207).

- [ ] Visible config-error reporting for Explorer launches, where stderr is invisible.

- [ ] DirectWrite font discovery/fallback eventually, replacing directory-scanning FreeType discovery.



### 5. Finish D3D11 parity



The good news is that the existing D3D11 path already wires text, color glyphs, Kitty graphics, background images and multi-pass custom shaders.



Remaining graphics work:



- [ ] Implement real desktop transparency. The current swap chain uses `DXGI_ALPHA_MODE_IGNORE`, so `background-opacity` cannot work: [Direct3D11.zig](C:/src/ghostty/src/renderer/Direct3D11.zig:563). The right solution is DirectComposition with premultiplied-alpha composition swap chains.

- [ ] Support tearing when `window-vsync=false`; current swap-chain and Present flags never enable it.

- [ ] Add optional D3D debug-layer and InfoQueue validation.

- [ ] Add deterministic WARP render/readback tests, not merely device and swap-chain creation.

- [ ] Test resize/DPI, image placement, custom shaders, alpha blending, device loss and pacing races.

- [ ] Precompile/cache built-in HLSL instead of recompiling every pipeline for every surface.

- [ ] Improve animation pacing beyond the current fixed 120 Hz timer and handle fully occluded windows efficiently.



### 6. Create a real Windows distribution



A supported port needs more than `ghostty.exe`:



- [ ] Portable ZIP containing the required `bin` and `share` layout.

- [ ] Signed and timestamped executable and installer.

- [ ] MSI/WiX or MSIX with stable application identity, shortcuts and uninstall/upgrade behavior.

- [ ] Generated version resources; most fields in [ghostty.rc](C:/src/ghostty/dist/windows/ghostty.rc:10) are currently placeholders.

- [ ] x64 artifacts and ARM64 support.

- [ ] PDB publication, minidump/crash handling and build IDs.

- [ ] Clean Windows 10/11 installation tests.

- [ ] Windows release workflow and eventually Winget metadata.

- [ ] Windows build, configuration, shell and support documentation.



The immediate next milestone should be **Windows hardening**: fix the frame-pacer race, add native D3D11 CI, correct process/command/terminfo behavior, and establish packaged-resource smoke tests. After that, the window/tab/split refactor is the critical path for nearly every visible parity feature.
