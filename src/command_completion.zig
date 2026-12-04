const std = @import("std");

const dap = @import("dap");

const color = @import("color.zig");
const jumper = @import("jumper.zig");
const main = @import("main.zig");

const View = std.meta.Child(@FieldType(main.CLI.View, "_completion"));

pub const home_unresolved = "cannot resolve installation directory: $HOME is not set";

pub fn run(arena: std.mem.Allocator, init: std.process.Init, view: View) anyerror!void {
    const environ = init.minimal.environ;

    const shell: dap.Completion.Shell = switch (view.shell.view) {
        .bash => .bash,
        .zsh => .zsh,
        .fish => .fish,
    };
    const shell_kind: jumper.Shell = switch (shell) {
        .bash => .bash,
        .zsh => .zsh,
        .fish => .fish,
    };
    const shell_name: []const u8 = shellName(shell_kind);

    const roots = try jumper.roots(arena, environ);
    const paths = jumper.paths(arena, roots, shell_kind, view.jumper) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.HomeUnresolved => {
            try main.fail(arena, init.io, "{s}", .{home_unresolved});
            return error.Failed;
        },
    };

    var completion = main.CLI.completion(arena, "portalctl", shell, &main.CLI.default_locale);
    const script = try completion.text();
    try completion.install(init.io, environ);

    if (try jumper.functionBody(arena, shell_kind, view.jumper)) |body| {
        try jumper.writeAll(init.io, paths.function.?, body);
    }
    try jumper.writeAll(init.io, paths.completion, try jumper.completionBody(arena, shell_kind, view.jumper));

    const block = try jumper.rcBlock(arena, shell_kind, view.jumper, color.useColor(init.io, view.__no_color));
    const saved = try jumper.abbreviateHome(arena, roots.home, paths.script);

    var buffer: [0x1000]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    const stdout = &writer.interface;
    try stdout.writeAll("generated script:\n");
    try stdout.writeAll(script);
    if (block) |bytes| try stdout.writeAll(bytes);
    try stdout.print(
        "Saved it in {s}. Restart your {s} or reload your {s}.\n",
        .{ saved, shell_name, jumper.rcName(shell_kind) },
    );
    try stdout.flush();
}

fn shellName(shell: jumper.Shell) []const u8 {
    return switch (shell) {
        .bash => "bash",
        .zsh => "zsh",
        .fish => "fish",
    };
}
