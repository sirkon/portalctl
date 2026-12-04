const std = @import("std");

const build_options = @import("build_options");
const main = @import("main.zig");

const View = std.meta.Child(@FieldType(main.CLI.View, "_version"));

pub const message = "portalctl version {s}\n";

pub fn run(init: std.process.Init, view: View) anyerror!void {
    _ = view;

    var buffer: [0x1000]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const stdout = &writer.interface;
    try stdout.print(message, .{build_options.version});
    try stdout.flush();
}
