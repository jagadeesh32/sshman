// tui/tui.zig — Terminal UI top-level module

pub const renderer = @import("renderer.zig");
pub const input = @import("input.zig");
pub const file_manager = @import("file_manager.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const SessionManager = @import("../core/session.zig").SessionManager;
const AppConfig = @import("../config/config.zig").AppConfig;
const SftpManager = @import("../sftp/sftp.zig").SftpManager;

pub const ViewMode = enum {
    sessions,
    file_manager,
    help,
    new_session_dialog,
};

/// Global keybinding actions
pub const Action = enum {
    quit,
    new_session,
    close_session,
    split_vertical,
    split_horizontal,
    next_session,
    prev_session,
    open_file_manager,
    close_file_manager,
    broadcast_toggle,
    help_toggle,
    navigate_up,
    navigate_down,
    enter,
    escape,
    upload,
    download,
    tab_switch,
    none,
};

/// The main TUI application state
pub const TuiApp = struct {
    allocator: Allocator,
    session_mgr: *SessionManager,
    config: *AppConfig,
    sftp: SftpManager,
    view_mode: ViewMode,
    running: bool,
    selected_index: usize,
    fm: file_manager.FileManager,
    dialog_input: std.ArrayList(u8),
    dialog_field: u8, // 0=name, 1=host, 2=user, 3=port
    dialog_fields: [4][]const u8,

    pub fn init(allocator: Allocator, session_mgr: *SessionManager, config: *AppConfig) TuiApp {
        return TuiApp{
            .allocator = allocator,
            .session_mgr = session_mgr,
            .config = config,
            .sftp = SftpManager.init(allocator),
            .view_mode = .sessions,
            .running = true,
            .selected_index = 0,
            .fm = file_manager.FileManager.init(allocator),
            .dialog_input = .empty,
            .dialog_field = 0,
            .dialog_fields = .{ "", "", "", "" },
        };
    }

    pub fn deinit(self: *TuiApp) void {
        self.clearDialogFields();
        self.dialog_input.deinit(self.allocator);
        self.fm.deinit();
    }

    pub fn clearDialogFields(self: *TuiApp) void {
        for (&self.dialog_fields) |*field| {
            if (field.len > 0) {
                self.allocator.free(field.*);
                field.* = "";
            }
        }
    }

    /// Map a keypress to an action
    pub fn mapKey(self: *TuiApp, ch: i32) Action {
        _ = self;
        if (ch == 14) return .new_session;
        if (ch == 23) return .close_session;
        if (ch == 19) return .split_vertical;
        if (ch == 2) return .broadcast_toggle;
        if (ch == 6) return .open_file_manager;
        if (ch == '\t') return .tab_switch;
        if (ch == 8) return .help_toggle;
        if (ch == renderer.KEY_UP or ch == 'k') return .navigate_up;
        if (ch == renderer.KEY_DOWN or ch == 'j') return .navigate_down;
        if (ch == '\n' or ch == 13) return .enter;
        if (ch == 27 or ch == 'q') return .escape;
        if (ch == 'u') return .upload;
        if (ch == 'd') return .download;
        return .none;
    }
};
