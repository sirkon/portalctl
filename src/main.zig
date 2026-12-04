const std = @import("std");
const dap = @import("dap");

const build_options = @import("build_options");
const portal_name = @import("portal_name.zig");

const PortalName = portal_name.PortalName;

const def = .{
    .here = dap.Command(.{ .help = "Add current directory to portals under the given name." }, .{
        .name = dap.Argument(PortalName){
            .validation = portal_name.portalNameValidation,
            .help = "Portal name.",
        },
    }),
    .delete = dap.Command(.{ .help = "Remove portal with the given name." }, .{
        .name = dap.Argument(PortalName){
            .validation = portal_name.portalNameValidation,
            .help = "Portal name to delete.",
        },
    }),
    .show = dap.Command(.{ .help = "Show path of the given portal." }, .{
        .name = dap.Argument(dap.String){ .help = "Portal name." },
    }),
    .list = dap.Command(.{ .help = "List portals." }, .{
        .prefix = dap.Argument(dap.String){
            .default = dap.defaultValue(dap.String, ""),
            .help = "Prefix filter.",
        },
    }),
    .prefix = dap.Command(.{ .help = "List all portals with the given prefix." }, .{
        .prefix = dap.Argument(dap.String){
            .default = dap.defaultValue(dap.String, ""),
            .help = "Portal name prefix.",
        },
    }),
    .log_compact = dap.Command(.{ .name = "log-compact", .help = "Compact existing op log." }, .{}),
    .version = dap.Command(.{ .help = "Show version and exit." }, .{}),
    .completion = dap.Command(.{ .help = "Generate completion function." }, .{
        .shell = dap.Argument(dap.Completion.ShellType){},
        .jumper = dap.Flag(dap.String){
            .short = "j",
            .default = dap.defaultValue(dap.String, "pj"),
            .validation = jumperValidation,
            .help = "Jumper function name to cd into portals.",
        },
    }),
};

pub const CLI = dap.generate(dap.App{
    .name = "portalctl",
    .help = "Record directories as named portals.",
}, def);

pub const Failure = error{Failed};

pub fn jumperValidation(allocator: std.mem.Allocator, name: dap.String) std.mem.Allocator.Error!?dap.String {
    if (!isJumperName(name)) return try allocator.dupe(u8, "jumper must be an identifier");
    return null;
}

fn isJumperName(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!std.ascii.isAlphabetic(first) and first != '_') return false;
    for (name[1..]) |byte| {
        if (byte >= 0x80) continue;
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    if (argv.len == 1) {
        printHelp(arena, init.io);
        std.process.exit(1);
    }

    var diag: dap.Diag = .{};
    defer diag.deinit(arena);

    var cli = try CLI.parse(arena, init, null, argv[1..], &diag);
    defer CLI.deinit(&cli, arena);

    dispatch(arena, init, cli) catch |err| exitOnError(init.io, err);
}

fn dispatch(arena: std.mem.Allocator, init: std.process.Init, cli: CLI.View) anyerror!void {
    const command = CLI.command(cli) orelse {
        printHelp(arena, init.io);
        std.process.exit(1);
    };

    switch (command) {
        .here,
        .delete,
        .show,
        .list,
        .prefix,
        .log_compact,
        .version,
        .completion,
        => return error.NotImplemented,
    }
}

fn printHelp(arena: std.mem.Allocator, io: std.Io) void {
    const text = CLI.helpText(arena) catch return;
    var buffer: [0x1000]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buffer);
    const stdout = &writer.interface;
    stdout.print("{s}\n", .{text}) catch return;
    stdout.flush() catch return;
}

pub fn fail(arena: std.mem.Allocator, io: std.Io, comptime fmt: []const u8, args: anytype) (Failure || std.mem.Allocator.Error)!void {
    const message = try std.fmt.allocPrint(arena, fmt, args);
    report(io, "portalctl: {s}\n", .{message}) catch return error.Failed;
}

pub fn failContext(arena: std.mem.Allocator, io: std.Io, context: []const u8, err: anyerror) (Failure || std.mem.Allocator.Error)!void {
    return fail(arena, io, "{s}: {s}", .{ context, @errorName(err) });
}

fn report(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [0x1000]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buffer);
    const stderr = &writer.interface;
    try stderr.print(fmt, args);
    try stderr.flush();
}

fn exitOnError(io: std.Io, err: anyerror) noreturn {
    if (err != error.Failed) report(io, "portalctl: {s}\n", .{@errorName(err)}) catch {};
    std.process.exit(1);
}

test "build wiring: version is present" {
    try std.testing.expect(build_options.version.len > 0);
}

test "build wiring: version matches the package manifest" {
    try std.testing.expectEqualStrings("0.0.1", build_options.version);
}

fn expectJumperAccepted(name: []const u8) !void {
    const rejection = try jumperValidation(std.testing.allocator, name);
    defer if (rejection) |text| std.testing.allocator.free(text);
    try std.testing.expect(rejection == null);
}

fn expectJumperRejected(name: []const u8) !void {
    const rejection = try jumperValidation(std.testing.allocator, name);
    defer if (rejection) |text| std.testing.allocator.free(text);
    try std.testing.expect(rejection != null);
    try std.testing.expectEqualStrings("jumper must be an identifier", rejection.?);
}

test "jumper names that are identifiers are accepted" {
    for ([_][]const u8{ "pj", "_x", "p1", "p\xc3\xa9", "P" }) |name| {
        try expectJumperAccepted(name);
    }
}

test "jumper names that are not identifiers are rejected" {
    for ([_][]const u8{ "", "1x", "x-y", "x/y", "x y", "\xc3\xa9x" }) |name| {
        try expectJumperRejected(name);
    }
}

test {
    _ = @import("portal_name.zig");
    _ = @import("cache.zig");
    _ = @import("portallog.zig");
    _ = @import("process_test.zig");
}
