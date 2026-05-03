// tui/input.zig — Input handling and keybinding dispatch

const std = @import("std");
const renderer = @import("renderer.zig");
const TuiApp = @import("tui.zig").TuiApp;
const Action = @import("tui.zig").Action;
const SshConnection = @import("../ssh/ssh.zig").SshConnection;
const SessionConfig = @import("../config/config.zig").SessionConfig;
const SessionState = @import("../core/session.zig").SessionState;

/// Process a single keypress and return the resulting action
pub fn processInput(app: *TuiApp, ch: i32) Action {
    switch (app.view_mode) {
        .new_session_dialog => return processDialogInput(app, ch),
        .help => {
            if (ch == 27 or ch == 'q' or ch == 8) {
                app.view_mode = .sessions;
                return .none;
            }
            return .none;
        },
        else => {
            const action = app.mapKey(ch);
            if (action == .none and app.view_mode == .sessions) {
                sendRawInput(app, ch);
            }
            return action;
        },
    }
}

/// Handle input in the new-session dialog
fn replaceDialogField(app: *TuiApp) !void {
    const idx = app.dialog_field;
    if (app.dialog_fields[idx].len > 0) {
        app.allocator.free(app.dialog_fields[idx]);
        app.dialog_fields[idx] = "";
    }
    app.dialog_fields[idx] = try app.dialog_input.toOwnedSlice(app.allocator);
}

fn sendRawInput(app: *TuiApp, ch: i32) void {
    if (ch < 0 or ch > 255) return;
    const byte: u8 = @intCast(ch);
    const data = [_]u8{byte};
    var ssh = SshConnection.init(app.allocator);

    if (app.session_mgr.broadcast_mode) {
        for (app.session_mgr.sessions.items) |session| {
            if (session.state == .connected) {
                if (session.pty_fd) |fd| ssh.writeInput(fd, &data) catch {};
            }
        }
    } else if (app.session_mgr.getActiveSession()) |session| {
        if (session.state == .connected) {
            if (session.pty_fd) |fd| ssh.writeInput(fd, &data) catch {};
        }
    }
}

fn processDialogInput(app: *TuiApp, ch: i32) Action {
    if (ch == 27) {
        app.view_mode = .sessions;
        app.dialog_input.clearRetainingCapacity();
        app.clearDialogFields();
        return .none;
    }
    if (ch == '\t') {
        replaceDialogField(app) catch {};
        app.dialog_field = (app.dialog_field + 1) % 4;
        const existing = app.dialog_fields[app.dialog_field];
        app.dialog_input.clearRetainingCapacity();
        app.dialog_input.appendSlice(app.allocator, existing) catch {};
        return .none;
    }
    if (ch == '\n' or ch == 13) {
        replaceDialogField(app) catch {};
        return .enter;
    }
    if (ch == 127 or ch == 8) {
        if (app.dialog_input.items.len > 0) {
            _ = app.dialog_input.pop();
        }
        return .none;
    }
    if (ch >= 32 and ch < 127) {
        app.dialog_input.append(app.allocator, @intCast(ch)) catch {};
        return .none;
    }
    return .none;
}

/// Execute an action, returning true if the app should continue running
pub fn executeAction(app: *TuiApp, action: Action) bool {
    switch (action) {
        .quit => {
            app.running = false;
            return false;
        },
        .help_toggle => {
            app.view_mode = if (app.view_mode == .help) .sessions else .help;
        },
        .new_session => {
            app.view_mode = .new_session_dialog;
            app.dialog_field = 0;
            app.dialog_input.clearRetainingCapacity();
            app.clearDialogFields();
        },
        .close_session => {
            if (app.session_mgr.getActiveSession()) |session| {
                app.session_mgr.removeSession(session.id);
            }
            if (app.session_mgr.count() == 0) {
                app.view_mode = .sessions;
            }
        },
        .tab_switch => {
            if (app.view_mode == .file_manager) {
                app.fm.switchPane();
            } else {
                app.session_mgr.switchToNext();
            }
        },
        .navigate_up => {
            if (app.view_mode == .file_manager) {
                app.fm.moveUp();
            } else if (app.selected_index > 0) app.selected_index -= 1;
        },
        .navigate_down => {
            if (app.view_mode == .file_manager) {
                app.fm.moveDown();
            } else {
                const cnt = app.session_mgr.count();
                if (app.selected_index + 1 < cnt) app.selected_index += 1;
            }
        },
        .enter => {
            if (app.view_mode == .new_session_dialog) {
                const name = app.dialog_fields[0];
                const host = app.dialog_fields[1];
                const user = if (app.dialog_fields[2].len > 0) app.dialog_fields[2] else app.config.default_user;
                const port_str = if (app.dialog_fields[3].len > 0) app.dialog_fields[3] else "22";
                const port = std.fmt.parseInt(u16, port_str, 10) catch 22;

                if (name.len > 0 and host.len > 0) {
                    const config = SessionConfig{
                        .name = name,
                        .host = host,
                        .port = port,
                        .user = user,
                        .identity_file = null,
                        .ssh_config_host = null,
                    };
                    app.config.addSession(name, host, port, user, null) catch {};
                    const session = app.session_mgr.createSession(name, config) catch {
                        app.view_mode = .sessions;
                        return true;
                    };

                    var ssh = SshConnection.init(app.allocator);
                    const handle = ssh.connect(config) catch {
                        session.state = .err;
                        app.view_mode = .sessions;
                        return true;
                    };
                    session.pty_fd = handle.master_fd;
                    session.pid = handle.pid;
                    session.state = .connected;

                    app.view_mode = .sessions;
                }
            } else if (app.view_mode == .file_manager) {
                app.fm.openSelected(if (app.session_mgr.getActiveSession()) |s| s.config else null) catch {};
            } else if (app.view_mode == .sessions) {
                if (app.session_mgr.getActiveSession()) |active| {
                    if (active.state == .connected and active.pty_fd != null) {
                        sendRawInput(app, '\n');
                        return true;
                    }
                }
                if (app.selected_index < app.session_mgr.count()) {
                    const session = app.session_mgr.sessions.items[app.selected_index];
                    if (session.state == .disconnected) {
                        var ssh = SshConnection.init(app.allocator);
                        const handle = ssh.connect(session.config) catch {
                            session.state = .err;
                            return true;
                        };
                        session.pty_fd = handle.master_fd;
                        session.pid = handle.pid;
                        session.state = .connected;
                        app.session_mgr.active_session_id = session.id;
                    } else {
                        app.session_mgr.active_session_id = session.id;
                    }
                }
            }
        },
        .open_file_manager => {
            app.view_mode = if (app.view_mode == .file_manager) .sessions else .file_manager;
            if (app.view_mode == .file_manager) {
                app.fm.refreshLocal() catch {};
                if (app.fm.remote_path.items.len == 0) {
                    app.fm.remote_path.appendSlice(app.allocator, ".") catch {};
                }
                if (app.session_mgr.getActiveSession()) |session| {
                    app.fm.refreshRemote(session.config) catch {};
                }
            }
        },
        .close_file_manager => {
            app.view_mode = .sessions;
        },
        .broadcast_toggle => {
            app.session_mgr.broadcast_mode = !app.session_mgr.broadcast_mode;
        },
        .upload => {
            if (app.view_mode == .file_manager) {
                if (app.session_mgr.getActiveSession()) |session| {
                    app.fm.uploadSelected(session.config) catch {};
                }
            }
        },
        .download => {
            if (app.view_mode == .file_manager) {
                if (app.session_mgr.getActiveSession()) |session| {
                    app.fm.downloadSelected(session.config) catch {};
                }
            }
        },
        .split_vertical, .split_horizontal => {
            // TODO: Implement pane splitting
        },
        .escape => {
            if (app.view_mode == .help or app.view_mode == .file_manager) {
                app.view_mode = .sessions;
            } else if (app.session_mgr.count() == 0) {
                app.running = false;
                return false;
            }
        },
        .none, .prev_session, .next_session => {},
    }
    return true;
}
