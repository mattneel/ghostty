//! Native Windows application runtime.

pub const App = @import("win32/App.zig");
pub const Surface = @import("win32/Surface.zig");
pub const Tab = @import("win32/Tab.zig");
pub const Window = @import("win32/Window.zig");
pub const TabModel = @import("win32/TabModel.zig");
pub const SplitLayout = @import("win32/SplitLayout.zig");

pub const resourcesDir = @import("../os/main.zig").resourcesDir;
