const std = @import("std");

pub fn useColor(io: std.Io, no_color: bool) bool {
    if (no_color) return false;
    return std.Io.File.stdout().supportsAnsiEscapeCodes(io) catch false;
}

const testing = std.testing;

test "NO_COLOR disables colour unconditionally" {
    try testing.expect(!useColor(testing.io, true));
}

test "without NO_COLOR colour follows the terminal check" {
    const terminal = std.Io.File.stdout().supportsAnsiEscapeCodes(testing.io) catch false;
    try testing.expectEqual(terminal, useColor(testing.io, false));
}
