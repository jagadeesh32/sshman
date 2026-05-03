// config/config.zig — Configuration parsing and management
//
// Uses raw POSIX calls for file I/O to avoid Zig 0.16 stdlib API changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const O = posix.O;

/// Represents a single saved SSH session configuration
pub const SessionConfig = struct {
    name: []const u8,
    host: []const u8,
    port: u16,
    user: []const u8,
    identity_file: ?[]const u8,
    ssh_config_host: ?[]const u8,

    pub fn deinit(self: *SessionConfig, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.host);
        allocator.free(self.user);
        if (self.identity_file) |f| allocator.free(f);
        if (self.ssh_config_host) |h| allocator.free(h);
    }
};

/// Parsed entry from ~/.ssh/config
pub const SshConfigEntry = struct {
    host_alias: []const u8,
    hostname: ?[]const u8,
    user: ?[]const u8,
    port: u16,
    identity_file: ?[]const u8,

    pub fn deinit(self: *SshConfigEntry, allocator: Allocator) void {
        allocator.free(self.host_alias);
        if (self.hostname) |h| allocator.free(h);
        if (self.user) |u| allocator.free(u);
        if (self.identity_file) |f| allocator.free(f);
    }
};

/// Application-wide configuration
pub const AppConfig = struct {
    allocator: Allocator,
    sessions: std.ArrayList(SessionConfig),
    ssh_config_entries: std.ArrayList(SshConfigEntry),
    default_user: []const u8,
    default_port: u16,
    config_dir: []const u8,

    pub fn init(allocator: Allocator) !AppConfig {
        const home = std.c.getenv("HOME") orelse return error.NoHome;
        const home_slice = std.mem.sliceTo(home, 0);
        const config_dir = try std.fmt.allocPrint(allocator, "{s}/.sshman", .{home_slice});

        const user = std.c.getenv("USER") orelse "";
        const user_slice = std.mem.sliceTo(user, 0);

        return AppConfig{
            .allocator = allocator,
            .sessions = .empty,
            .ssh_config_entries = .empty,
            .default_user = if (user_slice.len > 0) user_slice else "ssh",
            .default_port = 22,
            .config_dir = config_dir,
        };
    }

    pub fn deinit(self: *AppConfig) void {
        for (self.sessions.items) |*s| s.deinit(self.allocator);
        self.sessions.deinit(self.allocator);
        for (self.ssh_config_entries.items) |*e| e.deinit(self.allocator);
        self.ssh_config_entries.deinit(self.allocator);
        self.allocator.free(self.config_dir);
    }

    pub fn ensureConfigDir(self: *AppConfig) !void {
        const pathZ = try self.allocator.dupeZ(u8, self.config_dir);
        defer self.allocator.free(pathZ);
        _ = posix.system.mkdir(pathZ, 0o700);
        _ = posix.system.chmod(pathZ, 0o700);
    }

    pub fn parseSshConfig(self: *AppConfig) !void {
        const home = std.c.getenv("HOME") orelse return;
        const home_slice = std.mem.sliceTo(home, 0);
        const ssh_config_path = try std.fmt.allocPrint(self.allocator, "{s}/.ssh/config", .{home_slice});
        defer self.allocator.free(ssh_config_path);

        const content = readFileAlloc(self.allocator, ssh_config_path) catch return;
        defer self.allocator.free(content);

        var lines = std.mem.splitSequence(u8, content, "\n");
        var current: ?SshConfigEntry = null;

        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            if (std.mem.startsWith(u8, line, "Host ")) {
                if (current) |entry| {
                    try self.ssh_config_entries.append(self.allocator, entry);
                }
                const alias = std.mem.trim(u8, line["Host ".len..], " \t");
                if (alias.len == 0) continue;
                if (std.mem.indexOfAny(u8, alias, "*?") != null) {
                    current = null;
                    continue;
                }
                current = SshConfigEntry{
                    .host_alias = try self.allocator.dupe(u8, alias),
                    .hostname = null,
                    .user = null,
                    .port = 22,
                    .identity_file = null,
                };
            } else if (current != null) {
                var entry = &current.?;
                if (std.mem.startsWith(u8, line, "HostName")) {
                    const val = std.mem.trim(u8, line["HostName".len..], " \t");
                    entry.hostname = try self.allocator.dupe(u8, val);
                } else if (std.mem.startsWith(u8, line, "User")) {
                    const val = std.mem.trim(u8, line["User".len..], " \t");
                    entry.user = try self.allocator.dupe(u8, val);
                } else if (std.mem.startsWith(u8, line, "Port")) {
                    const val = std.mem.trim(u8, line["Port".len..], " \t");
                    entry.port = std.fmt.parseInt(u16, val, 10) catch 22;
                } else if (std.mem.startsWith(u8, line, "IdentityFile")) {
                    const val = std.mem.trim(u8, line["IdentityFile".len..], " \t");
                    entry.identity_file = try self.allocator.dupe(u8, val);
                }
            }
        }
        if (current) |entry| {
            try self.ssh_config_entries.append(self.allocator, entry);
        }
    }

    pub fn saveSessions(self: *AppConfig) !void {
        try self.ensureConfigDir();
        const path = try std.fmt.allocPrint(self.allocator, "{s}/sessions.conf", .{self.config_dir});
        defer self.allocator.free(path);

        const pathZ = try self.allocator.dupeZ(u8, path);
        defer self.allocator.free(pathZ);

        const fd = posix.openatZ(posix.AT.FDCWD, pathZ, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
        }, 0o600) catch return;
        _ = posix.system.fchmod(fd, 0o600);
        defer _ = posix.system.close(fd);

        for (self.sessions.items) |session| {
            const line1 = try std.fmt.allocPrint(self.allocator, "[{s}]\nhost={s}\nport={d}\nuser={s}\n", .{
                session.name, session.host, session.port, session.user,
            });
            defer self.allocator.free(line1);
            _ = std.c.write(fd, line1.ptr, line1.len);

            if (session.identity_file) |f| {
                const lid = try std.fmt.allocPrint(self.allocator, "identity_file={s}\n", .{f});
                defer self.allocator.free(lid);
                _ = std.c.write(fd, lid.ptr, lid.len);
            }
            _ = std.c.write(fd, "\n", 1);
        }
    }

    pub fn loadSessions(self: *AppConfig) !void {
        const path = try std.fmt.allocPrint(self.allocator, "{s}/sessions.conf", .{self.config_dir});
        defer self.allocator.free(path);

        const content = readFileAlloc(self.allocator, path) catch return;
        defer self.allocator.free(content);

        var lines = std.mem.splitSequence(u8, content, "\n");
        var current_name: ?[]const u8 = null;
        var current_host: ?[]const u8 = null;
        var current_port: u16 = 22;
        var current_user: ?[]const u8 = null;
        var current_identity: ?[]const u8 = null;
        var current_ssh_host: ?[]const u8 = null;

        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) {
                if (current_name != null and current_host != null) {
                    try self.sessions.append(self.allocator, .{
                        .name = current_name.?,
                        .host = current_host.?,
                        .port = current_port,
                        .user = current_user orelse self.default_user,
                        .identity_file = current_identity,
                        .ssh_config_host = current_ssh_host,
                    });
                }
                current_name = null;
                current_host = null;
                current_port = 22;
                current_user = null;
                current_identity = null;
                current_ssh_host = null;
                continue;
            }
            if (line[0] == '[' and line[line.len - 1] == ']') {
                current_name = try self.allocator.dupe(u8, line[1 .. line.len - 1]);
            } else if (std.mem.startsWith(u8, line, "host=")) {
                current_host = try self.allocator.dupe(u8, line["host=".len..]);
            } else if (std.mem.startsWith(u8, line, "port=")) {
                current_port = std.fmt.parseInt(u16, line["port=".len..], 10) catch 22;
            } else if (std.mem.startsWith(u8, line, "user=")) {
                current_user = try self.allocator.dupe(u8, line["user=".len..]);
            } else if (std.mem.startsWith(u8, line, "identity_file=")) {
                current_identity = try self.allocator.dupe(u8, line["identity_file=".len..]);
            } else if (std.mem.startsWith(u8, line, "ssh_config_host=")) {
                current_ssh_host = try self.allocator.dupe(u8, line["ssh_config_host=".len..]);
            }
        }
        if (current_name != null and current_host != null) {
            try self.sessions.append(self.allocator, .{
                .name = current_name.?,
                .host = current_host.?,
                .port = current_port,
                .user = current_user orelse self.default_user,
                .identity_file = current_identity,
                .ssh_config_host = current_ssh_host,
            });
        }
    }

    pub fn addSession(self: *AppConfig, name: []const u8, host: []const u8, port: u16, user: []const u8, identity_file: ?[]const u8) !void {
        try self.sessions.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, name),
            .host = try self.allocator.dupe(u8, host),
            .port = port,
            .user = try self.allocator.dupe(u8, user),
            .identity_file = if (identity_file) |f| try self.allocator.dupe(u8, f) else null,
            .ssh_config_host = null,
        });
    }

    pub fn removeSession(self: *AppConfig, name: []const u8) void {
        for (self.sessions.items, 0..) |s, i| {
            if (std.mem.eql(u8, s.name, name)) {
                var session = self.sessions.orderedRemove(i);
                session.deinit(self.allocator);
                return;
            }
        }
    }

    pub fn findSession(self: *AppConfig, name: []const u8) ?SessionConfig {
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }
};

/// Read entire file into an allocated buffer using POSIX openat
/// Reads in chunks until EOF since fstat is unavailable on Linux in Zig 0.16
fn readFileAlloc(allocator: Allocator, path: []const u8) ![]u8 {
    const pathZ = try allocator.dupeZ(u8, path);
    defer allocator.free(pathZ);

    const fd = try posix.openatZ(posix.AT.FDCWD, pathZ, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = posix.system.close(fd);

    var buf = std.ArrayList(u8){ .items = &.{}, .capacity = 0 };
    errdefer buf.deinit(allocator);

    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = try posix.read(fd, &tmp);
        if (n == 0) break;
        try buf.appendSlice(allocator, tmp[0..n]);
    }
    return buf.toOwnedSlice(allocator);
}
