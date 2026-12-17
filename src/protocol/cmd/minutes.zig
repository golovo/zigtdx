//! 分时类命令: 0x051B 分时副图, 0x0537 当日分时, 0x0FB4 历史分时,
//! 0x0FEB 近期分时, 0x0FD1 小走势图.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const DEFAULT_TODAY_RESERVED_TAIL = [4]u8{ 0, 0, 0, 0x93 };
pub const DEFAULT_SPARKLINE_SELECTOR: u8 = 1;
pub const DEFAULT_SPARKLINE_WINDOW: u16 = 20;
pub const DEFAULT_SPARKLINE_FIXED_RAW: u32 = 0x0100_0000;

pub const MinutePoint = struct {
    index: u16,
    time_label: [5]u8,
    time: ?unit.DateTimeParts = null,
    price: f64,
    price_milli: i64,
    volume: i64,
    avg_price: ?f64 = null,
};

pub const MinuteSeries = struct {
    points: []MinutePoint,
    prev_close: ?f32 = null,
    open_price: ?f32 = null,
    raw_payload: []const u8,

    pub fn deinit(self: *MinuteSeries, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        allocator.free(self.raw_payload);
    }
};

pub const AuxKind = enum(u8) { buy_sell_strength = 0, volume_comparison = 0x0b };

pub const AuxPoint = struct {
    index: u16,
    time_label: [5]u8,
    series_a: i64 = 0,
    series_b: i64 = 0,
    previous_day_volume: f32 = 0,
    current_day_volume: f32 = 0,
};

pub const AuxSeries = struct {
    points: []AuxPoint,
    raw_payload: []const u8,
    pub fn deinit(self: *AuxSeries, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        allocator.free(self.raw_payload);
    }
};

pub const SparklinePrice = struct { value: f32 };
pub const SparklineSeries = struct {
    response_market: unit.Market,
    response_code: [6]u8,
    selector_echo: u8,
    base_price: f32,
    prices: []SparklinePrice,
    raw_payload: []const u8,
    pub fn deinit(self: *SparklineSeries, allocator: std.mem.Allocator) void {
        allocator.free(self.prices);
        allocator.free(self.raw_payload);
    }
};

// ---- Request frames ----

pub fn todayFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, reserved_tail: [4]u8) ProtocolError!frame.RequestFrame {
    var data: [12]u8 = undefined;
    std.mem.writeInt(u16, data[0..2], code.market.id(), .little);
    @memcpy(data[2..8], &code.number);
    @memcpy(data[8..12], &reserved_tail);
    return frame.RequestFrame.owned(allocator, msg_id, reg.today_intraday, &data);
}

pub fn historicalFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, trading_date: unit.DateParts) ProtocolError!frame.RequestFrame {
    var data: [11]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], try trading_date.yyyymmdd(), .little);
    data[4] = code.market.id();
    @memcpy(data[5..11], &code.number);
    return frame.RequestFrame.owned(allocator, msg_id, reg.historical_intraday, &data);
}

pub fn recentFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, trading_date: unit.DateParts) ProtocolError!frame.RequestFrame {
    var data: [11]u8 = undefined;
    const raw = try trading_date.yyyymmdd();
    std.mem.writeInt(u32, data[0..4], 0 -% raw, .little);
    data[4] = code.market.id();
    @memcpy(data[5..11], &code.number);
    return frame.RequestFrame.owned(allocator, msg_id, reg.recent_intraday, &data);
}

pub fn auxFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, kind: AuxKind) ProtocolError!frame.RequestFrame {
    var data: [28]u8 = undefined;
    @memset(&data, 0);
    std.mem.writeInt(u16, data[0..2], code.market.id(), .little);
    @memcpy(data[2..8], &code.number);
    data[27] = @backingInt(kind);
    return frame.RequestFrame.owned(allocator, msg_id, reg.intraday_aux, &data);
}

pub fn sparklineFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, selector: u8, window: u16, fixed_raw: u32) ProtocolError!frame.RequestFrame {
    var data: [37]u8 = undefined;
    @memset(&data, 0);
    data[0] = code.market.id();
    @memcpy(data[2..8], &code.number);
    data[24] = selector;
    std.mem.writeInt(u16, data[26..28], window, .little);
    std.mem.writeInt(u32, data[28..32], fixed_raw, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.sparkline, &data);
}

// ---- Response parsers ----

pub fn parseToday(allocator: std.mem.Allocator, payload: []const u8, code: unit.NormalizedCode) ProtocolError!MinuteSeries {
    if (payload.len < 4) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (count > (payload.len - 4) / 3) return error.InvalidData;
    var points: std.ArrayList(MinutePoint) = .empty;
    errdefer {
        points.deinit(allocator);
    }
    var offset: usize = 4;
    var first_price: i64 = 0;
    var first_avg: i64 = 0;
    const divisor: i64 = @intCast(unit.priceDivisor(code));
    for (0..count) |i| {
        const price_field = try unit.consumePrice(payload, offset);
        offset = price_field.next;
        const avg_field = try unit.consumePrice(payload, offset);
        offset = avg_field.next;
        const volume = try unit.consumeVarint(payload, offset);
        offset = volume.next;
        if (i == 0) {
            first_price = price_field.value;
            first_avg = avg_field.value;
        }
        const price_raw = if (i == 0) price_field.value else try unit.add(first_price, price_field.value);
        const avg_raw = if (i == 0) avg_field.value else try unit.add(first_avg, avg_field.value);
        const price_milli = try unit.minutePriceMilli(price_raw, divisor);
        try points.append(allocator, .{
            .index = @intCast(i),
            .time_label = try unit.minuteIndexLabel(@intCast(i)),
            .price = unit.milliToFloat(price_milli),
            .price_milli = price_milli,
            .volume = volume.value,
            .avg_price = @as(f64, @floatFromInt(avg_raw)) / (10000.0 * @as(f64, @floatFromInt(divisor))),
        });
    }
    if (offset != payload.len) return error.InvalidData;
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_points = try points.toOwnedSlice(allocator);
    return .{ .points = owned_points, .raw_payload = raw_payload };
}

pub fn parseHistorical(allocator: std.mem.Allocator, payload: []const u8, code: unit.NormalizedCode, date: unit.DateParts) ProtocolError!MinuteSeries {
    if (payload.len < 6) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (count > (payload.len - 6) / 3) return error.InvalidData;
    const prev_close = try unit.littleF32(payload[2..6]);
    var points: std.ArrayList(MinutePoint) = .empty;
    errdefer {
        points.deinit(allocator);
    }
    var offset: usize = 6;
    var acc: i64 = 0;
    const divisor: i64 = @intCast(unit.priceDivisor(code));
    for (0..count) |i| {
        const price_delta = try unit.consumePrice(payload, offset);
        offset = price_delta.next;
        const aux = try unit.consumePrice(payload, offset); // aux delta (unused for price)
        offset = aux.next;
        const volume = try unit.consumeVarint(payload, offset);
        offset = volume.next;
        acc = try unit.add(acc, price_delta.value);
        const price_milli = try unit.minutePriceMilli(acc, divisor);
        try points.append(allocator, .{
            .index = @intCast(i),
            .time_label = try unit.minuteIndexLabel(@intCast(i)),
            .time = try unit.minuteIndexDatetime(date, @intCast(i)),
            .price = unit.milliToFloat(price_milli),
            .price_milli = price_milli,
            .volume = volume.value,
        });
    }
    if (offset != payload.len) return error.InvalidData;
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_points = try points.toOwnedSlice(allocator);
    return .{ .points = owned_points, .prev_close = prev_close, .raw_payload = raw_payload };
}

pub fn parseRecent(allocator: std.mem.Allocator, payload: []const u8, code: unit.NormalizedCode, date: unit.DateParts) ProtocolError!MinuteSeries {
    if (payload.len < 10) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (count > (payload.len - 10) / 3) return error.InvalidData;
    const prev_close = try unit.littleF32(payload[2..6]);
    const open_price = try unit.littleF32(payload[6..10]);
    var points: std.ArrayList(MinutePoint) = .empty;
    errdefer {
        points.deinit(allocator);
    }
    var offset: usize = 10;
    var first_price: i64 = 0;
    var first_avg: i64 = 0;
    const divisor: i64 = @intCast(unit.priceDivisor(code));
    for (0..count) |i| {
        const price_field = try unit.consumePrice(payload, offset);
        offset = price_field.next;
        const avg_field = try unit.consumePrice(payload, offset);
        offset = avg_field.next;
        const volume = try unit.consumeVarint(payload, offset);
        offset = volume.next;
        if (i == 0) {
            first_price = price_field.value;
            first_avg = avg_field.value;
        }
        const price_raw = if (i == 0) price_field.value else try unit.add(first_price, price_field.value);
        const avg_raw = if (i == 0) avg_field.value else try unit.add(first_avg, avg_field.value);
        const price_milli = try unit.minutePriceMilli(price_raw, divisor);
        try points.append(allocator, .{
            .index = @intCast(i),
            .time_label = try unit.minuteIndexLabel(@intCast(i)),
            .time = try unit.minuteIndexDatetime(date, @intCast(i)),
            .price = unit.milliToFloat(price_milli),
            .price_milli = price_milli,
            .volume = volume.value,
            .avg_price = @as(f64, @floatFromInt(avg_raw)) / (10000.0 * @as(f64, @floatFromInt(divisor))),
        });
    }
    if (offset != payload.len) return error.InvalidData;
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_points = try points.toOwnedSlice(allocator);
    return .{ .points = owned_points, .prev_close = prev_close, .open_price = open_price, .raw_payload = raw_payload };
}

pub fn parseAux(allocator: std.mem.Allocator, payload: []const u8, kind: AuxKind) ProtocolError!AuxSeries {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    var points: std.ArrayList(AuxPoint) = .empty;
    errdefer {
        points.deinit(allocator);
    }
    var offset: usize = 2;
    if (kind == .volume_comparison) {
        if (payload.len != 2 + count * 8) return error.InvalidData;
        for (0..count) |i| {
            const prev = try unit.littleF32(payload[offset .. offset + 4]);
            const current = try unit.littleF32(payload[offset + 4 .. offset + 8]);
            offset += 8;
            try points.append(allocator, .{
                .index = @intCast(i),
                .time_label = try unit.minuteIndexLabel(@intCast(i)),
                .previous_day_volume = prev,
                .current_day_volume = current,
            });
        }
    } else {
        if (count > (payload.len - 2) / 2) return error.InvalidData;
        for (0..count) |i| {
            const a = try unit.consumeVarint(payload, offset);
            offset = a.next;
            const b = try unit.consumeVarint(payload, offset);
            offset = b.next;
            try points.append(allocator, .{
                .index = @intCast(i),
                .time_label = try unit.minuteIndexLabel(@intCast(i)),
                .series_a = a.value,
                .series_b = b.value,
            });
        }
    }
    if (offset != payload.len) return error.InvalidData;
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_points = try points.toOwnedSlice(allocator);
    return .{ .points = owned_points, .raw_payload = raw_payload };
}

pub fn parseSparkline(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!SparklineSeries {
    if (payload.len < 42) return error.InvalidData;
    const market = unit.Market.fromByte(payload[0]) catch .shenzhen;
    var code: [6]u8 = undefined;
    @memcpy(&code, payload[2..8]);
    const price_count: usize = try unit.littleU16(payload[40..42]);
    if (payload.len != 42 + price_count * 4) return error.InvalidData;
    const prices = try allocator.alloc(SparklinePrice, price_count);
    errdefer allocator.free(prices);
    for (0..price_count) |i| prices[i] = .{ .value = try unit.littleF32(payload[42 + i * 4 ..]) };
    const base_price = try unit.littleF32(payload[36..40]);
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    return .{
        .response_market = market,
        .response_code = code,
        .selector_echo = payload[24],
        .base_price = base_price,
        .prices = prices,
        .raw_payload = raw_payload,
    };
}

test "recent selector is two's complement of yyyymmdd" {
    var frame_buf: std.ArrayList(u8) = .empty;
    defer frame_buf.deinit(std.testing.allocator);
    const date = try unit.DateParts.new(2026, 11, 25);
    var f = try recentFrame(std.testing.allocator, 7, try unit.NormalizedCode.parse("sz000988"), date);
    defer f.deinit(std.testing.allocator);
    try f.encode(std.testing.allocator, &frame_buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xfb, 0xd6, 0xca, 0xfe }, frame_buf.items[12..16]);
}

// ---- Upstream frozen vectors ------------------------------------------------

test "today/recent/historical minute price semantics" {
    const a = std.testing.allocator;
    const code = try unit.NormalizedCode.parse("sz000001");
    var today = try parseToday(a, &[_]u8{ 2, 0, 0, 0, 10, 11, 12, 1, 2, 3 }, code);
    defer today.deinit(a);
    try std.testing.expectEqual(@as(i64, 100), today.points[0].price_milli);
    try std.testing.expectEqual(@as(i64, 110), today.points[1].price_milli);
    try std.testing.expectApproxEqAbs(@as(f64, 13), today.points[1].avg_price.? * 10000.0, 1e-6);

    const date = try unit.DateParts.new(2026, 5, 11);
    var recent_payload: std.ArrayList(u8) = .empty;
    defer recent_payload.deinit(a);
    try recent_payload.appendSlice(a, &[_]u8{ 1, 0 });
    try recent_payload.appendSlice(a, &[_]u8{ 0, 0, 0x20, 0x41 }); // 10.0f32
    try recent_payload.appendSlice(a, &[_]u8{ 0x9a, 0x99, 0x21, 0x41 }); // 10.1f32
    try recent_payload.appendSlice(a, &[_]u8{ 10, 11, 12 });
    var recent = try parseRecent(a, recent_payload.items, code, date);
    defer recent.deinit(a);
    try std.testing.expectEqual(@as(i64, 100), recent.points[0].price_milli);
    try std.testing.expectApproxEqAbs(@as(f64, 11), recent.points[0].avg_price.? * 10000.0, 1e-6);

    var history_payload: std.ArrayList(u8) = .empty;
    defer history_payload.deinit(a);
    try history_payload.appendSlice(a, &[_]u8{ 2, 0 });
    try history_payload.appendSlice(a, &[_]u8{ 0, 0, 0x20, 0x41 });
    try history_payload.appendSlice(a, &[_]u8{ 10, 0, 1, 2, 0, 1 });
    var history = try parseHistorical(a, history_payload.items, code, date);
    defer history.deinit(a);
    try std.testing.expectEqual(@as(i64, 100), history.points[0].price_milli);
    try std.testing.expectEqual(@as(i64, 120), history.points[1].price_milli);
    try std.testing.expectEqualStrings("09:32", &history.points[1].time_label);
}

test "both aux record families" {
    const a = std.testing.allocator;
    var strength = try parseAux(a, &[_]u8{ 1, 0, 5, 6 }, .buy_sell_strength);
    defer strength.deinit(a);
    try std.testing.expectEqual(@as(i64, 5), strength.points[0].series_a);
    try std.testing.expectEqual(@as(i64, 6), strength.points[0].series_b);

    var volume_payload: std.ArrayList(u8) = .empty;
    defer volume_payload.deinit(a);
    try volume_payload.appendSlice(a, &[_]u8{ 1, 0 });
    try volume_payload.appendSlice(a, &[_]u8{ 0, 0, 0xc9, 0x42 }); // 100.5
    try volume_payload.appendSlice(a, &[_]u8{ 0, 0, 0xf1, 0x42 }); // 120.5
    var volume = try parseAux(a, volume_payload.items, .volume_comparison);
    defer volume.deinit(a);
    try std.testing.expectEqual(@as(f32, 100.5), volume.points[0].previous_day_volume);
    try std.testing.expectEqual(@as(f32, 120.5), volume.points[0].current_day_volume);
}

fn parseSparklineAndFree(allocator: std.mem.Allocator, payload: []const u8) !void {
    var series = try parseSparkline(allocator, payload);
    series.deinit(allocator);
}

test "sparkline rolls back all allocations on failure" {
    const a = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);
    try payload.appendSlice(a, &[_]u8{ 0, 0 });
    try payload.appendSlice(a, "000001");
    try payload.appendNTimes(a, 0, 16);
    try payload.appendSlice(a, &[_]u8{ 1, 0 });
    try payload.appendNTimes(a, 0, 8);
    try payload.appendSlice(a, &[_]u8{ 60, 0 });
    try payload.appendSlice(a, &[_]u8{ 0, 0, 0x20, 0x41 });
    try payload.appendSlice(a, &[_]u8{ 2, 0 });
    try payload.appendNTimes(a, 0, 8);
    try std.testing.checkAllAllocationFailures(a, parseSparklineAndFree, .{payload.items});
}

test "sparkline layout and raw floats" {
    const a = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);
    try payload.appendSlice(a, &[_]u8{ 0, 0 });
    try payload.appendSlice(a, "000001");
    try payload.appendNTimes(a, 0, 16);
    try payload.appendSlice(a, &[_]u8{ 1, 0 });
    try payload.appendNTimes(a, 0, 8);
    try payload.appendSlice(a, &[_]u8{ 60, 0 });
    try payload.appendSlice(a, &[_]u8{ 0, 0, 0x20, 0x41 });
    try payload.appendSlice(a, &[_]u8{ 2, 0 });
    try payload.appendSlice(a, &[_]u8{ 0, 0, 0x20, 0x41 });
    try payload.appendSlice(a, &[_]u8{ 0x9a, 0x99, 0x21, 0x41 });
    var series = try parseSparkline(a, payload.items);
    defer series.deinit(a);
    try std.testing.expectEqualStrings("000001", &series.response_code);
    try std.testing.expectEqual(@as(u16, 60), @as(u16, @bitCast(try unit.littleU16(payload.items[34..36]))));
    try std.testing.expectEqual(@as(usize, 2), series.prices.len);
    try std.testing.expectEqual(@as(f32, 10.1), series.prices[1].value);
}
