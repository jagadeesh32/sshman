// tui/renderer.zig — Low-level ncurses rendering wrappers
//
// Wraps ncurses functions for Zig using @cImport.

const std = @import("std");
const c = @cImport({
    @cInclude("ncurses.h");
});

// Key constants
pub const KEY_UP = c.KEY_UP;
pub const KEY_DOWN = c.KEY_DOWN;
pub const KEY_LEFT = c.KEY_LEFT;
pub const KEY_RIGHT = c.KEY_RIGHT;
pub const KEY_PPAGE = c.KEY_PPAGE;
pub const KEY_NPAGE = c.KEY_NPAGE;
pub const KEY_HOME = c.KEY_HOME;
pub const KEY_END = c.KEY_END;
pub const KEY_ENTER = c.KEY_ENTER;
pub const KEY_RESIZE = c.KEY_RESIZE;

/// Color pair IDs
pub const ColorPair = enum(u16) {
    normal = 1,
    highlight = 2,
    status_bar = 3,
    sidebar = 4,
    sidebar_active = 5,
    border = 6,
    err = 7,
    success = 8,
    dialog = 9,
    file_local = 10,
    file_remote = 11,
};

/// Initialize ncurses and our color scheme
pub fn init() void {
    _ = c.initscr();
    _ = c.cbreak();
    _ = c.noecho();
    _ = c.curs_set(0);
    _ = c.keypad(c.stdscr, true);
    _ = c.nodelay(c.stdscr, true);
    _ = c.set_escdelay(25);

    if (c.has_colors()) {
        _ = c.start_color();
        _ = c.use_default_colors();

        _ = c.init_pair(1, c.COLOR_WHITE, -1);        // normal text
        _ = c.init_pair(2, c.COLOR_BLACK, c.COLOR_CYAN); // selected item
        _ = c.init_pair(3, c.COLOR_WHITE, c.COLOR_BLUE); // status/header bars
        _ = c.init_pair(4, c.COLOR_CYAN, -1);         // sidebar labels
        _ = c.init_pair(5, c.COLOR_BLACK, c.COLOR_GREEN); // active session
        _ = c.init_pair(6, c.COLOR_BLUE, -1);         // borders
        _ = c.init_pair(7, c.COLOR_RED, -1);          // errors
        _ = c.init_pair(8, c.COLOR_GREEN, -1);        // success/connected
        _ = c.init_pair(9, c.COLOR_BLACK, c.COLOR_YELLOW); // dialogs
        _ = c.init_pair(10, c.COLOR_GREEN, -1);       // local files
        _ = c.init_pair(11, c.COLOR_MAGENTA, -1);     // remote files
    }
}

/// Shutdown ncurses
pub fn shutdown() void {
    _ = c.endwin();
}

/// Get terminal dimensions
pub fn getDimensions() struct { w: i32, h: i32 } {
    var max_y: c_int = 0;
    var max_x: c_int = 0;
    // getmaxyx is a macro that can't be translated by Zig; use getmaxyx as getmaxy+getmaxx
    max_y = c.getmaxy(c.stdscr);
    max_x = c.getmaxx(c.stdscr);
    return .{ .w = max_x, .h = max_y };
}

/// Clear screen
pub fn clear() void {
    _ = c.wclear(c.stdscr);
}

/// Refresh screen
pub fn refresh() void {
    _ = c.wrefresh(c.stdscr);
}

/// Read a keypress (non-blocking, returns -1 if nothing available)
pub fn getch() i32 {
    return c.getch();
}

/// Move cursor and print
pub fn mvPrint(y: i32, x: i32, comptime fmt: []const u8, args: anytype) void {
    const buf_len = 4096;
    var buf: [buf_len]u8 = undefined;
    const slice = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = c.mvaddnstr(y, x, slice.ptr, @as(c_int, @intCast(slice.len)));
}

/// Set color pair
pub fn setColor(pair: ColorPair) void {
    _ = c.attron(c.COLOR_PAIR(@intFromEnum(pair)));
}

/// Unset color pair
pub fn unsetColor(pair: ColorPair) void {
    _ = c.attroff(c.COLOR_PAIR(@intFromEnum(pair)));
}

/// Draw a horizontal line
pub fn hLine(y: i32, x: i32, width: i32, ch: i32) void {
    _ = c.mvhline(y, x, @as(c.chtype, @intCast(ch)), width);
}

/// Draw a vertical line
pub fn vLine(y: i32, x: i32, height: i32, ch: i32) void {
    _ = c.mvvline(y, x, @as(c.chtype, @intCast(ch)), height);
}

/// Draw a box border using simple ASCII characters
pub fn drawBox(y: i32, x: i32, h: i32, w: i32) void {
    // Top
    _ = c.mvaddch(y, x, '+');
    _ = c.mvaddch(y, x + w, '+');
    _ = c.mvhline(y, x + 1, '-', w - 1);
    // Bottom
    _ = c.mvaddch(y + h, x, '+');
    _ = c.mvaddch(y + h, x + w, '+');
    _ = c.mvhline(y + h, x + 1, '-', w - 1);
    // Sides
    _ = c.mvvline(y + 1, x, '|', h - 1);
    _ = c.mvvline(y + 1, x + w, '|', h - 1);
}

/// Draw the status bar and inline key hints.
pub fn drawStatusBar(h: i32, w: i32, active_session: ?[]const u8, broadcast: bool, latency_us: u64, view: []const u8) void {
    setColor(.status_bar);
    hLine(h - 1, 0, w, ' ');

    if (active_session) |name| {
        mvPrint(h - 1, 1, " {s}  session:{s}  latency:{d}us", .{ viewIcon(view), name, latency_us });
    } else {
        mvPrint(h - 1, 1, " {s}  SSH Manager  no active session", .{viewIcon(view)});
    }

    if (broadcast) {
        mvPrint(h - 1, @max(1, w - 22), " BROADCAST ON ", .{});
    } else if (w > 68) {
        mvPrint(h - 1, w - 58, " Ctrl+N new  Tab switch  Ctrl+F files  Ctrl+H help ", .{});
    }

    unsetColor(.status_bar);
}

fn viewIcon(view: []const u8) []const u8 {
    if (std.mem.eql(u8, view, "file_manager")) return "FILES";
    if (std.mem.eql(u8, view, "help")) return "HELP";
    if (std.mem.eql(u8, view, "new_session_dialog")) return "NEW";
    return "SSH";
}

/// Draw the session tabs at the top.
pub fn drawSessionTabs(w: i32, session_names: []const []const u8, active_index: ?usize) void {
    setColor(.status_bar);
    hLine(0, 0, w, ' ');
    mvPrint(0, 1, " sshman ", .{});
    unsetColor(.status_bar);

    var x: i32 = 10;
    for (session_names, 0..) |name, i| {
        const remaining = w - x - 1;
        if (remaining <= 4) break;
        if (active_index != null and i == active_index.?) {
            setColor(.sidebar_active);
            mvPrint(0, x, " {d}:{s} ", .{ i + 1, name });
            unsetColor(.sidebar_active);
        } else {
            setColor(.border);
            mvPrint(0, x, " {d}:{s} ", .{ i + 1, name });
            unsetColor(.border);
        }
        x += @as(i32, @intCast(name.len)) + 6;
    }
}

/// Draw the session list sidebar.
pub fn drawSidebar(h: i32, w_sidebar: i32, session_names: []const []const u8, active_index: ?usize, selected_index: usize) void {
    setColor(.border);
    drawBox(1, 0, h - 3, w_sidebar);
    mvPrint(1, 2, " Sessions ", .{});
    unsetColor(.border);

    setColor(.sidebar);
    mvPrint(2, 2, "Enter connect/open", .{});
    mvPrint(3, 2, "Ctrl+W close", .{});
    unsetColor(.sidebar);

    const first_row: i32 = 5;
    const inner_h = h - first_row - 2;

    if (session_names.len == 0) {
        setColor(.sidebar);
        mvPrint(first_row, 2, "No sessions yet", .{});
        mvPrint(first_row + 1, 2, "Press Ctrl+N", .{});
        unsetColor(.sidebar);
        return;
    }

    for (0..@intCast(inner_h)) |i| {
        if (i >= session_names.len) break;
        const y: i32 = @intCast(first_row + i);
        const marker = if (active_index != null and i == active_index.?) "●" else " ";

        if (i == selected_index) {
            setColor(.highlight);
            mvPrint(y, 1, " {s} {s:<18}", .{ marker, session_names[i] });
            unsetColor(.highlight);
        } else if (active_index != null and i == active_index.?) {
            setColor(.success);
            mvPrint(y, 2, "{s} {s}", .{ marker, session_names[i] });
            unsetColor(.success);
        } else {
            setColor(.sidebar);
            mvPrint(y, 2, "  {s}", .{session_names[i]});
            unsetColor(.sidebar);
        }
    }
}

/// Draw a pane with SSH terminal output.
pub fn drawTerminalPane(y: i32, x: i32, h: i32, w: i32, scrollback: []const u8, title: []const u8) void {
    setColor(.border);
    drawBox(y, x, h, w);

    if (title.len > 0) {
        setColor(.status_bar);
        const title_x = x + @max(2, @divTrunc(w - @as(i32, @intCast(title.len)) - 4, 2));
        mvPrint(y, title_x, " {s} ", .{title});
        unsetColor(.status_bar);
        setColor(.border);
    }
    unsetColor(.border);

    const inner_h = h - 2;
    if (scrollback.len == 0) {
        setColor(.sidebar);
        const msg = "Terminal output will appear here";
        mvPrint(y + @divTrunc(inner_h, 2), x + @max(2, @divTrunc(w - @as(i32, @intCast(msg.len)), 2)), "{s}", .{msg});
        unsetColor(.sidebar);
        return;
    }

    // Split scrollback into lines.
    var line_count: usize = 0;
    var line_starts = std.ArrayList(usize).initCapacity(std.heap.c_allocator, 256) catch return;
    defer line_starts.deinit(std.heap.c_allocator);
    line_starts.append(std.heap.c_allocator, 0) catch {};

    for (scrollback, 0..) |ch, i| {
        if (ch == '\n') {
            line_count += 1;
            line_starts.append(std.heap.c_allocator, i + 1) catch {};
        }
    }
    if (scrollback[scrollback.len - 1] != '\n') line_count += 1;

    const line_start_idx = if (line_count > inner_h) line_count - @as(usize, @intCast(inner_h)) else 0;

    setColor(.normal);
    for (line_start_idx..line_count) |li| {
        const row: i32 = y + 1 + @as(i32, @intCast(li - line_start_idx));
        if (row >= y + h) break;
        const start = line_starts.items[li];
        const end = if (li + 1 < line_starts.items.len) line_starts.items[li + 1] - 1 else scrollback.len;
        var line = if (end > start) scrollback[start..end] else "";
        line = std.mem.trim(u8, line, "\r");
        const display_len = @min(line.len, @as(usize, @intCast(@max(1, w - 2))));
        mvPrint(row, x + 1, "{s}", .{line[0..display_len]});
    }
    unsetColor(.normal);
}

/// Draw help overlay
pub fn drawHelp(h: i32, w: i32) void {
    const help_w: i32 = 52;
    const help_h: i32 = 20;
    const start_y = @divTrunc(h - help_h, 2);
    const start_x = @divTrunc(w - help_w, 2);

    setColor(.dialog);
    drawBox(start_y, start_x, help_h, help_w);

    const title = " SSH Manager - Keybindings ";
    mvPrint(start_y, start_x + @divTrunc(help_w - @as(i32, @intCast(title.len)), 2), "{s}", .{title});

    const Binding = struct { key: []const u8, desc: []const u8 };
    const bindings = [_]Binding{
        .{ .key = "Ctrl+N", .desc = "New session" },
        .{ .key = "Ctrl+W", .desc = "Close session" },
        .{ .key = "Ctrl+S", .desc = "Split pane vertical" },
        .{ .key = "Ctrl+B", .desc = "Toggle broadcast mode" },
        .{ .key = "Ctrl+F", .desc = "Open file manager" },
        .{ .key = "Ctrl+H", .desc = "Toggle this help" },
        .{ .key = "Tab", .desc = "Switch to next session" },
        .{ .key = "j/k/Up/Down", .desc = "Navigate session list" },
        .{ .key = "Enter", .desc = "Connect / Send newline / Open dir" },
        .{ .key = "u", .desc = "Upload file (file manager)" },
        .{ .key = "d", .desc = "Download file (file manager)" },
        .{ .key = "q/Esc", .desc = "Close dialog / Quit" },
    };

    setColor(.normal);
    for (bindings, 0..) |binding, i| {
        const row: i32 = @intCast(start_y + 2 + @as(i32, @intCast(i)));
        setColor(.highlight);
        mvPrint(row, start_x + 3, " {s:<12}", .{binding.key});
        unsetColor(.highlight);
        mvPrint(row, start_x + 18, " {s}", .{binding.desc});
    }

    unsetColor(.dialog);
}

/// Draw the new session dialog
pub fn drawNewSessionDialog(h: i32, w: i32, fields: [4][]const u8, active_field: u8, input_buf: []const u8) void {
    const dlg_w: i32 = 50;
    const dlg_h: i32 = 12;
    const sy = @divTrunc(h - dlg_h, 2);
    const sx = @divTrunc(w - dlg_w, 2);

    setColor(.dialog);
    drawBox(sy, sx, dlg_h, dlg_w);

    mvPrint(sy, sx + @divTrunc(dlg_w - 20, 2), " New SSH Session ", .{});

    const labels = [_][]const u8{ "Session Name:", "Host:", "User:", "Port:" };
    setColor(.normal);
    for (labels, 0..) |label, i| {
        const row: i32 = @intCast(sy + 2 + @as(i32, @intCast(i)) * 2);
        mvPrint(row, sx + 3, "{s}", .{label});
        const value = fields[i];
        if (i == active_field) {
            setColor(.highlight);
            mvPrint(row, sx + 18, "{s}_", .{input_buf});
            unsetColor(.highlight);
        } else {
            mvPrint(row, sx + 18, "{s}", .{value});
        }
    }

    mvPrint(sy + dlg_h - 1, sx + 3, " Enter:Connect  Tab:Next field  Esc:Cancel ", .{});
    unsetColor(.dialog);
}
