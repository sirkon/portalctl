const std = @import("std");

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
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, build_options.portalctl_exe);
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

test "every pending command reports NotImplemented and exits 1" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    const cases = [_][]const []const u8{
        &.{ "here", "ab" },
        &.{ "delete", "ab" },
        &.{ "show", "ab" },
        &.{"list"},
        &.{"prefix"},
        &.{"log-compact"},
        &.{"version"},
        &.{ "completion", "zsh" },
    };
    for (cases) |argv| {
        const result = try runSandbox(&sandbox, argv);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(u8, 1), result.code);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expectEqualStrings("portalctl: NotImplemented\n", result.stderr);
    }
}
