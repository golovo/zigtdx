//! 0x0FC5 当日成交明细 / 0x0FC6 历史成交明细.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const DEFAULT_TRADE_PAGE_SIZE: u16 = 1800;
pub const MAX_TRADE_PAGE_SIZE: u16 = 1800;

pub const TradeSide = enum { buy, sell, neutral, status };
pub const EventKind = enum { trade, opening_match, auction_snapshot };

pub const TradeTick = struct {
    index: u16,
    absolute_index: u32,
    time_minutes: u16,
    time_label: [5]u8,
    price: f64,
    price_milli: i64,
    volume: i64,
    order_count: i64,
    status_raw: i64,
    side: TradeSide,
    event_kind: EventKind,
};

pub const TradePage = struct {
    ticks: []TradeTick,
    raw_payload: []const u8,
    pub fn deinit(self: *TradePage, allocator: std.mem.Allocator) void {
        allocator.free(self.ticks);
        allocator.free(self.raw_payload);
    }
};

pub fn todayFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, start: u16, count: u16) ProtocolError!frame.RequestFrame {
    if (count == 0 or count > MAX_TRADE_PAGE_SIZE) return error.InvalidArgument;
    var data: [12]u8 = undefined;
    data[0] = code.market.id();
    data[1] = 0;
    @memcpy(data[2..8], &code.number);
    std.mem.writeInt(u16, data[8..10], start, .little);
    std.mem.writeInt(u16, data[10..12], count, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.today_ticks, &data);
}

pub fn historicalFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, date: unit.DateParts, start: u16, count: u16) ProtocolError!frame.RequestFrame {
    if (count == 0 or count > MAX_TRADE_PAGE_SIZE) return error.InvalidArgument;
    var data: [16]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], try date.yyyymmdd(), .little);
    std.mem.writeInt(u16, data[4..6], code.market.id(), .little);
    @memcpy(data[6..12], &code.number);
    std.mem.writeInt(u16, data[12..14], start, .little);
    std.mem.writeInt(u16, data[14..16], count, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.historical_ticks, &data);
}

pub fn parseToday(allocator: std.mem.Allocator, payload: []const u8, code: unit.NormalizedCode, start: u16) ProtocolError!TradePage {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    return parseRecords(allocator, payload, 2, count, start, code);
}

pub fn parseHistorical(allocator: std.mem.Allocator, payload: []const u8, code: unit.NormalizedCode, date: unit.DateParts, start: u16) ProtocolError!TradePage {
    _ = date;
    if (payload.len < 6) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    return parseRecords(allocator, payload, 6, count, start, code);
}

fn parseRecords(allocator: std.mem.Allocator, payload: []const u8, offset_start: usize, count: usize, start: u16, code: unit.NormalizedCode) ProtocolError!TradePage {
    if (count > (payload.len - offset_start) / 7) return error.InvalidData;
    var ticks: std.ArrayList(TradeTick) = .empty;
    errdefer {
        ticks.deinit(allocator);
    }
    var offset = offset_start;
    var acc: i64 = 0;
    const is_bond = code.isConvertibleBond();
    const price_scale: f64 = if (is_bond) 1000.0 else 100.0;
    for (0..count) |i| {
        if (offset + 2 > payload.len) return error.UnexpectedEof;
        const time_minutes = try unit.littleU16(payload[offset .. offset + 2]);
        if (time_minutes >= 24 * 60) return error.InvalidData;
        offset += 2;
        const price_delta = try unit.consumePrice(payload, offset);
        offset = price_delta.next;
        const volume = try unit.consumeVarint(payload, offset);
        offset = volume.next;
        const order_count = try unit.consumeVarint(payload, offset);
        offset = order_count.next;
        const status = try unit.consumeVarint(payload, offset);
        offset = status.next;
        const tail = try unit.consumeVarint(payload, offset);
        offset = tail.next;
        acc = std.math.add(i64, acc, price_delta.value) catch return error.InvalidData;
        const price: f64 = @as(f64, @floatFromInt(acc)) / price_scale;
        const price_milli = if (is_bond) acc else try unit.pythonRoundToI64(price * 1000.0);
        const event_kind: EventKind = if (status.value == 8) .auction_snapshot else if (time_minutes == 9 * 60 + 25) .opening_match else .trade;
        const side: TradeSide = switch (status.value) {
            0 => .buy,
            1 => .sell,
            2 => .neutral,
            else => .status,
        };
        const absolute_index = @as(u32, start) + @as(u32, @intCast(i));
        var label_buf: [8]u8 = undefined;
        const time_label = unit.minuteOfDayLabel(time_minutes, null, &label_buf);
        var label: [5]u8 = undefined;
        @memcpy(&label, time_label);
        try ticks.append(allocator, .{
            .index = @intCast(i),
            .absolute_index = absolute_index,
            .time_minutes = time_minutes,
            .time_label = label,
            .price = price,
            .price_milli = price_milli,
            .volume = volume.value,
            .order_count = order_count.value,
            .status_raw = status.value,
            .side = side,
            .event_kind = event_kind,
        });
    }
    if (offset != payload.len) return error.InvalidData;
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_ticks = try ticks.toOwnedSlice(allocator);
    return .{ .ticks = owned_ticks, .raw_payload = raw_payload };
}

test "tick request wire layouts" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var t = try todayFrame(std.testing.allocator, 1, try unit.NormalizedCode.parse("sz000001"), 0, 115);
    defer t.deinit(std.testing.allocator);
    try t.encode(std.testing.allocator, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, '0', '0', '0', '0', '0', '1', 0, 0, 115, 0 }, out.items[12..]);

    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(std.testing.allocator);
    const date = try unit.DateParts.new(2026, 5, 11);
    var h = try historicalFrame(std.testing.allocator, 1, try unit.NormalizedCode.parse("sz300308"), date, 0, 900);
    defer h.deinit(std.testing.allocator);
    try h.encode(std.testing.allocator, &out2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x9f, 0x26, 0x35, 0x01, 0, 0, '3', '0', '0', '3', '0', '8', 0, 0, 0x84, 0x03 }, out2.items[12..]);
}

test "regular auction and historical tick frozen vectors" {
    const a = std.testing.allocator;
    const code = try unit.NormalizedCode.parse("sz000001");
    var regular = try parseToday(a, &[_]u8{ 1, 0, 0x50, 0x03, 0x0a, 0x14, 0x03, 0x00, 0x00 }, code, 0);
    defer regular.deinit(a);
    try std.testing.expectEqualStrings("14:08", &regular.ticks[0].time_label);
    try std.testing.expectEqual(@as(i64, 100), regular.ticks[0].price_milli);
    try std.testing.expectEqual(TradeSide.buy, regular.ticks[0].side);

    var auction = try parseToday(a, &[_]u8{ 1, 0, 0x2b, 0x02, 0x00, 0x8f, 0x0f, 0x96, 0x03, 0x08, 0x00 }, code, 0);
    defer auction.deinit(a);
    try std.testing.expectEqual(EventKind.auction_snapshot, auction.ticks[0].event_kind);
    try std.testing.expectEqual(@as(i64, 975), auction.ticks[0].volume);
    try std.testing.expectEqual(@as(i64, 214), auction.ticks[0].order_count);

    var history_payload: std.ArrayList(u8) = .empty;
    defer history_payload.deinit(a);
    try history_payload.appendSlice(a, &[_]u8{ 1, 0 });
    try history_payload.appendSlice(a, &[_]u8{ 0, 0, 0x10, 0x42 }); // 35.5
    try history_payload.appendSlice(a, &[_]u8{ 0x50, 0x03, 0x0a, 0x14, 0x03, 0x05, 0x00 });
    const date = try unit.DateParts.new(2026, 5, 11);
    var history = try parseHistorical(a, history_payload.items, try unit.NormalizedCode.parse("sz300308"), date, 0);
    defer history.deinit(a);
    try std.testing.expectEqual(TradeSide.status, history.ticks[0].side);
    try std.testing.expectEqual(@as(i64, 5), history.ticks[0].status_raw);
}

test "python half-even rounding" {
    try std.testing.expectEqual(@as(i64, 2), try unit.pythonRoundToI64(2.5));
    try std.testing.expectEqual(@as(i64, 4), try unit.pythonRoundToI64(3.5));
    try std.testing.expectEqual(@as(i64, -2), try unit.pythonRoundToI64(-2.5));
    try std.testing.expectEqual(@as(i64, -4), try unit.pythonRoundToI64(-3.5));
}
