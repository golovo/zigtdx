//! 0x06B9 服务器文件读取 / 0x02C5 板块文件元数据.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const reg = @import("registry.zig");
const unit = @import("../unit.zig");
const frame = @import("../frame.zig");

pub const FILE_PATH_FIELD_SIZE: usize = 300;
pub const DEFAULT_FILE_CHUNK_SIZE: u32 = 30_000;
pub const MAX_FILE_CHUNK_SIZE: u32 = 60_000;
pub const BLOCK_META_FILENAME_SIZE: usize = 40;
pub const BLOCK_META_PAYLOAD_SIZE: usize = 38;

pub const FileContentChunk = struct {
    chunk_len: u32,
    content: []const u8,
    trailing_payload: []const u8,
    raw_payload: []const u8,
    pub fn deinit(self: *FileContentChunk, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_payload);
    }
    pub fn isLast(self: FileContentChunk, requested_size: u32) bool {
        return self.chunk_len < requested_size;
    }
};

fn normalizePath(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > FILE_PATH_FIELD_SIZE) return error.InvalidArgument;
    for (trimmed) |c| {
        if (c == 0 or c >= 0x80) return error.InvalidArgument;
    }
    const result = try allocator.dupe(u8, trimmed);
    for (result) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return result;
}

pub fn fileContentFrame(allocator: std.mem.Allocator, msg_id: u32, path: []const u8, offset: u32, size: u32) ProtocolError!frame.RequestFrame {
    if (size == 0 or size > MAX_FILE_CHUNK_SIZE) return error.InvalidArgument;
    const normalized = try normalizePath(allocator, path);
    defer allocator.free(normalized);
    var data: [8 + FILE_PATH_FIELD_SIZE]u8 = undefined;
    @memset(&data, 0);
    std.mem.writeInt(u32, data[0..4], offset, .little);
    std.mem.writeInt(u32, data[4..8], size, .little);
    @memcpy(data[8 .. 8 + normalized.len], normalized);
    return frame.RequestFrame.owned(allocator, msg_id, reg.file_content, &data);
}

pub fn parseFileContent(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!FileContentChunk {
    if (payload.len < 4) return error.InvalidData;
    const chunk_len = try unit.littleU32(payload[0..4]);
    const expected: usize = std.math.add(usize, 4, chunk_len) catch return error.InvalidData;
    if (payload.len < expected) return error.InvalidData;
    const raw_payload = try allocator.dupe(u8, payload);
    return .{
        .chunk_len = chunk_len,
        .content = raw_payload[4..expected],
        .trailing_payload = raw_payload[expected..],
        .raw_payload = raw_payload,
    };
}

pub fn blockMetaFrame(allocator: std.mem.Allocator, msg_id: u32, filename: []const u8) ProtocolError!frame.RequestFrame {
    const trimmed = std.mem.trim(u8, filename, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > BLOCK_META_FILENAME_SIZE) return error.InvalidArgument;
    for (trimmed) |c| if (c == 0 or c >= 0x80) return error.InvalidArgument;
    var data: [BLOCK_META_FILENAME_SIZE]u8 = undefined;
    @memset(&data, 0);
    @memcpy(data[0..trimmed.len], trimmed);
    return frame.RequestFrame.owned(allocator, msg_id, reg.block_meta, &data);
}

pub const BlockMeta = struct { size: u32, md5: []const u8 };

pub fn parseBlockMeta(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!BlockMeta {
    if (payload.len < BLOCK_META_PAYLOAD_SIZE) return error.InvalidData;
    const size = try unit.littleU32(payload[0..4]);
    const hash = payload[5 .. 5 + 32];
    const end = std.mem.indexOfScalar(u8, hash, 0) orelse hash.len;
    return .{ .size = size, .md5 = try allocator.dupe(u8, std.mem.trim(u8, hash[0..end], " \t\r\n")) };
}

test "file content request layout" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var f = try fileContentFrame(std.testing.allocator, 11, " T0002\\hq_cache.dat ", 30_000, 12_000);
    defer f.deinit(std.testing.allocator);
    try f.encode(std.testing.allocator, &out);
    const data = out.items[12..];
    try std.testing.expectEqual(@as(usize, 308), data.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x30, 0x75, 0, 0, 0xe0, 0x2e, 0, 0 }, data[0..8]);
    try std.testing.expectEqualStrings("T0002/hq_cache.dat", data[8..26]);
}

test "file content and block meta parsers" {
    const a = std.testing.allocator;
    const chunk = [_]u8{ 6, 0, 0, 0, 'a', 'b', 'c', '1', '2', '3', 0xaa, 0xbb };
    var parsed = try parseFileContent(a, &chunk);
    defer parsed.deinit(a);
    try std.testing.expectEqualSlices(u8, "abc123", parsed.content);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xaa, 0xbb }, parsed.trailing_payload);
    try std.testing.expect(parsed.isLast(30_000));
    // content / trailing_payload must point into the owned raw_payload copy.
    const raw_start = @intFromPtr(parsed.raw_payload.ptr);
    const raw_end = raw_start + parsed.raw_payload.len;
    try std.testing.expect(@intFromPtr(parsed.content.ptr) >= raw_start);
    try std.testing.expect(@intFromPtr(parsed.content.ptr) + parsed.content.len <= raw_end);
    try std.testing.expect(@intFromPtr(parsed.trailing_payload.ptr) >= raw_start);
    try std.testing.expect(@intFromPtr(parsed.trailing_payload.ptr) + parsed.trailing_payload.len <= raw_end);

    try std.testing.expectError(error.InvalidData, parseFileContent(a, &[_]u8{ 0xff, 0xff, 0xff, 0xff, 'x' }));

    var meta_payload: [BLOCK_META_PAYLOAD_SIZE]u8 = undefined;
    @memset(&meta_payload, 0);
    std.mem.writeInt(u32, meta_payload[0..4], 12_345, .little);
    @memcpy(meta_payload[5..37], "0123456789abcdef0123456789abcdef");
    const meta = try parseBlockMeta(a, &meta_payload);
    defer a.free(meta.md5);
    try std.testing.expectEqual(@as(u32, 12_345), meta.size);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", meta.md5);
}
