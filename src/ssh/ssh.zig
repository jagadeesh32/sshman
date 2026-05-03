// ssh/ssh.zig — SSH connectivity via subprocess

const std = @import("std");
const Allocator = std.mem.Allocator;
const SessionConfig = @import("../config/config.zig").SessionConfig;

const posix = std.posix;
const c = std.c;

fn isSafePrincipal(value: []const u8) bool {
    if (value.len == 0 or value[0] == '-') return false;
    for (value) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == '@' or ch == ':' or ch == '\'' or ch == '"') return false;
    }
    return true;
}

fn isSafeHost(value: []const u8) bool {
    if (value.len == 0 or value[0] == '-') return false;
    for (value) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == '@' or ch == ':' or ch == '\'' or ch == '"') return false;
    }
    return true;
}

fn nonblockFlag() c_int {
    return @intCast(@as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
}

// POSIX PTY functions not declared in Zig's c.zig on Linux
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]?[*:0]const u8) c_int;

/// Result of spawning an SSH subprocess
pub const SshHandle = struct {
    pid: posix.pid_t,
    master_fd: i32,

    pub fn deinit(self: *SshHandle) void {
        if (self.master_fd >= 0) {
            _ = posix.system.close(self.master_fd);
            self.master_fd = -1;
        }
    }
};

/// SSH connection operations
pub const SshConnection = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) SshConnection {
        return SshConnection{ .allocator = allocator };
    }

    /// Fork and exec an SSH session with PTY
    pub fn connect(
        self: *SshConnection,
        config: SessionConfig,
    ) !SshHandle {
        const master_fd = posix.openatZ(posix.AT.FDCWD, "/dev/ptmx", .{ .ACCMODE = .RDWR }, 0) catch |err| {
            std.debug.print("Failed to open /dev/ptmx: {}\n", .{err});
            return error.PtyOpenFailed;
        };
        errdefer _ = posix.system.close(master_fd);

        if (grantpt(master_fd) != 0) return error.GrantptFailed;
        if (unlockpt(master_fd) != 0) return error.UnlockptFailed;

        // The UI loop must never block while polling PTY output.
        const flags = c.fcntl(master_fd, posix.F.GETFL, @as(c_int, 0));
        if (flags >= 0) _ = c.fcntl(master_fd, posix.F.SETFL, @as(c_int, flags | nonblockFlag()));

        const slave_name_c = ptsname(master_fd) orelse return error.PtsnameFailed;
        const slave_name: [*:0]const u8 = @ptrCast(slave_name_c);

        // Build SSH command arguments
        var args = std.ArrayList([]const u8){ .items = &.{}, .capacity = 0 };
        defer args.deinit(self.allocator);

        if (!isSafePrincipal(config.user) or !isSafeHost(config.host)) return error.InvalidSshTarget;

        try args.append(self.allocator, "ssh");
        try args.append(self.allocator, "-o");
        try args.append(self.allocator, "StrictHostKeyChecking=accept-new");
        try args.append(self.allocator, "-p");
        const port_str = try std.fmt.allocPrint(self.allocator, "{d}", .{config.port});
        defer self.allocator.free(port_str);
        try args.append(self.allocator, port_str);

        if (config.identity_file) |key| {
            try args.append(self.allocator, "-i");
            try args.append(self.allocator, key);
        }

        // Do not enable SSH agent forwarding by default; it broadens credential exposure.

        const target = try std.fmt.allocPrint(self.allocator, "{s}@{s}", .{ config.user, config.host });
        defer self.allocator.free(target);
        try args.append(self.allocator, target);

        // Fork
        const pid_result = std.c.fork();
        if (pid_result < 0) return error.ForkFailed;
        const pid: posix.pid_t = pid_result;

        if (pid == 0) {
            // Child process
            _ = c.setsid();

            const slave_fd = posix.openatZ(posix.AT.FDCWD, slave_name, .{ .ACCMODE = .RDWR }, 0) catch std.c.exit(1);

            // Set controlling terminal
            _ = c.ioctl(slave_fd, posix.T.IOCSCTTY, @as(c_long, 0));

            // Redirect stdin/stdout/stderr to slave PTY
            _ = c.dup2(slave_fd, 0);
            _ = c.dup2(slave_fd, 1);
            _ = c.dup2(slave_fd, 2);
            if (slave_fd > 2) _ = posix.system.close(slave_fd);
            _ = posix.system.close(master_fd);

            // Build argv
            const argv = self.allocator.alloc(?[*:0]const u8, args.items.len + 1) catch std.c.exit(1);
            for (args.items, 0..) |arg, i| {
                const zarg = self.allocator.dupeZ(u8, arg) catch std.c.exit(1);
                argv[i] = zarg;
            }
            argv[args.items.len] = null;

            _ = execvp("ssh", @ptrCast(argv.ptr));
            std.c.exit(1);
        }

        return SshHandle{
            .pid = pid,
            .master_fd = master_fd,
        };
    }

    pub fn readOutput(_: *SshConnection, fd: i32, buf: []u8) !usize {
        const flags = c.fcntl(fd, posix.F.GETFL, @as(c_int, 0));
        if (flags >= 0) _ = c.fcntl(fd, posix.F.SETFL, @as(c_int, flags | nonblockFlag()));
        const bytes_read = posix.read(fd, buf) catch return 0;
        return bytes_read;
    }

    pub fn writeInput(_: *SshConnection, fd: i32, data: []const u8) !void {
        var written: usize = 0;
        while (written < data.len) {
            const n = std.c.write(fd, data.ptr + written, data.len - written);
            if (n <= 0) return error.WriteFailed;
            written += @intCast(n);
        }
    }

    pub fn measureLatency(_: *SshConnection, fd: i32) !u64 {
        const start = std.time.microTimestamp();
        _ = std.c.write(fd, " \x08", 2);
        const end = std.time.microTimestamp();
        return @intCast(end - start);
    }
};
