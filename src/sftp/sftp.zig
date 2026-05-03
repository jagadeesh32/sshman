// sftp/sftp.zig — SFTP/SCP file transfer operations
//
// Security note: all local process execution uses argv vectors (no /bin/sh -c),
// and remote paths are single-quote escaped before being embedded in remote scp/ssh commands.

const std = @import("std");
const c = @cImport({
    @cInclude("dirent.h");
    @cInclude("sys/stat.h");
    @cInclude("sys/wait.h");
    @cInclude("unistd.h");
});
const Allocator = std.mem.Allocator;
const SessionConfig = @import("../config/config.zig").SessionConfig;

/// A file/directory entry
pub const FileEntry = struct {
    name: []const u8,
    is_dir: bool,
    size: u64,
    modified: i64,

    pub fn deinit(self: *FileEntry, allocator: Allocator) void {
        allocator.free(self.name);
    }
};

/// Result of a directory listing
pub const DirListing = struct {
    entries: std.ArrayList(FileEntry),
    path: []const u8,

    pub fn deinit(self: *DirListing, allocator: Allocator) void {
        for (self.entries.items) |*e| e.deinit(allocator);
        self.entries.deinit(allocator);
        allocator.free(self.path);
    }
};

/// SFTP transfer manager
pub const SftpManager = struct {
    allocator: Allocator,

    pub fn init(allocator: Allocator) SftpManager {
        return SftpManager{ .allocator = allocator };
    }

    /// List local directory contents
    pub fn listLocalDir(self: *SftpManager, path: []const u8) !DirListing {
        var entries = std.ArrayList(FileEntry){ .items = &.{}, .capacity = 0 };
        errdefer {
            for (entries.items) |*e| e.deinit(self.allocator);
            entries.deinit(self.allocator);
        }

        const path_z = try self.allocator.dupeZ(u8, path);
        defer self.allocator.free(path_z);
        const dir = c.opendir(path_z.ptr) orelse return error.OpenDirFailed;
        defer _ = c.closedir(dir);

        while (true) {
            const dent = c.readdir(dir) orelse break;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&dent.*.d_name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            const full_path = try joinPath(self.allocator, path, name);
            defer self.allocator.free(full_path);
            const full_path_z = try self.allocator.dupeZ(u8, full_path);
            defer self.allocator.free(full_path_z);

            var st: c.struct_stat = undefined;
            var is_dir = false;
            var size: u64 = 0;
            if (c.stat(full_path_z.ptr, &st) == 0) {
                const mode: u32 = @intCast(st.st_mode);
                is_dir = (mode & 0o170000) == 0o040000;
                if (!is_dir and st.st_size > 0) size = @intCast(st.st_size);
            }

            try entries.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, name),
                .is_dir = is_dir,
                .size = size,
                .modified = 0,
            });
        }

        return DirListing{
            .entries = entries,
            .path = try self.allocator.dupe(u8, path),
        };
    }

    /// List remote directory via SSH.
    pub fn listRemoteDir(self: *SftpManager, config: SessionConfig, remote_path: []const u8) !DirListing {
        var entries = std.ArrayList(FileEntry){ .items = &.{}, .capacity = 0 };
        errdefer {
            for (entries.items) |*e| e.deinit(self.allocator);
            entries.deinit(self.allocator);
        }

        const target = try sshTarget(self.allocator, config);
        defer self.allocator.free(target);
        const quoted_path = try shellQuote(self.allocator, remote_path);
        defer self.allocator.free(quoted_path);
        const remote_cmd = try std.fmt.allocPrint(self.allocator,
            "LC_ALL=C ls -la --time-style=+%s -- {s}",
            .{quoted_path},
        );
        defer self.allocator.free(remote_cmd);

        var args = std.ArrayList([]const u8){ .items = &.{}, .capacity = 0 };
        defer args.deinit(self.allocator);
        try appendSshBaseArgs(self.allocator, &args, config, target);
        try args.append(self.allocator, remote_cmd);

        const result = try execArgv(self.allocator, args.items);
        defer self.allocator.free(result);

        // Parse standard `ls -la --time-style=+%s` output.
        var lines = std.mem.splitSequence(u8, result, "\n");
        while (lines.next()) |line| {
            if (line.len == 0 or std.mem.startsWith(u8, line, "total ")) continue;
            var toks = std.mem.tokenizeScalar(u8, line, ' ');
            const mode = toks.next() orelse continue;
            _ = toks.next(); // links
            _ = toks.next(); // owner
            _ = toks.next(); // group
            const size_str = toks.next() orelse continue;
            const modified_str = toks.next() orelse "0";
            const name_start = if (std.mem.indexOf(u8, line, modified_str)) |idx| idx + modified_str.len else continue;
            const name = std.mem.trim(u8, line[name_start..], " \r\n");
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            try entries.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, name),
                .is_dir = mode[0] == 'd',
                .size = std.fmt.parseInt(u64, size_str, 10) catch 0,
                .modified = std.fmt.parseInt(i64, modified_str, 10) catch 0,
            });
        }

        return DirListing{
            .entries = entries,
            .path = try self.allocator.dupe(u8, remote_path),
        };
    }

    /// Upload file: local → remote
    pub fn upload(self: *SftpManager, config: SessionConfig, local_path: []const u8, remote_path: []const u8) !void {
        const remote = try remoteScpSpec(self.allocator, config, remote_path);
        defer self.allocator.free(remote);

        var args = std.ArrayList([]const u8){ .items = &.{}, .capacity = 0 };
        defer args.deinit(self.allocator);
        try appendScpBaseArgs(self.allocator, &args, config);
        try args.append(self.allocator, local_path);
        try args.append(self.allocator, remote);

        const result = try execArgv(self.allocator, args.items);
        self.allocator.free(result);
    }

    /// Download file: remote → local
    pub fn download(self: *SftpManager, config: SessionConfig, remote_path: []const u8, local_path: []const u8) !void {
        const remote = try remoteScpSpec(self.allocator, config, remote_path);
        defer self.allocator.free(remote);

        var args = std.ArrayList([]const u8){ .items = &.{}, .capacity = 0 };
        defer args.deinit(self.allocator);
        try appendScpBaseArgs(self.allocator, &args, config);
        try args.append(self.allocator, remote);
        try args.append(self.allocator, local_path);

        const result = try execArgv(self.allocator, args.items);
        self.allocator.free(result);
    }

    /// Remote-to-remote transfer via scp -3. Uses the source SSH port; OpenSSH's
    /// legacy scp syntax has limited support for two different remote ports.
    pub fn remoteToRemote(
        self: *SftpManager,
        src_config: SessionConfig,
        dst_config: SessionConfig,
        remote_src_path: []const u8,
        remote_dst_path: []const u8,
    ) !void {
        const src = try remoteScpSpec(self.allocator, src_config, remote_src_path);
        defer self.allocator.free(src);
        const dst = try remoteScpSpec(self.allocator, dst_config, remote_dst_path);
        defer self.allocator.free(dst);

        var args = std.ArrayList([]const u8){ .items = &.{}, .capacity = 0 };
        defer args.deinit(self.allocator);
        try args.append(self.allocator, "scp");
        try args.append(self.allocator, "-3");
        try args.append(self.allocator, "-o");
        try args.append(self.allocator, "StrictHostKeyChecking=accept-new");
        try args.append(self.allocator, "-P");
        const port_str = try std.fmt.allocPrint(self.allocator, "{d}", .{src_config.port});
        defer self.allocator.free(port_str);
        try args.append(self.allocator, port_str);
        try args.append(self.allocator, src);
        try args.append(self.allocator, dst);

        const result = try execArgv(self.allocator, args.items);
        self.allocator.free(result);
    }
};

pub fn joinPath(allocator: Allocator, base: []const u8, name: []const u8) ![]u8 {
    if (base.len == 0 or std.mem.eql(u8, base, ".")) return allocator.dupe(u8, name);
    if (base[base.len - 1] == '/') return std.fmt.allocPrint(allocator, "{s}{s}", .{ base, name });
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, name });
}

fn appendSshBaseArgs(allocator: Allocator, args: *std.ArrayList([]const u8), config: SessionConfig, target: []const u8) !void {
    try args.append(allocator, "ssh");
    try args.append(allocator, "-o");
    try args.append(allocator, "StrictHostKeyChecking=accept-new");
    try args.append(allocator, "-p");
    const port_str = try std.fmt.allocPrint(allocator, "{d}", .{config.port});
    errdefer allocator.free(port_str);
    try args.append(allocator, port_str);
    if (config.identity_file) |key| {
        try args.append(allocator, "-i");
        try args.append(allocator, key);
    }
    try args.append(allocator, target);
}

fn appendScpBaseArgs(allocator: Allocator, args: *std.ArrayList([]const u8), config: SessionConfig) !void {
    try args.append(allocator, "scp");
    try args.append(allocator, "-o");
    try args.append(allocator, "StrictHostKeyChecking=accept-new");
    try args.append(allocator, "-P");
    const port_str = try std.fmt.allocPrint(allocator, "{d}", .{config.port});
    errdefer allocator.free(port_str);
    try args.append(allocator, port_str);
    if (config.identity_file) |key| {
        try args.append(allocator, "-i");
        try args.append(allocator, key);
    }
}

fn sshTarget(allocator: Allocator, config: SessionConfig) ![]u8 {
    try validateTarget(config);
    return std.fmt.allocPrint(allocator, "{s}@{s}", .{ config.user, config.host });
}

fn remoteScpSpec(allocator: Allocator, config: SessionConfig, path: []const u8) ![]u8 {
    const target = try sshTarget(allocator, config);
    defer allocator.free(target);
    const quoted = try shellQuote(allocator, path);
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "{s}:{s}", .{ target, quoted });
}

fn validateTarget(config: SessionConfig) !void {
    if (!safeToken(config.user) or !safeToken(config.host)) return error.InvalidSshTarget;
}

fn safeToken(value: []const u8) bool {
    if (value.len == 0 or value[0] == '-') return false;
    for (value) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == '@' or ch == ':' or ch == '\'' or ch == '"') return false;
    }
    return true;
}

fn shellQuote(allocator: Allocator, value: []const u8) ![]u8 {
    var out = std.ArrayList(u8){ .items = &.{}, .capacity = 0 };
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |ch| {
        if (ch == 0 or ch == '\n' or ch == '\r') return error.InvalidPath;
        if (ch == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, ch);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

fn execArgv(allocator: Allocator, argv: []const []const u8) ![]u8 {
    if (argv.len == 0) return error.InvalidArgument;

    var stdout_pipe: [2]c_int = undefined;
    if (c.pipe(&stdout_pipe) != 0) return error.PipeFailed;
    errdefer {
        _ = c.close(stdout_pipe[0]);
        _ = c.close(stdout_pipe[1]);
    }

    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = c.close(stdout_pipe[0]);
        _ = c.dup2(stdout_pipe[1], 1);
        _ = c.dup2(stdout_pipe[1], 2);
        _ = c.close(stdout_pipe[1]);

        const cargv = allocator.alloc(?[*:0]const u8, argv.len + 1) catch c._exit(127);
        for (argv, 0..) |arg, i| {
            cargv[i] = (allocator.dupeZ(u8, arg) catch c._exit(127)).ptr;
        }
        cargv[argv.len] = null;
        _ = c.execvp(cargv[0].?, @ptrCast(cargv.ptr));
        c._exit(127);
    }

    _ = c.close(stdout_pipe[1]);

    var stdout = std.ArrayList(u8){ .items = &.{}, .capacity = 0 };
    errdefer stdout.deinit(allocator);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = c.read(stdout_pipe[0], &tmp, tmp.len);
        if (n <= 0) break;
        if (stdout.items.len + @as(usize, @intCast(n)) > 1024 * 1024) return error.StreamTooLong;
        try stdout.appendSlice(allocator, tmp[0..@intCast(n)]);
    }
    _ = c.close(stdout_pipe[0]);

    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    if (!c.WIFEXITED(status) or c.WEXITSTATUS(status) != 0) return error.CommandFailed;

    return stdout.toOwnedSlice(allocator);
}
