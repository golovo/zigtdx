//! 0x0004 心跳 / 0x000D 握手.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const Error = @import("../error.zig").Error;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const HANDSHAKE_PAYLOAD_MIN_SIZE: usize = 189;

pub const HandshakeAck = struct {
    server_datetime: ?unit.DateTimeParts = null,
    session_minutes_1: [8][5]u8 = undefined,
    session_minutes_2: [8][5]u8 = undefined,
    server_date_1: ?unit.DateParts = null,
    server_date_2: ?unit.DateParts = null,
    server_name: []const u8 = "",
    product_tag: []const u8 = "",
    raw_payload: []const u8 = "",
};

pub const HeartbeatAck = struct {
    server_date_raw: u32 = 0,
    server_date: ?unit.DateParts = null,
    raw_payload: []const u8 = "",
};

pub fn heartbeatFrame(allocator: std.mem.Allocator, msg_id: u32) ProtocolError!frame.RequestFrame {
    return frame.RequestFrame.owned(allocator, msg_id, reg.heartbeat, &.{});
}

pub fn handshakeFrame(allocator: std.mem.Allocator, msg_id: u32) ProtocolError!frame.RequestFrame {
    return frame.RequestFrame.owned(allocator, msg_id, reg.handshake, &[_]u8{1});
}

pub fn parseHandshake(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!HandshakeAck {
    if (payload.len < HANDSHAKE_PAYLOAD_MIN_SIZE) return error.InvalidData;
    var result = HandshakeAck{};
    const year = try unit.littleU16(payload[1..3]);
    const date = unit.DateParts.new(year, payload[4], payload[3]) catch null;
    if (date) |d| {
        result.server_datetime = .{
            .date = d,
            .hour = payload[6],
            .minute = payload[5],
            .second = payload[8],
        };
    }
    for (0..8) |i| {
        const minute = try unit.littleU16(payload[9 + i * 2 .. 11 + i * 2]);
        result.session_minutes_1[i] = minuteLabel(minute);
        const minute2 = try unit.littleU16(payload[25 + i * 2 .. 27 + i * 2]);
        result.session_minutes_2[i] = minuteLabel(minute2);
    }
    const date1_raw = try unit.littleU32(payload[42..46]);
    const date2_raw = try unit.littleU32(payload[50..54]);
    result.server_date_1 = unit.DateParts.fromYyyymmdd(date1_raw);
    result.server_date_2 = unit.DateParts.fromYyyymmdd(date2_raw);

    const server_name = try decodeGbkField(allocator, payload[68..152]);
    errdefer allocator.free(server_name);
    const product_tag = try decodeGbkField(allocator, payload[160..189]);
    errdefer allocator.free(product_tag);
    const raw_payload = try allocator.dupe(u8, payload);
    return .{
        .server_datetime = result.server_datetime,
        .session_minutes_1 = result.session_minutes_1,
        .session_minutes_2 = result.session_minutes_2,
        .server_date_1 = result.server_date_1,
        .server_date_2 = result.server_date_2,
        .server_name = server_name,
        .product_tag = product_tag,
        .raw_payload = raw_payload,
    };
}

pub fn parseHeartbeat(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!HeartbeatAck {
    if (payload.len < 10) return error.InvalidData;
    const raw = try unit.littleU32(payload[6..10]);
    return .{
        .server_date_raw = raw,
        .server_date = unit.DateParts.fromYyyymmdd(raw),
        .raw_payload = try allocator.dupe(u8, payload),
    };
}

fn minuteLabel(minute: u16) [5]u8 {
    var buf: [5]u8 = undefined;
    const h = minute / 60;
    const m = minute % 60;
    buf[0] = '0' + @as(u8, @intCast(h / 10));
    buf[1] = '0' + @as(u8, @intCast(h % 10));
    buf[2] = ':';
    buf[3] = '0' + @as(u8, @intCast(m / 10));
    buf[4] = '0' + @as(u8, @intCast(m % 10));
    return buf;
}

/// GBK fixed-width field: decode bytes before the first NUL.
pub fn decodeGbkField(allocator: std.mem.Allocator, data: []const u8) ProtocolError![]u8 {
    return unit.decodeGbkField(allocator, data);
}

test "handshake/heartbeat request frames match frozen bytes" {
    var h: std.ArrayList(u8) = .empty;
    defer h.deinit(std.testing.allocator);
    var hf = try heartbeatFrame(std.testing.allocator, 2);
    defer hf.deinit(std.testing.allocator);
    try hf.encode(std.testing.allocator, &h);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0c, 2, 0, 0, 0, 1, 2, 0, 2, 0, 4, 0 }, h.items);
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(std.testing.allocator);
    var sf = try handshakeFrame(std.testing.allocator, 1);
    defer sf.deinit(std.testing.allocator);
    try sf.encode(std.testing.allocator, &s);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0c, 1, 0, 0, 0, 1, 3, 0, 3, 0, 0x0d, 0, 1 }, s.items);
}

fn parseHandshakeAndFree(allocator: std.mem.Allocator, payload: []const u8) !void {
    const ack = try parseHandshake(allocator, payload);
    allocator.free(ack.server_name);
    allocator.free(ack.product_tag);
    allocator.free(ack.raw_payload);
}

test "handshake parse frees all fields on success and allocation failure" {
    var payload: [HANDSHAKE_PAYLOAD_MIN_SIZE]u8 = undefined;
    @memset(&payload, 0);
    std.mem.writeInt(u16, payload[1..3], 2026, .little);
    payload[3] = 19; // day
    payload[4] = 5; // month
    payload[5] = 30; // minute
    payload[6] = 9; // hour
    payload[8] = 15; // second
    @memcpy(payload[68..72], "test");
    @memcpy(payload[160..163], "vip");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseHandshakeAndFree, .{&payload});

    const ack = try parseHandshake(std.testing.allocator, &payload);
    defer {
        std.testing.allocator.free(ack.server_name);
        std.testing.allocator.free(ack.product_tag);
        std.testing.allocator.free(ack.raw_payload);
    }
    try std.testing.expectEqualStrings("test", ack.server_name);
    try std.testing.expectEqualStrings("vip", ack.product_tag);
    try std.testing.expectEqual(@as(i32, 2026), ack.server_datetime.?.date.year);
    try std.testing.expectEqual(@as(u8, 9), ack.server_datetime.?.hour);
}

test "heartbeat parses server date" {
    const ack = try parseHeartbeat(std.testing.allocator, &[_]u8{ 0, 0, 0, 0, 0, 0, 0xa8, 0x26, 0x35, 0x01 });
    defer std.testing.allocator.free(ack.raw_payload);
    try std.testing.expectEqual(@as(u32, 20_260_520), ack.server_date_raw);
    try std.testing.expect(ack.server_date != null);
}
