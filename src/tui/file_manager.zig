// tui/file_manager.zig — Two-pane file manager UI (Midnight Commander style)

const std = @import("std");
const Allocator = std.mem.Allocator;
const renderer = @import("renderer.zig");
const SftpManager = @import("../sftp/sftp.zig").SftpManager;
const DirListing = @import("../sftp/sftp.zig").DirListing;
const FileEntry = @import("../sftp/sftp.zig").FileEntry;
const SessionConfig = @import("../config/config.zig").SessionConfig;
const joinPath = @import("../sftp/sftp.zig").joinPath;

pub const FileManager = struct {
    allocator: Allocator,
    local_path: std.ArrayList(u8),
    remote_path: std.ArrayList(u8),
    local_listing: ?DirListing,
    remote_listing: ?DirListing,
    active_pane: enum { local, remote },
    local_selected: usize,
    remote_selected: usize,
    message: ?[]const u8,
    status: enum { idle, uploading, downloading, err_msg },

    pub fn init(allocator: Allocator) FileManager {
        var local_path = std.ArrayList(u8){ .items = &.{}, .capacity = 0 };
        local_path.appendSlice(allocator, ".") catch {};
        return FileManager{
            .allocator = allocator,
            .local_path = local_path,
            .remote_path = .empty,
            .local_listing = null,
            .remote_listing = null,
            .active_pane = .local,
            .local_selected = 0,
            .remote_selected = 0,
            .message = null,
            .status = .idle,
        };
    }

    pub fn deinit(self: *FileManager) void {
        self.local_path.deinit(self.allocator);
        self.remote_path.deinit(self.allocator);
        if (self.local_listing) |*l| l.deinit(self.allocator);
        if (self.remote_listing) |*l| l.deinit(self.allocator);
        if (self.message) |msg| self.allocator.free(msg);
    }

    fn setMessage(self: *FileManager, comptime fmt: []const u8, args: anytype) !void {
        if (self.message) |msg| self.allocator.free(msg);
        self.message = try std.fmt.allocPrint(self.allocator, fmt, args);
    }

    /// Refresh the local directory listing
    pub fn refreshLocal(self: *FileManager) !void {
        if (self.local_listing) |*l| l.deinit(self.allocator);
        var sftp = SftpManager.init(self.allocator);
        self.local_listing = sftp.listLocalDir(self.local_path.items) catch null;
        self.local_selected = 0;
    }

    pub fn switchPane(self: *FileManager) void {
        self.active_pane = if (self.active_pane == .local) .remote else .local;
    }

    pub fn moveUp(self: *FileManager) void {
        switch (self.active_pane) {
            .local => {
                if (self.local_selected > 0) self.local_selected -= 1;
            },
            .remote => {
                if (self.remote_selected > 0) self.remote_selected -= 1;
            },
        }
    }

    pub fn moveDown(self: *FileManager) void {
        switch (self.active_pane) {
            .local => {
                if (self.local_listing) |listing| {
                    if (self.local_selected + 1 < listing.entries.items.len) self.local_selected += 1;
                }
            },
            .remote => {
                if (self.remote_listing) |listing| {
                    if (self.remote_selected + 1 < listing.entries.items.len) self.remote_selected += 1;
                }
            },
        }
    }

    pub fn openSelected(self: *FileManager, config: ?SessionConfig) !void {
        switch (self.active_pane) {
            .local => {
                const listing = self.local_listing orelse return;
                if (self.local_selected >= listing.entries.items.len) return;
                const entry = listing.entries.items[self.local_selected];
                if (!entry.is_dir) return;
                const next = try joinPath(self.allocator, self.local_path.items, entry.name);
                defer self.allocator.free(next);
                self.local_path.clearRetainingCapacity();
                try self.local_path.appendSlice(self.allocator, next);
                try self.refreshLocal();
            },
            .remote => {
                const cfg = config orelse return;
                const listing = self.remote_listing orelse return;
                if (self.remote_selected >= listing.entries.items.len) return;
                const entry = listing.entries.items[self.remote_selected];
                if (!entry.is_dir) return;
                const next = try joinPath(self.allocator, self.remote_path.items, entry.name);
                defer self.allocator.free(next);
                self.remote_path.clearRetainingCapacity();
                try self.remote_path.appendSlice(self.allocator, next);
                try self.refreshRemote(cfg);
            },
        }
    }

    /// Refresh the remote directory listing
    pub fn refreshRemote(self: *FileManager, config: SessionConfig) !void {
        if (self.remote_listing) |*l| l.deinit(self.allocator);
        if (self.remote_path.items.len > 0) {
            var sftp = SftpManager.init(self.allocator);
            self.remote_listing = sftp.listRemoteDir(config, self.remote_path.items) catch null;
        }
        self.remote_selected = 0;
    }

    /// Start upload of selected local file to remote
    pub fn startUpload(self: *FileManager) !void {
        const listing = self.local_listing orelse return;
        if (self.local_selected >= listing.entries.items.len) return;
        const entry = listing.entries.items[self.local_selected];
        if (entry.is_dir) {
            try self.setMessage("Cannot upload directories yet", .{});
            return;
        }
        self.status = .uploading;
        try self.setMessage("Uploading {s}...", .{entry.name});
    }

    pub fn uploadSelected(self: *FileManager, config: SessionConfig) !void {
        const listing = self.local_listing orelse return;
        if (self.local_selected >= listing.entries.items.len) return;
        const entry = listing.entries.items[self.local_selected];
        if (entry.is_dir) {
            try self.setMessage("Cannot upload directories yet", .{});
            return;
        }
        const local_path = try joinPath(self.allocator, self.local_path.items, entry.name);
        defer self.allocator.free(local_path);
        const remote_path = try joinPath(self.allocator, self.remote_path.items, entry.name);
        defer self.allocator.free(remote_path);

        self.status = .uploading;
        var sftp = SftpManager.init(self.allocator);
        sftp.upload(config, local_path, remote_path) catch |err| {
            self.status = .err_msg;
            try self.setMessage("Upload failed: {}", .{err});
            return;
        };
        self.status = .idle;
        try self.setMessage("Uploaded {s}", .{entry.name});
        self.refreshRemote(config) catch {};
    }

    /// Start download of selected remote file to local
    pub fn startDownload(self: *FileManager) !void {
        const listing = self.remote_listing orelse return;
        if (self.remote_selected >= listing.entries.items.len) return;
        const entry = listing.entries.items[self.remote_selected];
        if (entry.is_dir) {
            try self.setMessage("Cannot download directories yet", .{});
            return;
        }
        self.status = .downloading;
        try self.setMessage("Downloading {s}...", .{entry.name});
    }

    pub fn downloadSelected(self: *FileManager, config: SessionConfig) !void {
        const listing = self.remote_listing orelse return;
        if (self.remote_selected >= listing.entries.items.len) return;
        const entry = listing.entries.items[self.remote_selected];
        if (entry.is_dir) {
            try self.setMessage("Cannot download directories yet", .{});
            return;
        }
        const remote_path = try joinPath(self.allocator, self.remote_path.items, entry.name);
        defer self.allocator.free(remote_path);
        const local_path = try joinPath(self.allocator, self.local_path.items, entry.name);
        defer self.allocator.free(local_path);

        self.status = .downloading;
        var sftp = SftpManager.init(self.allocator);
        sftp.download(config, remote_path, local_path) catch |err| {
            self.status = .err_msg;
            try self.setMessage("Download failed: {}", .{err});
            return;
        };
        self.status = .idle;
        try self.setMessage("Downloaded {s}", .{entry.name});
        self.refreshLocal() catch {};
    }

    /// Draw the two-pane file manager
    pub fn draw(self: *FileManager, h: i32, w: i32) void {
        const half_w = @divTrunc(w, 2) - 1;
        const list_h = h - 4;

        // Local pane
        renderer.setColor(if (self.active_pane == .local) .highlight else .file_local);
        renderer.drawBox(1, 0, list_h, half_w);
        renderer.mvPrint(1, 2, " Local: {s} ", .{self.local_path.items});
        renderer.unsetColor(if (self.active_pane == .local) .highlight else .file_local);

        // Remote pane
        renderer.setColor(if (self.active_pane == .remote) .highlight else .file_remote);
        renderer.drawBox(1, half_w + 2, list_h, @divTrunc(w, 2) - 2);
        renderer.mvPrint(1, half_w + 4, " Remote: {s} ", .{if (self.remote_path.items.len > 0) self.remote_path.items else "."});
        renderer.unsetColor(if (self.active_pane == .remote) .highlight else .file_remote);

        // Draw local entries
        if (self.local_listing) |listing| {
            const max_entries = @min(listing.entries.items.len, @as(usize, @intCast(list_h - 2)));
            for (0..max_entries) |i| {
                const row: i32 = @intCast(2 + i);
                const entry = listing.entries.items[i];
                if (i == self.local_selected and self.active_pane == .local) {
                    renderer.setColor(.highlight);
                    renderer.mvPrint(row, 2, " {s}{s} ({d})", .{
                        if (entry.is_dir) "[DIR]" else "     ",
                        entry.name,
                        entry.size,
                    });
                    renderer.unsetColor(.highlight);
                } else {
                    const color: renderer.ColorPair = if (entry.is_dir) .file_local else .normal;
                    renderer.setColor(color);
                    renderer.mvPrint(row, 2, " {s}{s} ({d})", .{
                        if (entry.is_dir) "[DIR]" else "     ",
                        entry.name,
                        entry.size,
                    });
                    renderer.unsetColor(color);
                }
            }
        }

        // Draw remote entries
        if (self.remote_listing) |listing| {
            const max_entries = @min(listing.entries.items.len, @as(usize, @intCast(list_h - 2)));
            for (0..max_entries) |i| {
                const row: i32 = @intCast(2 + i);
                const entry = listing.entries.items[i];
                if (i == self.remote_selected and self.active_pane == .remote) {
                    renderer.setColor(.highlight);
                    renderer.mvPrint(row, half_w + 4, " {s}{s} ({d})", .{
                        if (entry.is_dir) "[DIR]" else "     ",
                        entry.name,
                        entry.size,
                    });
                    renderer.unsetColor(.highlight);
                } else {
                    const color: renderer.ColorPair = if (entry.is_dir) .file_remote else .normal;
                    renderer.setColor(color);
                    renderer.mvPrint(row, half_w + 4, " {s}{s} ({d})", .{
                        if (entry.is_dir) "[DIR]" else "     ",
                        entry.name,
                        entry.size,
                    });
                    renderer.unsetColor(color);
                }
            }
        }

        if (self.local_listing == null) {
            renderer.setColor(.sidebar);
            renderer.mvPrint(3, 2, "Press Ctrl+F again to refresh local files", .{});
            renderer.unsetColor(.sidebar);
        }
        if (self.remote_listing == null) {
            renderer.setColor(.sidebar);
            renderer.mvPrint(3, half_w + 4, "No remote listing. Connect a session first.", .{});
            renderer.unsetColor(.sidebar);
        }

        // Status message
        if (self.message) |msg| {
            renderer.setColor(if (self.status == .err_msg) .err else .dialog);
            renderer.mvPrint(h - 2, 2, "{s}", .{msg});
            renderer.unsetColor(if (self.status == .err_msg) .err else .dialog);
        }

        // Keybinding hints
        renderer.setColor(.border);
        renderer.mvPrint(h - 2, @max(2, w - 62), "Tab switch pane  ↑/↓ select  Enter open dir  u upload  d download", .{});
        renderer.unsetColor(.border);
    }
};
