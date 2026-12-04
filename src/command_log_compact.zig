const std = @import("std");

const cache = @import("cache.zig");
const main = @import("main.zig");
const portallog = @import("portallog.zig");

const View = std.meta.Child(@FieldType(main.CLI.View, "_log_compact"));

const create_cache_directory = "create cache directory";

pub fn run(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cfg: *const cache.Cache,
    view: View,
) anyerror!void {
    _ = view;

    cache.ensure(init.io, cfg.*) catch |err| {
        try main.failContext(arena, init.io, create_cache_directory, err);
    };

    var warn_buffer: [0x1000]u8 = undefined;
    var warn_writer = std.Io.File.stderr().writer(init.io, &warn_buffer);
    const warn = &warn_writer.interface;

    var failure: portallog.Failure = undefined;
    portallog.compact(arena, init.io, cfg.*, warn, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OpLogFailed => {
            warn.flush() catch {};
            try main.failContext(arena, init.io, failure.context.text(), failure.err);
        },
    };
    warn.flush() catch {};
}
