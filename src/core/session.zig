// core/session.zig — Session manager: lifecycle, switching, layout persistence
//
// Each active SSH session is tracked here with its PTY fd, name, and state.

const std = @import("std");
const Allocator = std.mem.Allocator;
const SessionConfig = @import("../config/config.zig").SessionConfig;

fn cloneSessionConfig(allocator: Allocator, config: SessionConfig) !SessionConfig {
    return .{
        .name = try allocator.dupe(u8, config.name),
        .host = try allocator.dupe(u8, config.host),
        .port = config.port,
        .user = try allocator.dupe(u8, config.user),
        .identity_file = if (config.identity_file) |f| try allocator.dupe(u8, f) else null,
        .ssh_config_host = if (config.ssh_config_host) |h| try allocator.dupe(u8, h) else null,
    };
}

/// State of an SSH session
pub const SessionState = enum {
    connecting,
    connected,
    disconnected,
    err,
};

/// An active SSH session with its PTY and metadata
pub const Session = struct {
    id: u32,
    name: []const u8,
    config: SessionConfig,
    state: SessionState,
    pty_fd: ?i32, // master fd of the PTY (-1 if not connected)
    pid: ?std.posix.pid_t, // child process PID
    scrollback: std.ArrayList(u8), // captured output buffer
    last_latency_us: u64, // last measured round-trip in microseconds

    pub fn init(id: u32, name: []const u8, config: SessionConfig) Session {
        return Session{
            .id = id,
            .name = name,
            .config = config,
            .state = .disconnected,
            .pty_fd = null,
            .pid = null,
            .scrollback = .empty,
            .last_latency_us = 0,
        };
    }

    pub fn deinit(self: *Session, allocator: Allocator) void {
        if (self.pty_fd) |fd| {
            _ = std.posix.system.close(fd);
            self.pty_fd = null;
        }
        if (self.pid) |pid| {
            _ = std.posix.system.kill(pid, std.posix.SIG.TERM);
            _ = std.posix.system.waitpid(pid, null, std.posix.W.NOHANG);
            self.pid = null;
        }
        self.scrollback.deinit(allocator);
        allocator.free(self.name);
        self.config.deinit(allocator);
    }
};

/// Pane direction for splitting
pub const SplitDirection = enum {
    horizontal,
    vertical,
};

/// A UI pane that holds a session
pub const Pane = struct {
    session_id: ?u32, // null if empty pane
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    split: ?SplitDirection, // how this pane was split (null for leaf)
    children: ?struct { left: *Pane, right: *Pane },

    pub fn init(session_id: ?u32, x: u16, y: u16, w: u16, h: u16) Pane {
        return Pane{
            .session_id = session_id,
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .split = null,
            .children = null,
        };
    }
};

/// Manages all active sessions and the pane layout
pub const SessionManager = struct {
    allocator: Allocator,
    sessions: std.ArrayList(*Session),
    next_id: u32,
    active_session_id: ?u32,
    root_pane: ?*Pane,
    focused_pane: ?*Pane,
    broadcast_mode: bool,

    pub fn init(allocator: Allocator) SessionManager {
        return SessionManager{
            .allocator = allocator,
            .sessions = .empty,
            .next_id = 1,
            .active_session_id = null,
            .root_pane = null,
            .focused_pane = null,
            .broadcast_mode = false,
        };
    }

    pub fn deinit(self: *SessionManager) void {
        for (self.sessions.items) |s| {
            var session = s.*;
            session.deinit(self.allocator);
            self.allocator.destroy(s);
        }
        self.sessions.deinit(self.allocator);
        // TODO: free pane tree
    }

    /// Create a new session (does NOT connect yet). All configuration strings are cloned.
    pub fn createSession(self: *SessionManager, name: []const u8, config: SessionConfig) !*Session {
        const id = self.next_id;
        self.next_id += 1;

        const owned_config = try cloneSessionConfig(self.allocator, config);
        errdefer {
            var cfg = owned_config;
            cfg.deinit(self.allocator);
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);

        session.* = Session.init(id, owned_name, owned_config);
        try self.sessions.append(self.allocator, session);
        self.active_session_id = id;
        return session;
    }

    /// Get session by ID
    pub fn getSession(self: *SessionManager, id: u32) ?*Session {
        for (self.sessions.items) |s| {
            if (s.id == id) return s;
        }
        return null;
    }

    /// Get the active session
    pub fn getActiveSession(self: *SessionManager) ?*Session {
        const id = self.active_session_id orelse return null;
        return self.getSession(id);
    }

    /// Switch to next session
    pub fn switchToNext(self: *SessionManager) void {
        if (self.sessions.items.len == 0) return;
        const current_id = self.active_session_id orelse {
            self.active_session_id = self.sessions.items[0].id;
            return;
        };
        for (self.sessions.items, 0..) |s, i| {
            if (s.id == current_id) {
                const next_i = (i + 1) % self.sessions.items.len;
                self.active_session_id = self.sessions.items[next_i].id;
                return;
            }
        }
    }

    /// Switch to previous session
    pub fn switchToPrev(self: *SessionManager) void {
        if (self.sessions.items.len == 0) return;
        const current_id = self.active_session_id orelse {
            self.active_session_id = self.sessions.items[0].id;
            return;
        };
        for (self.sessions.items, 0..) |s, i| {
            if (s.id == current_id) {
                const prev_i = if (i == 0) self.sessions.items.len - 1 else i - 1;
                self.active_session_id = self.sessions.items[prev_i].id;
                return;
            }
        }
    }

    /// Switch to session by name
    pub fn switchToName(self: *SessionManager, name: []const u8) void {
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, s.name, name)) {
                self.active_session_id = s.id;
                return;
            }
        }
    }

    /// Remove and disconnect a session
    pub fn removeSession(self: *SessionManager, id: u32) void {
        for (self.sessions.items, 0..) |s, i| {
            if (s.id == id) {
                var session = self.sessions.orderedRemove(i);
                session.deinit(self.allocator);
                self.allocator.destroy(session);

                // If this was the active session, switch to next
                if (self.active_session_id == id) {
                    if (self.sessions.items.len > 0) {
                        const idx = if (i > 0) i - 1 else 0;
                        self.active_session_id = self.sessions.items[idx].id;
                    } else {
                        self.active_session_id = null;
                    }
                }
                return;
            }
        }
    }

    /// Get number of sessions
    pub fn count(self: *SessionManager) usize {
        return self.sessions.items.len;
    }
};
