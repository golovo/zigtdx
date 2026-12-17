//! 0x052D K线 / 周期线, 0x052B 退市K线.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const MAX_KLINE_PAGE_SIZE: u16 = 800;

pub const KlineKind = enum { stock, index };

pub const KlinesRequest = struct {
    code: unit.NormalizedCode,
    period: unit.KlinePeriod,
    start: u16,
    count: u16,
    adjust: unit.AdjustMode,
    anchor_date_raw: u32,
    kind: KlineKind = .stock,
    include_raw: bool = false,
};

pub fn klinesFrame(allocator: std.mem.Allocator, self: KlinesRequest, msg_id: u32) ProtocolError!frame.RequestFrame {
    if (self.count == 0 or self.count > MAX_KLINE_PAGE_SIZE) return error.InvalidArgument;
    var data: [42]u8 = undefined;
    @memset(&data, 0);
    std.mem.writeInt(u16, data[0..2], self.code.market.id(), .little);
    @memcpy(data[2..8], &self.code.number);
    std.mem.writeInt(u16, data[8..10], self.period.raw, .little);
    std.mem.writeInt(u16, data[10..12], self.period.parameter, .little);
    std.mem.writeInt(u16, data[12..14], self.start, .little);
    std.mem.writeInt(u16, data[14..16], self.count, .little);
    std.mem.writeInt(u16, data[16..18], @backingInt(self.adjust), .little);
    std.mem.writeInt(u32, data[18..22], self.anchor_date_raw, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.klines, &data);
}

pub const KlineBar = struct {
    time: unit.DateTimeParts,
    open: f64,
    close: f64,
    high: f64,
    low: f64,
    open_price_milli: i64,
    close_price_milli: i64,
    high_price_milli: i64,
    low_price_milli: i64,
    last_close_price_milli: ?i64,
    volume_raw: u32,
    amount_raw: u32,
    volume_wire_value: f64,
    volume_lots: f64,
    amount: f64,
    up_count: ?u16 = null,
    down_count: ?u16 = null,
};

pub const KlineSeries = struct {
    bars: []KlineBar,
    raw_payload: []const u8,
    anchor_date: ?unit.DateParts,

    pub fn deinit(self: *KlineSeries, allocator: std.mem.Allocator) void {
        allocator.free(self.bars);
        allocator.free(self.raw_payload);
    }
};

pub fn parseKlines(allocator: std.mem.Allocator, payload: []const u8, request: KlinesRequest) ProtocolError!KlineSeries {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    const minimum_record: usize = if (request.kind == .index) 20 else 16;
    if (count > (payload.len - 2) / minimum_record) return error.InvalidData;

    var bars: std.ArrayList(KlineBar) = .empty;
    errdefer {
        bars.deinit(allocator);
    }
    var offset: usize = 2;
    var last_close: i64 = 0;
    for (0..count) |i| {
        if (offset + 4 > payload.len) return error.UnexpectedEof;
        const time = try unit.decodeKlineTime(payload[offset .. offset + 4], request.period.raw);
        offset += 4;
        const open_delta = try unit.consumePrice(payload, offset);
        offset = open_delta.next;
        const close_delta = try unit.consumePrice(payload, offset);
        offset = close_delta.next;
        const high_delta = try unit.consumePrice(payload, offset);
        offset = high_delta.next;
        const low_delta = try unit.consumePrice(payload, offset);
        offset = low_delta.next;
        const previous_close: ?i64 = if (i == 0) null else last_close;
        const open_milli = try unit.add(last_close, open_delta.value);
        const close_milli = try unit.add(open_milli, close_delta.value);
        const high_milli = try unit.add(open_milli, high_delta.value);
        const low_milli = try unit.add(open_milli, low_delta.value);
        if (low_milli > @min(open_milli, close_milli) or
            high_milli < @max(open_milli, close_milli) or
            low_milli > high_milli) return error.InvalidData;
        last_close = close_milli;
        if (offset + 8 > payload.len) return error.UnexpectedEof;
        const volume_raw = try unit.littleU32(payload[offset .. offset + 4]);
        offset += 4;
        const amount_raw = try unit.littleU32(payload[offset .. offset + 4]);
        offset += 4;
        var up_count: ?u16 = null;
        var down_count: ?u16 = null;
        if (request.kind == .index) {
            if (offset + 4 > payload.len) return error.UnexpectedEof;
            up_count = try unit.littleU16(payload[offset .. offset + 2]);
            down_count = try unit.littleU16(payload[offset + 2 .. offset + 4]);
            offset += 4;
        }
        const wire_volume = unit.getVolume(volume_raw);
        try bars.append(allocator, .{
            .time = time,
            .open = unit.milliToFloat(open_milli),
            .close = unit.milliToFloat(close_milli),
            .high = unit.milliToFloat(high_milli),
            .low = unit.milliToFloat(low_milli),
            .open_price_milli = open_milli,
            .close_price_milli = close_milli,
            .high_price_milli = high_milli,
            .low_price_milli = low_milli,
            .last_close_price_milli = previous_close,
            .volume_raw = volume_raw,
            .amount_raw = amount_raw,
            .volume_wire_value = wire_volume,
            .volume_lots = if (request.code.isConvertibleBond()) wire_volume else wire_volume / 100.0,
            .amount = unit.getVolume(amount_raw),
            .up_count = up_count,
            .down_count = down_count,
        });
    }
    if (offset != payload.len) return error.InvalidData;
    const anchor_date: ?unit.DateParts = if (request.anchor_date_raw == 0) null else unit.DateParts.fromYyyymmdd(request.anchor_date_raw);
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_bars = try bars.toOwnedSlice(allocator);
    return .{
        .bars = owned_bars,
        .raw_payload = raw_payload,
        .anchor_date = anchor_date,
    };
}

// ---- 0x052B 退市K线 ----

pub fn delistedFrame(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode, start: u16, count: u16) ProtocolError!frame.RequestFrame {
    if (count == 0 or count > MAX_KLINE_PAGE_SIZE) return error.InvalidArgument;
    var data: [12]u8 = undefined;
    std.mem.writeInt(u16, data[0..2], code.market.id(), .little);
    @memcpy(data[2..8], &code.number);
    std.mem.writeInt(u16, data[8..10], start, .little);
    std.mem.writeInt(u16, data[10..12], count, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.delisted_klines, &data);
}

pub fn parseDelistedKlines(allocator: std.mem.Allocator, payload: []const u8, request_count: u16) ProtocolError!KlineSeries {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (count > request_count or count > (payload.len - 2) / 17) return error.InvalidData;
    var bars: std.ArrayList(KlineBar) = .empty;
    errdefer {
        bars.deinit(allocator);
    }
    var offset: usize = 2;
    var last_close: i64 = 0;
    for (0..count) |i| {
        if (offset + 4 > payload.len) return error.UnexpectedEof;
        const date_raw = try unit.littleU32(payload[offset .. offset + 4]);
        offset += 4;
        const date = unit.DateParts.fromYyyymmdd(date_raw) orelse return error.InvalidData;
        const time: unit.DateTimeParts = .{ .date = date, .hour = 0, .minute = 0, .second = 0, .utc_offset_seconds = unit.SHANGHAI_UTC_OFFSET_SECONDS };
        const open_delta = try unit.consumePrice(payload, offset);
        offset = open_delta.next;
        const close_delta = try unit.consumePrice(payload, offset);
        offset = close_delta.next;
        const high_delta = try unit.consumePrice(payload, offset);
        offset = high_delta.next;
        const low_delta = try unit.consumePrice(payload, offset);
        offset = low_delta.next;
        const previous_close: ?i64 = if (i == 0) null else last_close;
        const open_milli = try unit.add(last_close, open_delta.value);
        const close_milli = try unit.add(open_milli, close_delta.value);
        const high_milli = try unit.add(open_milli, high_delta.value);
        const low_milli = try unit.add(open_milli, low_delta.value);
        if (low_milli > @min(open_milli, close_milli) or high_milli < @max(open_milli, close_milli) or low_milli > high_milli) return error.InvalidData;
        const volume_shares = try unit.consumePrice(payload, offset);
        offset = volume_shares.next;
        if (volume_shares.value < 0 or volume_shares.value > std.math.maxInt(u32)) return error.InvalidData;
        const volume_raw: u32 = @intCast(volume_shares.value);
        if (offset + 8 > payload.len) return error.UnexpectedEof;
        const amount_raw = try unit.littleU32(payload[offset .. offset + 4]);
        offset += 8; // amount + unknown 4-byte suffix
        last_close = close_milli;
        const wire_volume: f64 = @floatFromInt(volume_raw);
        try bars.append(allocator, .{
            .time = time,
            .open = unit.milliToFloat(open_milli),
            .close = unit.milliToFloat(close_milli),
            .high = unit.milliToFloat(high_milli),
            .low = unit.milliToFloat(low_milli),
            .open_price_milli = open_milli,
            .close_price_milli = close_milli,
            .high_price_milli = high_milli,
            .low_price_milli = low_milli,
            .last_close_price_milli = previous_close,
            .volume_raw = volume_raw,
            .amount_raw = amount_raw,
            .volume_wire_value = wire_volume,
            .volume_lots = wire_volume / 100.0,
            .amount = unit.getVolume(amount_raw),
        });
    }
    if (offset != payload.len) return error.InvalidData;
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_bars = try bars.toOwnedSlice(allocator);
    return .{
        .bars = owned_bars,
        .raw_payload = raw_payload,
        .anchor_date = null,
    };
}

test "kline request matches frozen layout" {
    const request = KlinesRequest{
        .code = try unit.NormalizedCode.parse("sz300308"),
        .period = try unit.KlinePeriod.normalize("day"),
        .start = 0,
        .count = 420,
        .adjust = .none,
        .anchor_date_raw = 0,
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var f = try klinesFrame(std.testing.allocator, request, 10);
    defer f.deinit(std.testing.allocator);
    try f.encode(std.testing.allocator, &out);
    const data = out.items[12..];
    try std.testing.expectEqualSlices(u8, &[_]u8{ 4, 0, 1, 0 }, data[8..12]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0xa4, 0x01 }, data[12..16]);
}

test "minimal day bar parses" {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(std.testing.allocator);
    try payload.appendSlice(std.testing.allocator, &[_]u8{ 1, 0 });
    try payload.appendSlice(std.testing.allocator, &[_]u8{ 0x9e, 0x26, 0x35, 0x01 }); // 20260814 LE
    try payload.appendNTimes(std.testing.allocator, 0, 12);
    const request = KlinesRequest{
        .code = try unit.NormalizedCode.parse("sz000001"),
        .period = try unit.KlinePeriod.normalize("day"),
        .start = 0,
        .count = 1,
        .adjust = .none,
        .anchor_date_raw = 0,
    };
    var series = try parseKlines(std.testing.allocator, payload.items, request);
    defer series.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), series.bars.len);
}

test "delisted kline frozen daily record" {
    const a = std.testing.allocator;
    const payload = [_]u8{
        1,    0,    0x18, 0xb1, 0x34, 0x01, 0xb8, 0x33, 0xb4, 0x02, 0x88, 0x03,
        0x00, 0x84, 0xe4, 0x9a, 0x04, 0xdb, 0xb8, 0x67, 0x4b, 0,    0,    1,
        0,
    };
    var series = try parseDelistedKlines(a, &payload, 1);
    defer series.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), series.bars.len);
    try std.testing.expectEqual(@as(i64, 3500), series.bars[0].close_price_milli);
    try std.testing.expectEqual(@as(u32, 4_413_700), series.bars[0].volume_raw);
}

test "convertible bond volume uses bond lots" {
    const a = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);
    try payload.appendSlice(a, &[_]u8{ 1, 0 });
    try payload.appendSlice(a, &[_]u8{ 0x9f, 0x26, 0x35, 0x01 }); // 20260511
    try payload.appendSlice(a, &[_]u8{ 10, 0, 0, 0 }); // open=10, close/high/low delta=0
    try payload.appendSlice(a, &[_]u8{ 0, 0, 0, 0x40 }); // compact float 2.0 volume
    try payload.appendSlice(a, &[_]u8{ 0, 0, 0x80, 0x3f }); // amount 1.0f
    for ([_][]const u8{ "sh110076", "sz123288", "sz000001" }) |code_text| {
        const request = KlinesRequest{
            .code = try unit.NormalizedCode.parse(code_text),
            .period = try unit.KlinePeriod.normalize("day"),
            .start = 0,
            .count = 1,
            .adjust = .none,
            .anchor_date_raw = 0,
        };
        var series = try parseKlines(a, payload.items, request);
        defer series.deinit(a);
        try std.testing.expectEqual(@as(f64, 2), series.bars[0].volume_wire_value);
        const expected_lots: f64 = if (std.mem.eql(u8, code_text, "sz000001")) 0.02 else 2.0;
        try std.testing.expectApproxEqAbs(expected_lots, series.bars[0].volume_lots, 1e-9);
    }
}
