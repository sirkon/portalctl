const std = @import("std");

const main = @import("main.zig");
const portallog = @import("portallog.zig");

const View = std.meta.Child(@FieldType(main.CLI.View, "_show"));

pub const unknown = "unknown portal \"{s}\"";

pub fn run(
    arena: std.mem.Allocator,
    init: std.process.Init,
    view: View,
) anyerror!void {
    const name = view.name;

    const slash = std.mem.indexOfScalar(u8, name, '/');
    if (slash == 0) return;

    const cfg = try main.resolveCache(arena, init);
    const portal_name = if (slash) |pos| name[0..pos] else name;

    var warn_buffer: [0x1000]u8 = undefined;
    var warn_writer = std.Io.File.stderr().writer(init.io, &warn_buffer);
    const warn = &warn_writer.interface;

    var failure: portallog.Failure = undefined;
    const set = portallog.load(arena, init.io, cfg, warn, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OpLogFailed => {
            try main.failContext(arena, init.io, failure.context.text(), failure.err);
            return error.Failed;
        },
    };
    warn.flush() catch {};

    const stored = set.get(portal_name);
    if (stored == null) {
        try main.fail(arena, init.io, unknown, .{portal_name});
    }
    const path = stored.?;

    const printed = if (slash) |pos| try joinClean(arena, path, name[pos + 1 ..]) else path;

    var buffer: [0x1000]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const stdout = &writer.interface;
    try stdout.print("{s}\n", .{printed});
    try stdout.flush();
}

fn joinClean(allocator: std.mem.Allocator, base: []const u8, rest: []const u8) std.mem.Allocator.Error![]const u8 {
    const absolute = startsWithSlash(base) or (base.len == 0 and startsWithSlash(rest));

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    try appendParts(&parts, allocator, base);
    try appendParts(&parts, allocator, rest);

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    if (absolute) try result.append(allocator, '/');
    for (parts.items, 0..) |part, index| {
        if (index != 0) try result.append(allocator, '/');
        try result.appendSlice(allocator, part);
    }
    return result.toOwnedSlice(allocator);
}

fn startsWithSlash(text: []const u8) bool {
    return text.len != 0 and text[0] == '/';
}

fn appendParts(parts: *std.ArrayList([]const u8), allocator: std.mem.Allocator, text: []const u8) !void {
    var tokens = std.mem.splitScalar(u8, text, '/');
    while (tokens.next()) |token| {
        if (token.len == 0 or std.mem.eql(u8, token, ".")) continue;
        if (std.mem.eql(u8, token, "..")) {
            if (parts.items.len != 0) _ = parts.pop();
            continue;
        }
        try parts.append(allocator, token);
    }
}

const testing = std.testing;

const CleaningCase = struct {
    base: []const u8,
    rest: []const u8,
    expected: []const u8,
};

fn expectClean(case: CleaningCase) !void {
    const actual = try joinClean(testing.allocator, case.base, case.rest);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(case.expected, actual);
}

test "joinClean drops empty, dot and trailing components" {
    for ([_]CleaningCase{
        .{ .base = "", .rest = "a/b/../c", .expected = "a/c" },
        .{ .base = "", .rest = "a//b", .expected = "a/b" },
        .{ .base = "", .rest = "a/b/", .expected = "a/b" },
        .{ .base = "", .rest = "a/./b", .expected = "a/b" },
        .{ .base = "", .rest = "", .expected = "" },
    }) |case| {
        try expectClean(case);
    }
}

test "joinClean discards pops that would escape the result" {
    for ([_]CleaningCase{
        .{ .base = "", .rest = "../x", .expected = "x" },
        .{ .base = "", .rest = "a/../../x", .expected = "x" },
        .{ .base = "", .rest = "../../../x", .expected = "x" },
    }) |case| {
        try expectClean(case);
    }
}

test "joinClean preserves a single leading slash" {
    for ([_]CleaningCase{
        .{ .base = "", .rest = "/a/../b", .expected = "/b" },
        .{ .base = "/", .rest = "a/../b", .expected = "/b" },
        .{ .base = "/", .rest = "..", .expected = "/" },
    }) |case| {
        try expectClean(case);
    }
}

test "joinClean appends the rest to an absolute base" {
    for ([_]CleaningCase{
        .{ .base = "/home/u/p", .rest = "a/b", .expected = "/home/u/p/a/b" },
        .{ .base = "/home/u/p", .rest = "a/../b", .expected = "/home/u/p/b" },
        .{ .base = "/home/u/p", .rest = "../x", .expected = "/home/u/x" },
        .{ .base = "/home/u/p", .rest = "/x", .expected = "/home/u/p/x" },
        .{ .base = "/home/u/p", .rest = "", .expected = "/home/u/p" },
    }) |case| {
        try expectClean(case);
    }
}
