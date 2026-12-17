//! 行情类命令: 0x053E 旧版批量行情, 0x0547 增量刷新, 0x054B 分类行情,
//! 0x054C 批量快照.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const MAX_REFRESH_CODES: usize = 100;
const QUOTE_LIST_PREFIX = [8]u8{ 5, 0, 0, 0, 0, 0, 0, 0 };

pub const QuoteLevel = struct { price: f64, volume: i64, delta: i64 };

pub const Snapshot = struct {
    market_id: u8,
    code: [6]u8,
    active1: u16,
    last_price: f64,
    pre_close_price: f64,
    open_price: f64,
    high_price: f64,
    low_price: f64,
    time_raw: i64,
    total_hand: i64,
    current_hand: i64,
    amount: f64,
    amount_raw: u32,
    inside_dish: i64,
    outer_disc: i64,
    open_amount_yuan: f64,
    bid: QuoteLevel,
    ask: QuoteLevel,
};

pub const LegacyQuote = struct {
    market: unit.Market,
    code: [6]u8,
    active1: u16,
    last_price: f64,
    pre_close_price: f64,
    open_price: f64,
    high_price: f64,
    low_price: f64,
    server_time_raw: i64,
    total_hand: i64,
    current_hand: i64,
    amount: f64,
    inside_dish: i64,
    outer_disc: i64,
    open_amount_yuan: f64,
    buy_levels: [5]QuoteLevel,
    sell_levels: [5]QuoteLevel,
    trading_status_raw: u16 = 0,
};

pub const RefreshRecord = struct {
    market_id: u8,
    code: [6]u8,
    active: u16,
    update_time_raw: u32,
    last_price: f64,
    last_close_price: f64,
    open_price: f64,
    high_price: f64,
    low_price: f64,
    total_hand: i64,
    current_hand: i64,
    amount: f64,
    inside_dish: i64,
    outer_disc: i64,
    open_amount_yuan: f64,
    buy_levels: [5]QuoteLevel,
    sell_levels: [5]QuoteLevel,
};

pub const RefreshPage = struct {
    records: []RefreshRecord,
    decoded_payload: []const u8,
    raw_payload: []const u8,
    pub fn deinit(self: *RefreshPage, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        allocator.free(self.decoded_payload);
        allocator.free(self.raw_payload);
    }
};

pub const CategoryQuote = struct {
    market_id: u8,
    code: [6]u8,
    active1: u16,
    active2: u16,
    last_price: f64,
    pre_close_price: f64,
    open_price: f64,
    high_price: f64,
    low_price: f64,
    total_hand: i64,
    current_hand: i64,
    amount: f64,
    inside_dish: i64,
    outer_disc: i64,
    open_amount: f64,
    bid1: f64,
    ask1: f64,
    bid_vol1: i64,
    ask_vol1: i64,
    status_or_sort_raw: u16,
    rise_speed: f64,
    short_turnover: f64,
    min2_amount: f32,
    opening_rush: f64,
    vol_rise_speed: f32,
    depth: f32,
    /// Raw 56-byte trailing block retained for fields not yet decoded.
    tail_raw: [56]u8,
};

pub const CategoryPage = struct {
    header: u16,
    records: []CategoryQuote,
    raw_payload: []const u8,
    pub fn deinit(self: *CategoryPage, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        allocator.free(self.raw_payload);
    }
};

// ---- Request encoders ----

fn appendLe(comptime T: type, out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

pub fn snapshotsFrame(allocator: std.mem.Allocator, msg_id: u32, codes: []const unit.NormalizedCode) ProtocolError!frame.RequestFrame {
    return .{ .msg_id = msg_id, .msg_type = reg.snapshots, .data = try encodeQuoteCodeList(allocator, codes) };
}

pub fn legacyFrame(allocator: std.mem.Allocator, msg_id: u32, codes: []const unit.NormalizedCode) ProtocolError!frame.RequestFrame {
    if (codes.len == 0) return error.InvalidArgument;
    return .{ .msg_id = msg_id, .msg_type = reg.legacy_quotes, .data = try encodeQuoteCodeList(allocator, codes) };
}

fn encodeQuoteCodeList(allocator: std.mem.Allocator, codes: []const unit.NormalizedCode) ![]const u8 {
    if (codes.len > 65535) return error.InvalidArgument;
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &QUOTE_LIST_PREFIX);
    try appendLe(u16, &data, allocator, @intCast(codes.len));
    for (codes) |code| {
        try data.append(allocator, code.market.id());
        try data.appendSlice(allocator, &code.number);
    }
    return data.toOwnedSlice(allocator);
}

pub const RefreshCursor = struct { code: unit.NormalizedCode, cursor: u32 };

pub fn refreshFrame(allocator: std.mem.Allocator, msg_id: u32, items: []const RefreshCursor) ProtocolError!frame.RequestFrame {
    if (items.len > MAX_REFRESH_CODES) return error.InvalidArgument;
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try appendLe(u16, &data, allocator, @intCast(items.len));
    for (items) |item| {
        try data.append(allocator, item.code.market.id());
        try data.appendSlice(allocator, &item.code.number);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, item.cursor, .little);
        try data.appendSlice(allocator, &buf);
    }
    return .{ .msg_id = msg_id, .msg_type = reg.refresh_stream, .data = try data.toOwnedSlice(allocator) };
}

pub fn categoryFrame(allocator: std.mem.Allocator, msg_id: u32, category: u16, start: u32, count: u16) ProtocolError!frame.RequestFrame {
    var data: [18]u8 = undefined;
    @memset(&data, 0);
    // Rust layout: [category u16][u16 0][start u32][count u16][sort u16][5][0][1][0]
    std.mem.writeInt(u16, data[0..2], category, .little);
    std.mem.writeInt(u32, data[2..6], start, .little);
    std.mem.writeInt(u16, data[6..8], count, .little);
    data[10] = 5;
    data[14] = 1;
    return frame.RequestFrame.owned(allocator, msg_id, reg.category_quotes, &data);
}

// ---- Parsers ----

fn codeMarker(code: unit.NormalizedCode, buf: *[7]u8) []const u8 {
    buf[0] = code.market.id();
    @memcpy(buf[1..7], &code.number);
    return buf;
}

fn findSubslice(data: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > data.len) return null;
    for (0..data.len - needle.len + 1) |i| {
        if (std.mem.eql(u8, data[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn parseAsciiCode(data: []const u8) ![6]u8 {
    if (data.len != 6) return error.InvalidData;
    var code: [6]u8 = undefined;
    for (data, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c)) return error.InvalidData;
        code[i] = c;
    }
    return code;
}

fn readU32(data: []const u8, offset: usize) !u32 {
    if (offset + 4 > data.len) return error.UnexpectedEof;
    return unit.littleU32(data[offset .. offset + 4]);
}

fn floorDiv(value: i64, divisor: i64) !i64 {
    return unit.floorDiv(value, divisor);
}
fn scaledPrice(current: i64, delta: i64, divisor: i64) !i64 {
    return unit.scaledPrice(current, delta, divisor);
}

fn parseSnapshotRecord(record: []const u8, expected: unit.NormalizedCode) !Snapshot {
    if (record.len < 9) return error.InvalidData;
    const market = try unit.Market.fromByte(record[0]);
    const code = try parseAsciiCode(record[1..7]);
    if (market != expected.market or !std.mem.eql(u8, &code, &expected.number)) return error.InvalidData;
    const active1 = try unit.littleU16(record[7..9]);
    const prices = try unit.decodeK(record, 9);
    var offset = prices.next;
    const time = try unit.consumeVarint(record, offset);
    offset = time.next;
    const unk_time = try unit.consumeVarint(record, offset);
    offset = unk_time.next;
    const total_hand = try unit.consumeVarint(record, offset);
    offset = total_hand.next;
    const current_hand = try unit.consumeVarint(record, offset);
    offset = current_hand.next;
    const amount_raw = try readU32(record, offset);
    offset += 4;
    const inside = try unit.consumeVarint(record, offset);
    offset = inside.next;
    const outer = try unit.consumeVarint(record, offset);
    offset = outer.next;
    const unk_outer = try unit.consumeVarint(record, offset);
    offset = unk_outer.next;
    const open_amount = try unit.consumeVarint(record, offset);
    offset = open_amount.next;
    const divisor: i64 = @intCast(unit.priceDivisor(expected));
    const bid_delta = try unit.consumePrice(record, offset);
    offset = bid_delta.next;
    const ask_delta = try unit.consumePrice(record, offset);
    offset = ask_delta.next;
    const bid_vol = try unit.consumeVarint(record, offset);
    offset = bid_vol.next;
    const ask_vol = try unit.consumeVarint(record, offset);
    offset = ask_vol.next;
    const bid_milli = try scaledPrice(prices.prices.current_milli, bid_delta.value, divisor);
    const ask_milli = try scaledPrice(prices.prices.current_milli, ask_delta.value, divisor);
    if (offset != record.len) return error.InvalidData;
    return .{
        .market_id = market.id(),
        .code = code,
        .active1 = active1,
        .last_price = unit.milliToFloat(try floorDiv(prices.prices.current_milli, divisor)),
        .pre_close_price = unit.milliToFloat(try floorDiv(prices.prices.last_close_milli, divisor)),
        .open_price = unit.milliToFloat(try floorDiv(prices.prices.open_milli, divisor)),
        .high_price = unit.milliToFloat(try floorDiv(prices.prices.high_milli, divisor)),
        .low_price = unit.milliToFloat(try floorDiv(prices.prices.low_milli, divisor)),
        .time_raw = time.value,
        .total_hand = total_hand.value,
        .current_hand = current_hand.value,
        .amount = unit.getVolume(amount_raw),
        .amount_raw = amount_raw,
        .inside_dish = inside.value,
        .outer_disc = outer.value,
        .open_amount_yuan = @floatFromInt(try unit.scale(open_amount.value, 100)),
        .bid = .{ .price = unit.milliToFloat(bid_milli), .volume = bid_vol.value, .delta = bid_delta.value },
        .ask = .{ .price = unit.milliToFloat(ask_milli), .volume = ask_vol.value, .delta = ask_delta.value },
    };
}

pub fn parseSnapshots(allocator: std.mem.Allocator, payload: []const u8, requested: []const unit.NormalizedCode) ProtocolError![]Snapshot {
    if (payload.len < 4) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[2..4]);
    if (count == 0) return allocator.alloc(Snapshot, 0);
    if (count != requested.len) return error.InvalidData;
    const data = payload[4..];
    // 某些服务器对不可用的单个代码会返回一个别的代码的合法快照。
    // 先完整校验这条外来记录，再判定请求的代码缺失；损坏字节仍是错误。
    if (count == 1 and data.len >= 7) {
        const returned_market = unit.Market.fromByte(data[0]) catch return error.InvalidData;
        var digits: [6]u8 = undefined;
        for (data[1..7], 0..) |c, i| {
            if (!std.ascii.isDigit(c)) return error.InvalidData;
            digits[i] = c;
        }
        const returned = try unit.NormalizedCode.fromParts(returned_market, &digits);
        if (!returned.eql(requested[0])) {
            _ = try parseSnapshotRecord(data, returned);
            return error.InvalidData; // 请求的代码缺失
        }
    }
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(allocator);
    var search_from: usize = 0;
    for (requested[0..count]) |code| {
        var marker_buf: [7]u8 = undefined;
        const marker = codeMarker(code, &marker_buf);
        const relative = findSubslice(data[search_from..], marker) orelse return error.InvalidData;
        const pos = search_from + relative;
        try starts.append(allocator, pos);
        search_from = pos + marker.len;
    }
    const result = try allocator.alloc(Snapshot, count);
    errdefer allocator.free(result);
    for (0..count) |i| {
        const start = starts.items[i];
        const end = if (i + 1 < count) starts.items[i + 1] else data.len;
        result[i] = try parseSnapshotRecord(data[start..end], requested[i]);
    }
    return result;
}

fn parseLegacyRecord(payload: []const u8, offset_start: usize, code_hint: ?unit.NormalizedCode) !struct { quote: LegacyQuote, next: usize } {
    var offset = offset_start;
    if (payload.len < offset + 9) return error.UnexpectedEof;
    const market = try unit.Market.fromByte(payload[offset]);
    const code = try parseAsciiCode(payload[offset + 1 .. offset + 7]);
    const active1 = try unit.littleU16(payload[offset + 7 .. offset + 9]);
    offset += 9;
    const normalized = try unit.NormalizedCode.fromParts(market, &code);
    const divisor: f64 = @floatFromInt(unit.priceDivisor(normalized));
    const price_scale = 100.0 * divisor;
    const close = try unit.consumeVarint(payload, offset);
    offset = close.next;
    const pre_diff = try unit.consumeVarint(payload, offset);
    offset = pre_diff.next;
    const open_diff = try unit.consumeVarint(payload, offset);
    offset = open_diff.next;
    const high_diff = try unit.consumeVarint(payload, offset);
    offset = high_diff.next;
    const low_diff = try unit.consumeVarint(payload, offset);
    offset = low_diff.next;
    const server_time = try unit.consumeVarint(payload, offset);
    offset = server_time.next;
    const unk_time = try unit.consumeVarint(payload, offset);
    offset = unk_time.next;
    const total_hand = try unit.consumeVarint(payload, offset);
    offset = total_hand.next;
    const current_hand = try unit.consumeVarint(payload, offset);
    offset = current_hand.next;
    const amount_raw = try readU32(payload, offset);
    offset += 4;
    const inside = try unit.consumeVarint(payload, offset);
    offset = inside.next;
    const outer = try unit.consumeVarint(payload, offset);
    offset = outer.next;
    const unk_outer = try unit.consumeVarint(payload, offset);
    offset = unk_outer.next;
    const open_amount = try unit.consumeVarint(payload, offset);
    offset = open_amount.next;
    var buy: [5]QuoteLevel = undefined;
    var sell: [5]QuoteLevel = undefined;
    for (0..5) |i| {
        const bid_delta = try unit.consumeVarint(payload, offset);
        offset = bid_delta.next;
        const ask_delta = try unit.consumeVarint(payload, offset);
        offset = ask_delta.next;
        const bid_vol = try unit.consumeVarint(payload, offset);
        offset = bid_vol.next;
        const ask_vol = try unit.consumeVarint(payload, offset);
        offset = ask_vol.next;
        buy[i] = .{
            .price = @as(f64, @floatFromInt(try unit.add(close.value, bid_delta.value))) / price_scale,
            .volume = bid_vol.value,
            .delta = bid_delta.value,
        };
        sell[i] = .{
            .price = @as(f64, @floatFromInt(try unit.add(close.value, ask_delta.value))) / price_scale,
            .volume = ask_vol.value,
            .delta = ask_delta.value,
        };
    }
    _ = code_hint;
    return .{
        .next = offset,
        .quote = .{
            .market = market,
            .code = code,
            .active1 = active1,
            .last_price = @as(f64, @floatFromInt(close.value)) / price_scale,
            .pre_close_price = @as(f64, @floatFromInt(try unit.add(close.value, pre_diff.value))) / price_scale,
            .open_price = @as(f64, @floatFromInt(try unit.add(close.value, open_diff.value))) / price_scale,
            .high_price = @as(f64, @floatFromInt(try unit.add(close.value, high_diff.value))) / price_scale,
            .low_price = @as(f64, @floatFromInt(try unit.add(close.value, low_diff.value))) / price_scale,
            .server_time_raw = server_time.value,
            .total_hand = total_hand.value,
            .current_hand = current_hand.value,
            .amount = unit.getVolume(amount_raw),
            .inside_dish = inside.value,
            .outer_disc = outer.value,
            .open_amount_yuan = @floatFromInt(try unit.scale(open_amount.value, 100)),
            .buy_levels = buy,
            .sell_levels = sell,
        },
    };
}

pub fn parseLegacy(allocator: std.mem.Allocator, payload: []const u8, requested: []const unit.NormalizedCode) ProtocolError![]LegacyQuote {
    if (payload.len < 4) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[2..4]);
    if (count > (payload.len - 4) / 46) return error.InvalidData;
    const result = try allocator.alloc(LegacyQuote, count);
    errdefer allocator.free(result);
    const data = payload[4..];

    if (count > 0 and requested.len >= count) {
        var starts: std.ArrayList(usize) = .empty;
        defer starts.deinit(allocator);
        var search_from: usize = 0;
        for (requested[0..count]) |code| {
            var marker_buf: [7]u8 = undefined;
            const marker = codeMarker(code, &marker_buf);
            const relative = findSubslice(data[search_from..], marker) orelse return error.InvalidData;
            const pos = search_from + relative;
            try starts.append(allocator, pos);
            search_from = pos + marker.len;
        }
        for (0..count) |i| {
            const start = starts.items[i];
            const end = if (i + 1 < count) starts.items[i + 1] else data.len;
            const record = data[start..end];
            const parsed = try parseLegacyRecord(record, 0, requested[i]);
            if (parsed.next != record.len) return error.InvalidData;
            result[i] = parsed.quote;
        }
        return result;
    }

    var offset: usize = 4;
    for (0..count) |i| {
        const parsed = try parseLegacyRecord(payload, offset, if (i < requested.len) requested[i] else null);
        result[i] = parsed.quote;
        offset = parsed.next;
    }
    if (offset != payload.len) return error.InvalidData;
    return result;
}

fn parseRefreshRecord(record: []const u8) !RefreshRecord {
    if (record.len < 9) return error.InvalidData;
    const market = try unit.Market.fromByte(record[0]);
    const code = try parseAsciiCode(record[1..7]);
    const active = try unit.littleU16(record[7..9]);
    const prices = try unit.decodeK(record, 9);
    var offset = prices.next;
    const update_time = try readU32(record, offset);
    offset += 4;
    const status = try unit.consumeVarint(record, offset);
    offset = status.next;
    const total_hand = try unit.consumeVarint(record, offset);
    offset = total_hand.next;
    const current_hand = try unit.consumeVarint(record, offset);
    offset = current_hand.next;
    const amount_raw = try readU32(record, offset);
    offset += 4;
    const inside = try unit.consumeVarint(record, offset);
    offset = inside.next;
    const outer = try unit.consumeVarint(record, offset);
    offset = outer.next;
    const unk_outer = try unit.consumeVarint(record, offset);
    offset = unk_outer.next;
    const open_amount = try unit.consumeVarint(record, offset);
    offset = open_amount.next;
    const normalized = try unit.NormalizedCode.fromParts(market, &code);
    const divisor: i64 = @intCast(unit.priceDivisor(normalized));
    var buy: [5]QuoteLevel = undefined;
    var sell: [5]QuoteLevel = undefined;
    for (0..5) |i| {
        const bid_delta = try unit.consumePrice(record, offset);
        offset = bid_delta.next;
        const ask_delta = try unit.consumePrice(record, offset);
        offset = ask_delta.next;
        const bid_vol = try unit.consumeVarint(record, offset);
        offset = bid_vol.next;
        const ask_vol = try unit.consumeVarint(record, offset);
        offset = ask_vol.next;
        buy[i] = .{ .price = unit.milliToFloat(try scaledPrice(prices.prices.current_milli, bid_delta.value, divisor)), .volume = bid_vol.value, .delta = bid_delta.value };
        sell[i] = .{ .price = unit.milliToFloat(try scaledPrice(prices.prices.current_milli, ask_delta.value, divisor)), .volume = ask_vol.value, .delta = ask_delta.value };
    }
    if (offset != record.len) return error.InvalidData;
    return .{
        .market_id = market.id(),
        .code = code,
        .active = active,
        .update_time_raw = update_time,
        .last_price = unit.milliToFloat(try floorDiv(prices.prices.current_milli, divisor)),
        .last_close_price = unit.milliToFloat(try floorDiv(prices.prices.last_close_milli, divisor)),
        .open_price = unit.milliToFloat(try floorDiv(prices.prices.open_milli, divisor)),
        .high_price = unit.milliToFloat(try floorDiv(prices.prices.high_milli, divisor)),
        .low_price = unit.milliToFloat(try floorDiv(prices.prices.low_milli, divisor)),
        .total_hand = total_hand.value,
        .current_hand = current_hand.value,
        .amount = unit.getVolume(amount_raw),
        .inside_dish = inside.value,
        .outer_disc = outer.value,
        .open_amount_yuan = @floatFromInt(try unit.scale(open_amount.value, 10)),
        .buy_levels = buy,
        .sell_levels = sell,
    };
}

pub fn parseRefresh(allocator: std.mem.Allocator, raw_payload: []const u8, requested: []const unit.NormalizedCode) ProtocolError!RefreshPage {
    if (requested.len > MAX_REFRESH_CODES) return error.InvalidArgument;
    const raw_copy = try allocator.dupe(u8, raw_payload);
    errdefer allocator.free(raw_copy);
    const decoded = try allocator.alloc(u8, raw_payload.len);
    errdefer allocator.free(decoded);
    for (raw_payload, 0..) |b, i| decoded[i] = b ^ 0x93;
    if (decoded.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(decoded[0..2]);
    if (count == 0) {
        const records = try allocator.alloc(RefreshRecord, 0);
        return .{ .records = records, .decoded_payload = decoded, .raw_payload = raw_copy };
    }
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(allocator);
    const data = decoded[2..];
    try starts.append(allocator, 0);
    if (count > 1) {
        if (requested.len == 0) return error.InvalidData;
        var search_from: usize = 7;
        while (starts.items.len < count) {
            if (search_from > data.len) return error.InvalidData;
            var best: ?usize = null;
            for (requested) |code| {
                var marker_buf: [7]u8 = undefined;
                const marker = codeMarker(code, &marker_buf);
                if (findSubslice(data[search_from..], marker)) |rel| {
                    const pos = search_from + rel;
                    if (best == null or pos < best.?) best = pos;
                }
            }
            const next = best orelse return error.InvalidData;
            try starts.append(allocator, next);
            search_from = next + 7;
        }
    }
    const records = try allocator.alloc(RefreshRecord, count);
    errdefer allocator.free(records);
    for (0..count) |i| {
        const start = starts.items[i];
        const end = if (i + 1 < count) starts.items[i + 1] else data.len;
        records[i] = try parseRefreshRecord(data[start..end]);
    }
    return .{ .records = records, .decoded_payload = decoded, .raw_payload = raw_copy };
}

fn parseCategoryRecord(payload: []const u8, offset_start: usize) !struct { quote: CategoryQuote, next: usize } {
    var offset = offset_start;
    if (payload.len < offset + 9) return error.UnexpectedEof;
    const market_id = payload[offset];
    const market = try unit.Market.fromByte(market_id);
    const code = try parseAsciiCode(payload[offset + 1 .. offset + 7]);
    const active1 = try unit.littleU16(payload[offset + 7 .. offset + 9]);
    offset += 9;
    const close_raw = try unit.consumePrice(payload, offset);
    offset = close_raw.next;
    const pre_diff = try unit.consumePrice(payload, offset);
    offset = pre_diff.next;
    const open_diff = try unit.consumePrice(payload, offset);
    offset = open_diff.next;
    const high_diff = try unit.consumePrice(payload, offset);
    offset = high_diff.next;
    const low_diff = try unit.consumePrice(payload, offset);
    offset = low_diff.next;
    const server_time = try unit.consumeVarint(payload, offset);
    offset = server_time.next;
    const neg_price = try unit.consumeVarint(payload, offset);
    offset = neg_price.next;
    const total_hand = try unit.consumeVarint(payload, offset);
    offset = total_hand.next;
    const current_hand = try unit.consumeVarint(payload, offset);
    offset = current_hand.next;
    const amount_raw = try readU32(payload, offset);
    offset += 4;
    const inside = try unit.consumeVarint(payload, offset);
    offset = inside.next;
    const outer = try unit.consumeVarint(payload, offset);
    offset = outer.next;
    const after_outer = try unit.consumeVarint(payload, offset);
    offset = after_outer.next;
    const open_amount = try unit.consumeVarint(payload, offset);
    offset = open_amount.next;
    const bid1_diff = try unit.consumePrice(payload, offset);
    offset = bid1_diff.next;
    const ask1_diff = try unit.consumePrice(payload, offset);
    offset = ask1_diff.next;
    const bid_vol = try unit.consumeVarint(payload, offset);
    offset = bid_vol.next;
    const ask_vol = try unit.consumeVarint(payload, offset);
    offset = ask_vol.next;
    if (offset + 56 > payload.len) return error.UnexpectedEof;
    const tail = payload[offset .. offset + 56];
    offset += 56;
    const normalized = try unit.NormalizedCode.fromParts(market, &code);
    const divisor: i64 = @intCast(unit.priceDivisor(normalized));
    return .{
        .next = offset,
        .quote = .{
            .market_id = market_id,
            .code = code,
            .active1 = active1,
            .active2 = try unit.littleU16(tail[54..56]),
            .last_price = try unit.quotePrice(close_raw.value, divisor),
            .pre_close_price = try unit.quotePrice(try unit.add(close_raw.value, pre_diff.value), divisor),
            .open_price = try unit.quotePrice(try unit.add(close_raw.value, open_diff.value), divisor),
            .high_price = try unit.quotePrice(try unit.add(close_raw.value, high_diff.value), divisor),
            .low_price = try unit.quotePrice(try unit.add(close_raw.value, low_diff.value), divisor),
            .total_hand = total_hand.value,
            .current_hand = current_hand.value,
            .amount = unit.getVolume(amount_raw),
            .inside_dish = inside.value,
            .outer_disc = outer.value,
            .open_amount = @floatFromInt(try unit.scale(open_amount.value, 100)),
            .bid1 = try unit.quotePrice(try unit.add(close_raw.value, bid1_diff.value), divisor),
            .ask1 = try unit.quotePrice(try unit.add(close_raw.value, ask1_diff.value), divisor),
            .bid_vol1 = bid_vol.value,
            .ask_vol1 = ask_vol.value,
            .status_or_sort_raw = try unit.littleU16(tail[0..2]),
            .rise_speed = @as(f64, @floatFromInt(try unit.littleI16(tail[2..4]))) / 100.0,
            .short_turnover = @as(f64, @floatFromInt(try unit.littleI16(tail[4..6]))) / 100.0,
            .min2_amount = try unit.littleF32(tail[6..10]),
            .opening_rush = @as(f64, @floatFromInt(try unit.littleI16(tail[10..12]))) / 100.0,
            .vol_rise_speed = try unit.littleF32(tail[22..26]),
            .depth = try unit.littleF32(tail[26..30]),
            .tail_raw = tail[0..56].*,
        },
    };
}

pub fn parseCategory(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!CategoryPage {
    if (payload.len < 4) return error.InvalidData;
    const header = try unit.littleU16(payload[0..2]);
    const count: usize = try unit.littleU16(payload[2..4]);
    if (count > (payload.len - 4) / 86) return error.InvalidData;
    const records = try allocator.alloc(CategoryQuote, count);
    errdefer allocator.free(records);
    var offset: usize = 4;
    for (0..count) |i| {
        const parsed = try parseCategoryRecord(payload, offset);
        records[i] = parsed.quote;
        offset = parsed.next;
    }
    if (offset != payload.len) return error.InvalidData;
    return .{ .header = header, .records = records, .raw_payload = try allocator.dupe(u8, payload) };
}

test "quote request wire layouts" {
    const allocator = std.testing.allocator;
    const codes = [_]unit.NormalizedCode{
        try unit.NormalizedCode.parse("sz000001"),
        try unit.NormalizedCode.parse("sh600000"),
        try unit.NormalizedCode.parse("bj899050"),
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var f = try snapshotsFrame(allocator, 9, &codes);
    defer allocator.free(f.data);
    try f.encode(allocator, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        5,   0,   0,   0,   0,   0,   0,   0,   3,   0,
        0,   '0', '0', '0', '0', '0', '1', 1,   '6', '0',
        '0', '0', '0', '0', 2,   '8', '9', '9', '0', '5',
        '0',
    }, out.items[12..]);

    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(allocator);
    var refresh = try refreshFrame(allocator, 1, &.{.{ .code = try unit.NormalizedCode.parse("sz000001"), .cursor = 0 }});
    defer allocator.free(refresh.data);
    try refresh.encode(allocator, &out2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 0, '0', '0', '0', '0', '0', '1', 0, 0, 0, 0 }, out2.items[12..]);
}

test "category request wire layout" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var cf = try categoryFrame(std.testing.allocator, 1, 6, 0, 42);
    defer cf.deinit(std.testing.allocator);
    try cf.encode(std.testing.allocator, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 6, 0, 0, 0, 0, 0, 42, 0, 0, 0, 5, 0, 0, 0, 1, 0, 0, 0 }, out.items[12..]);
}

test "refresh parses multiple records after xor decode" {
    const a = std.testing.allocator;
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(a);
    try decoded.appendSlice(a, &[_]u8{ 2, 0 });
    for ([_]struct { market: u8, code: *const [6]u8, active: u16, update_time: u32 }{
        .{ .market = 0, .code = "000001", .active = 1, .update_time = 100 },
        .{ .market = 1, .code = "600000", .active = 2, .update_time = 200 },
    }) |rec| {
        try decoded.append(a, rec.market);
        try decoded.appendSlice(a, rec.code);
        var u16_buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &u16_buf, rec.active, .little);
        try decoded.appendSlice(a, &u16_buf);
        // decodeK: current, last_close delta, open delta, high delta, low delta
        try decoded.appendSlice(a, &[_]u8{ 10, 0, 0, 0, 0 });
        var u32_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &u32_buf, rec.update_time, .little);
        try decoded.appendSlice(a, &u32_buf);
        try decoded.appendSlice(a, &[_]u8{ 0, 10, 5 }); // status, total_hand, current_hand
        try decoded.appendSlice(a, &[_]u8{ 0, 0, 0, 0 }); // amount_raw
        try decoded.appendSlice(a, &[_]u8{ 1, 2, 3, 4 }); // inside, outer, unk_outer, open_amount
        for (0..5) |_| try decoded.appendSlice(a, &[_]u8{ 1, 2, 3, 4 });
    }
    const raw_payload = try a.alloc(u8, decoded.items.len);
    defer a.free(raw_payload);
    for (decoded.items, 0..) |b, i| raw_payload[i] = b ^ 0x93;

    const requested = [_]unit.NormalizedCode{
        try unit.NormalizedCode.parse("sz000001"),
        try unit.NormalizedCode.parse("sh600000"),
    };
    var page = try parseRefresh(a, raw_payload, &requested);
    defer page.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), page.records.len);
    try std.testing.expectEqualStrings("000001", &page.records[0].code);
    try std.testing.expectEqual(@as(u16, 1), page.records[0].active);
    try std.testing.expectEqual(@as(u32, 100), page.records[0].update_time_raw);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), page.records[0].last_price, 1e-9);
    try std.testing.expectEqualStrings("600000", &page.records[1].code);
    try std.testing.expectEqual(@as(u8, 1), page.records[1].market_id);
    try std.testing.expectEqual(@as(u32, 200), page.records[1].update_time_raw);

    try std.testing.expectError(error.InvalidData, parseRefresh(a, raw_payload, &.{}));
}

test "legacy quotes reject trailing and truncated records" {
    const a = std.testing.allocator;
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(a);
    try record.appendSlice(a, &[_]u8{ 0, '0', '0', '0', '0', '0', '1', 1, 0 });
    try record.appendSlice(a, &[_]u8{ 10, 0, 0, 0, 0, 0, 0, 0, 0 }); // close + 8 deltas
    try record.appendNTimes(a, 0, 4); // amount
    try record.appendNTimes(a, 0, 4); // inside/outer/unk/open_amount
    try record.appendNTimes(a, 0, 20); // five levels x four varints

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);
    try payload.appendSlice(a, &[_]u8{ 0, 0, 1, 0 });
    try payload.appendSlice(a, record.items);
    const request = [_]unit.NormalizedCode{try unit.NormalizedCode.parse("sz000001")};

    const quotes = try parseLegacy(a, payload.items, &request);
    defer a.free(quotes);
    try std.testing.expectEqual(@as(usize, 1), quotes.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), quotes[0].last_price, 1e-9);

    const sequential = try parseLegacy(a, payload.items, &.{});
    defer a.free(sequential);
    try std.testing.expectEqual(@as(usize, 1), sequential.len);

    try payload.append(a, 0);
    try std.testing.expectError(error.InvalidData, parseLegacy(a, payload.items, &request));
    try std.testing.expectError(error.InvalidData, parseLegacy(a, payload.items, &.{}));
}

test "snapshot marker errors and empty refresh" {
    const a = std.testing.allocator;
    const requested = [_]unit.NormalizedCode{try unit.NormalizedCode.parse("sz000001")};
    // 缺失标记时必须报错
    try std.testing.expectError(error.InvalidData, parseSnapshots(a, &[_]u8{ 0, 0, 1, 0, 0, '0', '0', '0' }, &requested));
    // 只有标记、没有完整记录时也必须报错（这里外来记录校验先失败）
    try std.testing.expectError(error.InvalidData, parseSnapshots(a, &[_]u8{ 0, 0, 1, 0, 0, '0', '0', '0', '0', '0', '1' }, &requested));

    var empty = try parseRefresh(a, &[_]u8{ 0x93, 0x93 }, &requested);
    defer empty.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), empty.records.len);
}
