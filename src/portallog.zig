const std = @import("std");

const cache = @import("cache.zig");

const max_record_len: usize = 64 << 20;

const append_permissions: std.posix.mode_t = 0o644;

pub const Op = union(enum) {
    add: struct { name: []const u8, path: []const u8 },
    delete: struct { name: []const u8 },
};

pub const Context = enum {
    open_op_log,
    truncate_op_log,
    compact_op_log,

    pub fn text(self: Context) []const u8 {
        return switch (self) {
            .open_op_log => "open op log",
            .truncate_op_log => "truncate op log",
            .compact_op_log => "compact op log",
        };
    }
};

pub const Failure = struct {
    context: Context,
    err: anyerror,
};

pub const LogError = error{OpLogFailed} || std.mem.Allocator.Error;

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

pub const PortalSet = struct {
    portals: std.StringHashMapUnmanaged([]const u8) = .empty,
    ops: []const Op = &.{},

    pub fn get(self: PortalSet, name: []const u8) ?[]const u8 {
        return self.portals.get(name);
    }

    pub fn count(self: PortalSet) usize {
        return self.portals.count();
    }

    pub fn names(self: PortalSet, arena: std.mem.Allocator) ![][]const u8 {
        const sorted = try arena.alloc([]const u8, self.portals.count());
        var keys = self.portals.keyIterator();
        for (sorted) |*slot| {
            const key = keys.next() orelse unreachable;
            slot.* = key.*;
        }
        std.mem.sort([]const u8, sorted, {}, lessThanName);
        return sorted;
    }

    pub fn apply(self: *PortalSet, arena: std.mem.Allocator, op: Op) !void {
        switch (op) {
            .add => |add| try self.portals.put(arena, add.name, add.path),
            .delete => |delete| _ = self.portals.remove(delete.name),
        }
    }
};

fn lessThanName(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

pub fn readAll(
    arena: std.mem.Allocator,
    io: std.Io,
    cfg: cache.Cache,
    warn: ?*std.Io.Writer,
    failure: *Failure,
) LogError![]const Op {
    const file = std.Io.Dir.cwd().openFile(io, cfg.log_path, .{ .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => {
            failure.* = .{ .context = .open_op_log, .err = err };
            return error.OpLogFailed;
        },
    };
    defer file.close(io);

    var data: std.ArrayList(u8) = .empty;
    var damaged = false;
    var file_reader = file.reader(io, &.{});
    file_reader.interface.appendRemaining(arena, &data, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => unreachable,
        error.ReadFailed => damaged = true,
    };

    var ops: std.ArrayList(Op) = .empty;
    var offset: usize = 0;
    while (offset < data.items.len) {
        const decoded = decodeRecord(arena, data.items[offset..]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => {
                damaged = true;
                break;
            },
        };
        try ops.append(arena, decoded.op);
        offset += decoded.consumed;
    }

    if (damaged) {
        try truncateTo(io, cfg.log_path, offset, failure);
        if (warn) |writer| writer.print("portalctl: warning: truncating malformed op log at offset {d}\n", .{offset}) catch {};
    }

    return ops.items;
}

pub fn load(
    arena: std.mem.Allocator,
    io: std.Io,
    cfg: cache.Cache,
    warn: ?*std.Io.Writer,
    failure: *Failure,
) LogError!PortalSet {
    const ops = try readAll(arena, io, cfg, warn, failure);
    var set: PortalSet = .{ .ops = ops };
    for (ops) |op| try set.apply(arena, op);
    return set;
}

pub fn append(arena: std.mem.Allocator, io: std.Io, cfg: cache.Cache, op: Op) !void {
    const record = try encodeRecord(arena, op);
    const fd = try std.posix.openat(std.posix.AT.FDCWD, cfg.log_path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, append_permissions);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    try file.writeStreamingAll(io, record);
}

pub fn compact(
    arena: std.mem.Allocator,
    io: std.Io,
    cfg: cache.Cache,
    warn: ?*std.Io.Writer,
    failure: *Failure,
) LogError!void {
    const set = try load(arena, io, cfg, warn, failure);
    try rewrite(arena, io, cfg, set, failure);
}

fn rewrite(
    arena: std.mem.Allocator,
    io: std.Io,
    cfg: cache.Cache,
    set: PortalSet,
    failure: *Failure,
) LogError!void {
    const sorted = try set.names(arena);
    const tmp_path = try std.fs.path.join(arena, &.{ cfg.dir, ".tmp" });

    const file = std.Io.Dir.cwd().createFile(io, tmp_path, .{}) catch |err| {
        failure.* = .{ .context = .compact_op_log, .err = err };
        return error.OpLogFailed;
    };
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    {
        defer file.close(io);
        for (sorted) |name| {
            const record = try encodeRecord(arena, .{ .add = .{ .name = name, .path = set.get(name).? } });
            file.writeStreamingAll(io, record) catch |err| {
                failure.* = .{ .context = .compact_op_log, .err = err };
                return error.OpLogFailed;
            };
        }
    }

    std.Io.Dir.renameAbsolute(tmp_path, cfg.log_path, io) catch |err| {
        failure.* = .{ .context = .compact_op_log, .err = err };
        return error.OpLogFailed;
    };
}

fn truncateTo(io: std.Io, log_path: []const u8, len: usize, failure: *Failure) LogError!void {
    const file = std.Io.Dir.cwd().openFile(io, log_path, .{ .mode = .write_only }) catch |err| {
        failure.* = .{ .context = .truncate_op_log, .err = err };
        return error.OpLogFailed;
    };
    defer file.close(io);
    file.setLength(io, len) catch |err| {
        failure.* = .{ .context = .truncate_op_log, .err = err };
        return error.OpLogFailed;
    };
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

const testing = std.testing;

fn tempCache(arena: std.mem.Allocator, tmp: *testing.TmpDir) !cache.Cache {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const dir = try std.fs.path.join(arena, &.{ buffer[0..len], "portalctl" });
    return .{ .dir = dir, .log_path = try std.fs.path.join(arena, &.{ dir, "portalctl.bin" }) };
}

fn writeLog(cfg: cache.Cache, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = cfg.log_path, .data = bytes });
}

fn readLog(arena: std.mem.Allocator, cfg: cache.Cache) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, cfg.log_path, arena, .unlimited);
}

fn logSize(cfg: cache.Cache) !u64 {
    const stat = try std.Io.Dir.cwd().statFile(testing.io, cfg.log_path, .{});
    return stat.size;
}

fn exists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(testing.io, path, .{}) catch return false;
    return true;
}

fn tmpPath(arena: std.mem.Allocator, cfg: cache.Cache) ![]const u8 {
    return std.fs.path.join(arena, &.{ cfg.dir, ".tmp" });
}

const proj_add = Op{ .add = .{ .name = "proj", .path = "/home/u/p" } };

test "a missing log is an empty log and is not created" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 0), ops.len);
    try testing.expectEqualStrings("", warn.buffered());
    try testing.expect(!exists(cfg.log_path));
}

test "an empty log yields nothing and is not truncated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);
    try writeLog(cfg, "");

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 0), ops.len);
    try testing.expectEqualStrings("", warn.buffered());
    try testing.expectEqual(@as(u64, 0), try logSize(cfg));
}

test "a truncated tail is repaired to the last good record" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    const good = try encodeRecord(arena, proj_add);
    const damaged = try std.mem.concat(arena, u8, &.{ good, &[_]u8{ 0x05, 0x02, 0x00 } });
    try writeLog(cfg, damaged);

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 1), ops.len);
    try testing.expectEqualStrings("proj", ops[0].add.name);
    try testing.expectEqualStrings("/home/u/p", ops[0].add.path);
    try testing.expectEqualStrings("portalctl: warning: truncating malformed op log at offset 20\n", warn.buffered());
    try testing.expectEqual(@as(u64, good.len), try logSize(cfg));
}

test "garbage as the first record truncates the log to nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);
    try writeLog(cfg, &[_]u8{ 0xff, 0xff });

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 0), ops.len);
    try testing.expectEqualStrings("portalctl: warning: truncating malformed op log at offset 0\n", warn.buffered());
    try testing.expectEqual(@as(u64, 0), try logSize(cfg));
}

test "an unknown operation code in the middle is repaired" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    const good = try encodeRecord(arena, proj_add);
    const later = try encodeRecord(arena, .{ .add = .{ .name = "other", .path = "/home/u/o" } });
    const damaged = try std.mem.concat(arena, u8, &.{ good, &[_]u8{ 0x05, 0x03, 0x00, 0x00, 0x00 }, later });
    try writeLog(cfg, damaged);

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 1), ops.len);
    try testing.expectEqualStrings("proj", ops[0].add.name);
    try testing.expectEqualStrings("portalctl: warning: truncating malformed op log at offset 20\n", warn.buffered());
    try testing.expectEqual(@as(u64, good.len), try logSize(cfg));
}

test "a declared length above the cap is repaired without allocating" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    const good = try encodeRecord(arena, proj_add);
    const damaged = try std.mem.concat(arena, u8, &.{ good, &[_]u8{ 0x81, 0x80, 0x80, 0x20 } });
    try writeLog(cfg, damaged);

    const oversized = [_]u8{ 0x81, 0x80, 0x80, 0x20 };
    try testing.expectError(error.Malformed, decodeRecord(testing.failing_allocator, &oversized));

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 1), ops.len);
    try testing.expectEqualStrings("portalctl: warning: truncating malformed op log at offset 20\n", warn.buffered());
    try testing.expectEqual(@as(u64, good.len), try logSize(cfg));
}

test "a non-minimal length prefix keeps the following record readable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    const prefix = [_]u8{ 0x86, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 'a' };
    const good = try encodeRecord(arena, proj_add);
    const bytes = try std.mem.concat(arena, u8, &.{ &prefix, good });
    try writeLog(cfg, bytes);

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 2), ops.len);
    try testing.expectEqualStrings("a", ops[0].delete.name);
    try testing.expectEqualStrings("proj", ops[1].add.name);
    try testing.expectEqualStrings("", warn.buffered());
    try testing.expectEqual(@as(u64, bytes.len), try logSize(cfg));
}

test "a directory in place of the log is an error without truncation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);

    const dir = try std.Io.Dir.cwd().createDirPathOpen(testing.io, cfg.log_path, .{});
    dir.close(testing.io);

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    try testing.expectError(error.OpLogFailed, readAll(arena, testing.io, cfg, &warn, &failure));
    try testing.expectEqual(Context.open_op_log, failure.context);
    try testing.expectEqual(@as(anyerror, error.IsDir), failure.err);
    try testing.expectEqualStrings("", warn.buffered());

    const stat = try std.Io.Dir.cwd().statFile(testing.io, cfg.log_path, .{});
    try testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
}

test "an unreadable log is an error without truncation" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    const good = try encodeRecord(arena, proj_add);
    try writeLog(cfg, good);
    {
        const file = try std.Io.Dir.cwd().openFile(testing.io, cfg.log_path, .{});
        defer file.close(testing.io);
        try file.setPermissions(testing.io, .fromMode(0o000));
    }

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    try testing.expectError(error.OpLogFailed, readAll(arena, testing.io, cfg, &warn, &failure));
    try testing.expectEqual(Context.open_op_log, failure.context);
    try testing.expectEqual(@as(anyerror, error.AccessDenied), failure.err);
    try testing.expectEqualStrings("", warn.buffered());
    try testing.expectEqual(@as(u64, good.len), try logSize(cfg));
}

test "append then read returns the same operations" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    try append(arena, testing.io, cfg, proj_add);
    try append(arena, testing.io, cfg, .{ .delete = .{ .name = "proj" } });
    try testing.expectEqual(@as(u64, 30), try logSize(cfg));

    var warn_buffer: [256]u8 = undefined;
    var warn = std.Io.Writer.fixed(&warn_buffer);
    var failure: Failure = undefined;
    const ops = try readAll(arena, testing.io, cfg, &warn, &failure);
    try testing.expectEqual(@as(usize, 2), ops.len);
    try testing.expectEqualStrings("proj", ops[0].add.name);
    try testing.expectEqualStrings("/home/u/p", ops[0].add.path);
    try testing.expectEqualStrings("proj", ops[1].delete.name);
    try testing.expectEqualStrings("", warn.buffered());
}

test "load applies records in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    try append(arena, testing.io, cfg, .{ .add = .{ .name = "a", .path = "/one" } });
    try append(arena, testing.io, cfg, .{ .add = .{ .name = "b", .path = "/two" } });
    try append(arena, testing.io, cfg, .{ .add = .{ .name = "a", .path = "/three" } });
    try append(arena, testing.io, cfg, .{ .delete = .{ .name = "b" } });

    var failure: Failure = undefined;
    const set = try load(arena, testing.io, cfg, null, &failure);
    try testing.expectEqual(@as(usize, 4), set.ops.len);
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expectEqualStrings("/three", set.get("a").?);
    try testing.expect(set.get("b") == null);
}

test "compaction rewrites the log sorted and is idempotent" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    try append(arena, testing.io, cfg, .{ .add = .{ .name = "b", .path = "/p/b" } });
    try append(arena, testing.io, cfg, .{ .add = .{ .name = "a", .path = "/p/a" } });
    try append(arena, testing.io, cfg, .{ .delete = .{ .name = "b" } });
    try append(arena, testing.io, cfg, .{ .add = .{ .name = "c", .path = "/p/c" } });
    try append(arena, testing.io, cfg, .{ .add = .{ .name = "b", .path = "/p/b2" } });

    var failure: Failure = undefined;
    try compact(arena, testing.io, cfg, null, &failure);

    const expected = try std.mem.concat(arena, u8, &.{
        try encodeRecord(arena, .{ .add = .{ .name = "a", .path = "/p/a" } }),
        try encodeRecord(arena, .{ .add = .{ .name = "b", .path = "/p/b2" } }),
        try encodeRecord(arena, .{ .add = .{ .name = "c", .path = "/p/c" } }),
    });
    const first = try readLog(arena, cfg);
    try testing.expectEqualSlices(u8, expected, first);
    try testing.expect(!exists(try tmpPath(arena, cfg)));

    try compact(arena, testing.io, cfg, null, &failure);
    const second = try readLog(arena, cfg);
    try testing.expectEqualSlices(u8, first, second);
    try testing.expect(!exists(try tmpPath(arena, cfg)));
}

test "a failed rename removes the temporary file and keeps the log" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try tempCache(arena, &tmp);
    try cache.ensure(testing.io, cfg);

    const original = try encodeRecord(arena, proj_add);
    try writeLog(cfg, original);

    var failure: Failure = undefined;
    const set = try load(arena, testing.io, cfg, null, &failure);
    try testing.expectEqual(@as(usize, 1), set.count());

    const broken: cache.Cache = .{
        .dir = cfg.dir,
        .log_path = try std.fs.path.join(arena, &.{ cfg.dir, "missing", "portalctl.bin" }),
    };
    try testing.expectError(error.OpLogFailed, rewrite(arena, testing.io, broken, set, &failure));
    try testing.expectEqual(Context.compact_op_log, failure.context);
    try testing.expectEqual(@as(anyerror, error.FileNotFound), failure.err);

    try testing.expect(!exists(try tmpPath(arena, cfg)));
    const kept = try readLog(arena, cfg);
    try testing.expectEqualSlices(u8, original, kept);
}
