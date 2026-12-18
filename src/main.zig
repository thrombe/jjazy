const std = @import("std");

const utils_mod = @import("utils.zig");
const config_mod = @import("config.zig");

const event_mod = @import("event.zig");

pub const std_options = std.Options{
    .log_level = .debug,
    .logFn = utils_mod.FileLogger.log,
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}).init;
    const alloc = gpa.allocator();
    defer _ = gpa.deinit();

    var paths = try config_mod.Paths.init(alloc);
    errdefer paths.deinit(alloc);

    var config = config_mod.Config.load(alloc, paths.config_path) catch |e| blk: {
        utils_mod.dump_error(e);
        break :blk config_mod.Config{};
    };
    errdefer config.deinit(alloc);

    var log_path: ?[]const u8 = null;
    if (config.log_file) |configured| {
        log_path = try config_mod.expandHome(alloc, paths.home, configured);
        if (std.fs.path.dirname(log_path.?)) |dir| {
            std.fs.cwd().makePath(dir) catch {};
        }
    }

    try utils_mod.FileLogger.logger.init(.{
        .path = log_path.?,
        .allow_fail = true,
        .console_logs = false,
    });

    defer if (log_path) |path| alloc.free(path);
    defer utils_mod.FileLogger.logger.deinit();

    const app = try event_mod.App.init(alloc, paths, config);
    defer app.deinit();

    app.event_loop() catch |e| utils_mod.dump_error(e);
}
