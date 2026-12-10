const std = @import("std");
const dap = @import("dap");

const cache = @import("cache.zig");
const portallog = @import("portallog.zig");

pub fn portalNames(
    allocator: std.mem.Allocator,
    init: std.process.Init,
    cur: []const u8,
    line: []const []const u8,
) anyerror![]const dap.Completion.Suggestion {
    _ = line;
    return suggest(allocator, init.io, init.minimal.environ, cur);
}

fn suggest(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    cur: []const u8,
) std.mem.Allocator.Error![]const dap.Completion.Suggestion {
    const cfg = cache.resolve(allocator, environ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CacheDirUnresolved => return allocator.alloc(dap.Completion.Suggestion, 0),
    };

    var failure: portallog.Failure = undefined;
    const set = portallog.load(allocator, io, cfg, null, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OpLogFailed => return allocator.alloc(dap.Completion.Suggestion, 0),
    };

    return collect(allocator, set, cur);
}

fn collect(
    allocator: std.mem.Allocator,
    set: portallog.PortalSet,
    cur: []const u8,
) std.mem.Allocator.Error![]const dap.Completion.Suggestion {
    const names = try set.names(allocator);

    var count: usize = 0;
    for (names) |name| {
        if (std.mem.startsWith(u8, name, cur)) count += 1;
    }

    const suggestions = try allocator.alloc(dap.Completion.Suggestion, count);
    var built: usize = 0;
    errdefer {
        for (suggestions[0..built]) |suggestion| allocator.free(suggestion.value);
        allocator.free(suggestions);
    }
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, cur)) continue;
        suggestions[built] = .{ .value = try allocator.dupe(u8, name) };
        built += 1;
    }
    return suggestions;
}

const testing = std.testing;

fn fixtureEnviron(arena: std.mem.Allocator, pairs: []const [2][]const u8) !std.process.Environ {
    var map: std.process.Environ.Map = .init(arena);
    for (pairs) |pair| try map.put(pair[0], pair[1]);
    return .{ .block = try map.createPosixBlock(arena, .{}) };
}

fn tempPath(arena: std.mem.Allocator, tmp: *testing.TmpDir) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    return arena.dupe(u8, buffer[0..len]);
}

fn expectNames(suggestions: []const dap.Completion.Suggestion, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, suggestions.len);
    for (expected, suggestions) |want, got| try testing.expectEqualStrings(want, got.value);
}

test "portal names are listed in sorted order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);
    const environ = try fixtureEnviron(arena, &.{.{ "XDG_CACHE_HOME", base }});
    const cfg = try cache.resolve(arena, environ);
    try cache.ensure(testing.io, cfg);
    try portallog.append(arena, testing.io, cfg, .{ .add = .{ .name = "beta", .path = "/b" } });
    try portallog.append(arena, testing.io, cfg, .{ .add = .{ .name = "alpha", .path = "/a" } });
    try portallog.append(arena, testing.io, cfg, .{ .add = .{ .name = "gamma", .path = "/g" } });

    try expectNames(try suggest(arena, testing.io, environ, ""), &.{ "alpha", "beta", "gamma" });
    try expectNames(try suggest(arena, testing.io, environ, "b"), &.{"beta"});
    try expectNames(try suggest(arena, testing.io, environ, "zzz"), &.{});
}

test "deleted portals are not suggested" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);
    const environ = try fixtureEnviron(arena, &.{.{ "XDG_CACHE_HOME", base }});
    const cfg = try cache.resolve(arena, environ);
    try cache.ensure(testing.io, cfg);
    try portallog.append(arena, testing.io, cfg, .{ .add = .{ .name = "alpha", .path = "/a" } });
    try portallog.append(arena, testing.io, cfg, .{ .add = .{ .name = "beta", .path = "/b" } });
    try portallog.append(arena, testing.io, cfg, .{ .delete = .{ .name = "alpha" } });

    try expectNames(try suggest(arena, testing.io, environ, ""), &.{"beta"});
}

test "an unresolvable cache yields no suggestions and creates nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const environ = try fixtureEnviron(arena, &.{});
    try expectNames(try suggest(arena, testing.io, environ, ""), &.{});
}

test "a missing log yields no suggestions and creates nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);
    const environ = try fixtureEnviron(arena, &.{.{ "XDG_CACHE_HOME", base }});
    const cfg = try cache.resolve(arena, environ);

    try expectNames(try suggest(arena, testing.io, environ, ""), &.{});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, cfg.dir, .{}));
}

test "a malformed log yields no suggestions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);
    const environ = try fixtureEnviron(arena, &.{.{ "XDG_CACHE_HOME", base }});
    const cfg = try cache.resolve(arena, environ);
    try cache.ensure(testing.io, cfg);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = cfg.log_path, .data = "garbage" });

    try expectNames(try suggest(arena, testing.io, environ, ""), &.{});
}
