const std = @import("std");

pub const Shell = enum { zsh, bash, fish };

pub const Roots = struct {
    home: ?[]const u8,
    data: ?[]const u8,
    config: ?[]const u8,
};

pub const Paths = struct {
    script: []const u8,
    function: ?[]const u8,
    completion: []const u8,
};

pub const PathError = error{HomeUnresolved} || std.mem.Allocator.Error;

pub const red = "\x1b[0;31m";
pub const green = "\x1b[0;32m";
pub const reset = "\x1b[0m";

pub const zsh_rc = "# Put this into your ~/.zshrc";
pub const bash_rc = "# Put this into your ~/.bashrc";

pub const zsh_function =
    \\<j>() {
    \\    cd "`portalctl show $1`"
    \\}
;

pub const zsh_completion =
    \\#compdef <j>
    \\compdef _<j> <j>
    \\
    \\_<j>() {
    \\    if [ ${#words[@]} -ge 3 ]; then
++ "\n\t" ++
    \\    return
    \\    fi
    \\    local -a _values
    \\    tocomp=${words[2]}
    \\    _values=("${(@f)$(portalctl prefix $tocomp)}")
    \\    compadd -a _values
    \\}
    \\
;

pub const bash_completion =
    \\complete_portal() {
    \\    COMPREPLY=($(compgen -W "`portalctl prefix $2`"))
    \\}
    \\complete -F complete_portal <j>
;

pub const fish_function =
    \\function <j>
    \\    cd "(portalctl show $argv[1])"
    \\end
;

pub const fish_completion =
    \\complete -c <j> -f -a "(portalctl prefix (commandline -ct) 2>/dev/null)"
;

pub const zsh_rc_snippet =
    \\autoload -Uz <j>
;

pub fn roots(arena: std.mem.Allocator, environ: std.process.Environ) std.mem.Allocator.Error!Roots {
    const home = try nonEmptyEnv(arena, environ, "HOME");
    return .{
        .home = home,
        .data = try xdgRoot(arena, environ, "XDG_DATA_HOME", home, ".local/share"),
        .config = try xdgRoot(arena, environ, "XDG_CONFIG_HOME", home, ".config"),
    };
}

fn xdgRoot(
    arena: std.mem.Allocator,
    environ: std.process.Environ,
    key: []const u8,
    home: ?[]const u8,
    fallback: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    if (try nonEmptyEnv(arena, environ, key)) |dir| {
        if (std.fs.path.isAbsolute(dir)) return dir;
    }
    const base = home orelse return null;
    return try std.fs.path.join(arena, &.{ base, fallback });
}

fn nonEmptyEnv(
    arena: std.mem.Allocator,
    environ: std.process.Environ,
    key: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    const value = std.process.Environ.getPosix(environ, key) orelse return null;
    if (value.len == 0) return null;
    return try arena.dupe(u8, value);
}

pub fn paths(arena: std.mem.Allocator, roots_value: Roots, shell: Shell, name: []const u8) PathError!Paths {
    return switch (shell) {
        .zsh => blk: {
            const dir = try std.fs.path.join(arena, &.{
                roots_value.data orelse return error.HomeUnresolved,
                "zsh",
                "site-functions",
            });
            break :blk .{
                .script = try std.fs.path.join(arena, &.{ dir, "_portalctl" }),
                .function = try std.fs.path.join(arena, &.{ dir, name }),
                .completion = try std.fs.path.join(arena, &.{ dir, try prefixed(arena, "_", name) }),
            };
        },
        .bash => blk: {
            const dir = try std.fs.path.join(arena, &.{
                roots_value.data orelse return error.HomeUnresolved,
                "bash-completion",
                "completions",
            });
            break :blk .{
                .script = try std.fs.path.join(arena, &.{ dir, "portalctl" }),
                .function = null,
                .completion = try std.fs.path.join(arena, &.{ dir, name }),
            };
        },
        .fish => blk: {
            const config = roots_value.config orelse return error.HomeUnresolved;
            break :blk .{
                .script = try std.fs.path.join(arena, &.{ config, "fish", "completions", "portalctl.fish" }),
                .function = try std.fs.path.join(arena, &.{ config, "fish", "functions", try prefixed(arena, name, ".fish") }),
                .completion = try std.fs.path.join(arena, &.{ config, "fish", "completions", try prefixed(arena, name, ".fish") }),
            };
        },
    };
}

fn prefixed(arena: std.mem.Allocator, prefix: []const u8, name: []const u8) std.mem.Allocator.Error![]const u8 {
    return try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, name });
}

fn substitute(arena: std.mem.Allocator, template: []const u8, name: []const u8) std.mem.Allocator.Error![]const u8 {
    return try std.mem.replaceOwned(u8, arena, template, "<j>", name);
}

pub fn functionBody(arena: std.mem.Allocator, shell: Shell, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
    return switch (shell) {
        .zsh => try substitute(arena, zsh_function, name),
        .bash => null,
        .fish => try substitute(arena, fish_function, name),
    };
}

pub fn completionBody(arena: std.mem.Allocator, shell: Shell, name: []const u8) std.mem.Allocator.Error![]const u8 {
    return try substitute(arena, switch (shell) {
        .zsh => zsh_completion,
        .bash => bash_completion,
        .fish => fish_completion,
    }, name);
}

pub fn rcName(shell: Shell) []const u8 {
    return switch (shell) {
        .zsh => "~/.zshrc",
        .bash => "~/.bashrc",
        .fish => "~/.config/fish/config.fish",
    };
}

pub fn rcBlock(
    arena: std.mem.Allocator,
    shell: Shell,
    name: []const u8,
    colored: bool,
) std.mem.Allocator.Error!?[]const u8 {
    const comment = switch (shell) {
        .zsh => zsh_rc,
        .bash => bash_rc,
        .fish => return null,
    };
    const snippet = switch (shell) {
        .zsh => try substitute(arena, zsh_rc_snippet, name),
        .bash => try completionBody(arena, .bash, name),
        .fish => unreachable,
    };
    if (colored) {
        return try std.fmt.allocPrint(arena, "\n{s}{s}{s}\n{s}\n{s}\n", .{ red, comment, green, snippet, reset });
    }
    return try std.fmt.allocPrint(arena, "\n{s}\n{s}\n\n", .{ comment, snippet });
}

pub fn writeAll(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse ".";
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, parent, .{});
    dir.close(io);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

pub fn abbreviateHome(arena: std.mem.Allocator, home: ?[]const u8, path: []const u8) std.mem.Allocator.Error![]const u8 {
    const base = home orelse return path;
    if (base.len == 0 or !std.mem.startsWith(u8, path, base)) return path;
    const rest = path[base.len..];
    if (rest.len != 0 and rest[0] != '/') return path;
    return try std.fmt.allocPrint(arena, "~{s}", .{rest});
}

const testing = std.testing;

fn fixtureEnviron(arena: std.mem.Allocator, pairs: []const [2][]const u8) !std.process.Environ {
    var map: std.process.Environ.Map = .init(arena);
    for (pairs) |pair| try map.put(pair[0], pair[1]);
    return .{ .block = try map.createPosixBlock(arena, .{}) };
}

test "an absolute XDG root wins and a relative one falls back to home" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const absolute = try roots(arena, try fixtureEnviron(arena, &.{
        .{ "HOME", "/home/u" },
        .{ "XDG_DATA_HOME", "/xdg/data" },
        .{ "XDG_CONFIG_HOME", "/xdg/config" },
    }));
    try testing.expectEqualStrings("/home/u", absolute.home.?);
    try testing.expectEqualStrings("/xdg/data", absolute.data.?);
    try testing.expectEqualStrings("/xdg/config", absolute.config.?);

    const relative = try roots(arena, try fixtureEnviron(arena, &.{
        .{ "HOME", "/home/u" },
        .{ "XDG_DATA_HOME", "relative/data" },
        .{ "XDG_CONFIG_HOME", "relative/config" },
    }));
    try testing.expectEqualStrings("/home/u/.local/share", relative.data.?);
    try testing.expectEqualStrings("/home/u/.config", relative.config.?);
}

test "without HOME only absolute XDG roots remain usable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bare = try roots(arena, try fixtureEnviron(arena, &.{}));
    try testing.expect(bare.home == null);
    try testing.expect(bare.data == null);
    try testing.expect(bare.config == null);

    const xdg = try roots(arena, try fixtureEnviron(arena, &.{.{ "XDG_DATA_HOME", "/xdg/data" }}));
    try testing.expectEqualStrings("/xdg/data", xdg.data.?);
    try testing.expect(xdg.config == null);
}

test "every install path matches the table in the design" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const roots_value: Roots = .{ .home = "/home/u", .data = "/data", .config = "/config" };

    const zsh = try paths(arena, roots_value, .zsh, "pj");
    try testing.expectEqualStrings("/data/zsh/site-functions/_portalctl", zsh.script);
    try testing.expectEqualStrings("/data/zsh/site-functions/pj", zsh.function.?);
    try testing.expectEqualStrings("/data/zsh/site-functions/_pj", zsh.completion);

    const bash = try paths(arena, roots_value, .bash, "pj");
    try testing.expectEqualStrings("/data/bash-completion/completions/portalctl", bash.script);
    try testing.expect(bash.function == null);
    try testing.expectEqualStrings("/data/bash-completion/completions/pj", bash.completion);

    const fish = try paths(arena, roots_value, .fish, "pj");
    try testing.expectEqualStrings("/config/fish/completions/portalctl.fish", fish.script);
    try testing.expectEqualStrings("/config/fish/functions/pj.fish", fish.function.?);
    try testing.expectEqualStrings("/config/fish/completions/pj.fish", fish.completion);

    try testing.expectError(error.HomeUnresolved, paths(arena, .{ .home = null, .data = null, .config = null }, .zsh, "pj"));
    try testing.expectError(error.HomeUnresolved, paths(arena, .{ .home = null, .data = "/data", .config = null }, .fish, "pj"));
}

test "template bodies are the exact bytes from the design" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "pj() {\n    cd \"`portalctl show $1`\"\n}",
        (try functionBody(arena, .zsh, "pj")).?,
    );
    try testing.expectEqualStrings(
        "#compdef pj\ncompdef _pj pj\n\n_pj() {\n    if [ ${#words[@]} -ge 3 ]; then\n\t    return\n" ++
            "    fi\n    local -a _values\n    tocomp=${words[2]}\n" ++
            "    _values=(\"${(@f)$(portalctl prefix $tocomp)}\")\n    compadd -a _values\n}\n",
        try completionBody(arena, .zsh, "pj"),
    );
    try testing.expectEqualStrings(
        "complete_portal() {\n    COMPREPLY=($(compgen -W \"`portalctl prefix $2`\"))\n}\ncomplete -F complete_portal pj",
        try completionBody(arena, .bash, "pj"),
    );
    try testing.expect((try functionBody(arena, .bash, "pj")) == null);
    try testing.expectEqualStrings(
        "function pj\n    cd \"(portalctl show $argv[1])\"\nend",
        (try functionBody(arena, .fish, "pj")).?,
    );
    try testing.expectEqualStrings(
        "complete -c pj -f -a \"(portalctl prefix (commandline -ct) 2>/dev/null)\"",
        try completionBody(arena, .fish, "pj"),
    );
}

test "the rc block is plain without colour and escape-delimited with it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "\n" ++ zsh_rc ++ "\nautoload -Uz pj\n\n",
        (try rcBlock(arena, .zsh, "pj", false)).?,
    );
    try testing.expectEqualStrings(
        "\n" ++ red ++ zsh_rc ++ green ++ "\nautoload -Uz pj\n" ++ reset ++ "\n",
        (try rcBlock(arena, .zsh, "pj", true)).?,
    );

    const bash_snippet = try completionBody(arena, .bash, "pj");
    const bash_block = try std.fmt.allocPrint(arena, "\n{s}\n{s}\n\n", .{ bash_rc, bash_snippet });
    try testing.expectEqualStrings(bash_block, (try rcBlock(arena, .bash, "pj", false)).?);

    try testing.expect((try rcBlock(arena, .fish, "pj", false)) == null);
    try testing.expect((try rcBlock(arena, .fish, "pj", true)) == null);
}

test "home abbreviations only rewrite a path prefix" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("~/.local/share/x", try abbreviateHome(arena, "/home/u", "/home/u/.local/share/x"));
    try testing.expectEqualStrings("/other/.local/share/x", try abbreviateHome(arena, "/home/u", "/other/.local/share/x"));
    try testing.expectEqualStrings("/home/ufo/x", try abbreviateHome(arena, "/home/u", "/home/ufo/x"));
    try testing.expectEqualStrings("~", try abbreviateHome(arena, "/home/u", "/home/u"));
    try testing.expectEqualStrings("/x", try abbreviateHome(arena, null, "/x"));
}
