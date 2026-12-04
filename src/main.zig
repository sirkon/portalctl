const std = @import("std");

const build_options = @import("build_options");

pub fn main(init: std.process.Init) !void {
    _ = init;
}

test "build wiring: version is present" {
    try std.testing.expect(build_options.version.len > 0);
}

test "build wiring: version matches the package manifest" {
    try std.testing.expectEqualStrings("0.0.1", build_options.version);
}

test {
    _ = @import("cache.zig");
    _ = @import("portallog.zig");
}
