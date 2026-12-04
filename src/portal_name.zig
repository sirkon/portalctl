const std = @import("std");
const dap = @import("dap");

pub const empty_message = "portal name must not be empty";
pub const shape_message = "portal name must have only alphanumeric characters with optional _ and - signs in the middle";

pub const PortalName = struct {
    value: []const u8,

    pub fn decode(allocator: std.mem.Allocator, token: []const u8) dap.DecodeError!PortalName {
        return .{ .value = try allocator.dupe(u8, token) };
    }

    pub fn encode(self: *PortalName, allocator: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        return try allocator.dupe(u8, self.value);
    }

    pub fn deinit(self: *PortalName, allocator: std.mem.Allocator) void {
        allocator.free(self.value);
    }
};

pub fn portalNameValidation(allocator: std.mem.Allocator, name: PortalName) std.mem.Allocator.Error!?dap.String {
    if (name.value.len == 0) return try allocator.dupe(u8, empty_message);
    if (!matchesGoName(name.value)) return try allocator.dupe(u8, shape_message);
    return null;
}

fn matchesGoName(token: []const u8) bool {
    if (token.len < 2) return false;
    if (!isAlnum(token[0])) return false;
    if (!isAlnum(token[token.len - 1])) return false;
    for (token[1 .. token.len - 1]) |byte| {
        if (!isAlnum(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

fn isAlnum(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte);
}

const testing = std.testing;

fn expectAccepted(token: []const u8) !void {
    const rejection = try portalNameValidation(testing.allocator, .{ .value = token });
    defer if (rejection) |text| testing.allocator.free(text);
    try testing.expect(rejection == null);
}

fn expectRejected(token: []const u8, message: []const u8) !void {
    const rejection = try portalNameValidation(testing.allocator, .{ .value = token });
    defer if (rejection) |text| testing.allocator.free(text);
    try testing.expect(rejection != null);
    try testing.expectEqualStrings(message, rejection.?);
}

test "valid names are accepted" {
    for ([_][]const u8{ "ab", "a-b", "a_b", "a1", "mine", "cmd-tools", "3rd" }) |token| {
        try expectAccepted(token);
    }
}

test "an empty name is rejected with the empty sentence" {
    try expectRejected("", empty_message);
}

test "names outside the Go regex are rejected with the shape sentence" {
    for ([_][]const u8{ "a", "-ab", "ab-", "a b", "a/b", "a.b", "_ab" }) |token| {
        try expectRejected(token, shape_message);
    }
}

test "decode accepts any token and encode round-trips it" {
    var name = try PortalName.decode(testing.allocator, "a b");
    defer name.deinit(testing.allocator);
    try testing.expectEqualStrings("a b", name.value);

    const spelling = try name.encode(testing.allocator);
    defer testing.allocator.free(spelling);
    try testing.expectEqualStrings("a b", spelling);
}

test "decode accepts an empty token that validation rejects" {
    var name = try PortalName.decode(testing.allocator, "");
    defer name.deinit(testing.allocator);
    try testing.expectEqualStrings("", name.value);
}
