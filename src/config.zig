const std = @import("std");

pub const Paths = struct {
    home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    config_path: ?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator) !@This() {
        const home = if (std.posix.getenv("HOME")) |v| try alloc.dupe(u8, v) else null;
        errdefer if (home) |h| alloc.free(h);

        const xdg = if (std.posix.getenv("XDG_CONFIG_HOME")) |v| try alloc.dupe(u8, v) else null;
        errdefer if (xdg) |x| alloc.free(x);

        return .{
            .home = home,
            .xdg_config_home = xdg,
            .config_path = if (xdg) |x| try std.fs.path.join(alloc, &.{ x, "jjazy", "config.json" }) else null,
        };
    }

    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        if (self.home) |home| alloc.free(home);
        if (self.xdg_config_home) |xdg| alloc.free(xdg);
        if (self.config_path) |path| alloc.free(path);
        self.* = .{};
    }
};

pub const Config = struct {
    workspace_root: ?[]const u8 = null,
    default_whitespace: ?[]const u8 = null,

    pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        if (self.workspace_root) |root| alloc.free(root);
        if (self.default_whitespace) |ws| alloc.free(ws);
        self.* = .{};
    }

    pub fn load(alloc: std.mem.Allocator, config_path: ?[]const u8) !@This() {
        const path = config_path orelse return .{};

        const file = std.fs.openFileAbsolute(path, .{}) catch |e| switch (e) {
            error.FileNotFound => return .{},
            else => return e,
        };
        defer file.close();

        const contents = try file.readToEndAlloc(alloc, 1024 * 1024);
        defer alloc.free(contents);

        const Disk = struct {
            workspace_root: ?[]const u8 = null,
            default_whitespace: ?[]const u8 = null,
        };
        const parsed = try std.json.parseFromSlice(Disk, alloc, contents, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        return .{
            .workspace_root = if (parsed.value.workspace_root) |root|
                if (root.len > 0) try alloc.dupe(u8, root) else null
            else
                null,
            .default_whitespace = if (parsed.value.default_whitespace) |ws|
                if (ws.len > 0) try alloc.dupe(u8, ws) else null
            else
                null,
        };
    }

    pub fn save(self: *const @This(), config_path: ?[]const u8) !void {
        const path = config_path orelse return error.XdgConfigHomeNotSet;

        if (std.fs.path.dirname(path)) |dir| {
            try std.fs.cwd().makePath(dir);
        }

        const file = try std.fs.createFileAbsolute(path, .{});
        defer file.close();

        try std.json.stringify(.{
            .workspace_root = self.workspace_root,
            .default_whitespace = self.default_whitespace,
        }, .{ .whitespace = .indent_2 }, file.writer());
        try file.writeAll("\n");
    }

    pub fn setWorkspaceRoot(self: *@This(), alloc: std.mem.Allocator, root: []const u8) !void {
        if (self.workspace_root) |old| alloc.free(old);
        self.workspace_root = try alloc.dupe(u8, root);
    }
};

pub fn resolveRepoRoot(alloc: std.mem.Allocator, workspace_root: []const u8) ![]const u8 {
    const jj_dir = try std.fs.path.join(alloc, &.{ workspace_root, ".jj" });
    defer alloc.free(jj_dir);
    const repo_path = try std.fs.path.join(alloc, &.{ jj_dir, "repo" });
    defer alloc.free(repo_path);

    const stat = std.fs.cwd().statFile(repo_path) catch return alloc.dupe(u8, workspace_root);
    if (stat.kind == .directory) return alloc.dupe(u8, workspace_root);

    const contents = std.fs.cwd().readFileAlloc(alloc, repo_path, 4096) catch return alloc.dupe(u8, workspace_root);
    defer alloc.free(contents);

    const target = std.mem.trim(u8, contents, " \t\r\n");
    if (target.len == 0) return alloc.dupe(u8, workspace_root);

    const resolved = if (std.fs.path.isAbsolute(target))
        try alloc.dupe(u8, target)
    else
        try std.fs.path.resolve(alloc, &.{ jj_dir, target });
    defer alloc.free(resolved);

    const shared_jj_dir = std.fs.path.dirname(resolved) orelse return alloc.dupe(u8, workspace_root);
    return alloc.dupe(u8, std.fs.path.dirname(shared_jj_dir) orelse return alloc.dupe(u8, workspace_root));
}

pub fn expandHome(alloc: std.mem.Allocator, home: ?[]const u8, path: []const u8) ![]const u8 {
    if (path.len >= 2 and path[0] == '~' and path[1] == '/') {
        const h = home orelse return alloc.dupe(u8, path);
        return std.fs.path.join(alloc, &.{ h, path[2..] });
    }
    return alloc.dupe(u8, path);
}

pub fn displayPath(alloc: std.mem.Allocator, home: ?[]const u8, path: []const u8) ![]const u8 {
    const h = home orelse return alloc.dupe(u8, path);
    if (std.mem.eql(u8, path, h)) return alloc.dupe(u8, "~");
    if (std.mem.startsWith(u8, path, h) and path.len > h.len and path[h.len] == '/') {
        return std.fmt.allocPrint(alloc, "~{s}", .{path[h.len..]});
    }
    return alloc.dupe(u8, path);
}
