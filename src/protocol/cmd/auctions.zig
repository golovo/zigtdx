//! 0x056A 集合竞价明细.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const DEFAULT_SELECTOR: u32 = 3;
pub const DEFAULT_START: u32 = 0;
pub const DEFAULT_LIMIT: u32 = 500;
pub const RECORD_SIZE: usize = 16;

pub const AuctionPoint = struct {
    index: u16,
    minute_of_day_raw: u16,
    second_raw: u8,
    time_label: [8]u8,
    time_seconds: u32,
    price: f32,
    price_milli: i64,
    matched_volume: u32,
    unmatched_signed_raw: i32,
    unmatched_volume: u32,
    unmatched_direction: i8,
};

pub const AuctionSeries = struct {
    points: []AuctionPoint,
    raw_payload: []const u8,
    pub fn deinit(self: *AuctionSeries, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        allocator.free(self.raw_payload);
    }
};

pub fn frameRequest(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, trading_date: ?unit.DateParts, selector: u32, start: u32, limit: u32) ProtocolError!frame.RequestFrame {
    var data: [28]u8 = undefined;
    @memset(&data, 0);
    data[0] = code.market.id();
    @memcpy(data[2..8], &code.number);
    if (trading_date) |date| std.mem.writeInt(u32, data[8..12], try date.yyyymmdd(), .little);
    std.mem.writeInt(u32, data[12..16], selector, .little);
    std.mem.writeInt(u32, data[20..24], start, .little);
    std.mem.writeInt(u32, data[24..28], limit, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.auction_series, &data);
}

pub fn parse(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!AuctionSeries {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (payload.len != 2 + count * RECORD_SIZE) return error.InvalidData;
    var points: std.ArrayList(AuctionPoint) = .empty;
    errdefer {
        points.deinit(allocator);
    }
    var offset: usize = 2;
    for (0..count) |i| {
        const record = payload[offset .. offset + RECORD_SIZE];
        offset += RECORD_SIZE;
        const minute = try unit.littleU16(record[0..2]);
        if (minute >= 24 * 60) return error.InvalidData;
        const price = try unit.littleF32(record[2..6]);
        const matched = try unit.littleU32(record[6..10]);
        const unmatched_signed: i32 = @bitCast(try unit.littleU32(record[10..14]));
        const second = record[15];
        if (second >= 60) return error.InvalidData;
        var label_buf: [8]u8 = undefined;
        const label = unit.minuteOfDayLabel(minute, second, &label_buf);
        var time_label: [8]u8 = undefined;
        @memcpy(&time_label, label);
        try points.append(allocator, .{
            .index = @intCast(i),
            .minute_of_day_raw = minute,
            .second_raw = second,
            .time_label = time_label,
            .time_seconds = @as(u32, minute) * 60 + second,
            .price = price,
            .price_milli = try unit.pythonRoundToI64(@as(f64, price) * 1000.0),
            .matched_volume = matched,
            .unmatched_signed_raw = unmatched_signed,
            .unmatched_volume = @intCast(if (unmatched_signed < 0) -@as(i64, unmatched_signed) else unmatched_signed),
            .unmatched_direction = if (unmatched_signed >= 0) 1 else -1,
        });
    }
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_points = try points.toOwnedSlice(allocator);
    return .{ .points = owned_points, .raw_payload = raw_payload };
}

test "auction request default wire layout" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var f = try frameRequest(std.testing.allocator, 1, try unit.NormalizedCode.parse("sz000988"), null, DEFAULT_SELECTOR, 0, 500);
    defer f.deinit(std.testing.allocator);
    try f.encode(std.testing.allocator, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        0, 0, '0', '0', '0', '9', '8', '8', 0,    0,    0, 0, 3, 0, 0, 0,
        0, 0, 0,   0,   0,   0,   0,   0,   0xf4, 0x01, 0, 0,
    }, out.items[12..]);
}

test "auction parse frozen record" {
    const payload = [_]u8{ 1, 0, 0x2b, 0x02, 0xb8, 0x1e, 0x22, 0x43, 0x08, 0x0a, 0x00, 0x00, 0x81, 0x09, 0x00, 0x00, 0x00, 0x00 };
    var series = try parse(std.testing.allocator, &payload);
    defer series.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("09:15:00", series.points[0].time_label[0..8]);
    try std.testing.expectEqual(@as(u32, 2568), series.points[0].matched_volume);
    try std.testing.expectEqual(@as(i32, 2433), series.points[0].unmatched_signed_raw);
}

test "auction parse rejects out-of-range time and handles signed extremes" {
    const a = std.testing.allocator;
    var payload: [18]u8 = undefined;
    @memset(&payload, 0);
    payload[0] = 1;
    // minute == 1440 is rejected
    std.mem.writeInt(u16, payload[2..4], 24 * 60, .little);
    try std.testing.expectError(error.InvalidData, parse(a, &payload));

    // second == 60 is rejected
    std.mem.writeInt(u16, payload[2..4], 9 * 60 + 15, .little);
    payload[17] = 60;
    try std.testing.expectError(error.InvalidData, parse(a, &payload));

    // minInt(i32) unmatched magnitude must convert to u32 without panic.
    payload[17] = 59;
    std.mem.writeInt(u32, payload[12..16], @bitCast(@as(i32, std.math.minInt(i32))), .little);
    var series = try parse(a, &payload);
    defer series.deinit(a);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), series.points[0].unmatched_volume);
    try std.testing.expectEqual(@as(i8, -1), series.points[0].unmatched_direction);
    try std.testing.expectEqualStrings("09:15:59", series.points[0].time_label[0..8]);
}
