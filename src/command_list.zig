const std = @import("std");

const cache = @import("cache.zig");
const color = @import("color.zig");
const main = @import("main.zig");
const portallog = @import("portallog.zig");

const View = std.meta.Child(@FieldType(main.CLI.View, "_list"));

const green = "\x1b[1;32m";
const reset = "\x1b[0m";

pub fn run(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cfg: *const cache.Cache,
    view: View,
) anyerror!void {
    const current_dir = try cache.currentDir(arena, init.io, init.minimal.environ);

    var warn_buffer: [0x1000]u8 = undefined;
    var warn_writer = std.Io.File.stderr().writer(init.io, &warn_buffer);
    const warn = &warn_writer.interface;

    var failure: portallog.Failure = undefined;
    const set = portallog.load(arena, init.io, cfg.*, warn, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OpLogFailed => {
            try main.failContext(arena, init.io, failure.context.text(), failure.err);
            return error.Failed;
        },
    };
    warn.flush() catch {};

    var buffer: [0x1000]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const stdout = &writer.interface;
    try renderList(stdout, arena, set, view.prefix, current_dir, color.useColor(init.io, view.__no_color));
    try stdout.flush();
}

fn renderList(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    set: portallog.PortalSet,
    prefix: []const u8,
    current_dir: []const u8,
    colored: bool,
) !void {
    const names = try set.names(arena);

    var width: usize = 0;
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        width = @max(width, name.len);
    }

    for (names) |name| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;

        const path = set.get(name).?;
        const highlighted = colored and std.mem.eql(u8, path, current_dir);
        if (highlighted) try writer.writeAll(green);
        try writer.writeAll(name);
        try writer.splatByteAll(' ', width - name.len + 1);
        try writer.writeAll("-> ");
        try writer.writeAll(path);
        if (highlighted) try writer.writeAll(reset);
        try writer.writeByte('\n');
    }
}

const testing = std.testing;

fn render(
    arena: std.mem.Allocator,
    ops: []const portallog.Op,
    prefix: []const u8,
    current_dir: []const u8,
    colored: bool,
) ![]const u8 {
    var set: portallog.PortalSet = .{ .ops = ops };
    for (ops) |op| try set.apply(arena, op);

    var allocating: std.Io.Writer.Allocating = .init(arena);
    try renderList(&allocating.writer, arena, set, prefix, current_dir, colored);
    return allocating.toOwnedSlice();
}

test "list sorts by name and pads to the longest name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ops = [_]portallog.Op{
        .{ .add = .{ .name = "beta", .path = "/p/beta" } },
        .{ .add = .{ .name = "a", .path = "/p/a" } },
        .{ .add = .{ .name = "long-name", .path = "/p/long" } },
    };

    try testing.expectEqualStrings(
        "a         -> /p/a\n" ++
            "beta      -> /p/beta\n" ++
            "long-name -> /p/long\n",
        try render(arena, &ops, "", "/elsewhere", false),
    );
}

test "list colours only the current directory and only when asked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ops = [_]portallog.Op{
        .{ .add = .{ .name = "a", .path = "/p/a" } },
        .{ .add = .{ .name = "beta", .path = "/p/beta" } },
    };

    try testing.expectEqualStrings(
        green ++ "a    -> /p/a" ++ reset ++ "\n" ++
            "beta -> /p/beta\n",
        try render(arena, &ops, "", "/p/a", true),
    );
}

test "list without colour never emits an escape" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ops = [_]portallog.Op{
        .{ .add = .{ .name = "a", .path = "/p/a" } },
        .{ .add = .{ .name = "beta", .path = "/p/beta" } },
    };

    try testing.expectEqualStrings(
        "a    -> /p/a\n" ++
            "beta -> /p/beta\n",
        try render(arena, &ops, "", "/p/a", false),
    );
}

test "list filters by an inclusive byte prefix and pads within the matches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ops = [_]portallog.Op{
        .{ .add = .{ .name = "alps", .path = "/p/alps" } },
        .{ .add = .{ .name = "beta", .path = "/p/beta" } },
        .{ .add = .{ .name = "alpha-long", .path = "/p/alpha-long" } },
        .{ .add = .{ .name = "alpha", .path = "/p/alpha" } },
    };

    try testing.expectEqualStrings(
        "alpha      -> /p/alpha\n" ++
            "alpha-long -> /p/alpha-long\n" ++
            "alps       -> /p/alps\n",
        try render(arena, &ops, "al", "/elsewhere", false),
    );

    try testing.expectEqualStrings("", try render(arena, &ops, "zz", "/elsewhere", false));
}

test "list drops deleted portals and renders an empty log as nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ops = [_]portallog.Op{
        .{ .add = .{ .name = "gone", .path = "/p/gone" } },
        .{ .add = .{ .name = "kept", .path = "/p/kept" } },
        .{ .delete = .{ .name = "gone" } },
    };

    try testing.expectEqualStrings("kept -> /p/kept\n", try render(arena, &ops, "", "/elsewhere", false));
    try testing.expectEqualStrings("", try render(arena, &.{}, "", "/elsewhere", false));
}
