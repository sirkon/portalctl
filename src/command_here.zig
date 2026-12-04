const std = @import("std");

const cache = @import("cache.zig");
const main = @import("main.zig");
const portallog = @import("portallog.zig");

const View = std.meta.Child(@FieldType(main.CLI.View, "_here"));

pub const already_exists = "portal \"{s}\" already exists";

const create_cache_directory = "create cache directory";
const write_op_record = "write op record";

pub fn run(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cfg: *const cache.Cache,
    view: View,
) anyerror!void {
    cache.ensure(init.io, cfg.*) catch |err| {
        try main.failContext(arena, init.io, create_cache_directory, err);
    };

    const cwd = try cache.currentDir(arena, init.io, init.minimal.environ);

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

    if (set.get(view.name.value) != null) {
        try main.fail(arena, init.io, already_exists, .{view.name.value});
    }

    portallog.append(arena, init.io, cfg.*, .{ .add = .{ .name = view.name.value, .path = cwd } }) catch |err| {
        try main.failContext(arena, init.io, write_op_record, err);
    };
}
