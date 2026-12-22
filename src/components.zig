const std = @import("std");
const options = @import("options");

const utils_mod = @import("utils.zig");
const cast = utils_mod.cast;

const search_mod = @import("search.zig");
const unicode_mod = @import("unicode.zig");
const config_mod = @import("config.zig");

const lay_mod = @import("lay.zig");
const Vec2 = lay_mod.Vec2;

const term_mod = @import("term.zig");
const codes = term_mod.codes;
const symbols = term_mod.border;

const jj_mod = @import("jj.zig");

const event_mod = @import("event.zig");
const State = event_mod.State;
const App = event_mod.App;
const Action = event_mod.Action;

pub const Surface = struct {
    region: lay_mod.Region,

    y: i32 = 0,
    x: i32 = 0,

    y_scroll: i32 = 0,
    x_scroll: i32 = 0,
    border: bool = false,

    id: u32,
    depth: f32,
    screen: *term_mod.Screen,

    const Split = enum {
        none,
        gap,
        border,
    };

    fn init(screen: *term_mod.Screen, depth: f32, v: struct { origin: ?Vec2 = null, size: ?Vec2 = null }) !@This() {
        return .{
            .id = try screen.get_cmdbuf_id(depth),
            .depth = depth,
            .screen = screen,
            .region = .{
                .origin = v.origin orelse screen.term.screen.origin,
                .size = v.size orelse screen.term.screen.size,
            },
        };
    }

    fn size(self: *const @This()) Vec2 {
        return self.region.size;
    }

    fn clear(self: *@This()) !void {
        try self.screen.clear_region(self.id, self.region);
    }

    fn is_y_out(self: *@This()) bool {
        const region = self.region.border_sub(.splat(@intFromBool(self.border)));
        return !region.contains_y(region.origin.y + self.y);
    }

    fn is_x_out(self: *@This()) bool {
        const region = self.region.border_sub(.splat(@intFromBool(self.border)));
        return !region.contains_x(region.origin.x + self.x);
    }

    fn is_full(self: *@This()) bool {
        const region = self.region.border_sub(.splat(@intFromBool(self.border)));
        const x_full = region.size.y - 1 == self.y and self.is_x_out();
        return x_full or self.is_y_out();
    }

    fn new_line(self: *@This()) !void {
        try self.draw_buf("\n\n");
    }

    fn draw_border(self: *@This(), borders: anytype) !void {
        self.border = true;
        try self.screen.draw_border(self.id, self.region, borders);
    }

    fn apply_style(self: *@This(), style: term_mod.TermStyledGraphemeIterator.Style) !void {
        try style.write_to(self.screen.writer(self.id));
    }

    fn draw_border_heading(self: *@This(), heading: []const u8) !void {
        _ = try self.screen.draw_buf(self.id, heading, .{
            .origin = .{
                .x = @min(self.region.end().x, self.region.origin.x + 1),
                .y = self.region.origin.y,
            },
            .size = .{
                .x = @max(0, self.region.size.x - 2),
                .y = 1,
            },
        }, 0, 0, 0, @intCast(self.x_scroll + @max(0, -self.region.origin.x)));
    }

    fn draw_bufln(self: *@This(), buf: []const u8) !void {
        try self.draw_buf(buf);
        try self.new_line();
    }

    fn draw_buf(self: *@This(), buf: []const u8) !void {
        if (self.is_full()) return;

        self.y = @max(0, self.y);
        self.y_scroll = @max(0, self.y_scroll);
        const res = try self.screen.draw_buf(
            self.id,
            buf,
            self.region.border_sub(.splat(@intFromBool(self.border))),
            self.y,
            self.x,
            cast(u32, self.y_scroll),
            @intCast(self.x_scroll + @max(0, -self.region.origin.x)),
        );
        self.y = res.y;
        self.x = res.x;
        self.y_scroll -= res.skipped;
    }

    fn split_x(self: *@This(), x: i32, split: Split, keep: enum { left, right }) !@This() {
        const regions = self.region.border_sub(.splat(@intFromBool(self.border))).split_x(x, split != .none);

        if (split == .border) {
            try self.screen.draw_split(
                self.id,
                self.region,
                regions.split,
                null,
                self.border,
                symbols.thin.square,
            );
        }

        var other = @This(){
            .id = try self.screen.get_cmdbuf_id(self.depth),
            .depth = self.depth,
            .screen = self.screen,
            .region = regions.right,
        };

        self.* = @This(){
            .id = self.id,
            .depth = self.depth,
            .screen = self.screen,
            .region = regions.left,
        };

        switch (keep) {
            .left => {},
            .right => std.mem.swap(@This(), self, &other),
        }

        return other;
    }

    fn split_y(self: *@This(), y: i32, split: Split, keep: enum { top, bottom }) !@This() {
        const regions = self.region.border_sub(.splat(@intFromBool(self.border))).split_y(y, split != .none);

        if (split == .border) {
            try self.screen.draw_split(
                self.id,
                self.region,
                null,
                regions.split,
                self.border,
                symbols.thin.square,
            );
        }

        var other = @This(){
            .id = try self.screen.get_cmdbuf_id(self.depth),
            .depth = self.depth,
            .screen = self.screen,
            .region = regions.bottom,
        };

        self.* = @This(){
            .id = self.id,
            .depth = self.depth,
            .screen = self.screen,
            .region = regions.top,
        };

        switch (keep) {
            .top => {},
            .bottom => std.mem.swap(@This(), self, &other),
        }

        return other;
    }
};

pub const TextInput = struct {
    hash: u64 = 0,
    cursor: u32 = 0,
    text: std.ArrayList(u8),

    fn init(alloc: std.mem.Allocator) @This() {
        var self = @This(){ .text = .init(alloc) };
        self.update_hash();
        return self;
    }

    fn deinit(self: *@This()) void {
        self.text.deinit();
    }

    pub fn reset(self: *@This()) void {
        self.hash = 0;
        self.cursor = 0;
        self.text.clearRetainingCapacity();
        self.update_hash();
    }

    pub fn left(self: *@This()) void {
        self.cursor -|= 1;
    }

    pub fn right(self: *@This()) void {
        self.cursor += 1;
        if (self.cursor > self.text.items.len) {
            self.cursor = cast(u32, self.text.items.len);
        }
    }

    pub fn left_word(self: *@This()) void {
        self.left();
        while (true) {
            if (' ' == self.peek_back() orelse return) {
                return;
            } else {
                self.left();
            }
        }
    }

    pub fn right_word(self: *@This()) void {
        self.right();
        while (true) {
            if (' ' == self.peek() orelse return) {
                return;
            } else {
                self.right();
            }
        }
    }

    fn update_hash(self: *@This()) void {
        var hasher = std.hash.Wyhash.init(0);
        // we don't want it to be 0 ever
        hasher.update(&.{42});
        hasher.update(self.text.items);
        self.hash = hasher.final();
    }

    pub fn write(self: *@This(), byte: u8) !void {
        defer self.update_hash();
        try self.text.insert(self.cursor, byte);
        self.cursor += 1;
    }

    pub fn peek(self: *@This()) ?u8 {
        if (self.text.items.len > self.cursor) {
            return self.text.items[self.cursor];
        } else {
            return null;
        }
    }

    pub fn peek_back(self: *@This()) ?u8 {
        if (self.text.items.len >= self.cursor and self.cursor > 0) {
            return self.text.items[self.cursor - 1];
        } else {
            return null;
        }
    }

    pub fn back(self: *@This()) ?u8 {
        defer self.update_hash();
        if (self.text.items.len >= self.cursor and self.cursor > 0) {
            defer self.cursor -= 1;
            return self.text.orderedRemove(self.cursor - 1);
        } else {
            return null;
        }
    }

    fn draw(self: *const @This(), surf: *Surface, cursor: bool) !void {
        try surf.draw_buf(self.text.items[0..self.cursor]);
        if (cursor) try surf.apply_style(.invert);
        if (self.text.items.len > self.cursor) {
            try surf.draw_buf(self.text.items[self.cursor..][0..1]);
        } else {
            try surf.draw_buf(" ");
        }
        if (cursor) try surf.apply_style(.reset);
        if (self.text.items.len > self.cursor + 1) {
            try surf.draw_buf(self.text.items[self.cursor + 1 ..]);
        }
    }
};

pub const Toaster = struct {
    alloc: std.mem.Allocator,
    id: Id = 0,
    // toasts need to maintain order even when adding/removing items
    toasts: std.AutoArrayHashMap(Id, Toast),

    pub const Id = u32;
    pub const Toast = struct {
        msg: []const u8,
        mode: Mode,

        pub const Mode = union(enum) {
            err: anyerror,
            success,
            info,
            warn,
            none,
        };
    };

    pub fn deinit(self: *@This()) void {
        var it = self.toasts.iterator();
        while (it.next()) |toast| {
            self.alloc.free(toast.value_ptr.*.msg);
        }
        self.toasts.deinit();
    }

    pub fn add(self: *@This(), toast: Toast) !Id {
        defer self.id += 1;
        const id = self.id;
        try self.toasts.put(id, toast);
        return id;
    }

    pub fn remove(self: *@This(), id: Id) void {
        const toast = self.toasts.fetchOrderedRemove(id) orelse return;
        self.alloc.free(toast.value.msg);
    }

    fn render(self: *@This(), surface: *Surface, app: *App, dir: enum { down, up }) !void {
        const temp = app.arena.allocator();
        var buf = std.ArrayList(Toaster.Toast).init(temp);

        var it = self.toasts.iterator();
        while (it.next()) |e| try buf.append(e.value_ptr.*);

        var toast: Surface = undefined;
        for (buf.items) |e| {
            var height = utils_mod.LineIterator.init(e.msg).count_height();
            height += 2;

            switch (dir) {
                .up => {
                    toast = try surface.split_y(height, .gap, .bottom);
                },
                .down => {
                    toast = try surface.split_y(-height, .gap, .top);
                },
            }

            try toast.apply_style(.{ .foreground_color = switch (e.mode) {
                .err => .from_theme(.errors),
                .warn => .from_theme(.warnings),
                .info => .from_theme(.info),
                .success => .from_theme(.success),
                .none => .from_theme(.dim_text),
            } });
            try toast.clear();
            try toast.draw_border(symbols.thin.square);
            if (e.mode == .err) {
                try toast.apply_style(.{ .foreground_color = .from_theme(.max_contrast) });
                try toast.apply_style(.bold);
                try toast.draw_border_heading(try std.fmt.allocPrint(temp, " {any} ", .{e.mode.err}));
            }
            try toast.apply_style(.reset);

            try toast.draw_buf(e.msg);
        }
    }
};

pub const HelpSlate = struct {
    alloc: std.mem.Allocator,
    action_help_map: ActionHelpMap,

    const ActionHelpMap = std.AutoHashMap(Action, []const u8);

    pub fn init(alloc: std.mem.Allocator) !@This() {
        var map = ActionHelpMap.init(alloc);
        errdefer map.deinit();

        for (event_mod.action_help) |help| {
            try map.put(help.action, help.help);
        }

        return .{
            .alloc = alloc,
            .action_help_map = map,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.action_help_map.deinit();
    }

    // TODO: make window width dynamic with a min size
    pub fn render(self: *@This(), surface: *Surface, app: *App) !void {
        const temp = app.arena.allocator();
        const cmp = event_mod.InputActionMap.Input.HashCtx{};

        const HelpItem = struct {
            key: []const u8,
            desc: []const u8,
        };
        var help_items = std.ArrayList(HelpItem).init(temp);
        var scratch = std.ArrayList(u8).init(temp);

        var it = app.input_action_map.map.iterator();
        while (it.next()) |iam| {
            if (!cmp.eql_state(iam.key_ptr.state, app.state)) continue;
            const help = self.action_help_map.get(iam.value_ptr.*) orelse {
                std.log.debug("missing help entry for: {any}", .{iam.value_ptr.*});
                return error.MissingHelpEntry;
            };
            switch (iam.key_ptr.input) {
                inline .key, .functional, .mouse => |key| if (key.action == .repeat) continue,
                else => continue,
            }
            switch (iam.value_ptr.*) {
                // .toggle_help => continue,
                else => {},
            }
            switch (iam.key_ptr.input) {
                .key => |key| {
                    // NOTE: key + shift is usually a different key. ('k' vs 'K')
                    //  BUT, here we usually want it to work with/without kitty kb protocol
                    //  so we add keys with and without .shift
                    if (key.mod.shift) continue;
                },
                else => {},
            }

            switch (iam.key_ptr.input) {
                inline .key, .functional, .mouse => |key| switch (key.action) {
                    .release => try scratch.writer().print("release ", .{}),
                    .repeat, .none, .press => {},
                },
                else => {},
            }
            switch (iam.key_ptr.input) {
                .key => |key| {
                    inline for (std.meta.fields(@TypeOf(key.mod))) |field| {
                        if (comptime std.mem.eql(u8, field.name, "shift")) continue;
                        if (@field(key.mod, field.name)) {
                            try scratch.writer().print("{s} + ", .{field.name});
                        }
                    }
                },
                .functional => |key| {
                    inline for (std.meta.fields(@TypeOf(key.mod))) |field| {
                        if (@field(key.mod, field.name)) {
                            try scratch.writer().print("{s} + ", .{field.name});
                        }
                    }
                },
                else => {},
            }
            switch (iam.key_ptr.input) {
                .key => |key| {
                    switch (key.key) {
                        ' ' => try scratch.writer().print("space", .{}),
                        else => try scratch.writer().print("{c}", .{key.key}),
                    }
                },
                .functional => |key| {
                    try scratch.writer().print("{s}", .{@tagName(key.key)});
                },
                .mouse => |key| {
                    try scratch.writer().print("mouse {s}", .{@tagName(key.key)});
                },
                else => {},
            }

            try help_items.append(.{ .key = try scratch.toOwnedSlice(), .desc = help });
        }

        const SortCtx = struct {
            fn lessThan(_: @This(), lhs: HelpItem, rhs: HelpItem) bool {
                if (std.mem.eql(u8, lhs.desc, rhs.desc)) {
                    return std.mem.lessThan(u8, lhs.key, rhs.key);
                }
                return std.mem.lessThan(u8, lhs.desc, rhs.desc);
            }
        };
        std.mem.sort(HelpItem, help_items.items, SortCtx{}, SortCtx.lessThan);

        // +2 for border :|
        surface.region = surface.region.split_y(-cast(i32, help_items.items.len + 2), false).bottom;

        try surface.clear();
        try surface.apply_style(.bold);
        try surface.apply_style(.{ .foreground_color = .from_theme(.bright_info) });
        try surface.draw_border(symbols.thin.rounded);
        try surface.apply_style(.{ .foreground_color = .from_theme(.default_foreground) });
        try scratch.writer().print(" Help: {s} ", .{app.state.short_display()});
        try surface.draw_border_heading(scratch.items);
        try surface.apply_style(.reset);

        const desc = surface;
        var keys = try desc.split_x(20, .gap, .right);

        var i: u32 = 0;
        while (!desc.is_full()) {
            defer i += 1;
            if (i >= help_items.items.len) {
                break;
            }
            const item = help_items.items[i];

            const pad = keys.region.size.x - @as(i32, @intCast(item.key.len));
            for (0..@intCast(@max(0, pad))) |_| {
                try keys.draw_buf(" ");
            }
            try keys.apply_style(.bold);
            try keys.apply_style(.{ .foreground_color = .from_theme(.alt_info) });
            try keys.draw_bufln(item.key);
            try keys.apply_style(.reset);

            try desc.apply_style(.bold);
            try desc.apply_style(.{ .foreground_color = .from_theme(.info) });
            try desc.draw_bufln(item.desc);
            try desc.apply_style(.reset);
        }
    }
};

const JjazyLogs = struct {};

pub const ContentMatch = struct {
    line: i32,
    start: u32,
    end: u32,
};

pub const ContentSearch = struct {
    query_hash: u64 = 0,
    content_ptr: usize = 0,
    content_len: usize = 0,
    matches: std.ArrayListUnmanaged(ContentMatch) = .empty,
    current: usize = 0,
    viewport_height: i32 = 0,

    fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        self.matches.deinit(alloc);
    }
};

fn plainLine(width_table: *unicode_mod.WidthTable, line: []const u8, out: *std.ArrayList(u8)) !void {
    out.clearRetainingCapacity();
    var it = try term_mod.TermStyledGraphemeIterator.init(width_table, line);
    while (try it.next()) |token| {
        // Skip escape sequences / control codes.
        if (token.codepoint != null) continue;
        try out.appendSlice(token.grapheme);
    }
}

fn updateContentSearch(
    searcher: *search_mod.SublimeSearcher,
    alloc: std.mem.Allocator,
    search: *ContentSearch,
    content: []const u8,
    query: []const u8,
    width_table: *unicode_mod.WidthTable,
) !bool {
    const query_hash = std.hash.Wyhash.hash(0, query);
    const content_ptr = @intFromPtr(content.ptr);
    if (search.query_hash == query_hash and
        search.content_ptr == content_ptr and
        search.content_len == content.len)
    {
        return false;
    }
    search.query_hash = query_hash;
    search.content_ptr = content_ptr;
    search.content_len = content.len;
    search.matches.clearRetainingCapacity();
    search.current = 0;

    if (query.len == 0) return true;

    var plain = std.ArrayList(u8).init(alloc);
    defer plain.deinit();

    var line_it = utils_mod.LineIterator.init(content);
    var line_no: i32 = 0;
    while (line_it.next()) |line| : (line_no += 1) {
        try plainLine(width_table, line, &plain);
        const m = try searcher.best_match(plain.items, query, .insensitive) orelse continue;
        if (m.matches.len == 0) continue;
        try search.matches.append(alloc, .{
            .line = line_no,
            .start = m.matches[0],
            .end = m.matches[m.matches.len - 1] + 1,
        });
    }

    return true;
}

fn moveContentSearch(
    searcher: *search_mod.SublimeSearcher,
    alloc: std.mem.Allocator,
    search: *ContentSearch,
    content: []const u8,
    query: []const u8,
    next: bool,
    width_table: *unicode_mod.WidthTable,
) !void {
    _ = try updateContentSearch(searcher, alloc, search, content, query, width_table);
    if (search.matches.items.len == 0) return;

    if (next) {
        if (search.current + 1 >= search.matches.items.len) return;
        search.current += 1;
    } else {
        if (search.current == 0) return;
        search.current -= 1;
    }
}

fn drawContentLine(
    surface: *Surface,
    line: []const u8,
    match: ?ContentMatch,
    current: bool,
    width_table: *unicode_mod.WidthTable,
    scratch: *std.ArrayList(u8),
) !void {
    const m = match orelse {
        try surface.draw_bufln(line);
        return;
    };

    const Style = term_mod.TermStyledGraphemeIterator.Style;
    const StyleSet = term_mod.TermStyledGraphemeIterator.StyleSet;

    scratch.clearRetainingCapacity();
    var it = try term_mod.TermStyledGraphemeIterator.init(width_table, line);
    var plain: u32 = 0;
    var emitted: ?StyleSet = null;
    while (try it.next()) |token| {
        // Escape sequences update the iterator's style. Re-emitting from the
        // parsed style keeps the highlight on top of whatever bat/delta set.
        if (token.codepoint != null) continue;

        const start = plain;
        const end = plain + @as(u32, @intCast(token.grapheme.len));

        var desired = it.style;
        if (start < m.end and end > m.start) {
            // Current match: inverted colors. Other matches: underlined.
            if (current) {
                std.mem.swap(term_mod.TermStyledGraphemeIterator.Color, &desired.foreground_color, &desired.background_color);
            } else {
                desired.underline = .single;
            }
        }

        if (emitted == null) {
            // Each line is self-contained; start from a known style so
            // leftover state from the previous line cannot leak in.
            const reset: Style = .reset;
            try reset.write_to(scratch.writer());
            emitted = .{};
        }
        try emitted.?.write_diff(desired, scratch.writer());
        emitted = desired;

        try scratch.appendSlice(token.grapheme);
        plain = end;
    }
    if (emitted != null) {
        const reset: Style = .reset;
        try reset.write_to(scratch.writer());
    }
    try surface.draw_bufln(scratch.items);
}

fn DiffSlate(Op: type) type {
    return struct {
        alloc: std.mem.Allocator,
        cache: Cache,
        searcher: search_mod.SublimeSearcher,
        context: u32 = 3,
        whitespace: event_mod.WhitespaceMode = .none,

        const Hash = struct {
            hash: Op.Hash,
            context: u32,
            whitespace: event_mod.WhitespaceMode,
        };
        pub const Diff = struct {
            y: i32 = 0,
            buf: jj_mod.Formatted = .{},
            status: jj_mod.Formatted = .{},
            search: ContentSearch = .{},

            fn deinit(self: *const @This(), alloc: std.mem.Allocator) void {
                alloc.free(self.buf.buf);
                alloc.free(self.status.buf);
                var search = self.search;
                search.deinit(alloc);
            }
        };
        const Cache = utils_mod.DllLruCache(Hash, Diff, .{ .ptr = .follow });

        fn deinit(self: *@This()) void {
            while (self.cache.pop()) |e| {
                e.val.deinit(self.alloc);
            }
            self.cache.deinit();
            self.searcher.deinit();
        }

        pub fn put(self: *@This(), hash: Op.Hash, context: u32, val: Diff) !void {
            try self.cache.put(.{ .hash = hash, .context = context, .whitespace = self.whitespace }, val);
        }

        pub fn get(self: *@This(), hash: Op.Hash, op: Cache.Op) ?*Diff {
            return self.cache.get(.{ .hash = hash, .context = self.context, .whitespace = self.whitespace }, op);
        }

        pub fn getOrPut(self: *@This(), hash: Op.Hash, context: u32) !Cache.GetOrPutEntry {
            return try self.cache.getOrPut(.{ .hash = hash, .context = context, .whitespace = self.whitespace });
        }

        fn update_search(self: *@This(), diff: *Diff, query: []const u8, width_table: *unicode_mod.WidthTable) !bool {
            return updateContentSearch(&self.searcher, self.alloc, &diff.search, diff.buf.buf, query, width_table);
        }

        fn scroll_to_match(self: *@This(), diff: *Diff) void {
            _ = self;
            if (diff.search.matches.items.len == 0) return;
            const match = diff.search.matches.items[diff.search.current];
            const offset = if (diff.search.viewport_height > 0) @divTrunc(diff.search.viewport_height, 2) else 3;
            diff.y = @max(0, cast(i32, diff.status.height) + match.line - offset);
        }

        pub fn move_search(self: *@This(), diff: *Diff, query: []const u8, next: bool, width_table: *unicode_mod.WidthTable) !void {
            try moveContentSearch(&self.searcher, self.alloc, &diff.search, diff.buf.buf, query, next, width_table);
            self.scroll_to_match(diff);
        }

        fn render(self: *@This(), surface: *Surface, app: *App, focused: Op) !void {
            defer while (self.cache.retaining_pop(100)) |diff| {
                diff.val.deinit(self.alloc);
            };
            if (self.get(focused.hash, .touch)) |diff| {
                const state = app.state;
                const query = app.renderer.text_input.text.items;
                const width_table = &surface.screen.unicode_width_table;

                if (state.is_diff_focused() and (state.is_diff_search() or query.len > 0)) {
                    var heading_buf: [64]u8 = undefined;
                    var heading: []const u8 = " Search ";
                    if (diff.search.matches.items.len > 0) {
                        heading = try std.fmt.bufPrint(&heading_buf, " Search [{d}/{d}] ", .{ diff.search.current + 1, diff.search.matches.items.len });
                    }

                    var search_box = try surface.split_y(-3, .none, .top);
                    try search_box.clear();
                    try search_box.draw_border(symbols.thin.rounded);
                    try search_box.draw_border_heading(heading);
                    try app.renderer.text_input.draw(&search_box, state.is_diff_search());
                }

                diff.search.viewport_height = surface.region.size.y;
                if (state.is_diff_focused()) {
                    if (try self.update_search(diff, query, width_table)) {
                        self.scroll_to_match(diff);
                    }
                }

                diff.y = @max(0, diff.y);
                // +2 just so it is visually obvious in the UI that the diff has ended
                diff.y = @min(diff.y, cast(i32, diff.buf.height + diff.status.height) - surface.region.size.y + 2);

                var skip_y = diff.y;
                var it = utils_mod.LineIterator.init(diff.status.buf);
                while (it.next()) |line| {
                    if (surface.y < skip_y) {
                        skip_y -= 1;
                        continue;
                    }
                    try surface.draw_bufln(line);

                    if (surface.is_full()) break;
                }
                if (surface.is_full()) return;

                var scratch = std.ArrayList(u8).init(self.alloc);
                defer scratch.deinit();

                it = utils_mod.LineIterator.init(diff.buf.buf);
                var i: i32 = 0;
                var match_index: usize = 0;
                while (it.next()) |line| {
                    defer i += 1;
                    if (surface.y < skip_y) {
                        skip_y -= 1;
                        continue;
                    }

                    while (match_index < diff.search.matches.items.len and diff.search.matches.items[match_index].line < i) {
                        match_index += 1;
                    }
                    const match: ?ContentMatch = if (state.is_diff_focused() and match_index < diff.search.matches.items.len and diff.search.matches.items[match_index].line == i)
                        diff.search.matches.items[match_index]
                    else
                        null;
                    const is_current = match != null and match_index == diff.search.current;

                    try drawContentLine(surface, line, match, is_current, width_table, &scratch);

                    if (surface.is_full()) break;
                }
            } else {
                try surface.draw_buf(" loading ... ");
            }
        }
    };
}

pub const BookmarkRow = struct {
    name: []const u8,
    remote: ?[]const u8 = null,
    conflict: bool = false,
    /// null = absent/deleted side (no commit to act on)
    commit_id: ?[]const u8 = null,
    description: []const u8 = "",
    side: jj_mod.Schema.BookmarkTargetSide = .normal,
    /// Fuzzy-search label for this row (includes all variants separately).
    search_label: []const u8,
};

const BookmarkSlate = struct {
    alloc: std.mem.Allocator,
    buf: []const u8,
    it: jj_mod.Bookmark.Parsed.Iterator,
    y: i32 = 0,
    skip_y: i32 = 0,

    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(BookmarkRow),
    search_labels: std.ArrayList([]const u8),
    selected: ?BookmarkRow = null,

    input_hash: u64 = 0,
    forget_include_remotes: bool = false,
    bookmark_searcher: search_mod.SublimeSearcher,
    bookmark_search_collector: search_mod.SearchCollector,
    searched_rows: []const search_mod.SearchCollector.Match = &.{},

    fn init(alloc: std.mem.Allocator) @This() {
        return .{
            .alloc = alloc,
            .arena = .init(alloc),
            .buf = &.{},
            .it = .init(alloc, &.{}),
            .rows = .init(alloc),
            .search_labels = .init(alloc),
            .bookmark_searcher = .init(alloc, .{}),
            .bookmark_search_collector = .init(alloc),
        };
    }

    fn deinit(self: *@This()) void {
        self.alloc.free(self.buf);
        self.it.deinit();
        self.rows.deinit();
        self.search_labels.deinit();
        self.arena.deinit();
        self.selected = null;
        self.bookmark_searcher.deinit();
        self.bookmark_search_collector.deinit();
    }

    pub fn update(self: *@This(), buf: jj_mod.Formatted, app: *App) !void {
        self.alloc.free(self.buf);
        self.selected = null;
        self.y = 0;
        self.skip_y = 0;
        self.buf = buf.buf;
        self.input_hash = 0;
        try self._update_cache();
        try self.maybe_update_search(&app.renderer);
    }

    fn _update_cache(self: *@This()) !void {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        self.rows.clearRetainingCapacity();
        self.search_labels.clearRetainingCapacity();
        self.it.reset(self.buf);
        while (try self.it.next()) |bookmark| {
            const b = bookmark.parsed;
            if (b.targets.len == 0) {
                // Absent / deleted bookmark with no targets — still list it.
                const label = try self.make_search_label(arena, b.name, b.remote, null, "");
                try self.rows.append(.{
                    .name = try arena.dupe(u8, b.name),
                    .remote = if (b.remote) |r| try arena.dupe(u8, r) else null,
                    .conflict = b.conflict,
                    .commit_id = null,
                    .description = "",
                    .side = .normal,
                    .search_label = label,
                });
                try self.search_labels.append(label);
                continue;
            }

            for (b.targets) |t| {
                const label = try self.make_search_label(arena, b.name, b.remote, t.commit_id, t.description);
                try self.rows.append(.{
                    .name = try arena.dupe(u8, b.name),
                    .remote = if (b.remote) |r| try arena.dupe(u8, r) else null,
                    .conflict = b.conflict,
                    .commit_id = if (t.commit_id) |commit_id| try arena.dupe(u8, commit_id) else null,
                    .description = try arena.dupe(u8, t.description),
                    .side = t.side,
                    .search_label = label,
                });
                try self.search_labels.append(label);
            }
        }
    }

    fn make_search_label(
        self: *@This(),
        arena: std.mem.Allocator,
        name: []const u8,
        remote: ?[]const u8,
        commit_id: ?[]const u8,
        description: []const u8,
    ) ![]const u8 {
        _ = self;
        var list = std.ArrayList(u8).init(arena);
        try list.appendSlice(name);
        if (remote) |r| {
            try list.append('@');
            try list.appendSlice(r);
        }
        if (commit_id) |c| {
            try list.append(' ');
            try list.appendSlice(c[0..@min(c.len, 8)]);
        }
        if (description.len > 0) {
            try list.append(' ');
            try list.appendSlice(description);
        }
        return list.items;
    }

    fn maybe_update_search(self: *@This(), renderer: *Renderer) !void {
        if (renderer.text_input.hash == self.input_hash) return;
        self.input_hash = renderer.text_input.hash;
        // One search entry per row so every conflict/remote variant can match.
        self.searched_rows = try self.bookmark_search_collector.reorder_strings(
            self.search_labels.items,
            renderer.text_input.text.items,
            &self.bookmark_searcher,
            .insensitive,
        );
    }

    fn reset(self: *@This()) void {
        self.y = 0;
        self.it.reset(self.buf);
    }

    const Include = struct {
        local_only: bool = true,
        remotes: bool = true,
        git_as_remote: bool = false,
        /// When false, conflicted bookmarks collapse to one row (view mode).
        /// When true, each conflict side is its own row (goto mode).
        expand_conflicts: bool = false,
    };

    fn same_ref(a: BookmarkRow, b: BookmarkRow) bool {
        if (!std.mem.eql(u8, a.name, b.name)) return false;
        const ar = a.remote orelse "";
        const br = b.remote orelse "";
        return std.mem.eql(u8, ar, br);
    }

    fn row_included(self: *const @This(), row: BookmarkRow, include: Include, idx: usize, querying: bool) bool {
        if (!include.local_only and row.remote == null) return false;
        if (!include.remotes and row.remote != null) return false;
        if (!include.git_as_remote and std.mem.eql(u8, row.remote orelse &.{}, "git")) return false;
        // Absent remotes are noise in the list.
        if (row.commit_id == null) return false;
        // Collapse conflict sides unless goto-style expansion is on.
        if (!include.expand_conflicts and row.conflict) {
            var k: usize = 0;
            while (k < idx) : (k += 1) {
                const prev = if (querying)
                    self.rows.items[self.searched_rows[k].index]
                else
                    self.rows.items[k];
                if (prev.conflict and same_ref(prev, row)) return false;
            }
        }
        return true;
    }

    // TODO: make window width dynamic with a min size
    fn render(self: *@This(), surface: *Surface, renderer: *Renderer, app: *App, v: struct {
        update_search: bool = true,
        heading: []const u8 = " Bookmarks ",
    }, include: Include, show: struct {
        targets: bool = true,
    }) !void {
        // Only filter via search when actively searching. Otherwise walk `rows`
        // directly — searched_rows has been stale and hid new bookmarks.
        const querying = v.update_search and renderer.text_input.text.items.len > 0;
        if (querying) {
            try self.maybe_update_search(renderer);
        }
        try surface.clear();

        try surface.apply_style(.bold);
        try surface.draw_border(symbols.thin.rounded);
        try surface.draw_border_heading(v.heading);
        try surface.apply_style(.reset);

        var gutter = try surface.split_x(2, .gap, .right);

        self.y = @max(0, self.y);
        if (self.skip_y > self.y) {
            self.skip_y = self.y;
        }

        var ended = false;
        var i: i32 = 0;

        const total: usize = if (querying) self.searched_rows.len else self.rows.items.len;
        var j: usize = 0;
        while (j < total) : (j += 1) {
            const row = if (querying)
                self.rows.items[self.searched_rows[j].index]
            else
                self.rows.items[j];
            const at_end = j + 1 == total;

            if (!self.row_included(row, include, j, querying)) {
                ended = ended or at_end;
                continue;
            }

            defer i += 1;
            if (self.skip_y > i) {
                ended = ended or at_end;
                continue;
            }

            try surface.apply_style(.{ .foreground_color = .from_theme(.info) });
            try surface.draw_buf(row.name);
            try surface.apply_style(.reset);

            if (row.remote) |remote| {
                try surface.apply_style(.{ .foreground_color = .from_theme(.alt_info) });
                try surface.draw_buf("@");
                try surface.draw_buf(remote);
                try surface.apply_style(.reset);
            }

            // Collapsed view: red "conflict" after the name. Expanded goto view:
            // per-side +/- instead (shown with targets below).
            if (row.conflict and !include.expand_conflicts) {
                try surface.draw_buf(" ");
                try surface.apply_style(.{ .foreground_color = .from_theme(.errors) });
                try surface.draw_buf("conflict");
                try surface.apply_style(.reset);
            }

            if (show.targets) {
                if (include.expand_conflicts and row.conflict) {
                    try surface.draw_buf(" ");
                    try surface.apply_style(.{ .foreground_color = .from_theme(switch (row.side) {
                        .added => .success,
                        .removed => .errors,
                        .normal => .info,
                    }) });
                    try surface.draw_buf(switch (row.side) {
                        .added => "+",
                        .removed => "-",
                        .normal => "?",
                    });
                    try surface.apply_style(.reset);
                }
                if (row.commit_id) |commit_id| {
                    // Collapsed conflicts: name + marker only; sides carry commits in goto.
                    if (include.expand_conflicts or !row.conflict) {
                        try surface.draw_buf(" ");
                        try surface.apply_style(.{ .foreground_color = .from_theme(.alt_info) });
                        try surface.draw_buf(commit_id[0..@min(commit_id.len, 8)]);
                        try surface.apply_style(.reset);
                    }
                }
                if (row.description.len > 0 and (include.expand_conflicts or !row.conflict)) {
                    try surface.draw_buf(" ");
                    try surface.apply_style(.{ .foreground_color = .from_theme(.dim_text) });
                    try surface.draw_buf(row.description);
                    try surface.apply_style(.reset);
                }
            }
            try surface.new_line();

            if (i == self.y) {
                self.selected = row;
                try gutter.draw_bufln("->");
            } else {
                try gutter.new_line();
            }

            ended = ended or at_end;
            if (surface.is_full()) break;
        }
        if (total == 0) ended = true;

        if (ended and self.y >= i and i > 0) {
            self.y = i - 1;
        }

        if (self.y >= i and !ended and i > 0) {
            self.skip_y += 1;
            try app._send_event(.rerender);
        }
    }
};

pub const WorkspaceRow = struct {
    name: []const u8,
    commit_id: []const u8,
    change_id: []const u8,
    description: []const u8,
    current: bool,
    path: ?[]const u8,
};

const WorkspaceSlate = struct {
    alloc: std.mem.Allocator,
    buf: []const u8 = &.{},
    it: jj_mod.Workspace.Iterator,
    y: i32 = 0,
    skip_y: i32 = 0,

    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(WorkspaceRow),
    search_labels: std.ArrayList([]const u8),
    selected: ?WorkspaceRow = null,

    input_hash: u64 = 0,
    searcher: search_mod.SublimeSearcher,
    search_collector: search_mod.SearchCollector,
    searched_rows: []const search_mod.SearchCollector.Match = &.{},

    fn init(alloc: std.mem.Allocator) @This() {
        return .{
            .alloc = alloc,
            .arena = .init(alloc),
            .it = .init(&.{}),
            .rows = .init(alloc),
            .search_labels = .init(alloc),
            .searcher = .init(alloc, .{}),
            .search_collector = .init(alloc),
        };
    }

    fn deinit(self: *@This()) void {
        self.alloc.free(self.buf);
        self.rows.deinit();
        self.search_labels.deinit();
        self.arena.deinit();
        self.searcher.deinit();
        self.search_collector.deinit();
    }

    fn reset(self: *@This()) void {
        self.y = 0;
        self.skip_y = 0;
        self.selected = null;
        self.input_hash = 0;
    }

    pub fn update(self: *@This(), buf: jj_mod.Formatted, app: *App) !void {
        self.alloc.free(self.buf);
        self.buf = buf.buf;
        self.reset();
        try self._update_cache(app);
    }

    fn _update_cache(self: *@This(), app: *App) !void {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        self.rows.clearRetainingCapacity();
        self.search_labels.clearRetainingCapacity();

        self.it.reset(self.buf);
        while (self.it.next()) |w| {
            const path: ?[]const u8 = if (w.root) |root|
                try arena.dupe(u8, root)
            else if (w.current)
                try arena.dupe(u8, app.workspace_root_path)
            else if (std.mem.eql(u8, w.name, "default"))
                try arena.dupe(u8, app.repo_root_path)
            else
                null;

            var label = std.ArrayList(u8).init(arena);
            try label.appendSlice(w.name);
            try label.append(' ');
            try label.appendSlice(w.commit_id[0..@min(w.commit_id.len, 8)]);
            try label.append(' ');
            try label.appendSlice(w.change_id[0..@min(w.change_id.len, 8)]);
            if (w.description.len > 0) {
                try label.append(' ');
                try label.appendSlice(w.description);
            }
            if (path) |p| {
                try label.append(' ');
                try label.appendSlice(p);
            }

            try self.rows.append(.{
                .name = try arena.dupe(u8, w.name),
                .commit_id = try arena.dupe(u8, w.commit_id),
                .change_id = try arena.dupe(u8, w.change_id),
                .description = try arena.dupe(u8, w.description),
                .current = w.current,
                .path = path,
            });
            try self.search_labels.append(label.items);
        }
    }

    fn maybe_update_search(self: *@This(), renderer: *Renderer) !void {
        if (renderer.text_input.hash == self.input_hash) return;
        self.input_hash = renderer.text_input.hash;
        self.searched_rows = try self.search_collector.reorder_strings(
            self.search_labels.items,
            renderer.text_input.text.items,
            &self.searcher,
            .insensitive,
        );
    }

    fn filteredRow(self: *const @This(), index: usize, querying: bool) WorkspaceRow {
        return if (querying)
            self.rows.items[self.searched_rows[index].index]
        else
            self.rows.items[index];
    }

    fn render(self: *@This(), surface: *Surface, renderer: *Renderer, app: *App, temp: std.mem.Allocator) !void {
        const mode = app.state.workspace;
        const querying = switch (mode) {
            .view, .search, .confirm_forget => renderer.text_input.text.items.len > 0,
            else => false,
        };
        if (querying) try self.maybe_update_search(renderer);

        const needs_box = switch (mode) {
            .view => renderer.text_input.text.items.len > 0,
            .search, .add, .rename, .config_root, .confirm_forget => true,
        };
        var input_box: ?Surface = null;
        if (needs_box) {
            // Same layout as the bookmarks popup: a separate input box above the list.
            var box = try surface.split_y(3, .none, .bottom);
            try box.clear();
            try box.draw_border(symbols.thin.rounded);
            input_box = box;
        }

        try surface.clear();
        try surface.apply_style(.bold);
        try surface.draw_border(symbols.thin.rounded);
        try surface.draw_border_heading(" Workspaces ");
        try surface.apply_style(.reset);

        if (app.paths.config_path == null) {
            try surface.apply_style(.{ .foreground_color = .from_theme(.warnings) });
            try surface.draw_bufln(" XDG_CONFIG_HOME is not set. Set it to configure jjazy.");
            try surface.apply_style(.reset);
        } else if (app.config.workspace_root == null) {
            try surface.apply_style(.{ .foreground_color = .from_theme(.warnings) });
            try surface.draw_bufln(" workspace_root is not configured. Press 'r' to set it.");
            try surface.apply_style(.reset);
        }

        var gutter = try surface.split_x(3, .none, .right);

        self.y = @max(0, self.y);
        if (self.skip_y > self.y) self.skip_y = self.y;
        self.selected = null;

        const total: usize = if (querying) self.searched_rows.len else self.rows.items.len;
        var i: i32 = 0;
        var j: usize = 0;
        while (j < total) : (j += 1) {
            const row = self.filteredRow(j, querying);
            defer i += 1;
            if (self.skip_y > i) continue;

            const marker = if (row.current) "* " else "  ";
            try surface.draw_buf(marker);
            try surface.apply_style(.{ .foreground_color = .from_theme(.info) });
            try surface.draw_buf(row.name);
            try surface.apply_style(.reset);

            try surface.draw_buf(" ");
            try surface.apply_style(.{ .foreground_color = .from_theme(.default_foreground) });
            try surface.draw_buf(row.commit_id[0..@min(row.commit_id.len, 8)]);
            try surface.apply_style(.reset);

            try surface.draw_buf(" ");
            try surface.apply_style(.{ .foreground_color = .from_theme(.alt_info) });
            try surface.draw_buf(row.change_id[0..@min(row.change_id.len, 8)]);
            try surface.apply_style(.reset);

            if (row.description.len > 0) {
                try surface.draw_buf(" ");
                try surface.draw_buf(row.description);
            }

            if (row.path) |path| {
                const shown = try config_mod.displayPath(temp, app.paths.home, path);
                try surface.draw_buf(" ");
                try surface.apply_style(.{ .foreground_color = .from_theme(.dim_text) });
                try surface.draw_buf(shown);
                try surface.apply_style(.reset);
            } else {
                try surface.draw_buf(" ");
                try surface.apply_style(.{ .foreground_color = .from_theme(.dim_text) });
                try surface.draw_buf("(path unknown)");
                try surface.apply_style(.reset);
            }

            try surface.new_line();

            if (i == self.y) {
                self.selected = row;
                try gutter.draw_bufln("-> ");
            } else {
                try gutter.draw_bufln("   ");
            }

            if (surface.is_full()) break;
        }

        if (total == 0) {
            try surface.draw_bufln(" no workspaces ");
        } else if (i > 0 and self.y >= i) {
            self.y = i - 1;
        }

        if (input_box) |box_val| {
            var box = box_val;
            switch (mode) {
                .view, .search => {
                    try box.draw_border_heading(" Filter ");
                    try renderer.text_input.draw(&box, mode == .search);
                },
                .add => {
                    try box.draw_border_heading(" Workspace name ");
                    try renderer.text_input.draw(&box, true);
                },
                .rename => {
                    try box.draw_border_heading(" Rename workspace ");
                    try renderer.text_input.draw(&box, true);
                },
                .config_root => {
                    try box.draw_border_heading(" Workspace root ");
                    try renderer.text_input.draw(&box, true);
                },
                .confirm_forget => {
                    try box.draw_border_heading(" Confirm ");
                    if (self.selected) |row| {
                        try box.draw_buf(try std.fmt.allocPrint(temp, "Forget '{s}'? Enter = yes, Escape = no", .{row.name}));
                    }
                },
            }
        }
    }
};

const LogSlate = struct {
    y: i32 = 0,
    skip_y: i32 = 0,
    limit: u32 = limit_chunk,
    request_count: u32 = 0,
    status: jj_mod.Formatted,
    changes: jj_mod.Change.Parsed.Iterator,
    focused_change: jj_mod.Change = .{},
    alloc: std.mem.Allocator,
    // arrayhashmap to preserve insertion order
    selected_changes: std.AutoArrayHashMap(jj_mod.Change, void),

    const limit_chunk: u32 = 200;

    pub fn calc_limit(self: *const @This(), args: struct { y: ?i32 = null }) u32 {
        const val = @max(self.y, self.skip_y) + limit_chunk / 4;
        return (@as(u32, @intCast(@max(0, if (args.y) |y| y else val))) / limit_chunk + 1) * limit_chunk;
    }

    fn deinit(self: *@This()) void {
        self.alloc.free(self.status.buf);
        self.changes.deinit();
        self.selected_changes.deinit();
    }

    pub fn update(self: *@This(), status: jj_mod.Formatted) !void {
        self.alloc.free(self.status.buf);
        self.status = status;
        self.changes.reset(status.buf);

        if (std.mem.eql(u8, self.focused_change.id[0..], (jj_mod.Change{}).id[0..]) and self.y == 0) {
            return;
        }
        defer self.changes.reset(status.buf);
        var i: i32 = 0;
        while (try self.changes.next()) |parsed| {
            defer i += 1;
            const change = jj_mod.Change.from_parsed(&parsed);
            if (std.mem.eql(u8, self.focused_change.id[0..], change.id[0..])) {
                self.y = i;
                return;
            }
        }
    }

    pub fn focus_commit(self: *@This(), commit_id: []const u8) !void {
        self.changes.reset(self.status.buf);
        var i: i32 = 0;
        while (try self.changes.next()) |parsed| {
            defer i += 1;
            const change = jj_mod.Change.from_parsed(&parsed);
            if (std.mem.eql(u8, parsed.parsed.commit_id, commit_id)) {
                self.y = i;
                self.skip_y = @max(self.y - 2, 0);
                self.focused_change = change;
                break;
            }
        }
    }

    fn render(
        self: *@This(),
        surface: *Surface,
        app: *App,
        state: State,
        tropes: anytype,
    ) !void {
        self.y = @max(0, self.y);
        if (self.skip_y > self.y) {
            self.skip_y = self.y;
        }

        var gutter = try surface.split_x(3, .none, .right);

        var i: i32 = 0;
        self.changes.reset(self.status.buf);
        while (try self.changes.next()) |parsed| {
            defer i += 1;
            if (self.skip_y > i) {
                continue;
            }

            const change = jj_mod.Change.from_parsed(&parsed);
            const is_selected = self.selected_changes.contains(change);
            const is_range_from = app.file_tree_from != null and std.meta.eql(app.file_tree_from.?, change);
            if (i == self.y) {
                if (tropes.colored_gutter_cursor) {
                    try gutter.apply_style(.{ .background_color = .from_theme(.dim_text) });
                    try gutter.apply_style(.{ .foreground_color = .from_theme(.default_background) });
                    try gutter.apply_style(.bold);
                }

                switch (state) {
                    .duplicate, .rebase => |where| switch (where) {
                        .onto => {
                            if (is_selected) {
                                try gutter.draw_bufln("#>");
                            } else {
                                try gutter.draw_bufln("->");
                            }
                            for (0..parsed.formatted.height - 1) |_| {
                                try gutter.draw_bufln("  ");
                            }

                            try surface.draw_bufln(parsed.formatted.buf);
                        },
                        .after => {
                            try gutter.draw_bufln("->");
                            try surface.new_line();

                            if (is_selected) {
                                try gutter.draw_bufln("# ");
                            } else {
                                try gutter.draw_bufln("  ");
                            }
                            for (0..parsed.formatted.height - 1) |_| {
                                try gutter.draw_bufln("  ");
                            }

                            try surface.draw_bufln(parsed.formatted.buf);
                        },
                        .before => {
                            if (is_selected) {
                                try gutter.draw_bufln("# ");
                            } else {
                                try gutter.draw_bufln("  ");
                            }
                            for (0..parsed.formatted.height - 1) |_| {
                                try gutter.draw_bufln("  ");
                            }
                            try surface.draw_bufln(parsed.formatted.buf);

                            try gutter.draw_bufln("->");
                            try surface.new_line();
                        },
                    },
                    else => {
                        if (is_selected) {
                            try gutter.draw_bufln("#>");
                        } else if (is_range_from) {
                            try gutter.draw_bufln("L>");
                        } else {
                            try gutter.draw_bufln("->");
                        }
                        for (0..parsed.formatted.height - 1) |_| {
                            try gutter.draw_bufln("  ");
                        }
                        try surface.draw_bufln(parsed.formatted.buf);
                    },
                }

                if (tropes.colored_gutter_cursor) {
                    try gutter.apply_style(.reset);
                }
            } else {
                if (is_selected) {
                    try gutter.draw_buf("#");
                } else if (is_range_from) {
                    try gutter.draw_buf("L");
                }
                for (0..parsed.formatted.height) |_| {
                    try gutter.draw_bufln("  ");
                }

                try surface.draw_bufln(parsed.formatted.buf);
            }

            if (surface.is_full()) break;
        }

        if (self.changes.ended() and self.y >= i and i > 0) {
            self.y = i - 1;
        }

        if (self.y >= i and !self.changes.ended() and i > 0) {
            self.skip_y += 1;
            try app._send_event(.rerender);
        }
    }
};

const OpLogSlate = struct {
    y: i32 = 0,
    skip_y: i32 = 0,
    limit: u32 = limit_chunk,
    alloc: std.mem.Allocator,
    oplog: []const u8,
    ops: jj_mod.Operation.Parsed.Iterator,
    focused_op: jj_mod.Operation = .{},

    const limit_chunk: u32 = 200;

    pub fn calc_limit(self: *const @This(), args: struct { y: ?i32 = null }) u32 {
        const val = @max(self.y, self.skip_y) + limit_chunk / 4;
        return (@as(u32, @intCast(@max(0, if (args.y) |y| y else val))) / limit_chunk + 1) * limit_chunk;
    }

    fn deinit(self: *@This()) void {
        self.alloc.free(self.oplog);
        self.ops.deinit();
    }

    pub fn update(self: *@This(), oplog: []const u8) !void {
        self.alloc.free(self.oplog);
        self.oplog = oplog;
        self.ops.reset(oplog);

        if (std.mem.eql(u8, self.focused_op.hash[0..], (jj_mod.Operation{}).hash[0..]) and self.y == 0) {
            return;
        }
        defer self.ops.reset(oplog);
        var i: i32 = 0;
        while (try self.ops.next()) |parsed| {
            defer i += 1;
            const op = jj_mod.Operation.from_parsed(&parsed);
            if (std.mem.eql(u8, self.focused_op.hash[0..], op.hash[0..])) {
                self.y = i;
                return;
            }
        }
    }

    fn render(
        self: *@This(),
        surface: *Surface,
        app: *App,
    ) !void {
        self.y = @max(0, self.y);
        if (self.skip_y > self.y) {
            self.skip_y = self.y;
        }

        var gutter = try surface.split_x(3, .none, .right);

        var i: i32 = 0;
        self.ops.reset(self.oplog);
        while (try self.ops.next()) |parsed| {
            defer i += 1;
            if (self.skip_y > i) {
                continue;
            }

            if (i == self.y) {
                try gutter.draw_bufln("->");
                for (0..parsed.formatted.height - 1) |_| {
                    try gutter.draw_bufln("  ");
                }

                try surface.draw_bufln(parsed.formatted.buf);
            } else {
                for (0..parsed.formatted.height) |_| {
                    try gutter.draw_bufln("  ");
                }

                try surface.draw_bufln(parsed.formatted.buf);
            }

            if (surface.is_full()) break;
        }

        if (self.ops.ended() and self.y >= i and i > 0) {
            self.y = i - 1;
        }

        if (self.y >= i and !self.ops.ended() and i > 0) {
            self.skip_y += 1;
            try app._send_event(.rerender);
        }
    }
};

pub const FileTree = struct {
    alloc: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,

    height: u32 = 0,
    root: Node,

    pub const Node = struct {
        path: []const u8,
        name: []const u8,
        has_conflict_somewhere_inside: bool = false,
        typ: enum { dir, file },
        depth: u32,
        status: ?jj_mod.Schema.FileTreeDiffEntry.Status = null,
        aggregate_statuses: std.EnumSet(jj_mod.Schema.FileTreeDiffEntry.Status) = .initEmpty(),
        original_name: ?[]const u8 = null,

        collapsed: bool = true,
        children_names: std.StringHashMapUnmanaged(u32) = .empty,
        children: std.ArrayListUnmanaged(Node) = .empty,

        pub const root = @This(){ .path = "./", .name = "", .depth = 0, .typ = .dir, .collapsed = false };

        pub fn find_child(self: *@This(), path: []const u8) ?*Node {
            if (std.mem.eql(u8, self.path, path)) return self;
            for (self.children.items) |*child| {
                if (child.find_child(path)) |found| return found;
            }
            return null;
        }
    };

    pub fn init(alloc: std.mem.Allocator) @This() {
        return .{ .alloc = alloc, .arena = .init(alloc), .root = .root };
    }

    pub fn deinit(self: *@This()) void {
        self.arena.deinit();
    }

    pub fn reset(self: *@This()) void {
        self.arena.reset(.retain_capacity);
        self.root = .root;
    }

    pub fn clear_statuses(self: *@This()) void {
        const Clearer = struct {
            fn clear(node: *Node) void {
                node.status = null;
                node.aggregate_statuses = .initEmpty();
                node.original_name = null;
                for (node.children.items) |*child| {
                    clear(child);
                }
            }
        };
        Clearer.clear(&self.root);
    }

    pub fn consume_file_path(self: *@This(), path: []const u8, conflict: bool) !void {
        const alloc = self.arena.allocator();
        var it = try std.fs.path.componentIterator(path);

        var node = &self.root;
        while (it.next()) |comp| {
            const child_index = node.children_names.get(comp.name) orelse blk: {
                const index: u32 = @intCast(node.children.items.len);
                const duped_name = try alloc.dupe(u8, comp.name);
                try node.children_names.put(alloc, duped_name, index);
                const child = try node.children.addOne(alloc);
                child.* = Node{
                    .path = try alloc.dupe(u8, comp.path),
                    .name = duped_name,
                    .typ = if (it.peekNext() == null) .file else .dir,
                    .depth = node.depth + 1,
                };
                break :blk index;
            };
            const child = &node.children.items[child_index];

            child.has_conflict_somewhere_inside = child.has_conflict_somewhere_inside or conflict;
            self.height = @max(self.height, child.depth);
            node = child;
        }
    }

    pub fn set_node_status(self: *@This(), path: []const u8, status: jj_mod.Schema.FileTreeDiffEntry.Status, original_path: ?[]const u8) !void {
        var it = try std.fs.path.componentIterator(path);
        var node = &self.root;
        while (it.next()) |comp| {
            const child_index = node.children_names.get(comp.name) orelse return;
            const child = &node.children.items[child_index];
            child.aggregate_statuses.insert(status);
            if (it.peekNext() == null) {
                child.status = status;
                if (status == .renamed and original_path != null) {
                    child.original_name = std.fs.path.basename(original_path.?);
                }
            }
            node = child;
        }
    }

    pub fn sort_dirs_first(self: *@This()) void {
        const Sorter = struct {
            const Ctx = struct {
                fn lessThan(_: @This(), lhs: Node, rhs: Node) bool {
                    if (lhs.typ != rhs.typ) return lhs.typ == .dir;
                    return std.mem.order(u8, lhs.name, rhs.name) == .lt;
                }
            };
            fn sort(node: *Node) void {
                std.sort.block(Node, node.children.items, Ctx{}, Ctx.lessThan);
                // Rebuild children_names map because indices changed
                node.children_names.clearRetainingCapacity();
                for (node.children.items, 0..) |*child, i| {
                    node.children_names.putAssumeCapacity(child.name, @intCast(i));
                    sort(child);
                }
            }
        };
        Sorter.sort(&self.root);
    }

    pub fn iterator(self: *@This(), skip_removed: bool, only_changed: bool, ignore_collapsed: bool, alloc: std.mem.Allocator) !Iterator {
        var indices = try std.ArrayListUnmanaged(Iterator.IterNode).initCapacity(alloc, self.height + 1);
        indices.appendAssumeCapacity(.{ .node = &self.root, .index = 0, .iter_index = 0 });
        return .{
            .alloc = alloc,
            .root = &self.root,
            .indices = indices,
            .skip_removed = skip_removed,
            .only_changed = only_changed,
            .ignore_collapsed = ignore_collapsed,
        };
    }

    pub fn find_node(self: *@This(), path: []const u8) ?*Node {
        return self.root.find_child(path);
    }

    pub const Iterator = struct {
        index: u32 = 0,
        root: *Node,
        alloc: std.mem.Allocator,
        indices: std.ArrayListUnmanaged(IterNode),
        skip_removed: bool,
        only_changed: bool,
        ignore_collapsed: bool,

        const IterNode = struct {
            node: *Node,
            index: u32,
            iter_index: u32,
        };

        pub fn deinit(self: *@This()) void {
            self.indices.deinit(self.alloc);
        }

        pub fn next(self: *@This()) ?IterNode {
            while (true) {
                // If stack empty → finished
                var frame = if (self.indices.items.len > 0) &self.indices.items[self.indices.items.len - 1] else return null;

                // Otherwise try to descend into children
                if (frame.node.children.items.len > frame.index and (!frame.node.collapsed or self.ignore_collapsed)) {
                    // Push next child
                    const child = &frame.node.children.items[frame.index];
                    frame.index += 1;

                    if (self.skip_removed and child.status == .removed) {
                        continue;
                    }

                    if (self.only_changed) {
                        if (child.typ == .file and child.status == null) continue;
                        if (child.typ == .dir and child.aggregate_statuses.eql(.initEmpty())) continue;
                    }

                    const node = self.indices.addOneAssumeCapacity();
                    node.* = .{
                        .node = child,
                        .index = 0,
                        .iter_index = self.index,
                    };
                    self.index += 1;
                    return node.*;
                }

                // Finished this node → pop and continue upward
                _ = self.indices.pop();
            }
        }

        pub fn parent(self: *@This()) ?IterNode {
            // NOTE: > 2 because 0 is always root, and we don't want to return root
            if (self.indices.items.len > 2) {
                return self.indices.items[self.indices.items.len - 2];
            }
            return null;
        }

        pub fn reset(self: *@This()) void {
            self.index = 0;
            self.indices.clearRetainingCapacity();
            self.indices.appendAssumeCapacity(.{ .node = self.root, .index = 0, .iter_index = 0 });
        }

        pub fn ended(self: *@This()) bool {
            return self.indices.getLastOrNull() == null;
        }
    };
};

pub const FileTreeSlate = struct {
    alloc: std.mem.Allocator,
    cache: FileListCache,
    it: jj_mod.FileTreeEntry.Parsed.Iterator,
    diff_it: jj_mod.FileTreeDiffEntry.Parsed.Iterator,

    searcher: search_mod.SublimeSearcher,
    search_collector: search_mod.SearchCollector,

    pub const FileList = struct {
        pub const Mode = enum {
            list,
            diff,
            range_diff,

            pub fn is_diff(self: @This()) bool {
                return self == .diff or self == .range_diff;
            }
        };

        y: i32 = 0,
        skip_y: i32 = 0,
        status_y: i32 = 0,
        focused_node: ?*FileTree.Node = null,
        change_status: jj_mod.Formatted = .{},
        files: jj_mod.Formatted = .{},
        diffs: ?jj_mod.Formatted = .{},
        tree: FileTree,
        it: ?FileTree.Iterator = null,

        mode: Mode = .list,
        initial_y: ?i32 = null,
        search_expanded_nodes: std.ArrayList(*FileTree.Node) = undefined,
        search_hash: u64 = 0,
        search_skip_removed: bool = true,
        search_only_changed: bool = false,
        search_matches: std.ArrayList(*FileTree.Node) = undefined,
        search_current: usize = 0,
        viewport_height: i32 = 0,
        only_changed: bool = false,
        full_context: bool = false,

        pub fn init(
            alloc: std.mem.Allocator,
            it: *jj_mod.FileTreeEntry.Parsed.Iterator,
            change_status: jj_mod.Formatted,
            files: jj_mod.Formatted,
        ) !@This() {
            var tree = FileTree.init(alloc);
            errdefer tree.deinit();

            it.reset(files.buf);
            while (try it.next()) |parsed| {
                switch (parsed.parsed.file_type) {
                    .file => {},
                    .conflict => {},
                    else => continue,
                }
                try tree.consume_file_path(parsed.parsed.path, parsed.parsed.conflict);
            }

            tree.sort_dirs_first();
            return .{
                .change_status = change_status,
                .files = files,
                .tree = tree,
                .search_expanded_nodes = std.ArrayList(*FileTree.Node).init(alloc),
                .search_matches = std.ArrayList(*FileTree.Node).init(alloc),
            };
        }

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            alloc.free(self.change_status.buf);
            alloc.free(self.files.buf);
            if (self.diffs) |diff| alloc.free(diff.buf);
            self.search_expanded_nodes.deinit();
            self.search_matches.deinit();
            self.tree.deinit();
            if (self.it) |*it| it.deinit();
        }

        pub fn update_focused_node(self: *@This(), skip_removed: bool, only_changed: bool) !void {
            if (self.it == null) {
                self.it = try self.tree.iterator(skip_removed, only_changed, false, self.tree.alloc);
            }
            var it = &self.it.?;
            it.skip_removed = skip_removed;
            it.only_changed = only_changed;
            it.reset();
            var i: i32 = 0;
            while (it.next()) |e| {
                defer i += 1;
                if (i == self.y) {
                    self.focused_node = e.node;
                    return;
                }
            }
        }

        pub fn focus_parent(self: *@This(), skip_removed: bool, only_changed: bool) !?*const FileTree.Node {
            if (self.it == null) {
                self.it = try self.tree.iterator(skip_removed, only_changed, false, self.tree.alloc);
            }
            var it = &self.it.?;
            it.skip_removed = skip_removed;
            it.only_changed = only_changed;
            it.reset();
            while (it.next()) |e| {
                if (e.iter_index == self.y) {
                    const p = it.parent() orelse return null;
                    self.y = @intCast(p.iter_index);
                    self.skip_y = @min(self.y -| 2, self.skip_y);
                    return p.node;
                }
            }

            return null;
        }

        pub fn get_focused_file(self: *const @This()) ?[]const u8 {
            if (self.focused_node == null) return null;
            if (self.focused_node.?.typ != .file) return null;
            return self.focused_node.?.path;
        }
    };
    pub const RangeContext = struct {
        to: jj_mod.Change,
        from: ?jj_mod.Change = null,
    };
    pub const FileListCache = utils_mod.DllLruCache(RangeContext, FileList, .{ .ptr = .follow });

    fn deinit(self: *@This()) void {
        while (self.cache.pop()) |e| {
            var val = e.val;
            val.deinit(self.alloc);
        }
        self.cache.deinit();
        self.it.deinit();
        self.diff_it.deinit();
        self.searcher.deinit();
        self.search_collector.deinit();
    }

    pub fn update_list(self: *@This(), ctx: RangeContext, change_status: jj_mod.Formatted, files: jj_mod.Formatted, diffs: ?jj_mod.Formatted) !*FileList {
        const res = try self.cache.getOrPut(ctx);
        var list: *FileList = undefined;
        if (res.found_existing) {
            self.alloc.free(res.val.change_status.buf);
            self.alloc.free(res.val.files.buf);
            if (res.val.diffs) |diff| self.alloc.free(diff.buf);

            res.val.change_status = change_status;
            res.val.files = files;
            res.val.diffs = diffs;

            res.val.tree.clear_statuses();
            list = res.val;
        } else {
            res.val.* = try FileList.init(self.alloc, &self.it, change_status, files);
            list = res.val;
        }

        if (diffs) |d| {
            // Parse diffs and update nodes with status
            res.val.diffs = diffs;
            self.diff_it.reset(d.buf);
            while (try self.diff_it.next()) |parsed| {
                const diff_entry = parsed.parsed;
                // Ensure node exists (needed for removed files)
                try list.tree.consume_file_path(diff_entry.path, false);
                try list.tree.set_node_status(diff_entry.path, diff_entry.status, diff_entry.source.path);
            }
        }

        return list;
    }

    fn update_search(self: *@This(), list: *FileList, query: []const u8, skip_removed: bool, only_changed: bool, height: i32, temp: std.mem.Allocator) !void {
        const query_hash = std.hash.Wyhash.hash(0, query);
        if (list.search_hash == query_hash and
            list.search_skip_removed == skip_removed and
            list.search_only_changed == only_changed)
        {
            return;
        }
        list.search_hash = query_hash;
        list.search_skip_removed = skip_removed;
        list.search_only_changed = only_changed;

        // Revert previous expansions
        for (list.search_expanded_nodes.items) |node| {
            node.collapsed = true;
        }
        list.search_expanded_nodes.clearRetainingCapacity();
        list.search_matches.clearRetainingCapacity();
        list.search_current = 0;

        if (query.len == 0) return;

        if (list.initial_y == null) {
            list.initial_y = list.y;
        }

        // Collect all paths (including hidden ones)
        var collect_it = try list.tree.iterator(skip_removed, only_changed, true, temp);
        defer collect_it.deinit();

        var paths = std.ArrayList([]const u8).init(temp);
        defer paths.deinit();
        var nodes = std.ArrayList(*FileTree.Node).init(temp);
        defer nodes.deinit();

        while (collect_it.next()) |entry| {
            try paths.append(entry.node.path);
            try nodes.append(entry.node);
        }

        const matches = try self.search_collector.reorder_strings(paths.items, query, &self.searcher, .insensitive);
        for (matches) |m| {
            try list.search_matches.append(nodes.items[m.index]);
        }

        if (list.search_matches.items.len > 0) {
            try self.goto_search_match(list, list.search_current, skip_removed, only_changed, height, temp);
        } else if (list.initial_y) |y| {
            // No match found, revert cursor to initial position
            list.y = y;
        }
    }

    fn goto_search_match(self: *@This(), list: *FileList, index: usize, skip_removed: bool, only_changed: bool, height: i32, temp: std.mem.Allocator) !void {
        _ = self;
        if (list.search_matches.items.len == 0) return;
        list.search_current = @min(index, list.search_matches.items.len - 1);
        const target_node = list.search_matches.items[list.search_current];

        // Expand the target's parents.
        var expand_it = try list.tree.iterator(skip_removed, only_changed, true, temp);
        defer expand_it.deinit();

        while (expand_it.next()) |entry| {
            if (entry.node == target_node) {
                for (expand_it.indices.items) |frame| {
                    if (frame.node.collapsed) {
                        frame.node.collapsed = false;
                        try list.search_expanded_nodes.append(frame.node);
                    }
                    if (frame.node == target_node) break;
                }
                break;
            }
        }

        // Find visible index (y) of target_node.
        var visible_it = try list.tree.iterator(skip_removed, only_changed, false, temp);
        defer visible_it.deinit();

        var count: i32 = 0;
        while (visible_it.next()) |entry| {
            if (entry.node == target_node) {
                list.y = count;
                list.focused_node = target_node;

                // Only scroll if out of view
                const visible_start = list.skip_y;
                const visible_end = list.skip_y + height;

                if (list.y < visible_start or list.y >= visible_end) {
                    const half_height = @divTrunc(height, 2);
                    list.skip_y = @max(0, list.y - half_height);
                }
                return;
            }
            count += 1;
        }
    }

    pub fn search_move(self: *@This(), list: *FileList, next: bool, query: []const u8, skip_removed: bool, only_changed: bool, temp: std.mem.Allocator) !void {
        try self.update_search(list, query, skip_removed, only_changed, list.viewport_height, temp);
        if (list.search_matches.items.len == 0) return;

        if (next) {
            if (list.search_current + 1 >= list.search_matches.items.len) return;
            list.search_current += 1;
        } else {
            if (list.search_current == 0) return;
            list.search_current -= 1;
        }

        try self.goto_search_match(list, list.search_current, skip_removed, only_changed, list.viewport_height, temp);
    }

    fn render(
        self: *@This(),
        surface: *Surface,
        renderer: *Renderer,
        app: *App,
        tropes: anytype,
        temp: std.mem.Allocator,
    ) !void {
        defer while (self.cache.retaining_pop(100)) |e| {
            var val = e.val;
            val.deinit(self.alloc);
        };

        const is_diff_view = app.state.is_file_tree_diff();

        const change = renderer.log.focused_change;
        const tree = self.cache.get(.{ .to = change, .from = app.file_tree_from }, .touch) orelse return;
        tree.y = @max(0, tree.y);

        if (tree.it == null) {
            tree.it = try tree.tree.iterator(!is_diff_view, tree.only_changed and is_diff_view, false, tree.tree.alloc);
        }
        var it = &tree.it.?;
        it.skip_removed = !is_diff_view;
        it.only_changed = tree.only_changed and is_diff_view;
        tree.viewport_height = @intCast(surface.region.size.y);

        // Update search and move cursor to best match
        if (tropes.file_tree_search_enabled) {
            try self.update_search(tree, renderer.text_input.text.items, it.skip_removed, it.only_changed, tree.viewport_height, temp);
        }

        it.reset();
        if (tree.skip_y > tree.y) {
            tree.skip_y = tree.y;
        }

        const status_draw_height: i32 = @intCast(@min(tree.change_status.height, 7));

        var gutter = try surface.split_x(3, .none, .right);
        _ = try gutter.split_y(status_draw_height, .gap, .bottom);
        var status = try surface.split_y(status_draw_height, .gap, .bottom);

        const max_status_y = @max(0, cast(i32, tree.change_status.height) - status_draw_height);
        tree.status_y = std.math.clamp(tree.status_y, 0, max_status_y);
        status.y_scroll = tree.status_y;
        renderer._register_mouse_region(.file_tree_status, &status);
        try status.draw_buf(tree.change_status.buf);

        it.reset();
        var i: i32 = 0;
        var ended = false;
        while (it.next()) |e| {
            defer i += 1;
            if (tree.skip_y > i) {
                continue;
            }

            const node = e.node;
            if (i == tree.y) {
                try gutter.draw_bufln("->");
                tree.focused_node = node;
            } else {
                try gutter.draw_bufln("  ");
            }

            try surface.apply_style(.faint);
            for (0..node.depth -| 1) |_| {
                try surface.draw_buf("  ");
                try surface.draw_buf(term_mod.symbols.border.thin.edges.vertical);
            }
            try surface.apply_style(.reset);

            const icon = renderer.icons.get_icon(node.path) orelse term_mod.Icons.Icon{
                .icon = if (node.typ == .dir) term_mod.Icons.icons.folder[0..] else term_mod.Icons.icons.file[0..],
                .color = .from_theme(.info),
            };

            try surface.apply_style(.{ .foreground_color = icon.color });
            try surface.draw_buf(icon.icon);
            try surface.apply_style(.reset);
            try surface.draw_buf(" ");

            switch (node.typ) {
                .dir => {
                    try surface.apply_style(.faint);
                    if (node.collapsed) {
                        try surface.draw_buf(term_mod.symbols.arrow.line.small.right);
                    } else {
                        try surface.draw_buf(term_mod.symbols.arrow.line.small.down);
                    }
                    try surface.apply_style(.reset);

                    try surface.apply_style(.bold);
                    try surface.apply_style(.{ .foreground_color = .from_theme(.info) });
                    if (is_diff_view and node.original_name != null) {
                        try surface.draw_buf(node.original_name.?);
                        try surface.draw_buf(" -> ");
                    }
                    try surface.draw_buf(node.name);
                    try surface.apply_style(.reset);
                },
                .file => {
                    try surface.apply_style(.bold);
                    try surface.apply_style(.{ .foreground_color = .from_theme(.default_foreground) });
                    if (is_diff_view and node.original_name != null) {
                        try surface.draw_buf(node.original_name.?);
                        try surface.draw_buf(" -> ");
                    }
                    try surface.draw_buf(node.name);
                    try surface.apply_style(.reset);
                },
            }

            if (is_diff_view) {
                var sit = node.aggregate_statuses.iterator();
                while (sit.next()) |s| {
                    const char: u8 = switch (s) {
                        .modified => 'M',
                        .added => 'A',
                        .removed => 'D',
                        .copied => 'C',
                        .renamed => 'R',
                    };
                    const color = switch (s) {
                        .modified => term_mod.TermStyledGraphemeIterator.Color.from_theme(.warnings),
                        .added => term_mod.TermStyledGraphemeIterator.Color.from_theme(.success),
                        .removed => term_mod.TermStyledGraphemeIterator.Color.from_theme(.errors),
                        .copied => term_mod.TermStyledGraphemeIterator.Color.from_theme(.info),
                        .renamed => term_mod.TermStyledGraphemeIterator.Color.from_theme(.status),
                    };

                    try surface.draw_buf(" ");
                    try surface.apply_style(.{ .foreground_color = color });
                    try surface.draw_buf(&[_]u8{char});
                    try surface.apply_style(.reset);
                }
            }

            if (node.has_conflict_somewhere_inside) {
                try surface.draw_buf(" ");
                try surface.apply_style(.{ .foreground_color = .from_theme(.errors) });
                try surface.draw_buf("conflict");
                try surface.apply_style(.reset);
            }

            try surface.draw_bufln("");

            if (surface.is_full()) break;
        }
        ended = it.ended();

        if (ended and tree.y >= i and i > 0) {
            tree.y = i - 1;
        }

        if (tree.y >= i and !ended and i > 0) {
            tree.skip_y += 1;
            try app._send_event(.rerender);
        }
    }
};

pub const FileShowSlate = struct {
    alloc: std.mem.Allocator,
    filecache: FileCache,
    searcher: search_mod.SublimeSearcher,

    pub const Key = struct {
        to: jj_mod.Change.Hash,
        from: ?jj_mod.Change.Hash = null,
        path: []const u8,
        context: u32,
        whitespace: event_mod.WhitespaceMode = .none,
    };

    pub const CachedFile = struct {
        y: i32 = 0,
        len: i32 = 0,
        content: ?[]const u8 = null,

        diff_len: i32 = 0,
        diff: ?[]const u8 = null,

        search: ContentSearch = .{},
    };
    const FileCache = utils_mod.DllLruCache(Key, CachedFile, .{ .ptr = .follow });

    fn deinit(self: *@This()) void {
        while (self.filecache.pop()) |e| {
            self.alloc.free(e.key.path);
            if (e.val.content) |content| self.alloc.free(content);
            if (e.val.diff) |diff| self.alloc.free(diff);
            var search = e.val.search;
            search.deinit(self.alloc);
        }
        self.filecache.deinit();
        self.searcher.deinit();
    }

    pub fn move_search(self: *@This(), cfile: *CachedFile, content: []const u8, query: []const u8, next: bool, width_table: *unicode_mod.WidthTable) !void {
        try moveContentSearch(&self.searcher, self.alloc, &cfile.search, content, query, next, width_table);
        if (cfile.search.matches.items.len == 0) return;
        const match = cfile.search.matches.items[cfile.search.current];
        const offset = if (cfile.search.viewport_height > 0) @divTrunc(cfile.search.viewport_height, 2) else 3;
        cfile.y = @max(0, match.line - offset);
    }

    fn render(self: *@This(), surface: *Surface, app: *App, to: jj_mod.Change, from: ?jj_mod.Change, focused_file: ?[]const u8, context: u32) !void {
        if (focused_file == null) {
            try surface.draw_buf(" no file selected ");
            return;
        }
        const key = Key{
            .to = to.hash,
            .from = if (from) |f| f.hash else null,
            .path = focused_file.?,
            .context = context,
            .whitespace = app.whitespace_mode,
        };

        defer while (self.filecache.retaining_pop(100)) |e| {
            self.alloc.free(e.key.path);
            if (e.val.content) |buf| self.alloc.free(buf);
            if (e.val.diff) |buf| self.alloc.free(buf);
            var search = e.val.search;
            search.deinit(self.alloc);
        };

        if (self.filecache.get(key, .touch)) |cfile| {
            const is_diff_view = app.state.is_file_tree_diff();

            const content = if (is_diff_view and cfile.diff != null) cfile.diff.? else cfile.content orelse {
                try surface.draw_buf(" loading... ");
                return;
            };
            const len = if (is_diff_view and cfile.diff != null) cfile.diff_len else cfile.len;

            const content_focused = switch (app.state) {
                .file_tree => |state| switch (state) {
                    .list_content, .diff_content, .range_diff_content, .list_content_search, .diff_content_search, .range_diff_content_search => true,
                    else => false,
                },
                else => false,
            };

            const width_table = &surface.screen.unicode_width_table;
            cfile.search.viewport_height = surface.region.size.y;
            if (content_focused and try updateContentSearch(&self.searcher, self.alloc, &cfile.search, content, app.renderer.text_input.text.items, width_table)) {
                if (cfile.search.matches.items.len > 0) {
                    const match = cfile.search.matches.items[cfile.search.current];
                    const offset = if (cfile.search.viewport_height > 0) @divTrunc(cfile.search.viewport_height, 2) else 3;
                    cfile.y = @max(0, match.line - offset);
                }
            }

            cfile.y = @max(0, cfile.y);
            cfile.y = @min(cfile.y, len - surface.region.size.y + 2);

            var scratch = std.ArrayList(u8).init(self.alloc);
            defer scratch.deinit();

            var it = utils_mod.LineIterator.init(content);
            var i: i32 = 0;
            var match_index: usize = 0;
            while (it.next()) |line| {
                defer i += 1;
                if (i < cfile.y) continue;

                while (match_index < cfile.search.matches.items.len and cfile.search.matches.items[match_index].line < i) {
                    match_index += 1;
                }
                const match: ?ContentMatch = if (content_focused and match_index < cfile.search.matches.items.len and cfile.search.matches.items[match_index].line == i)
                    cfile.search.matches.items[match_index]
                else
                    null;
                const is_current = match != null and match_index == cfile.search.current;

                try drawContentLine(surface, line, match, is_current, width_table, &scratch);
                if (surface.is_full()) break;
            }
        } else {
            try surface.draw_buf(" loading... ");
        }
    }
};

pub const Renderer = struct {
    screen: term_mod.Screen,
    icons: term_mod.Icons,

    log: LogSlate,
    evolog: LogSlate,
    oplog: OpLogSlate,
    diff: DiffSlate(jj_mod.Change),
    opshow: DiffSlate(jj_mod.Operation),
    file_tree: FileTreeSlate,
    file_show: FileShowSlate,
    bookmarks: BookmarkSlate,
    workspaces: WorkspaceSlate,

    help: HelpSlate,
    toaster: Toaster,

    text_input: TextInput,
    mouse_regions: std.ArrayList(MouseRegion),

    x_split: f32 = 0.55,
    show_help: bool = false,

    rerender_pending_since: u64 = 0,
    rerender_pending_count: u64 = 0,
    render_count: u64 = 0,
    last_hash: u64 = 0,

    const MouseRegion = struct {
        region: lay_mod.Region,
        depth: f32,
        surface_id: u32,
        kind: event_mod.MouseRegionKind,
    };

    pub fn init(alloc: std.mem.Allocator, envmap: *const std.process.EnvMap, handler: type) !@This() {
        var icons = try term_mod.Icons.init(alloc);
        errdefer icons.deinit();

        var help = try HelpSlate.init(alloc);
        errdefer help.deinit();

        var screen = blk: {
            var term = try term_mod.Term.init(alloc, envmap);
            errdefer term.deinit();

            break :blk try term_mod.Screen.init(alloc, term);
        };
        errdefer screen.deinit();
        try screen.update_size();

        screen.term.register_signal_handlers(handler);
        errdefer screen.term.unregister_signal_handlers();

        try screen.term.uncook();
        errdefer screen.term.cook_restore() catch |e| utils_mod.dump_error(e);

        var self = @This(){
            .screen = screen,
            .icons = icons,
            .help = help,
            .log = .{
                .alloc = alloc,
                .status = .from(&.{}),
                .changes = .init(alloc, &[_]u8{}),
                .selected_changes = .init(alloc),
            },
            .evolog = .{
                .alloc = alloc,
                .status = .from(&.{}),
                .changes = .init(alloc, &[_]u8{}),
                .selected_changes = .init(alloc),
            },
            .oplog = .{
                .alloc = alloc,
                .oplog = &.{},
                .ops = .init(alloc, &[_]u8{}),
            },
            .diff = .{
                .alloc = alloc,
                .cache = .init(alloc),
                .searcher = .init(alloc, .{}),
            },
            .opshow = .{
                .alloc = alloc,
                .cache = .init(alloc),
                .searcher = .init(alloc, .{}),
            },
            .file_tree = .{
                .alloc = alloc,
                .cache = .init(alloc),
                .it = .init(alloc, &.{}),
                .diff_it = .init(alloc, &.{}),
                .searcher = .init(alloc, .{}),
                .search_collector = .init(alloc),
            },
            .file_show = .{
                .alloc = alloc,
                .filecache = .init(alloc),
                .searcher = .init(alloc, .{}),
            },
            .bookmarks = .init(alloc),
            .workspaces = .init(alloc),
            .toaster = .{
                .alloc = alloc,
                .toasts = .init(alloc),
            },
            .text_input = .init(alloc),
            .mouse_regions = .init(alloc),
        };

        try self.diff.put(self.log.focused_change.hash, self.diff.context, .{});
        try self.opshow.put(self.oplog.focused_op.hash, self.opshow.context, .{});

        return self;
    }

    pub fn deinit(self: *@This()) void {
        defer self.log.deinit();
        defer self.evolog.deinit();
        defer self.oplog.deinit();
        defer self.diff.deinit();
        defer self.opshow.deinit();
        defer self.file_tree.deinit();
        defer self.file_show.deinit();
        defer self.bookmarks.deinit();
        defer self.workspaces.deinit();
        defer self.help.deinit();
        defer self.toaster.deinit();
        defer self.text_input.deinit();
        defer self.mouse_regions.deinit();
        defer self.icons.deinit();

        defer self.screen.deinit();
        defer self.screen.term.unregister_signal_handlers();
        defer self.screen.term.cook_restore() catch |e| utils_mod.dump_error(e);
    }

    fn _register_mouse_region(self: *@This(), kind: event_mod.MouseRegionKind, surface: *Surface) void {
        self.mouse_regions.append(.{
            .kind = kind,
            .surface_id = surface.id,
            .depth = surface.depth,
            .region = surface.region,
        }) catch |e| utils_mod.dump_error(e);
    }

    fn draw_pane_indicator(self: *@This(), status: *Surface, diffs: *Surface, right_focused: bool) !void {
        const indicator = if (right_focused) term_mod.symbols.triangle.solid.giant.right else term_mod.symbols.triangle.solid.giant.left;
        const indicator_pos = lay_mod.Vec2{
            .x = status.region.origin.x + status.region.size.x,
            .y = diffs.region.origin.y + @divFloor(diffs.region.size.y, 2) - 1,
        };

        var split_surf = try Surface.init(&self.screen, 0, .{
            .origin = indicator_pos,
            .size = .{ .x = 1, .y = 3 },
        });

        if (right_focused) {
            try split_surf.apply_style(.{ .foreground_color = .from_theme(.info) });
            try split_surf.apply_style(.bold);
        } else {
            try split_surf.apply_style(.{ .foreground_color = .from_theme(.dim_text) });
        }
        try split_surf.draw_bufln(" ");
        try split_surf.draw_bufln(indicator);
        try split_surf.draw_bufln(" ");
        try split_surf.apply_style(.reset);
    }

    fn render_status_bar(self: *@This(), surface: *Surface, state: event_mod.State, whitespace: event_mod.WhitespaceMode, temp: std.mem.Allocator) !void {
        if (options.env == .debug) {
            var colors = try surface.split_x(-32, .none, .left);

            try colors.apply_style(.{ .foreground_color = .from_theme(.default_background) });
            var j: u8 = 0;
            while (!colors.is_full()) {
                if (j < 16) {
                    try colors.apply_style(.{ .background_color = .{ .bit8 = j } });
                } else if (j == 16) {
                    try colors.apply_style(.{ .background_color = .from_theme(.default_background) });
                }
                try colors.draw_buf(try std.fmt.allocPrint(temp, "{d:0>2}", .{j}));
                j += 1;
            }
            try colors.apply_style(.reset);
        }

        {
            try surface.apply_style(.{ .background_color = .from_theme(.default_foreground) });
            try surface.apply_style(.{ .foreground_color = .from_theme(.default_background) });
            try surface.apply_style(.bold);
            try surface.draw_buf(" ");
            try surface.draw_buf(state.short_display());
            try surface.draw_buf(" ");
            try surface.apply_style(.reset);

            // Separate badge for the whitespace mode.
            try surface.draw_buf(" ");
            try surface.apply_style(.{ .background_color = .from_theme(.default_foreground) });
            try surface.apply_style(.{ .foreground_color = .from_theme(.default_background) });
            try surface.apply_style(.bold);
            try surface.draw_buf(" ");
            try surface.draw_buf(whitespace.status());
            try surface.draw_buf(" ");
            try surface.apply_style(.reset);

            if (options.env == .debug) {
                try surface.draw_buf(" ");

                try surface.apply_style(.{ .background_color = .from_theme(.default_foreground) });
                try surface.apply_style(.{ .foreground_color = .from_theme(.default_background) });
                try surface.apply_style(.bold);
                try surface.draw_buf(try std.fmt.allocPrint(temp, " frame: {d} ", .{self.render_count}));
                try surface.apply_style(.reset);

                try surface.draw_buf(" ");
                try surface.apply_style(.{ .background_color = .from_theme(.default_foreground) });
                try surface.apply_style(.{ .foreground_color = .from_theme(.default_background) });
                try surface.apply_style(.bold);
                try surface.draw_buf(try std.fmt.allocPrint(temp, " log:{d} ", .{self.log.limit}));
                try surface.apply_style(.reset);

                try surface.draw_buf(" ");
                try surface.apply_style(.{ .background_color = .from_theme(.default_foreground) });
                try surface.apply_style(.{ .foreground_color = .from_theme(.default_background) });
                try surface.apply_style(.bold);
                try surface.draw_buf(try std.fmt.allocPrint(temp, " reqs:{d} ", .{self.log.request_count}));
                try surface.apply_style(.reset);
            }
        }
    }

    pub fn render(self: *@This(), app: *event_mod.App, tropes: anytype, temp: std.mem.Allocator) !void {
        const state = app.state;
        defer self.render_count += 1;

        self.x_split = @min(self.x_split, 1.0);
        self.x_split = @max(self.x_split, -1.0);
        self.mouse_regions.clearRetainingCapacity();

        {
            var status = try Surface.init(&self.screen, 0, .{});
            defer self._register_mouse_region(.status, &status);
            try status.clear();
            // try status.draw_border(symbols.thin.rounded);

            var bar = try status.split_y(-1, .none, .top);
            // defer self._register_mouse_region(.none, &bar);
            try self.render_status_bar(&bar, state, app.whitespace_mode, temp);

            const size = status.size();
            var diffs = try status.split_x(cast(i32, cast(f32, size.x) * @max(self.x_split, 0)), .border, .left);
            defer self._register_mouse_region(.diff, &diffs);

            if (self.x_split < 0) {
                const off = -cast(i32, cast(f32, size.x) * self.x_split);
                diffs.x_scroll += off;
            }

            const right_focused = switch (state) {
                .file_tree => |file_tree| switch (file_tree) {
                    .list_content, .diff_content, .range_diff_content, .list_content_search, .diff_content_search, .range_diff_content_search => true,
                    else => false,
                },
                else => state.is_diff_focused(),
            };
            try self.draw_pane_indicator(&status, &diffs, right_focused);

            switch (state) {
                .oplog => {
                    try self.oplog.render(&status, app);
                    try self.opshow.render(&diffs, app, self.oplog.focused_op);
                },
                .file_tree => {
                    const is_content_focused = right_focused;
                    const query = self.text_input.text.items;

                    if (!is_content_focused and (tropes.file_tree_search_enabled or query.len > 0)) {
                        var heading: []const u8 = " Search ";
                        if (query.len > 0) if (self.file_tree.cache.get(app.get_change_range(), .touch)) |list| {
                            if (list.search_matches.items.len > 0) {
                                heading = try std.fmt.allocPrint(temp, " Search [{d}/{d}] ", .{ list.search_current + 1, list.search_matches.items.len });
                            }
                        };

                        var search_box = try status.split_y(-3, .none, .top);
                        try search_box.clear();
                        try search_box.draw_border(symbols.thin.rounded);
                        try search_box.draw_border_heading(heading);
                        try self.text_input.draw(&search_box, tropes.file_tree_search_enabled);
                    }

                    try self.file_tree.render(&status, self, app, tropes, temp);
                    if (self.file_tree.cache.get(app.get_change_range(), .touch)) |tree| {
                        const res = app.get_file_tree_show_context(app.file_tree_from, if (tree.focused_node) |node| node.status else null);
                        const focused_file = tree.get_focused_file();

                        if (is_content_focused and (tropes.file_content_search_enabled or query.len > 0)) {
                            var heading: []const u8 = " Search ";
                            if (query.len > 0 and focused_file != null) {
                                const key = FileShowSlate.Key{
                                    .to = self.log.focused_change.hash,
                                    .from = res.from_hash,
                                    .path = focused_file.?,
                                    .context = res.context,
                                    .whitespace = app.whitespace_mode,
                                };
                                if (self.file_show.filecache.get(key, .touch)) |cfile| {
                                    if (cfile.search.matches.items.len > 0) {
                                        heading = try std.fmt.allocPrint(temp, " Search [{d}/{d}] ", .{ cfile.search.current + 1, cfile.search.matches.items.len });
                                    }
                                }
                            }

                            var search_box = try diffs.split_y(-3, .none, .top);
                            try search_box.clear();
                            try search_box.draw_border(symbols.thin.rounded);
                            try search_box.draw_border_heading(heading);
                            try self.text_input.draw(&search_box, tropes.file_content_search_enabled);
                        }

                        try self.file_show.render(&diffs, app, self.log.focused_change, res.from, focused_file, res.context);
                    }
                },
                .evolog => {
                    try self.evolog.render(&status, app, state, tropes);
                    try self.diff.render(&diffs, app, self.evolog.focused_change);
                },
                else => {
                    try self.log.render(&status, app, state, tropes);
                    try self.diff.render(&diffs, app, self.log.focused_change);
                },
            }

            const max_popup_region = self.screen.term.screen
                .split_y(-2, false).top
                .split_y(1, false).bottom
                .border_sub(.{ .x = 2 });

            if (tropes.bookmarks_enabled) {
                const popup_size = Vec2{ .x = 60, .y = 30 };
                const origin = max_popup_region.origin.add(max_popup_region.size.mul(0.5)).sub(popup_size.mul(0.5));
                const region = max_popup_region.clamp(.{ .origin = origin, .size = popup_size });
                var surface = try Surface.init(&self.screen, 1, .{ .origin = region.origin, .size = region.size });
                defer self._register_mouse_region(.bookmarks, &surface);

                if (tropes.bookmark_search_enabled or (self.text_input.text.items.len > 0 and !std.meta.eql(state, .{ .bookmark = .create }) and !std.meta.eql(state, .{ .bookmark = .confirm_forget }))) {
                    var input_box = try surface.split_y(3, .none, .bottom);

                    try input_box.clear();
                    try input_box.draw_border(symbols.thin.rounded);

                    try input_box.draw_border_heading(" Search ");

                    try self.text_input.draw(&input_box, tropes.bookmark_search_enabled);
                }

                var confirm_box: ?Surface = null;
                if (std.meta.eql(state, .{ .bookmark = .confirm_forget })) {
                    var box = try surface.split_y(3, .none, .bottom);
                    try box.clear();
                    try box.draw_border(symbols.thin.rounded);
                    confirm_box = box;
                }

                if (std.meta.eql(state, .{ .bookmark = .view_all }) or std.meta.eql(state, .{ .bookmark = .search_all })) {
                    try self.bookmarks.render(&surface, self, app, .{ .heading = " Bookmarks (all) " }, .{ .expand_conflicts = true }, .{});
                } else if (state == .bookmark) {
                    try self.bookmarks.render(&surface, self, app, .{
                        .update_search = state.bookmark != .create,
                    }, .{ .remotes = false }, .{});
                } else if (std.meta.eql(state, .{ .git = .push }) or std.meta.eql(state, .{ .git = .push_search })) {
                    try self.bookmarks.render(&surface, self, app, .{}, .{ .remotes = false }, .{});
                } else if (std.meta.eql(state, .{ .git = .fetch }) or std.meta.eql(state, .{ .git = .fetch_search }) or std.meta.eql(state, .{ .git = .fetch_new })) {
                    try self.bookmarks.render(&surface, self, app, .{}, .{ .remotes = false }, .{ .targets = false });
                } else unreachable;

                if (confirm_box) |box_val| {
                    var box = box_val;
                    try box.draw_border_heading(" Confirm ");
                    try box.draw_buf("Forget bookmark? Enter = yes, Escape = no");
                }
            }

            if (state == .workspace) {
                const popup_size = Vec2{ .x = 100, .y = 30 };
                const origin = max_popup_region.origin.add(max_popup_region.size.mul(0.5)).sub(popup_size.mul(0.5));
                const region = max_popup_region.clamp(.{ .origin = origin, .size = popup_size });
                var surface = try Surface.init(&self.screen, 1, .{ .origin = region.origin, .size = region.size });
                try self.workspaces.render(&surface, self, app, temp);
            }

            if (state == .command or (state == .bookmark and state.bookmark == .create) or (state == .git and state.git == .fetch_new)) {
                const popup_size = Vec2{ .x = 55, .y = 5 };
                const origin = max_popup_region.origin.add(max_popup_region.size.mul(0.5)).sub(popup_size.mul(0.5));
                const region = max_popup_region.clamp(.{ .origin = origin, .size = popup_size });
                var input_box = try Surface.init(&self.screen, 5, .{ .origin = region.origin, .size = region.size });
                // defer self._register_mouse_region(.none, &input_box);
                try input_box.clear();
                try input_box.draw_border(symbols.thin.rounded);

                if (state == .command) {
                    try input_box.draw_border_heading(" Command ");
                } else if (state == .git and state.git == .fetch_new) {
                    try input_box.draw_border_heading(" Enter branch to fetch ");
                } else {
                    try input_box.draw_border_heading(" Enter new bookmark name ");
                }

                try self.text_input.draw(&input_box, true);
            }

            {
                const region = max_popup_region.split_x(-100, false).right;
                var surface = try Surface.init(&self.screen, 10, .{ .origin = region.origin, .size = region.size });
                // defer self._register_mouse_region(.none, &surface);
                try self.toaster.render(&surface, app, if (self.show_help or tropes.show_help) .up else .down);
            }

            if (self.show_help or tropes.show_help) {
                const screen = self.screen.term.screen;
                const r0 = screen.border_sub(.{ .x = 3, .y = 2 });
                const r1 = r0.split_x(-80, false).right;
                var help = try Surface.init(&self.screen, 4, .{
                    .origin = r1.origin,
                    .size = r1.size,
                });
                // defer self._register_mouse_region(.none, &help);
                try self.help.render(&help, app);
            }
        }
        try self.screen.flush_writes();
    }
};
