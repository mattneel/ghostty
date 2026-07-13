//! Native Windows application runtime.

pub const App = @import("win32/App.zig");
pub const IpcProtocol = @import("win32/IpcProtocol.zig");
pub const Accessibility = @import("win32/Accessibility.zig");
pub const Surface = @import("win32/Surface.zig");
pub const Tab = @import("win32/Tab.zig");
pub const Window = @import("win32/Window.zig");
pub const TabModel = @import("win32/TabModel.zig");
pub const SplitLayout = @import("win32/SplitLayout.zig");
pub const ControlFont = @import("win32/ControlFont.zig");
pub const FocusModel = @import("win32/FocusModel.zig");
pub const FocusRestore = @import("win32/FocusRestore.zig");
pub const TsfModel = @import("win32/TsfModel.zig");
pub const TsfManager = @import("win32/TsfManager.zig");
pub const TsfTextStore = @import("win32/TsfTextStore.zig");
pub const UiaTextSnapshot = @import("win32/UiaTextSnapshot.zig");
pub const UiaTextEvents = @import("win32/UiaTextEvents.zig");
pub const UiaTextRangeModel = @import("win32/UiaTextRangeModel.zig");
pub const UiaTextRange = @import("win32/UiaTextRange.zig");
pub const UiaTextProvider = @import("win32/UiaTextProvider.zig");
pub const UiaChromeModel = @import("win32/UiaChromeModel.zig");
pub const UiaChromeProvider = @import("win32/UiaChromeProvider.zig");
pub const ScrollbarModel = @import("win32/ScrollbarModel.zig");
pub const Scrollbar = @import("win32/Scrollbar.zig");
pub const SearchModel = @import("win32/SearchModel.zig");
pub const SearchOverlay = @import("win32/SearchOverlay.zig");
pub const KeyLabel = @import("win32/KeyLabel.zig");
pub const KeyStateModel = @import("win32/KeyStateModel.zig");
pub const KeyStateOverlay = @import("win32/KeyStateOverlay.zig");
pub const CommandPaletteModel = @import("win32/CommandPaletteModel.zig");
pub const CommandPalette = @import("win32/CommandPalette.zig");
pub const TitleState = @import("win32/TitleState.zig");
pub const TitleEditor = @import("win32/TitleEditor.zig");
pub const ProgressModel = @import("win32/ProgressModel.zig");
pub const ProgressOverlay = @import("win32/ProgressOverlay.zig");
pub const TabOverviewModel = @import("win32/TabOverviewModel.zig");
pub const TabOverview = @import("win32/TabOverview.zig");
pub const ChildExitedModel = @import("win32/ChildExitedModel.zig");
pub const ReadonlyOverlay = @import("win32/ReadonlyOverlay.zig");
pub const ChildExitedOverlay = @import("win32/ChildExitedOverlay.zig");

test {
    _ = @import("win32/UiaTestFixtures.zig");
    _ = IpcProtocol;
    _ = UiaTextSnapshot;
    _ = UiaTextEvents;
    _ = UiaTextRangeModel;
    _ = UiaTextRange;
    _ = UiaTextProvider;
    _ = UiaChromeModel;
    _ = UiaChromeProvider;
}

pub const resourcesDir = @import("../os/main.zig").resourcesDir;
