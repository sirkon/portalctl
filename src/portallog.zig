const std = @import("std");

const max_record_len: usize = 64 << 20;

pub const Op = union(enum) {
    add: struct { name: []const u8, path: []const u8 },
    delete: struct { name: []const u8 },
};

pub const DecodeError = error{ Malformed, OutOfMemory };

pub const DecodedRecord = struct {
    op: Op,
    consumed: usize,
};

pub fn encodeRecord(allocator: std.mem.Allocator, op: Op) std.mem.Allocator.Error![]u8 {
    const payload_len = payloadLen(op);
    const record = try allocator.alloc(u8, uvarintLen(payload_len) + payload_len);
    errdefer allocator.free(record);
    var index = writeUvarint(record, payload_len);
    switch (op) {
        .add => |add| {
            index += writeCode(record[index..], 1);
            index += writeString(record[index..], add.name);
            index += writeString(record[index..], add.path);
        },
        .delete => |delete| {
            index += writeCode(record[index..], 2);
            index += writeString(record[index..], delete.name);
        },
    }
    std.debug.assert(index == record.len);
    return record;
}

pub fn decodeRecord(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!DecodedRecord {
    const prefix = try readUvarint(bytes);
    if (prefix.value > max_record_len) return error.Malformed;
    const payload_len: usize = @intCast(prefix.value);
    if (payload_len > bytes.len - prefix.consumed) return error.Malformed;
    const payload = bytes[prefix.consumed..][0..payload_len];
    const op = try decodePayload(allocator, payload);
    return .{ .op = op, .consumed = prefix.consumed + payload_len };
}

pub fn decodePayload(allocator: std.mem.Allocator, payload: []const u8) DecodeError!Op {
    if (payload.len < 4) return error.Malformed;
    const code = std.mem.readInt(u32, payload[0..4], .little);
    var cursor = Cursor{ .bytes = payload[4..] };
    switch (code) {
        1 => {
            const name = try cursor.string(allocator);
            errdefer allocator.free(name);
            const path = try cursor.string(allocator);
            errdefer allocator.free(path);
            try cursor.finish();
            return .{ .add = .{ .name = name, .path = path } };
        },
        2 => {
            const name = try cursor.string(allocator);
            errdefer allocator.free(name);
            try cursor.finish();
            return .{ .delete = .{ .name = name } };
        },
        else => return error.Malformed,
    }
}

pub fn freeOp(allocator: std.mem.Allocator, op: Op) void {
    switch (op) {
        .add => |add| {
            allocator.free(add.name);
            allocator.free(add.path);
        },
        .delete => |delete| allocator.free(delete.name),
    }
}

const Cursor = struct {
    bytes: []const u8,

    fn string(self: *Cursor, allocator: std.mem.Allocator) DecodeError![]u8 {
        const prefix = try readUvarint(self.bytes);
        const len: usize = @intCast(prefix.value);
        if (len > self.bytes.len - prefix.consumed) return error.Malformed;
        const out = try allocator.dupe(u8, self.bytes[prefix.consumed..][0..len]);
        self.bytes = self.bytes[prefix.consumed + len ..];
        return out;
    }

    fn finish(self: *Cursor) DecodeError!void {
        if (self.bytes.len != 0) return error.Malformed;
    }
};

const DecodedUvarint = struct {
    value: u64,
    consumed: usize,
};

fn readUvarint(bytes: []const u8) DecodeError!DecodedUvarint {
    var value: u64 = 0;
    var shift: u7 = 0;
    for (bytes, 0..) |byte, index| {
        if (index >= 10) return error.Malformed;
        const chunk: u64 = byte & 0x7f;
        if (index == 9 and chunk > 1) return error.Malformed;
        value |= chunk << @intCast(shift);
        if (byte & 0x80 == 0) return .{ .value = value, .consumed = index + 1 };
        shift += 7;
    }
    return error.Malformed;
}

fn writeUvarint(buffer: []u8, value: usize) usize {
    var rest: u64 = value;
    var index: usize = 0;
    while (rest >= 0x80) : (index += 1) {
        buffer[index] = @truncate(rest | 0x80);
        rest >>= 7;
    }
    buffer[index] = @intCast(rest);
    return index + 1;
}

fn uvarintLen(value: usize) usize {
    var rest: u64 = value;
    var len: usize = 1;
    while (rest >= 0x80) : (len += 1) rest >>= 7;
    return len;
}

fn payloadLen(op: Op) usize {
    return switch (op) {
        .add => |add| 4 + uvarintLen(add.name.len) + add.name.len + uvarintLen(add.path.len) + add.path.len,
        .delete => |delete| 4 + uvarintLen(delete.name.len) + delete.name.len,
    };
}

fn writeCode(buffer: []u8, code: u32) usize {
    std.mem.writeInt(u32, buffer[0..4], code, .little);
    return 4;
}

fn writeString(buffer: []u8, value: []const u8) usize {
    const prefix_len = writeUvarint(buffer, value.len);
    @memcpy(buffer[prefix_len..][0..value.len], value);
    return prefix_len + value.len;
}

test "add and delete records match the design hex" {
    const add_record = [_]u8{
        0x13, 0x01, 0x00, 0x00, 0x00, 0x04, 0x70, 0x72,
        0x6f, 0x6a, 0x09, 0x2f, 0x68, 0x6f, 0x6d, 0x65,
        0x2f, 0x75, 0x2f, 0x70,
    };
    const encoded_add = try encodeRecord(std.testing.allocator, .{ .add = .{ .name = "proj", .path = "/home/u/p" } });
    defer std.testing.allocator.free(encoded_add);
    try std.testing.expectEqualSlices(u8, &add_record, encoded_add);
    try std.testing.expectEqual(@as(usize, 20), encoded_add.len);
    try std.testing.expectEqual(@as(usize, 19), encoded_add.len - 1);

    const delete_record = [_]u8{
        0x09, 0x02, 0x00, 0x00, 0x00, 0x04, 0x70, 0x72, 0x6f, 0x6a,
    };
    const encoded_delete = try encodeRecord(std.testing.allocator, .{ .delete = .{ .name = "proj" } });
    defer std.testing.allocator.free(encoded_delete);
    try std.testing.expectEqualSlices(u8, &delete_record, encoded_delete);
    try std.testing.expectEqual(@as(usize, 10), encoded_delete.len);
    try std.testing.expectEqual(@as(usize, 9), encoded_delete.len - 1);

    const decoded_add = try decodeRecord(std.testing.allocator, &add_record);
    defer freeOp(std.testing.allocator, decoded_add.op);
    try std.testing.expectEqual(@as(usize, 20), decoded_add.consumed);
    try std.testing.expectEqualStrings("proj", decoded_add.op.add.name);
    try std.testing.expectEqualStrings("/home/u/p", decoded_add.op.add.path);

    const decoded_delete = try decodeRecord(std.testing.allocator, &delete_record);
    defer freeOp(std.testing.allocator, decoded_delete.op);
    try std.testing.expectEqual(@as(usize, 10), decoded_delete.consumed);
    try std.testing.expectEqualStrings("proj", decoded_delete.op.delete.name);

    const payload_add = try decodePayload(std.testing.allocator, add_record[1..]);
    defer freeOp(std.testing.allocator, payload_add);
    try std.testing.expectEqualStrings("proj", payload_add.add.name);
    try std.testing.expectEqualStrings("/home/u/p", payload_add.add.path);

    const payload_delete = try decodePayload(std.testing.allocator, delete_record[1..]);
    defer freeOp(std.testing.allocator, payload_delete);
    try std.testing.expectEqualStrings("proj", payload_delete.delete.name);
}

test "utf-8 names and paths round-trip" {
    const name = "проект-☂";
    const path = "/home/u/проекты/☂";
    const record = try encodeRecord(std.testing.allocator, .{ .add = .{ .name = name, .path = path } });
    defer std.testing.allocator.free(record);

    const decoded = try decodeRecord(std.testing.allocator, record);
    defer freeOp(std.testing.allocator, decoded.op);
    try std.testing.expectEqual(record.len, decoded.consumed);
    try std.testing.expectEqualStrings(name, decoded.op.add.name);
    try std.testing.expectEqualStrings(path, decoded.op.add.path);
}

test "names of length 127 and 128 cross the uvarint boundary" {
    const name_127: [127]u8 = @splat('a');
    const name_128: [128]u8 = @splat('b');
    const names = [_][]const u8{ &name_127, &name_128 };
    const record_lens = [_]usize{ 134, 136 };
    for (names, record_lens) |name, record_len| {
        const record = try encodeRecord(std.testing.allocator, .{ .delete = .{ .name = name } });
        defer std.testing.allocator.free(record);
        try std.testing.expectEqual(record_len, record.len);

        const decoded = try decodeRecord(std.testing.allocator, record);
        defer freeOp(std.testing.allocator, decoded.op);
        try std.testing.expectEqual(record.len, decoded.consumed);
        try std.testing.expectEqualStrings(name, decoded.op.delete.name);
    }
    try std.testing.expectEqual(@as(usize, 1), uvarintLen(127));
    try std.testing.expectEqual(@as(usize, 2), uvarintLen(128));
}

test "empty name and empty path are accepted" {
    const add_record = [_]u8{ 0x06, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 };
    const encoded_add = try encodeRecord(std.testing.allocator, .{ .add = .{ .name = "", .path = "" } });
    defer std.testing.allocator.free(encoded_add);
    try std.testing.expectEqualSlices(u8, &add_record, encoded_add);

    const decoded_add = try decodeRecord(std.testing.allocator, &add_record);
    defer freeOp(std.testing.allocator, decoded_add.op);
    try std.testing.expectEqual(@as(usize, add_record.len), decoded_add.consumed);
    try std.testing.expectEqualStrings("", decoded_add.op.add.name);
    try std.testing.expectEqualStrings("", decoded_add.op.add.path);

    const delete_record = [_]u8{ 0x05, 0x02, 0x00, 0x00, 0x00, 0x00 };
    const encoded_delete = try encodeRecord(std.testing.allocator, .{ .delete = .{ .name = "" } });
    defer std.testing.allocator.free(encoded_delete);
    try std.testing.expectEqualSlices(u8, &delete_record, encoded_delete);

    const decoded_delete = try decodeRecord(std.testing.allocator, &delete_record);
    defer freeOp(std.testing.allocator, decoded_delete.op);
    try std.testing.expectEqual(@as(usize, delete_record.len), decoded_delete.consumed);
    try std.testing.expectEqualStrings("", decoded_delete.op.delete.name);
}

test "malformed records are rejected" {
    const rejected = [_][]const u8{
        &[_]u8{ 0x03, 0x01, 0x00, 0x00 },
        &[_]u8{ 0x04, 0x00, 0x00, 0x00, 0x00 },
        &[_]u8{ 0x04, 0x03, 0x00, 0x00, 0x00 },
        &[_]u8{ 0x07, 0x02, 0x00, 0x00, 0x00, 0x01, 'a', 0xff },
        &[_]u8{ 0x05, 0x01, 0x00, 0x00, 0x00, 0x80 },
        &[_]u8{ 0x07, 0x02, 0x00, 0x00, 0x00, 0x05, 'a' },
        &[_]u8{ 0x0a, 0x02, 0x00, 0x00, 0x00, 0x00 },
        &[_]u8{0x00},
        &[_]u8{ 0x81, 0x80, 0x80, 0x20 },
    };
    for (rejected) |bytes| {
        try std.testing.expectError(error.Malformed, decodeRecord(std.testing.allocator, bytes));
    }
    try std.testing.expectError(error.Malformed, decodeRecord(std.testing.allocator, &[_]u8{}));
}

test "non-minimal length prefix decodes with the true consumed size" {
    const bytes = [_]u8{ 0x86, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 'a' };
    const decoded = try decodeRecord(std.testing.allocator, &bytes);
    defer freeOp(std.testing.allocator, decoded.op);
    try std.testing.expectEqual(@as(usize, bytes.len), decoded.consumed);
    try std.testing.expectEqualStrings("a", decoded.op.delete.name);

    const trailing = bytes ++ [_]u8{0xff};
    const first = try decodeRecord(std.testing.allocator, &trailing);
    defer freeOp(std.testing.allocator, first.op);
    try std.testing.expectEqual(@as(usize, bytes.len), first.consumed);
    try std.testing.expectError(error.Malformed, decodeRecord(std.testing.allocator, trailing[first.consumed..]));
}
