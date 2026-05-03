// src/main.zig — Entry point for the SSH Manager TUI application
//
// Architecture overview:
//   config/  → Parses ~/.ssh/config and app config files
//   core/    → Session lifecycle, pane layout management
//   ssh/     → Spawns SSH subprocesses with PTYs
//   tui/     → ncurses-based rendering and input handling
//   sftp/    → File transfer operations via scp/sftp

const std = @import("std");
const config_mod = @import("config/config.zig");
const core = @import("core/session.zig");
const SessionState = @import("core/session.zig").SessionState;
const ssh_mod = @import("ssh/ssh.zig");
const tui_mod = @import("tui/tui.zig");
const renderer = @import("tui/renderer.zig");
const input = @import("tui/input.zig");

pub fn main() !void {
    const allocator = std.heap.c_allocator;

    // Load configuration
    var app_config = config_mod.AppConfig.init(allocator) catch |err| {
        std.debug.print("Failed to initialize config: {}\n", .{err});
        return;
    };
    defer app_config.deinit();

    app_config.parseSshConfig() catch {};
    app_config.loadSessions() catch {};
    app_config.ensureConfigDir() catch {};

    // Initialize session manager and restore saved session definitions as disconnected sessions.
    var session_mgr = core.SessionManager.init(allocator);
    defer session_mgr.deinit();
    for (app_config.sessions.items) |saved| {
        _ = session_mgr.createSession(saved.name, saved) catch {};
    }
    if (session_mgr.sessions.items.len > 0) {
        session_mgr.active_session_id = session_mgr.sessions.items[0].id;
    }

    // Initialize TUI
    var app = tui_mod.TuiApp.init(allocator, &session_mgr, &app_config);
    defer app.deinit();

    renderer.init();
    defer renderer.shutdown();

    // ── Main event loop ──────────────────────────────────────────────
    while (app.running) {
        // ── Input handling ──
        const ch = renderer.getch();
        if (ch != -1) {
            const action = input.processInput(&app, ch);
            if (!input.executeAction(&app, action)) break;
        }

        // ── Read SSH output from active sessions ──
        for (session_mgr.sessions.items) |session| {
            if (session.pty_fd) |fd| {
                var buf: [4096]u8 = undefined;
                const n = std.posix.read(fd, &buf) catch |err| switch (err) {
                    error.WouldBlock => 0,
                    else => 0,
                };
                if (n > 0) {
                    session.scrollback.appendSlice(allocator, buf[0..n]) catch {};
                    // Keep scrollback bounded (max 1MB)
                    if (session.scrollback.items.len > 1024 * 1024) {
                        // Trim scrollback to keep it bounded
                        const keep_from = session.scrollback.items.len - 512 * 1024;
                        const trimmed = session.scrollback.items[keep_from..];
                        const new_buf = allocator.dupe(u8, trimmed) catch continue;
                        session.scrollback.deinit(allocator);
                        session.scrollback = .{ .items = new_buf, .capacity = new_buf.len };
                    }
                }
                // Check if child process exited.
                if (session.pid) |pid| {
                    const result = std.posix.system.waitpid(pid, null, std.posix.W.NOHANG);
                    if (result != 0) {
                        _ = std.posix.system.close(fd);
                        session.state = .disconnected;
                        session.pty_fd = null;
                        session.pid = null;
                    }
                }
            }
        }

        // ── Render ──
        const dims = renderer.getDimensions();
        if (dims.w < 60 or dims.h < 16) {
            renderer.clear();
            renderer.mvPrint(0, 0, "Terminal too small (need >= 60x16)", .{});
            renderer.refresh();
            continue;
        }

        renderer.clear();

        switch (app.view_mode) {
            .sessions => renderSessionView(&app, dims.h, dims.w),
            .file_manager => renderFileManagerView(&app, dims.h, dims.w),
            .help => {
                renderSessionView(&app, dims.h, dims.w);
                renderer.drawHelp(dims.h, dims.w);
            },
            .new_session_dialog => {
                renderSessionView(&app, dims.h, dims.w);
                renderer.drawNewSessionDialog(
                    dims.h,
                    dims.w,
                    app.dialog_fields,
                    app.dialog_field,
                    app.dialog_input.items,
                );
            },
        }

        renderer.refresh();

        // Frame rate limiting (~60fps)
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 16 * 1_000_000 };
        _ = std.c.nanosleep(&ts, null);
    }

    // Save config on exit
    app_config.saveSessions() catch {};
}

/// Render the main session view (sidebar + terminal pane + status bar)
fn renderSessionView(app: *tui_mod.TuiApp, h: i32, w: i32) void {
    const sidebar_w: i32 = if (w >= 110) 30 else 24;
    const term_x = sidebar_w + 1;
    const term_w = w - sidebar_w - 2;
    const term_h = h - 3;

    // Collect session names
    var names = std.ArrayList([]const u8).initCapacity(allocator_fixed(), app.session_mgr.count()) catch return;
    defer names.deinit(allocator_fixed());
    for (app.session_mgr.sessions.items) |s| {
        names.append(allocator_fixed(), s.name) catch {};
    }

    var active_idx: ?usize = null;
    for (app.session_mgr.sessions.items, 0..) |s, i| {
        if (s.id == app.session_mgr.active_session_id) {
            active_idx = i;
            break;
        }
    }

    // Session tabs at top
    if (names.items.len > 0) {
        renderer.drawSessionTabs(w, names.items, active_idx);
    } else {
        renderer.drawSessionTabs(w, names.items, active_idx);
    }

    // Sidebar
    renderer.drawSidebar(h, sidebar_w, names.items, active_idx, app.selected_index);

    // Terminal pane
    if (app.session_mgr.getActiveSession()) |session| {
        renderer.drawTerminalPane(
            1,
            term_x,
            term_h,
            term_w,
            session.scrollback.items,
            session.name,
        );

        switch (session.state) {
            .connecting => {
                renderer.setColor(.dialog);
                renderer.mvPrint(@divFloor(term_h, 2), term_x + @divFloor(term_w, 2) - 8, " Connecting...", .{});
                renderer.unsetColor(.dialog);
            },
            .err => {
                renderer.setColor(.err);
                renderer.mvPrint(@divFloor(term_h, 2), term_x + @divFloor(term_w, 2) - 8, " Connection Error", .{});
                renderer.unsetColor(.err);
            },
            .disconnected => {
                renderer.setColor(.err);
                renderer.mvPrint(@divFloor(term_h, 2), term_x + @divFloor(term_w, 2) - 8, " Disconnected", .{});
                renderer.unsetColor(.err);
            },
            .connected => {},
        }

        renderer.drawStatusBar(
            h,
            w,
            session.name,
            app.session_mgr.broadcast_mode,
            session.last_latency_us,
            @tagName(app.view_mode),
        );
    } else {
        renderer.drawTerminalPane(1, term_x, term_h, term_w, "", "Welcome");

        const center_y = @divFloor(term_h, 2);
        const center_x = term_x + @divFloor(term_w, 2);
        renderer.setColor(.success);
        renderer.mvPrint(center_y - 4, center_x - 19, "Welcome to sshman", .{});
        renderer.unsetColor(.success);
        renderer.setColor(.normal);
        renderer.mvPrint(center_y - 2, center_x - 24, "A keyboard-first SSH session manager for your terminal", .{});
        renderer.mvPrint(center_y, center_x - 18, "Ctrl+N  Create and connect a session", .{});
        renderer.mvPrint(center_y + 1, center_x - 18, "Ctrl+F  Open two-pane file manager", .{});
        renderer.mvPrint(center_y + 2, center_x - 18, "Ctrl+H  View help and keybindings", .{});
        renderer.unsetColor(.normal);

        // Draw SSH config hosts
        if (app.config.ssh_config_entries.items.len > 0) {
            renderer.setColor(.border);
            renderer.mvPrint(center_y + 5, center_x - 18, "Hosts from ~/.ssh/config:", .{});
            renderer.unsetColor(.border);
            for (app.config.ssh_config_entries.items, 0..) |entry, i| {
                if (i >= 10) break;
                const row: i32 = center_y + 6 + @as(i32, @intCast(i));
                renderer.mvPrint(row, center_x - 16, "- {s} ({s})", .{
                    entry.host_alias,
                    entry.hostname orelse entry.host_alias,
                });
            }
        }

        renderer.drawStatusBar(h, w, null, false, 0, @tagName(app.view_mode));
    }
}

/// Render the file manager view
fn renderFileManagerView(app: *tui_mod.TuiApp, h: i32, w: i32) void {
    renderer.setColor(.status_bar);
    renderer.hLine(0, 0, w, ' ');
    renderer.mvPrint(0, 1, " SFTP File Manager - {s}", .{
        if (app.session_mgr.getActiveSession()) |s| s.name else "No session",
    });
    renderer.unsetColor(.status_bar);

    app.fm.draw(h, w);

    renderer.drawStatusBar(h, w, if (app.session_mgr.getActiveSession()) |s| s.name else null, false, 0, "file_manager");
}

/// Simple allocator wrapper for temporary use in render functions
fn allocator_fixed() std.mem.Allocator {
    return std.heap.c_allocator;
}
