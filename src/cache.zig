const std = @import("std");

pub const Cache = struct {
    dir: []const u8,
    log_path: []const u8,
};

pub const ResolveError = error{CacheDirUnresolved} || std.mem.Allocator.Error;

const dir_name = "portalctl";
const log_name = "portalctl.bin";

const dir_permissions: std.Io.File.Permissions = .fromMode(0o755);

pub fn resolve(arena: std.mem.Allocator, environ: std.process.Environ) ResolveError!Cache {
    const root = try cacheRoot(arena, environ) orelse return error.CacheDirUnresolved;
    const dir = try std.fs.path.join(arena, &.{ root, dir_name });
    const log_path = try std.fs.path.join(arena, &.{ dir, log_name });
    return .{ .dir = dir, .log_path = log_path };
}

pub fn ensure(io: std.Io, cache: Cache) !void {
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, cache.dir, .{ .permissions = dir_permissions });
    dir.close(io);
}

pub fn currentDir(arena: std.mem.Allocator, io: std.Io, environ: std.process.Environ) ![]const u8 {
    const physical = try physicalDir(arena, io);
    const pwd = std.process.Environ.getPosix(environ, "PWD") orelse return physical;
    if (!std.fs.path.isAbsolute(pwd)) return physical;
    const logical = std.Io.Dir.realPathFileAbsoluteAlloc(io, pwd, arena) catch return physical;
    if (!std.mem.eql(u8, logical, physical)) return physical;
    return arena.dupe(u8, pwd);
}

fn physicalDir(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPath(io, &buffer);
    return arena.dupe(u8, buffer[0..len]);
}

fn cacheRoot(arena: std.mem.Allocator, environ: std.process.Environ) ResolveError!?[]const u8 {
    if (std.process.Environ.getPosix(environ, "XDG_CACHE_HOME")) |xdg| {
        if (xdg.len != 0 and std.fs.path.isAbsolute(xdg)) return xdg;
    }
    const home = std.process.Environ.getPosix(environ, "HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(arena, &.{ home, ".cache" });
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

test "an absolute XDG_CACHE_HOME is used verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const environ = try fixtureEnviron(arena, &.{
        .{ "XDG_CACHE_HOME", "/xdg/cache" },
        .{ "HOME", "/home/u" },
    });
    const cache = try resolve(arena, environ);
    try testing.expectEqualStrings("/xdg/cache/portalctl", cache.dir);
    try testing.expectEqualStrings("/xdg/cache/portalctl/portalctl.bin", cache.log_path);
}

test "a relative or empty XDG_CACHE_HOME falls back to HOME" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "relative/cache", "" }) |xdg| {
        const environ = try fixtureEnviron(arena, &.{
            .{ "XDG_CACHE_HOME", xdg },
            .{ "HOME", "/home/u" },
        });
        const cache = try resolve(arena, environ);
        try testing.expectEqualStrings("/home/u/.cache/portalctl", cache.dir);
        try testing.expectEqualStrings("/home/u/.cache/portalctl/portalctl.bin", cache.log_path);
    }
}

test "an unusable environment reports CacheDirUnresolved" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unset = try fixtureEnviron(arena, &.{});
    try testing.expectError(error.CacheDirUnresolved, resolve(arena, unset));

    const blank_home = try fixtureEnviron(arena, &.{.{ "HOME", "" }});
    try testing.expectError(error.CacheDirUnresolved, resolve(arena, blank_home));
}

test "resolve creates nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);

    const environ = try fixtureEnviron(arena, &.{.{ "XDG_CACHE_HOME", base }});
    const cache = try resolve(arena, environ);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, cache.dir, .{}));
}

test "ensure creates the portal directory with 0755" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);

    const environ = try fixtureEnviron(arena, &.{.{ "XDG_CACHE_HOME", base }});
    const cache = try resolve(arena, environ);
    try ensure(testing.io, cache);

    const stat = try std.Io.Dir.cwd().statFile(testing.io, cache.dir, .{});
    try testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o777);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, cache.log_path, .{}));
}

test "ensure is idempotent and creates missing parents" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);
    const nested = try std.fs.path.join(arena, &.{ base, "a", "b" });

    const environ = try fixtureEnviron(arena, &.{.{ "XDG_CACHE_HOME", nested }});
    const cache = try resolve(arena, environ);
    try ensure(testing.io, cache);
    try ensure(testing.io, cache);

    const stat = try std.Io.Dir.cwd().statFile(testing.io, cache.dir, .{});
    try testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, cache.log_path, .{}));
}

test "the composed log path ends in portalctl/portalctl.bin" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const environ = try fixtureEnviron(arena, &.{.{ "HOME", "/home/u" }});
    const cache = try resolve(arena, environ);
    try testing.expect(std.mem.endsWith(u8, cache.dir, "portalctl"));
    try testing.expect(std.mem.endsWith(u8, cache.log_path, "portalctl/portalctl.bin"));
}

fn physicalDirForTest(arena: std.mem.Allocator) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPath(testing.io, &buffer);
    return arena.dupe(u8, buffer[0..len]);
}

test "unset PWD yields the physical working directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const physical = try physicalDirForTest(arena);
    const dir = try currentDir(arena, testing.io, try fixtureEnviron(arena, &.{}));
    try testing.expectEqualStrings(physical, dir);
}

test "PWD naming the working directory is kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const physical = try physicalDirForTest(arena);
    const environ = try fixtureEnviron(arena, &.{.{ "PWD", physical }});
    const dir = try currentDir(arena, testing.io, environ);
    try testing.expectEqualStrings(physical, dir);
}

test "PWD naming another directory falls back to the physical path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const elsewhere = try tempPath(arena, &tmp);

    const physical = try physicalDirForTest(arena);
    for ([_][]const u8{ elsewhere, "/" }) |pwd| {
        const environ = try fixtureEnviron(arena, &.{.{ "PWD", pwd }});
        const dir = try currentDir(arena, testing.io, environ);
        try testing.expectEqualStrings(physical, dir);
    }
}

test "a relative PWD falls back to the physical path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const physical = try physicalDirForTest(arena);
    const environ = try fixtureEnviron(arena, &.{.{ "PWD", "." }});
    const dir = try currentDir(arena, testing.io, environ);
    try testing.expectEqualStrings(physical, dir);
}

test "a symlinked PWD keeps the logical spelling" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tempPath(arena, &tmp);
    const physical = try physicalDirForTest(arena);
    const logical = try std.fs.path.join(arena, &.{ base, "link" });
    try std.Io.Dir.cwd().symLink(testing.io, physical, logical, .{});

    const environ = try fixtureEnviron(arena, &.{.{ "PWD", logical }});
    const dir = try currentDir(arena, testing.io, environ);
    try testing.expectEqualStrings(logical, dir);
}
