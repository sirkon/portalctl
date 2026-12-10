const std = @import("std");

const dap = @import("dap");

const command_completion = @import("command_completion.zig");
const jumper = @import("jumper.zig");
const main = @import("main.zig");
const portallog = @import("portallog.zig");

const build_options = @import("build_options");

const testing = std.testing;

pub const Result = struct {
    stdout: []const u8,
    stderr: []const u8,
    code: u8,

    pub fn deinit(self: Result, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub const Case = struct {
    argv: []const []const u8,
    env: *const std.process.Environ.Map,
    cwd: ?[]const u8 = null,
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, case: Case) !Result {
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.portalctl_exe, allocator);
    defer allocator.free(exe);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe);
    try argv.appendSlice(allocator, case.argv);

    const result = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .environ_map = case.env,
        .cwd = if (case.cwd) |path| .{ .path = path } else .inherit,
    });
    errdefer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }

    const code: u8 = switch (result.term) {
        .exited => |status| status,
        else => return error.UnexpectedTermination,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .code = code };
}

pub const Home = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    env: std.process.Environ.Map,

    pub fn init(allocator: std.mem.Allocator) !Home {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(testing.io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..len]);

        var env: std.process.Environ.Map = .init(allocator);
        try env.put("HOME", try std.fs.path.join(allocator, &.{ root, "home" }));
        try env.put("XDG_CACHE_HOME", try std.fs.path.join(allocator, &.{ root, "cache" }));
        try env.put("XDG_DATA_HOME", try std.fs.path.join(allocator, &.{ root, "data" }));
        try env.put("XDG_CONFIG_HOME", try std.fs.path.join(allocator, &.{ root, "config" }));
        return .{ .tmp = tmp, .root = root, .env = env };
    }

    pub fn deinit(self: *Home, allocator: std.mem.Allocator) void {
        self.env.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

const Sandbox = struct {
    arena: std.heap.ArenaAllocator,
    home: Home,

    fn init() !Sandbox {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const home = try Home.init(arena.allocator());
        return .{ .arena = arena, .home = home };
    }

    fn deinit(self: *Sandbox) void {
        self.home.deinit(self.arena.allocator());
        self.arena.deinit();
    }
};

fn runSandbox(sandbox: *Sandbox, argv: []const []const u8) !Result {
    return run(testing.allocator, testing.io, .{ .argv = argv, .env = &sandbox.home.env });
}

fn runIn(sandbox: *Sandbox, cwd: []const u8, argv: []const []const u8) !Result {
    return run(testing.allocator, testing.io, .{ .argv = argv, .env = &sandbox.home.env, .cwd = cwd });
}

fn cacheDirPath(arena: std.mem.Allocator, home: *const Home) ![]const u8 {
    return std.fs.path.join(arena, &.{ home.root, "cache", "portalctl" });
}

fn cacheLogPath(arena: std.mem.Allocator, home: *const Home) ![]const u8 {
    return std.fs.path.join(arena, &.{ try cacheDirPath(arena, home), "portalctl.bin" });
}

fn readLog(arena: std.mem.Allocator, home: *const Home) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try cacheLogPath(arena, home), arena, .unlimited);
}

fn writeLog(arena: std.mem.Allocator, home: *const Home, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try cacheLogPath(arena, home), .data = bytes });
}

fn logChecksum(arena: std.mem.Allocator, home: *const Home) !u32 {
    return std.hash.Crc32.hash(try readLog(arena, home));
}

test "no arguments prints the help page on stdout and exits 1" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const result = try runSandbox(&sandbox, &.{});
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), result.code);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "Usage: portalctl") != null);
    for ([_][]const u8{ "here", "delete", "show", "list", "prefix", "log-compact", "version", "completion" }) |name| {
        try testing.expect(std.mem.indexOf(u8, result.stdout, name) != null);
    }
}

test "-h and --help print the very same page and exit 0" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const bare = try runSandbox(&sandbox, &.{});
    defer bare.deinit(testing.allocator);

    for ([_][]const u8{ "-h", "--help" }) |flag| {
        const result = try runSandbox(&sandbox, &.{flag});
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 0), result.code);
        try testing.expectEqualStrings("", result.stderr);
        try testing.expectEqualStrings(bare.stdout, result.stdout);
    }
}

const help_commands =
    \\Commands:
    \\  here           Add current directory to portals under the given name.
    \\  delete         Remove portal with the given name.
    \\  show           Show path of the given portal.
    \\  list           List portals.
    \\  prefix         List all portals with the given prefix.
    \\  log-compact    Compact existing op log.
    \\  version        Show version and exit.
    \\  completion     Generate completion function.
;

test "the help page lists every command with its declared sentence" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const result = try runSandbox(&sandbox, &.{"-h"});
    defer result.deinit(testing.allocator);

    try expectSucceeded(result);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "Usage: portalctl <command> [flags]") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "Record directories as named portals.") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, help_commands) != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "setup") == null);
    try expectTree(arena, sandbox.home.root, &.{});
}

test "here without an argument reports dap's diagnostic and exits 1" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const result = try runSandbox(&sandbox, &.{"here"});
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "is invalid or missing") != null);
}

test "here reports the portal name sentences from the specification" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const empty = try runSandbox(&sandbox, &.{ "here", "" });
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), empty.code);
    try testing.expectEqualStrings("", empty.stdout);
    try testing.expect(std.mem.indexOf(u8, empty.stderr, "portal name must not be empty") != null);

    const single = try runSandbox(&sandbox, &.{ "here", "a" });
    defer single.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), single.code);
    try testing.expectEqualStrings("", single.stdout);
    try testing.expect(std.mem.indexOf(u8, single.stderr, "portal name must have only alphanumeric characters") != null);
}

test "an unknown flag reports dap's diagnostic and exits 1" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const result = try runSandbox(&sandbox, &.{ "list", "--nope" });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--nope") != null);
}

test "version prints the package version on stdout and creates nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const result = try runSandbox(&sandbox, &.{"version"});
    defer result.deinit(testing.allocator);

    const expected = try std.fmt.allocPrint(arena, "portalctl version {s}\n", .{build_options.version});
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings(expected, result.stdout);
    try testing.expectEqualStrings("", result.stderr);

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, try cacheDirPath(arena, &sandbox.home), .{}),
    );
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, sandbox.home.env.get("HOME").?, .{}),
    );
}

test "here records the working directory with no output" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const result = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings("", result.stderr);

    const expected = try portallog.encodeRecord(arena, .{ .add = .{ .name = "proj", .path = sandbox.home.root } });
    try testing.expectEqualStrings(expected, try readLog(arena, &sandbox.home));
}

test "here refuses an existing portal and leaves the log unchanged" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const first = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer first.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), first.code);

    const before = try readLog(arena, &sandbox.home);

    const second = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer second.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), second.code);
    try testing.expectEqualStrings("", second.stdout);
    try testing.expectEqualStrings("portalctl: portal \"proj\" already exists\n", second.stderr);
    try testing.expectEqualStrings(before, try readLog(arena, &sandbox.home));
}

test "here creates the log under the cache root only" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const result = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), result.code);

    const stat = try std.Io.Dir.cwd().statFile(testing.io, try cacheLogPath(arena, &sandbox.home), .{});
    try testing.expect(stat.size > 0);

    const home_dir = sandbox.home.env.get("HOME").?;
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, home_dir, .{}));
}

test "here reports an unresolvable cache directory" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var env: std.process.Environ.Map = .init(sandbox.arena.allocator());

    const result = try run(testing.allocator, testing.io, .{
        .argv = &.{ "here", "proj" },
        .env = &env,
        .cwd = sandbox.home.root,
    });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings("portalctl: cannot resolve cache directory: $HOME is not set\n", result.stderr);
}

test "delete removes an existing portal and appends one record" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const added = try runIn(&sandbox, sandbox.home.root, &.{ "here", "p1" });
    defer added.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), added.code);

    const before = try readLog(arena, &sandbox.home);

    const result = try runSandbox(&sandbox, &.{ "delete", "p1" });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings("", result.stderr);

    const expected = try std.mem.concat(arena, u8, &.{
        before,
        try portallog.encodeRecord(arena, .{ .delete = .{ .name = "p1" } }),
    });
    try testing.expectEqualStrings(expected, try readLog(arena, &sandbox.home));
}

test "delete of an unknown portal reports the sentence and leaves the log untouched" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const added = try runIn(&sandbox, sandbox.home.root, &.{ "here", "p1" });
    defer added.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), added.code);

    const before = try logChecksum(arena, &sandbox.home);

    const result = try runSandbox(&sandbox, &.{ "delete", "missing" });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings("portalctl: unknown portal \"missing\"\n", result.stderr);
    try testing.expectEqual(before, try logChecksum(arena, &sandbox.home));
}

test "delete still works after the log is repaired" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const added = try runIn(&sandbox, sandbox.home.root, &.{ "here", "p1" });
    defer added.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), added.code);

    const good = try readLog(arena, &sandbox.home);
    try writeLog(arena, &sandbox.home, try std.mem.concat(arena, u8, &.{ good, &[_]u8{ 0x05, 0x02, 0x00 } }));

    const result = try runSandbox(&sandbox, &.{ "delete", "p1" });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "portalctl: warning: truncating malformed op log at offset {d}\n", .{good.len}),
        result.stderr,
    );

    const expected = try std.mem.concat(arena, u8, &.{
        good,
        try portallog.encodeRecord(arena, .{ .delete = .{ .name = "p1" } }),
    });
    try testing.expectEqualStrings(expected, try readLog(arena, &sandbox.home));
}

test "here, list, delete and list form one complete cycle" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const cycle = try createPortal(&sandbox, "cycle", "cycle");
    const spare = try createPortal(&sandbox, "spare", "spare");

    const before = try runSandbox(&sandbox, &.{"list"});
    defer before.deinit(testing.allocator);
    try expectSucceeded(before);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s:<6}-> {s}\n{s:<6}-> {s}\n", .{ "cycle", cycle, "spare", spare }),
        before.stdout,
    );

    const removed = try runSandbox(&sandbox, &.{ "delete", "cycle" });
    defer removed.deinit(testing.allocator);
    try expectSilent(removed);

    const after = try runSandbox(&sandbox, &.{"list"});
    defer after.deinit(testing.allocator);
    try expectSucceeded(after);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s:<6}-> {s}\n", .{ "spare", spare }), after.stdout);

    const shown = try runSandbox(&sandbox, &.{ "show", "cycle" });
    defer shown.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), shown.code);
    try testing.expectEqualStrings("", shown.stdout);
    try testing.expectEqualStrings("portalctl: unknown portal \"cycle\"\n", shown.stderr);
}

fn lineDecorate(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ text, "\n" });
}

test "show prints the recorded path of a known portal" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const added = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer added.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), added.code);

    const result = try runSandbox(&sandbox, &.{ "show", "proj" });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings(try lineDecorate(arena, sandbox.home.root), result.stdout);
}

test "show joins a nested suffix onto the portal path" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const added = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer added.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), added.code);

    const result = try runSandbox(&sandbox, &.{ "show", "proj/a/b" });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings(
        try lineDecorate(arena, try std.fs.path.join(arena, &.{ sandbox.home.root, "a/b" })),
        result.stdout,
    );
}

test "show cleans nested suffixes the way Go joins paths" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const added = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer added.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), added.code);

    const cases = [_]struct { argument: []const u8, suffix: []const u8 }{
        .{ .argument = "proj/a/../b", .suffix = "b" },
        .{ .argument = "proj/a//b", .suffix = "a/b" },
        .{ .argument = "proj/a/b/", .suffix = "a/b" },
        .{ .argument = "proj/a/./b", .suffix = "a/b" },
    };
    for (cases) |case| {
        const result = try runSandbox(&sandbox, &.{ "show", case.argument });
        defer result.deinit(testing.allocator);

        try testing.expectEqual(@as(u8, 0), result.code);
        try testing.expectEqualStrings("", result.stderr);
        try testing.expectEqualStrings(
            try lineDecorate(arena, try std.fs.path.join(arena, &.{ sandbox.home.root, case.suffix })),
            result.stdout,
        );
    }

    const escaping = try runSandbox(&sandbox, &.{ "show", "proj/../b" });
    defer escaping.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), escaping.code);
    try testing.expectEqualStrings("", escaping.stderr);
    try testing.expectEqualStrings(
        try lineDecorate(arena, try std.fs.path.join(arena, &.{ std.fs.path.dirname(sandbox.home.root).?, "b" })),
        escaping.stdout,
    );
}

test "show with a leading slash is silent and creates no cache directory" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    for ([_][]const u8{ "/", "/abs/path", "/../.." }) |argument| {
        const result = try runSandbox(&sandbox, &.{ "show", argument });
        defer result.deinit(testing.allocator);

        try testing.expectEqual(@as(u8, 0), result.code);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expectEqualStrings("", result.stderr);
    }

    var empty_env: std.process.Environ.Map = .init(arena);
    const bare = try run(testing.allocator, testing.io, .{
        .argv = &.{ "show", "/abs/path" },
        .env = &empty_env,
        .cwd = sandbox.home.root,
    });
    defer bare.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), bare.code);
    try testing.expectEqualStrings("", bare.stdout);
    try testing.expectEqualStrings("", bare.stderr);

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, try cacheDirPath(arena, &sandbox.home), .{}),
    );
}

test "show of an unknown portal reports the sentence and creates no cache directory" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const plain = try runSandbox(&sandbox, &.{ "show", "missing" });
    defer plain.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), plain.code);
    try testing.expectEqualStrings("", plain.stdout);
    try testing.expectEqualStrings("portalctl: unknown portal \"missing\"\n", plain.stderr);

    const nested = try runSandbox(&sandbox, &.{ "show", "missing/a/b" });
    defer nested.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), nested.code);
    try testing.expectEqualStrings("", nested.stdout);
    try testing.expectEqualStrings("portalctl: unknown portal \"missing\"\n", nested.stderr);

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, try cacheDirPath(arena, &sandbox.home), .{}),
    );
}

fn recordPortal(sandbox: *Sandbox, name: []const u8, path: []const u8) !void {
    const result = try runIn(sandbox, path, &.{ "here", name });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), result.code);
}

fn createPortal(sandbox: *Sandbox, name: []const u8, subdir: []const u8) ![]const u8 {
    const arena = sandbox.arena.allocator();
    try sandbox.home.tmp.dir.createDirPath(testing.io, subdir);
    const path = try std.fs.path.join(arena, &.{ sandbox.home.root, subdir });

    try recordPortal(sandbox, name, path);
    return path;
}

extern "c" fn openpty(
    amaster: *c_int,
    aslave: *c_int,
    name: ?[*:0]u8,
    termp: ?*const anyopaque,
    winp: ?*const anyopaque,
) c_int;

fn runInPty(allocator: std.mem.Allocator, io: std.Io, case: Case) ![]u8 {
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.portalctl_exe, allocator);
    defer allocator.free(exe);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe);
    try argv.appendSlice(allocator, case.argv);

    var master_fd: c_int = -1;
    var slave_fd: c_int = -1;
    if (openpty(&master_fd, &slave_fd, null, null, null) != 0) return error.OpenPtyFailed;

    const master: std.Io.File = .{ .handle = master_fd, .flags = .{ .nonblocking = false } };
    defer master.close(io);
    const slave: std.Io.File = .{ .handle = slave_fd, .flags = .{ .nonblocking = false } };

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = case.env,
        .cwd = if (case.cwd) |path| .{ .path = path } else .inherit,
        .stdin = .ignore,
        .stdout = .{ .file = slave },
        .stderr = .ignore,
    });
    slave.close(io);
    defer child.kill(io);

    switch (try child.wait(io)) {
        .exited => |code| try testing.expectEqual(@as(u8, 0), code),
        else => return error.UnexpectedTermination,
    }

    var captured: std.ArrayList(u8) = .empty;
    errdefer captured.deinit(allocator);

    var buffer: [0x400]u8 = undefined;
    const slices = [_][]u8{&buffer};
    while (true) {
        const count = master.readStreaming(io, &slices) catch break;
        if (count == 0) break;
        try captured.appendSlice(allocator, buffer[0..count]);
    }
    return captured.toOwnedSlice(allocator);
}

test "list prints every portal sorted and padded to the longest name" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const alpha = try createPortal(&sandbox, "alpha", "a");
    const beta = try createPortal(&sandbox, "beta", "b");
    const longer = try createPortal(&sandbox, "longer-name", "c");

    const result = try runSandbox(&sandbox, &.{"list"});
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s:<12}-> {s}\n{s:<12}-> {s}\n{s:<12}-> {s}\n", .{
            "alpha", alpha, "beta", beta, "longer-name", longer,
        }),
        result.stdout,
    );
}

test "list padding follows the matching names only" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const alpha = try createPortal(&sandbox, "alpha", "a");
    const alps = try createPortal(&sandbox, "alps", "b");
    _ = try createPortal(&sandbox, "longer-name", "c");

    const all = try runSandbox(&sandbox, &.{"list"});
    defer all.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), all.code);
    try testing.expectEqualStrings("", all.stderr);
    try testing.expect(std.mem.indexOf(u8, all.stdout, "alpha       ->") != null);
    try testing.expect(std.mem.indexOf(u8, all.stdout, "longer-name ->") != null);

    const filtered = try runSandbox(&sandbox, &.{ "list", "al" });
    defer filtered.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), filtered.code);
    try testing.expectEqualStrings("", filtered.stderr);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s:<6}-> {s}\n{s:<6}-> {s}\n", .{ "alpha", alpha, "alps", alps }),
        filtered.stdout,
    );
}

test "list pads every line to a deliberately long name" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const long = "a-portal-name-long-enough-to-force-padding";
    try testing.expectEqual(@as(usize, 42), long.len);

    const short = try createPortal(&sandbox, "a1", "a");
    const middle = try createPortal(&sandbox, "b22", "b");
    const wide = try createPortal(&sandbox, long, "c");

    const result = try runSandbox(&sandbox, &.{"list"});
    defer result.deinit(testing.allocator);

    try expectSucceeded(result);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s:<43}-> {s}\n{s:<43}-> {s}\n{s:<43}-> {s}\n", .{
            long, wide, "a1", short, "b22", middle,
        }),
        result.stdout,
    );
}

test "list of an empty cache prints nothing and creates nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    for ([_][]const []const u8{ &.{"list"}, &.{ "list", "pre" } }) |argv| {
        const result = try runSandbox(&sandbox, argv);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 0), result.code);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expectEqualStrings("", result.stderr);
    }

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, try cacheDirPath(arena, &sandbox.home), .{}),
    );
}

test "list colours the current directory only on a terminal without NO_COLOR" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const here = sandbox.home.root;
    try recordPortal(&sandbox, "proj", here);
    const other = try createPortal(&sandbox, "elsewhere", "other");

    const piped = try runSandbox(&sandbox, &.{"list"});
    defer piped.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), piped.code);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s:<10}-> {s}\n{s:<10}-> {s}\n", .{
            "elsewhere", other, "proj", here,
        }),
        piped.stdout,
    );

    const coloured = try runInPty(testing.allocator, testing.io, .{
        .argv = &.{"list"},
        .env = &sandbox.home.env,
        .cwd = sandbox.home.root,
    });
    defer testing.allocator.free(coloured);
    try testing.expect(std.mem.indexOf(
        u8,
        coloured,
        try std.fmt.allocPrint(arena, "\x1b[1;32m{s:<10}-> {s}\x1b[0m", .{ "proj", here }),
    ) != null);
    try testing.expect(std.mem.indexOf(u8, coloured, "\x1b[1;32melsewhere") == null);

    var no_color_env = try sandbox.home.env.clone(testing.allocator);
    defer no_color_env.deinit();
    try no_color_env.put("NO_COLOR", "1");

    const plain = try runInPty(testing.allocator, testing.io, .{
        .argv = &.{"list"},
        .env = &no_color_env,
        .cwd = sandbox.home.root,
    });
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(
        u8,
        plain,
        try std.fmt.allocPrint(arena, "{s:<10}-> {s}", .{ "proj", here }),
    ) != null);
    try testing.expect(std.mem.indexOf(u8, plain, "\x1b[") == null);
}

fn expectSucceeded(result: Result) !void {
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stderr);
}

fn expectSilent(result: Result) !void {
    try expectSucceeded(result);
    try testing.expectEqualStrings("", result.stdout);
}

test "prefix without a slash doubles every matching name in sorted order" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    _ = try createPortal(&sandbox, "warp", "w");
    _ = try createPortal(&sandbox, "mine", "p");

    const all = try runSandbox(&sandbox, &.{"prefix"});
    defer all.deinit(testing.allocator);
    try expectSucceeded(all);
    try testing.expectEqualStrings("mine\nmine/\nwarp\nwarp/\n", all.stdout);

    const filtered = try runSandbox(&sandbox, &.{ "prefix", "m" });
    defer filtered.deinit(testing.allocator);
    try expectSucceeded(filtered);
    try testing.expectEqualStrings("mine\nmine/\n", filtered.stdout);
}

test "prefix of a blank argument doubles the whole sorted portal set" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    _ = try createPortal(&sandbox, "beta", "b");
    _ = try createPortal(&sandbox, "alpha", "a");

    const result = try runSandbox(&sandbox, &.{ "prefix", "" });
    defer result.deinit(testing.allocator);
    try expectSucceeded(result);
    try testing.expectEqualStrings("alpha\nalpha/\nbeta\nbeta/\n", result.stdout);
}

test "prefix p/s lists matching subdirectories of the portal, sorted" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    _ = try createPortal(&sandbox, "proj", "p");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/sub");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/shared");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/sibling");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/other");
    const file = try sandbox.home.tmp.dir.createFile(testing.io, "p/subfile", .{});
    file.close(testing.io);

    const result = try runSandbox(&sandbox, &.{ "prefix", "proj/s" });
    defer result.deinit(testing.allocator);
    try expectSucceeded(result);
    try testing.expectEqualStrings("proj/shared\nproj/sibling\nproj/sub\n", result.stdout);
}

test "prefix with a trailing slash keeps an empty second part" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    _ = try createPortal(&sandbox, "proj", "p");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/zeta");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/alpha");
    const file = try sandbox.home.tmp.dir.createFile(testing.io, "p/afile", .{});
    file.close(testing.io);

    const result = try runSandbox(&sandbox, &.{ "prefix", "proj/" });
    defer result.deinit(testing.allocator);
    try expectSucceeded(result);
    try testing.expectEqualStrings("proj/alpha\nproj/zeta\n", result.stdout);
}

test "prefix silences shapes that are not one or two parts" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    _ = try createPortal(&sandbox, "proj", "p");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/sub");
    try sandbox.home.tmp.dir.createDirPath(testing.io, "p/sub/deep");

    for ([_][]const u8{ "proj/s/t", "proj//", "/proj", "proj/sub/deep", "proj/sub/" }) |argument| {
        const result = try runSandbox(&sandbox, &.{ "prefix", argument });
        defer result.deinit(testing.allocator);
        try expectSilent(result);
    }
}

test "prefix is silent for an unknown portal and creates no cache directory" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const result = try runSandbox(&sandbox, &.{ "prefix", "unknown/x" });
    defer result.deinit(testing.allocator);
    try expectSilent(result);

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, try cacheDirPath(arena, &sandbox.home), .{}),
    );
}

test "prefix is silent when the portal directory is gone" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    _ = try createPortal(&sandbox, "gone", "gone");
    try sandbox.home.tmp.dir.deleteTree(testing.io, "gone");

    const result = try runSandbox(&sandbox, &.{ "prefix", "gone/x" });
    defer result.deinit(testing.allocator);
    try expectSilent(result);
}

test "prefix of an empty cache prints nothing and creates nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    for ([_][]const []const u8{ &.{"prefix"}, &.{ "prefix", "pre" } }) |argv| {
        const result = try runSandbox(&sandbox, argv);
        defer result.deinit(testing.allocator);
        try expectSilent(result);
    }

    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, try cacheDirPath(arena, &sandbox.home), .{}),
    );
}

fn tmpLogPath(arena: std.mem.Allocator, home: *const Home) ![]const u8 {
    return std.fs.path.join(arena, &.{ try cacheDirPath(arena, home), ".tmp" });
}

fn expectNoTemporaryLog(arena: std.mem.Allocator, home: *const Home) !void {
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(testing.io, try tmpLogPath(arena, home), .{}),
    );
}

test "log-compact writes one sorted add record per portal" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const alpha = try createPortal(&sandbox, "alpha", "a");
    const beta = try createPortal(&sandbox, "beta", "b");

    const removed = try runSandbox(&sandbox, &.{ "delete", "alpha" });
    defer removed.deinit(testing.allocator);
    try expectSucceeded(removed);

    try recordPortal(&sandbox, "alpha", alpha);

    const result = try runSandbox(&sandbox, &.{"log-compact"});
    defer result.deinit(testing.allocator);
    try expectSilent(result);

    const expected = try std.mem.concat(arena, u8, &.{
        try portallog.encodeRecord(arena, .{ .add = .{ .name = "alpha", .path = alpha } }),
        try portallog.encodeRecord(arena, .{ .add = .{ .name = "beta", .path = beta } }),
    });
    try testing.expectEqualStrings(expected, try readLog(arena, &sandbox.home));
    try expectNoTemporaryLog(arena, &sandbox.home);
}

test "log-compact of the same portal set is byte identical twice" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    _ = try createPortal(&sandbox, "zulu", "z");
    _ = try createPortal(&sandbox, "alpha", "a");

    const first_run = try runSandbox(&sandbox, &.{"log-compact"});
    defer first_run.deinit(testing.allocator);
    try expectSilent(first_run);
    try expectNoTemporaryLog(arena, &sandbox.home);

    const first = try readLog(arena, &sandbox.home);

    const second_run = try runSandbox(&sandbox, &.{"log-compact"});
    defer second_run.deinit(testing.allocator);
    try expectSilent(second_run);
    try expectNoTemporaryLog(arena, &sandbox.home);

    try testing.expectEqualSlices(u8, first, try readLog(arena, &sandbox.home));

    const expected = try std.mem.concat(arena, u8, &.{
        try portallog.encodeRecord(arena, .{ .add = .{
            .name = "alpha",
            .path = try std.fs.path.join(arena, &.{ sandbox.home.root, "a" }),
        } }),
        try portallog.encodeRecord(arena, .{ .add = .{
            .name = "zulu",
            .path = try std.fs.path.join(arena, &.{ sandbox.home.root, "z" }),
        } }),
    });
    try testing.expectEqualStrings(expected, first);
}

test "log-compact of a missing log leaves an empty log behind" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const result = try runSandbox(&sandbox, &.{"log-compact"});
    defer result.deinit(testing.allocator);
    try expectSilent(result);

    const stat = try std.Io.Dir.cwd().statFile(testing.io, try cacheLogPath(arena, &sandbox.home), .{});
    try testing.expect(stat.size == 0);
    try expectNoTemporaryLog(arena, &sandbox.home);
}

test "log-compact keeps the surviving set of a repaired log" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    _ = try createPortal(&sandbox, "kept", "kept");
    _ = try createPortal(&sandbox, "dropped", "dropped");

    const removed = try runSandbox(&sandbox, &.{ "delete", "dropped" });
    defer removed.deinit(testing.allocator);
    try expectSucceeded(removed);

    const good = try readLog(arena, &sandbox.home);
    try writeLog(arena, &sandbox.home, try std.mem.concat(arena, u8, &.{ good, &[_]u8{ 0x05, 0x02, 0x00 } }));

    const result = try runSandbox(&sandbox, &.{"log-compact"});
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "portalctl: warning: truncating malformed op log at offset {d}\n", .{good.len}),
        result.stderr,
    );

    const expected = try portallog.encodeRecord(arena, .{ .add = .{
        .name = "kept",
        .path = try std.fs.path.join(arena, &.{ sandbox.home.root, "kept" }),
    } });
    try testing.expectEqualStrings(expected, try readLog(arena, &sandbox.home));
    try expectNoTemporaryLog(arena, &sandbox.home);
}

test "an unopenable log is an error that never truncates it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    try std.Io.Dir.cwd().createDirPath(testing.io, try cacheLogPath(arena, &sandbox.home));

    const cases = [_][]const []const u8{
        &.{"list"},
        &.{ "list", "p" },
        &.{"prefix"},
        &.{ "prefix", "p" },
        &.{"log-compact"},
        &.{ "show", "proj" },
        &.{ "delete", "proj" },
    };
    for (cases) |argv| {
        const result = try runSandbox(&sandbox, argv);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 1), result.code);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expectEqualStrings("portalctl: open op log: IsDir\n", result.stderr);
    }

    const here = try runIn(&sandbox, sandbox.home.root, &.{ "here", "proj" });
    defer here.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), here.code);
    try testing.expectEqualStrings("", here.stdout);
    try testing.expectEqualStrings("portalctl: open op log: IsDir\n", here.stderr);

    const stat = try std.Io.Dir.cwd().statFile(testing.io, try cacheLogPath(arena, &sandbox.home), .{});
    try testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    try expectNoTemporaryLog(arena, &sandbox.home);
}

const fixture_names = [_][]const u8{ "go-log.bin", "go-log.compact.bin", "go-log.list.txt", "go-log.prefix-m.txt" };

const fixture_digests = [_][]const u8{
    "386f9464b3078a969e388029681a6121cea246a511dbf4303bea4bdb6733d554",
    "3d64b522e41257b370f898d891419589a3aa1a8a9d1ee5697c056dd2e7625fc3",
    "dfc2fc5996029bf2b5b1a82519781da292e0d1b7e4cd3703fab031f1c22c9cbe",
    "b55b32bb59bb7f6aa0f84b7ea2831aa46a52889b498c486cb26c1bc2385238bb",
};

const fixture_sizes = [_]usize{ 647, 207, 217, 11 };

fn readFixture(arena: std.mem.Allocator, index: usize) ![]const u8 {
    const path = try std.fs.path.join(arena, &.{ build_options.testdata_dir, fixture_names[index] });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .unlimited);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try testing.expectEqual(fixture_sizes[index], bytes.len);
    try testing.expectEqualStrings(fixture_digests[index], &std.fmt.bytesToHex(digest, .lower));
    return bytes;
}

fn expectFixturesIntact(arena: std.mem.Allocator) !void {
    for (fixture_names, 0..) |_, index| _ = try readFixture(arena, index);
}

fn installFixtureLog(arena: std.mem.Allocator, home: *const Home) !void {
    try std.Io.Dir.cwd().createDirPath(testing.io, try cacheDirPath(arena, home));
    try writeLog(arena, home, try readFixture(arena, 0));
}

test "the Go fixture log holds fifteen records that decode to five portals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try readFixture(arena, 0);

    var portals: std.StringHashMapUnmanaged(void) = .empty;
    var records: usize = 0;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const decoded = try portallog.decodeRecord(arena, bytes[offset..]);
        switch (decoded.op) {
            .add => |add| try portals.put(arena, add.name, {}),
            .delete => |delete| _ = portals.remove(delete.name),
        }
        offset += decoded.consumed;
        records += 1;
    }

    try testing.expectEqual(@as(usize, 15), records);
    try testing.expectEqual(@as(usize, 5), portals.count());
    for ([_][]const u8{ "3rd", "cmd-tools", "icons", "mine", "work" }) |name| {
        try testing.expect(portals.contains(name));
    }
}

test "list over the Go fixture log reproduces the golden output" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    try installFixtureLog(arena, &sandbox.home);

    const result = try runSandbox(&sandbox, &.{"list"});
    defer result.deinit(testing.allocator);

    try expectSucceeded(result);
    try testing.expectEqualStrings(try readFixture(arena, 2), result.stdout);
    try expectFixturesIntact(arena);
}

test "prefix m over the Go fixture log reproduces the golden output" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    try installFixtureLog(arena, &sandbox.home);

    const result = try runSandbox(&sandbox, &.{ "prefix", "m" });
    defer result.deinit(testing.allocator);

    try expectSucceeded(result);
    try testing.expectEqualStrings(try readFixture(arena, 3), result.stdout);
    try expectFixturesIntact(arena);
}

test "log-compact over the Go fixture log reproduces the golden compaction" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    try installFixtureLog(arena, &sandbox.home);

    const result = try runSandbox(&sandbox, &.{"log-compact"});
    defer result.deinit(testing.allocator);

    try expectSilent(result);
    try testing.expectEqualStrings(try readFixture(arena, 1), try readLog(arena, &sandbox.home));
    try expectNoTemporaryLog(arena, &sandbox.home);
    try expectFixturesIntact(arena);
}

const completion_shells = [_]struct {
    token: []const u8,
    shell: dap.Completion.Shell,
    kind: jumper.Shell,
}{
    .{ .token = "zsh", .shell = .zsh, .kind = .zsh },
    .{ .token = "bash", .shell = .bash, .kind = .bash },
    .{ .token = "fish", .shell = .fish, .kind = .fish },
};

fn rootPath(arena: std.mem.Allocator, home: *const Home, root_name: []const u8, parts: []const []const u8) ![]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(arena, try std.fs.path.join(arena, &.{ home.root, root_name }));
    try list.appendSlice(arena, parts);
    return try std.fs.path.join(arena, list.items);
}

fn dataPath(arena: std.mem.Allocator, home: *const Home, parts: []const []const u8) ![]const u8 {
    return rootPath(arena, home, "data", parts);
}

fn configPath(arena: std.mem.Allocator, home: *const Home, parts: []const []const u8) ![]const u8 {
    return rootPath(arena, home, "config", parts);
}

fn suffixPath(arena: std.mem.Allocator, name: []const u8, suffix: []const u8) ![]const u8 {
    return try std.fmt.allocPrint(arena, "{s}{s}", .{ name, suffix });
}

fn prefixPath(arena: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    return try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, name });
}

fn completionScriptPath(arena: std.mem.Allocator, home: *const Home, shell: jumper.Shell) ![]const u8 {
    return switch (shell) {
        .zsh => dataPath(arena, home, &.{ "zsh", "site-functions", "_portalctl" }),
        .bash => dataPath(arena, home, &.{ "bash-completion", "completions", "portalctl" }),
        .fish => configPath(arena, home, &.{ "fish", "completions", "portalctl.fish" }),
    };
}

fn jumperFunctionPath(arena: std.mem.Allocator, home: *const Home, shell: jumper.Shell, name: []const u8) ![]const u8 {
    return switch (shell) {
        .zsh => dataPath(arena, home, &.{ "zsh", "site-functions", name }),
        .fish => configPath(arena, home, &.{ "fish", "functions", try suffixPath(arena, name, ".fish") }),
        .bash => unreachable,
    };
}

fn jumperCompletionPath(arena: std.mem.Allocator, home: *const Home, shell: jumper.Shell, name: []const u8) ![]const u8 {
    return switch (shell) {
        .zsh => dataPath(arena, home, &.{ "zsh", "site-functions", try prefixPath(arena, "_", name) }),
        .bash => dataPath(arena, home, &.{ "bash-completion", "completions", name }),
        .fish => configPath(arena, home, &.{ "fish", "completions", try suffixPath(arena, name, ".fish") }),
    };
}

fn renderedScript(arena: std.mem.Allocator, shell: dap.Completion.Shell) ![]const u8 {
    var completion = main.CLI.completion(arena, "portalctl", shell, &main.CLI.default_locale);
    return try completion.text();
}

fn expectFile(arena: std.mem.Allocator, path: []const u8, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .unlimited));
}

fn expectMissingFile(path: []const u8) !void {
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, path, .{}));
}

fn listTree(arena: std.mem.Allocator, root: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{ .iterate = true });
    defer dir.close(testing.io);

    var walker = try dir.walk(arena);
    defer walker.deinit();

    var names: std.ArrayList([]const u8) = .empty;
    while (try walker.next(testing.io)) |entry| {
        try names.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    return names.items;
}

fn expectTree(arena: std.mem.Allocator, root: []const u8, expected: []const []const u8) !void {
    const actual = try listTree(arena, root);
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

test "completion writes the portalctl script and the jumper files for every shell" {
    for (completion_shells) |entry| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const arena = sandbox.arena.allocator();

        const result = try runSandbox(&sandbox, &.{ "completion", entry.token });
        defer result.deinit(testing.allocator);
        try expectSucceeded(result);

        const rendered = try renderedScript(arena, entry.shell);
        try testing.expect(std.mem.startsWith(u8, result.stdout, "generated script:\n"));
        try testing.expect(std.mem.indexOf(u8, result.stdout, rendered) != null);

        try expectFile(arena, try completionScriptPath(arena, &sandbox.home, entry.kind), rendered);

        if (try jumper.functionBody(arena, entry.kind, "pj")) |body| {
            try expectFile(arena, try jumperFunctionPath(arena, &sandbox.home, entry.kind, "pj"), body);
        }
        try expectFile(
            arena,
            try jumperCompletionPath(arena, &sandbox.home, entry.kind, "pj"),
            try jumper.completionBody(arena, entry.kind, "pj"),
        );
    }
}

test "the jumper flag renames every file and rewrites every placeholder" {
    for (completion_shells) |entry| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const arena = sandbox.arena.allocator();

        const result = try runSandbox(&sandbox, &.{ "completion", entry.token, "-j", "zz" });
        defer result.deinit(testing.allocator);
        try expectSucceeded(result);
        try testing.expect(std.mem.indexOf(u8, result.stdout, "<j>") == null);

        if (try jumper.functionBody(arena, entry.kind, "zz")) |body| {
            try testing.expect(std.mem.indexOf(u8, body, "<j>") == null);
            try expectFile(arena, try jumperFunctionPath(arena, &sandbox.home, entry.kind, "zz"), body);
        }
        const completion = try jumper.completionBody(arena, entry.kind, "zz");
        try testing.expect(std.mem.indexOf(u8, completion, "<j>") == null);
        try testing.expect(std.mem.indexOf(u8, completion, "zz") != null);
        try expectFile(arena, try jumperCompletionPath(arena, &sandbox.home, entry.kind, "zz"), completion);

        if (entry.kind == .zsh) try testing.expect(std.mem.startsWith(u8, completion, "#compdef zz\n\n"));
        if (entry.kind == .bash) try testing.expect(std.mem.indexOf(u8, completion, "complete -F complete_portal zz") != null);

        try expectMissingFile(try jumperCompletionPath(arena, &sandbox.home, entry.kind, "pj"));
    }
}

test "completion accepts only the exact lower-case shell tokens" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    for ([_][]const u8{ "BASH", "Zsh", "FISH", "Bash", "zsh " }) |token| {
        const result = try runSandbox(&sandbox, &.{ "completion", token });
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 1), result.code);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expect(std.mem.indexOf(u8, result.stderr, "Possible values: bash, zsh, fish.") != null);
    }

    try expectTree(arena, sandbox.home.root, &.{});
}

test "the hidden route predicts portal names for delete, show and prefix" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    for ([_][]const u8{ "alpha", "beta", "gamma" }) |name| {
        const added = try runIn(&sandbox, sandbox.home.root, &.{ "here", name });
        defer added.deinit(testing.allocator);
        try expectSucceeded(added);
    }

    for ([_]struct { index: u8, cur: []const u8, expected: []const u8 }{
        .{ .index = 0, .cur = "", .expected = "alpha\nbeta\ngamma\n" },
        .{ .index = 1, .cur = "b", .expected = "beta\n" },
        .{ .index = 2, .cur = "g", .expected = "gamma\n" },
    }) |case| {
        const index = try std.fmt.allocPrint(arena, "{d}", .{case.index});
        const result = try runSandbox(&sandbox, &.{
            dap.Completion.route_marker,
            index,
            case.cur,
            "portalctl",
        });
        defer result.deinit(testing.allocator);
        try expectSucceeded(result);
        try testing.expectEqualStrings(case.expected, result.stdout);
    }
}

test "there is no setup command" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const result = try runSandbox(&sandbox, &.{"setup"});
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "token 'setup' is invalid") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "completion") != null);
    try expectTree(arena, sandbox.home.root, &.{});
}

test "completion prints the rc block for zsh and bash only, with and without colour" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const arena = sandbox.arena.allocator();

    const zsh = try runSandbox(&sandbox, &.{ "completion", "zsh" });
    defer zsh.deinit(testing.allocator);
    try expectSucceeded(zsh);
    try testing.expect(std.mem.indexOf(
        u8,
        zsh.stdout,
        "\n" ++ jumper.zsh_rc ++ "\nautoload -Uz pj\n\n",
    ) != null);

    const bash = try runSandbox(&sandbox, &.{ "completion", "bash" });
    defer bash.deinit(testing.allocator);
    try expectSucceeded(bash);
    try testing.expect(std.mem.indexOf(
        u8,
        bash.stdout,
        try std.fmt.allocPrint(arena, "\n{s}\n{s}\n\n", .{ jumper.bash_rc, try jumper.completionBody(arena, .bash, "pj") }),
    ) != null);

    const fish = try runSandbox(&sandbox, &.{ "completion", "fish" });
    defer fish.deinit(testing.allocator);
    try expectSucceeded(fish);
    try testing.expect(std.mem.indexOf(u8, fish.stdout, "# Put this into") == null);

    const coloured = try runInPty(testing.allocator, testing.io, .{
        .argv = &.{ "completion", "zsh" },
        .env = &sandbox.home.env,
    });
    defer testing.allocator.free(coloured);
    try testing.expect(std.mem.indexOf(u8, coloured, jumper.red ++ jumper.zsh_rc ++ jumper.green) != null);
    try testing.expect(std.mem.indexOf(u8, coloured, "autoload -Uz pj") != null);
    try testing.expect(std.mem.indexOf(u8, coloured, jumper.reset) != null);

    var no_color_env = try sandbox.home.env.clone(testing.allocator);
    defer no_color_env.deinit();
    try no_color_env.put("NO_COLOR", "1");

    const plain = try runInPty(testing.allocator, testing.io, .{
        .argv = &.{ "completion", "zsh" },
        .env = &no_color_env,
    });
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "\x1b[") == null);
    try testing.expect(std.mem.indexOf(u8, plain, jumper.zsh_rc) != null);
    try testing.expect(std.mem.indexOf(u8, plain, "autoload -Uz pj") != null);
}

test "the instruction line names the real rc file for each shell" {
    for (completion_shells) |entry| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const arena = sandbox.arena.allocator();

        const result = try runSandbox(&sandbox, &.{ "completion", entry.token });
        defer result.deinit(testing.allocator);
        try expectSucceeded(result);

        const expected = try std.fmt.allocPrint(arena, "Saved it in {s}. Restart your {s} or reload your {s}.\n", .{
            try completionScriptPath(arena, &sandbox.home, entry.kind),
            entry.token,
            jumper.rcName(entry.kind),
        });
        try testing.expect(std.mem.endsWith(u8, result.stdout, expected));
    }
}

test "completion creates only the expected files inside the temp tree" {
    for (completion_shells) |entry| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const arena = sandbox.arena.allocator();

        try expectTree(arena, sandbox.home.root, &.{});

        const result = try runSandbox(&sandbox, &.{ "completion", entry.token });
        defer result.deinit(testing.allocator);
        try expectSucceeded(result);

        const expected: []const []const u8 = switch (entry.kind) {
            .zsh => &.{
                "data",
                "data/zsh",
                "data/zsh/site-functions",
                "data/zsh/site-functions/_pj",
                "data/zsh/site-functions/_portalctl",
                "data/zsh/site-functions/pj",
            },
            .bash => &.{
                "data",
                "data/bash-completion",
                "data/bash-completion/completions",
                "data/bash-completion/completions/pj",
                "data/bash-completion/completions/portalctl",
            },
            .fish => &.{
                "config",
                "config/fish",
                "config/fish/completions",
                "config/fish/completions/pj.fish",
                "config/fish/completions/portalctl.fish",
                "config/fish/functions",
                "config/fish/functions/pj.fish",
            },
        };
        try expectTree(arena, sandbox.home.root, expected);
    }
}

test "a fresh home directory is created recursively and abbreviated to a tilde" {
    for (completion_shells) |entry| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const arena = sandbox.arena.allocator();

        var env: std.process.Environ.Map = .init(testing.allocator);
        defer env.deinit();
        try env.put("HOME", sandbox.home.env.get("HOME").?);

        const result = try run(testing.allocator, testing.io, .{ .argv = &.{ "completion", entry.token }, .env = &env });
        defer result.deinit(testing.allocator);
        try expectSucceeded(result);

        const relative_script = switch (entry.kind) {
            .zsh => ".local/share/zsh/site-functions/_portalctl",
            .bash => ".local/share/bash-completion/completions/portalctl",
            .fish => ".config/fish/completions/portalctl.fish",
        };
        const expected = try std.fmt.allocPrint(arena, "Saved it in ~/{s}. Restart your {s} or reload your {s}.\n", .{
            relative_script,
            entry.token,
            jumper.rcName(entry.kind),
        });
        try testing.expect(std.mem.endsWith(u8, result.stdout, expected));

        const expected_tree: []const []const u8 = switch (entry.kind) {
            .zsh => &.{
                "home",
                "home/.local",
                "home/.local/share",
                "home/.local/share/zsh",
                "home/.local/share/zsh/site-functions",
                "home/.local/share/zsh/site-functions/_pj",
                "home/.local/share/zsh/site-functions/_portalctl",
                "home/.local/share/zsh/site-functions/pj",
            },
            .bash => &.{
                "home",
                "home/.local",
                "home/.local/share",
                "home/.local/share/bash-completion",
                "home/.local/share/bash-completion/completions",
                "home/.local/share/bash-completion/completions/pj",
                "home/.local/share/bash-completion/completions/portalctl",
            },
            .fish => &.{
                "home",
                "home/.config",
                "home/.config/fish",
                "home/.config/fish/completions",
                "home/.config/fish/completions/pj.fish",
                "home/.config/fish/completions/portalctl.fish",
                "home/.config/fish/functions",
                "home/.config/fish/functions/pj.fish",
            },
        };
        try expectTree(arena, sandbox.home.root, expected_tree);
    }
}

test "completion reports an unresolvable installation directory" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();

    const result = try run(testing.allocator, testing.io, .{ .argv = &.{ "completion", "zsh" }, .env = &env });
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(u8, 1), result.code);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expectEqualStrings("portalctl: " ++ command_completion.home_unresolved ++ "\n", result.stderr);
}
