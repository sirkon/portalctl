const std = @import("std");

const cache = @import("cache.zig");
const main = @import("main.zig");
const portallog = @import("portallog.zig");

const View = std.meta.Child(@FieldType(main.CLI.View, "_prefix"));

pub fn run(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cfg: *const cache.Cache,
    view: View,
) anyerror!void {
    const argument = view.prefix;
    const slash = std.mem.indexOfScalar(u8, argument, '/');

    if (slash == null) {
        const set = try load(arena, init, cfg);
        const names = try set.names(arena);

        var buffer: [0x1000]u8 = undefined;
        var writer = std.Io.File.stdout().writer(init.io, &buffer);
        const stdout = &writer.interface;
        for (names) |name| {
            if (!std.mem.startsWith(u8, name, argument)) continue;
            try stdout.print("{s}\n{s}/\n", .{ name, name });
        }
        try stdout.flush();
        return;
    }

    const position = slash.?;
    if (position == 0) return;

    var parts = std.mem.splitScalar(u8, argument, '/');
    const portal = parts.next().?;
    const rest = parts.next() orelse return;
    if (parts.next() != null) return;

    const set = try load(arena, init, cfg);
    const path = set.get(portal) orelse return;

    const subdirectories = try listSubdirectories(arena, init.io, path, rest);

    var buffer: [0x1000]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const stdout = &writer.interface;
    for (subdirectories) |name| {
        try stdout.print("{s}/{s}\n", .{ portal, name });
    }
    try stdout.flush();
}

fn load(arena: std.mem.Allocator, init: std.process.Init, cfg: *const cache.Cache) anyerror!portallog.PortalSet {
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
    return set;
}

fn listSubdirectories(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    prefix: []const u8,
) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (!isDirectory(io, dir, entry.name, entry.kind)) continue;
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }

    std.mem.sort([]const u8, names.items, {}, lessThanName);
    return names.items;
}

fn isDirectory(io: std.Io, dir: std.Io.Dir, name: []const u8, kind: std.Io.File.Kind) bool {
    return switch (kind) {
        .directory => true,
        .file => false,
        else => {
            const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
            return stat.kind == .directory;
        },
    };
}

fn lessThanName(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}
