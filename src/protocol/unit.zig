//! Shared value types and binary primitives for the 7709 protocol.
//!
//! Ported from `eltdx-protocol::unit`.

const std = @import("std");
const Error = @import("error.zig").Error;
const ProtocolError = @import("error.zig").ProtocolError;

pub const SHANGHAI_UTC_OFFSET_SECONDS: i32 = 8 * 60 * 60;
pub const MAX_VARINT_BYTES: usize = 10;

const pricing_etf_prefixes = [_][]const u8{ "15", "16", "50", "51", "52", "53", "56", "58" };
const sh_convertible_prefixes = [_][]const u8{ "110", "113", "118" };
const sz_convertible_prefixes = [_][]const u8{ "123", "127", "128" };

/// 市场 / market identifier used on the wire.
pub const Market = enum(u8) {
    shenzhen = 0,
    shanghai = 1,
    beijing = 2,

    pub fn id(self: Market) u8 {
        return @backingInt(self);
    }

    pub fn asStr(self: Market) []const u8 {
        return switch (self) {
            .shenzhen => "sz",
            .shanghai => "sh",
            .beijing => "bj",
        };
    }

    pub fn fromId(value: i64) Error!Market {
        return switch (value) {
            0 => .shenzhen,
            1 => .shanghai,
            2 => .beijing,
            else => error.InvalidArgument,
        };
    }

    pub fn fromByte(value: u8) Error!Market {
        return fromId(@intCast(value));
    }

    pub fn normalize(value: []const u8) Error!Market {
        const text = std.mem.trim(u8, value, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(text, "sz") or std.mem.eql(u8, text, "0") or
            std.ascii.eqlIgnoreCase(text, "sza") or std.mem.eql(u8, text, "深市")) return .shenzhen;
        if (std.ascii.eqlIgnoreCase(text, "sh") or std.mem.eql(u8, text, "1") or
            std.ascii.eqlIgnoreCase(text, "sha") or std.mem.eql(u8, text, "沪市")) return .shanghai;
        if (std.ascii.eqlIgnoreCase(text, "bj") or std.mem.eql(u8, text, "2") or
            std.ascii.eqlIgnoreCase(text, "bse") or std.mem.eql(u8, text, "北交所")) return .beijing;
        return error.InvalidArgument;
    }
};

/// A normalized security code (`market` + six digit number).
pub const NormalizedCode = struct {
    market: Market,
    number: [6]u8,

    pub fn parse(value: []const u8) Error!NormalizedCode {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len != 6 and trimmed.len != 8) return error.InvalidArgument;
        for (trimmed) |c| if (!std.ascii.isAscii(c)) return error.InvalidArgument;

        var lower: [8]u8 = undefined;
        for (trimmed, 0..) |c, i| lower[i] = std.ascii.toLower(c);

        var market: ?Market = null;
        var number_slice: []const u8 = undefined;
        if (trimmed.len == 8) {
            market = try Market.normalize(lower[0..2]);
            number_slice = lower[2..8];
        } else {
            number_slice = lower[0..6];
        }
        for (number_slice) |c| if (!std.ascii.isDigit(c)) return error.InvalidArgument;
        var number: [6]u8 = undefined;
        @memcpy(&number, number_slice);

        const resolved: Market = market orelse blk: {
            if (std.mem.startsWith(u8, &number, "92")) break :blk Market.beijing;
            if (number[0] == '1' and startsAny(&number, &sh_convertible_prefixes)) break :blk Market.shanghai;
            break :blk switch (number[0]) {
                '5', '6', '9' => Market.shanghai,
                '0', '1', '2', '3' => Market.shenzhen,
                '4', '8' => Market.beijing,
                else => return error.InvalidArgument,
            };
        };
        return .{ .market = resolved, .number = number };
    }

    pub fn fromParts(market: Market, number: []const u8) Error!NormalizedCode {
        if (number.len != 6) return error.InvalidArgument;
        for (number) |c| if (!std.ascii.isDigit(c)) return error.InvalidArgument;
        var result: NormalizedCode = .{ .market = market, .number = undefined };
        @memcpy(&result.number, number);
        return result;
    }

    pub fn fullCode(self: NormalizedCode, buf: *[8]u8) []const u8 {
        @memcpy(buf[0..2], self.market.asStr());
        @memcpy(buf[2..8], &self.number);
        return buf;
    }

    pub fn isConvertibleBond(self: NormalizedCode) bool {
        return switch (self.market) {
            .shanghai => startsAny(&self.number, &sh_convertible_prefixes),
            .shenzhen => startsAny(&self.number, &sz_convertible_prefixes),
            .beijing => false,
        };
    }

    pub fn eql(a: NormalizedCode, b: NormalizedCode) bool {
        return a.market == b.market and std.mem.eql(u8, &a.number, &b.number);
    }
};

fn startsAny(value: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| if (std.mem.startsWith(u8, value, p)) return true;
    return false;
}

pub const DateParts = struct {
    year: i32,
    month: u8,
    day: u8,

    pub fn new(year: i32, month: u8, day: u8) Error!DateParts {
        if (!isValidDate(year, month, day)) return error.InvalidData;
        return .{ .year = year, .month = month, .day = day };
    }

    pub fn fromYyyymmdd(raw: u32) ?DateParts {
        const year: i32 = @intCast(raw / 10_000);
        const month: u8 = @intCast((raw / 100) % 100);
        const day: u8 = @intCast(raw % 100);
        if (isValidDate(year, month, day)) return .{ .year = year, .month = month, .day = day };
        return null;
    }

    pub fn yyyymmdd(self: DateParts) Error!u32 {
        _ = try new(self.year, self.month, self.day);
        const year: u32 = @intCast(self.year);
        return year * 10_000 + @as(u32, self.month) * 100 + @as(u32, self.day);
    }
};

/// Convert a POSIX timestamp (UTC) to a `YYYYMMDD` value.
pub fn yyyymmddFromUnixSeconds(seconds: i64) Error!u32 {
    // Keep the conversion inside the proleptic Gregorian range supported by
    // `DateParts` (year 1..9999); this also keeps `std.time.epoch` arithmetic
    // bounded for hostile inputs.
    if (seconds < 0 or seconds > 253_402_300_799) return error.InvalidData;
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return @as(u32, year_day.year) * 10_000 +
        @as(u32, @backingInt(month_day.month)) * 100 +
        @as(u32, month_day.day_index) + 1;
}

pub const DateTimeParts = struct {
    date: DateParts,
    hour: u8,
    minute: u8,
    second: u8,
    utc_offset_seconds: ?i32 = null,
};

pub const KlinePeriod = struct {
    raw: u16,
    parameter: u16,

    pub fn normalize(value: []const u8) Error!KlinePeriod {
        const key = std.mem.trim(u8, value, " \t\r\n");
        const known: ?KlinePeriod = if (eqlIgnore(key, "5m") or eqlIgnore(key, "5min"))
            KlinePeriod{ .raw = 0, .parameter = 1 }
        else if (eqlIgnore(key, "15m") or eqlIgnore(key, "15min"))
            .{ .raw = 1, .parameter = 1 }
        else if (eqlIgnore(key, "30m") or eqlIgnore(key, "30min"))
            .{ .raw = 2, .parameter = 1 }
        else if (eqlIgnore(key, "60m") or eqlIgnore(key, "60min") or eqlIgnore(key, "1h") or eqlIgnore(key, "hour"))
            .{ .raw = 3, .parameter = 1 }
        else if (eqlIgnore(key, "day") or eqlIgnore(key, "1d") or eqlIgnore(key, "d") or eqlIgnore(key, "daily"))
            .{ .raw = 4, .parameter = 1 }
        else if (eqlIgnore(key, "week") or eqlIgnore(key, "1w") or eqlIgnore(key, "w"))
            .{ .raw = 5, .parameter = 1 }
        else if (eqlIgnore(key, "month") or eqlIgnore(key, "1mo") or eqlIgnore(key, "mo"))
            .{ .raw = 6, .parameter = 1 }
        else if (eqlIgnore(key, "1m") or eqlIgnore(key, "1min") or eqlIgnore(key, "minute"))
            .{ .raw = 7, .parameter = 1 }
        else if (eqlIgnore(key, "quarter") or eqlIgnore(key, "1q") or eqlIgnore(key, "q"))
            .{ .raw = 10, .parameter = 1 }
        else if (eqlIgnore(key, "year") or eqlIgnore(key, "1y") or eqlIgnore(key, "y"))
            .{ .raw = 11, .parameter = 1 }
        else if (eqlIgnore(key, "flow") or eqlIgnore(key, "fund_flow") or eqlIgnore(key, "zjlx"))
            .{ .raw = 22, .parameter = 1 }
        else
            null;

        if (known) |p| return p;

        const suffix = splitPeriodSuffix(key) orelse return error.InvalidArgument;
        const parameter = std.fmt.parseInt(u16, suffix.number, 10) catch return error.InvalidArgument;
        if (parameter == 0) return error.InvalidArgument;
        if (std.mem.eql(u8, suffix.unit, "m") or std.mem.eql(u8, suffix.unit, "min")) {
            return switch (parameter) {
                1 => .{ .raw = 7, .parameter = 1 },
                5 => .{ .raw = 0, .parameter = 1 },
                15 => .{ .raw = 1, .parameter = 1 },
                30 => .{ .raw = 2, .parameter = 1 },
                60 => .{ .raw = 3, .parameter = 1 },
                else => .{ .raw = 8, .parameter = parameter },
            };
        }
        if (std.mem.eql(u8, suffix.unit, "d")) {
            if (parameter == 1) return .{ .raw = 4, .parameter = 1 };
            return .{ .raw = 9, .parameter = parameter };
        }
        if (std.mem.eql(u8, suffix.unit, "s")) return .{ .raw = 13, .parameter = parameter };
        return error.InvalidArgument;
    }
};

const PeriodSuffix = struct { number: []const u8, unit: []const u8 };
fn splitPeriodSuffix(value: []const u8) ?PeriodSuffix {
    inline for (.{
        .{ "min", "min" },
        .{ "m", "m" },
        .{ "d", "d" },
        .{ "s", "s" },
    }) |entry| {
        const suffix = entry[0];
        if (value.len > suffix.len and std.ascii.endsWithIgnoreCase(value, suffix)) {
            return .{
                .number = value[0 .. value.len - suffix.len],
                .unit = entry[1],
            };
        }
    }
    return null;
}

pub const AdjustMode = enum(u16) {
    none = 0,
    qfq = 1,
    hfq = 2,
    fixed_qfq = 3,
    fixed_hfq = 4,

    pub fn normalize(value: ?[]const u8) Error!AdjustMode {
        const key = if (value) |v| std.mem.trim(u8, v, " \t\r\n") else "";
        if (key.len == 0 or std.ascii.eqlIgnoreCase(key, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(key, "qfq") or std.ascii.eqlIgnoreCase(key, "front")) return .qfq;
        if (std.ascii.eqlIgnoreCase(key, "hfq") or std.ascii.eqlIgnoreCase(key, "back")) return .hfq;
        if (std.ascii.eqlIgnoreCase(key, "fixed_qfq") or std.ascii.eqlIgnoreCase(key, "fixed_front")) return .fixed_qfq;
        if (std.ascii.eqlIgnoreCase(key, "fixed_hfq") or std.ascii.eqlIgnoreCase(key, "fixed_back")) return .fixed_hfq;
        return error.InvalidArgument;
    }
};

pub const KPriceValues = struct {
    current_milli: i64,
    last_close_milli: i64,
    open_milli: i64,
    high_milli: i64,
    low_milli: i64,
};

pub fn littleU16(data: []const u8) Error!u16 {
    if (data.len < 2) return error.UnexpectedEof;
    return std.mem.readInt(u16, data[0..2], .little);
}
pub fn littleU32(data: []const u8) Error!u32 {
    if (data.len < 4) return error.UnexpectedEof;
    return std.mem.readInt(u32, data[0..4], .little);
}
pub fn littleI16(data: []const u8) Error!i16 {
    if (data.len < 2) return error.UnexpectedEof;
    return std.mem.readInt(i16, data[0..2], .little);
}
pub fn littleI32(data: []const u8) Error!i32 {
    if (data.len < 4) return error.UnexpectedEof;
    return std.mem.readInt(i32, data[0..4], .little);
}
pub fn littleF32(data: []const u8) Error!f32 {
    if (data.len < 4) return error.UnexpectedEof;
    return @bitCast(try littleU32(data));
}

/// GBK table: lead 0x81..0xFE, trail 0x40..0xFE, u16 LE codepoint, 0 = unmapped.
const gbk_table = @embedFile("gbk_table.bin");

fn gbkLookup(lead: u8, trail: u8) u16 {
    if (lead < 0x81 or lead > 0xfe) return 0;
    var t: usize = undefined;
    if (trail >= 0x40 and trail <= 0x7e) {
        t = trail - 0x40;
    } else if (trail >= 0x80 and trail <= 0xfe) {
        t = trail - 0x80 + 0x3f;
    } else return 0;
    const index = (@as(usize, lead - 0x81) * 190 + t) * 2;
    return std.mem.readInt(u16, gbk_table[index..][0..2], .little);
}

/// Decode GBK bytes to UTF-8. Invalid double-byte sequences are skipped.
pub fn decodeGbkText(allocator: std.mem.Allocator, data: []const u8) ProtocolError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < data.len) {
        const b = data[i];
        if (b == 0) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            // ASCII (including control characters): keep, caller may trim NULs.
            try out.append(allocator, b);
            i += 1;
            continue;
        }
        if (i + 1 < data.len) {
            const cp = gbkLookup(b, data[i + 1]);
            if (cp != 0) {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(@as(u21, cp), &buf) catch 0;
                if (len > 0) {
                    try out.appendSlice(allocator, buf[0..len]);
                    i += 2;
                    continue;
                }
            }
        }
        i += 1;
    }
    const result = try out.toOwnedSlice(allocator);
    const trimmed = std.mem.trim(u8, result, " \t\r\n\x00");
    if (trimmed.ptr != result.ptr or trimmed.len != result.len) {
        const copy = allocator.dupe(u8, trimmed) catch |err| {
            allocator.free(result);
            return err;
        };
        allocator.free(result);
        return copy;
    }
    return result;
}

/// Decode a fixed-width GBK field: only bytes before the first NUL count.
pub fn decodeGbkField(allocator: std.mem.Allocator, data: []const u8) ProtocolError![]u8 {
    const end = std.mem.indexOfScalar(u8, data, 0) orelse data.len;
    return decodeGbkText(allocator, data[0..end]);
}

pub fn normalizeYyyymmddText(value: []const u8) Error!u32 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    var compact: [8]u8 = undefined;
    var n: usize = 0;
    for (trimmed) |c| {
        if (c == '-') continue;
        if (n >= 8 or !std.ascii.isDigit(c)) return error.InvalidArgument;
        compact[n] = c;
        n += 1;
    }
    if (n != 8) return error.InvalidArgument;
    return std.fmt.parseInt(u32, &compact, 10) catch error.InvalidArgument;
}

/// ZigZag-ish varint used by TDX: first byte holds 6 bits, continuation uses 7.
pub fn consumeVarint(payload: []const u8, offset: usize) Error!VarintResult {
    if (offset >= payload.len) return error.UnexpectedEof;
    var magnitude: u64 = 0;
    var position = offset;
    var shift: u32 = 0;
    var byte_count: usize = 0;
    while (true) {
        if (position >= payload.len) return error.InvalidData;
        if (byte_count >= MAX_VARINT_BYTES) return error.InvalidData;
        const byte = payload[position];
        const part: u64 = if (byte_count == 0)
            @as(u64, byte & 0x3f)
        else blk: {
            const unshifted: u64 = byte & 0x7f;
            if (shift >= 64 or unshifted > (@as(u64, std.math.maxInt(u64)) >> @intCast(shift))) return error.InvalidData;
            break :blk unshifted << @intCast(shift);
        };
        magnitude = std.math.add(u64, magnitude, part) catch return error.InvalidData;
        position += 1;
        byte_count += 1;
        if (byte & 0x80 == 0) break;
        shift = if (byte_count == 1) 6 else shift + 7;
    }
    const is_negative = payload[offset] & 0x40 != 0;
    const value: i64 = if (magnitude == (@as(u64, 1) << 63))
        std.math.minInt(i64)
    else if (magnitude > std.math.maxInt(i64))
        return error.InvalidData
    else if (is_negative)
        -@as(i64, @intCast(magnitude))
    else
        @intCast(magnitude);
    return .{ .value = value, .next = position };
}

pub const VarintResult = struct { value: i64, next: usize };
pub fn consumePrice(payload: []const u8, offset: usize) Error!VarintResult {
    return consumeVarint(payload, offset);
}

pub fn decodeK(payload: []const u8, offset_in: usize) Error!struct { prices: KPriceValues, next: usize } {
    var offset = offset_in;
    const current = try consumePrice(payload, offset);
    offset = current.next;
    const last_close = try consumePrice(payload, offset);
    offset = last_close.next;
    const open = try consumePrice(payload, offset);
    offset = open.next;
    const high = try consumePrice(payload, offset);
    offset = high.next;
    const low = try consumePrice(payload, offset);
    offset = low.next;
    const current_milli = std.math.mul(i64, current.value, 10) catch return error.InvalidData;
    return .{
        .prices = .{
            .current_milli = current_milli,
            .last_close_milli = std.math.mul(i64, add(current.value, last_close.value) catch return error.InvalidData, 10) catch return error.InvalidData,
            .open_milli = std.math.mul(i64, add(current.value, open.value) catch return error.InvalidData, 10) catch return error.InvalidData,
            .high_milli = std.math.mul(i64, add(current.value, high.value) catch return error.InvalidData, 10) catch return error.InvalidData,
            .low_milli = std.math.mul(i64, add(current.value, low.value) catch return error.InvalidData, 10) catch return error.InvalidData,
        },
        .next = offset,
    };
}

pub fn add(a: i64, b: i64) Error!i64 {
    return std.math.add(i64, a, b) catch error.InvalidData;
}
pub fn scale(a: i64, factor: i64) Error!i64 {
    return std.math.mul(i64, a, factor) catch error.InvalidData;
}

pub fn milliToFloat(value: i64) f64 {
    return @as(f64, @floatFromInt(value)) / 1000.0;
}

/// 证券精度注册表。
///
/// `0x044D` 代码表里的 decimal 字段决定价格除数；这里把注册表封装为显式的
/// Zig 结构体，调用方可以自己持有一份，而不是依赖隐式全局可变状态。
pub const DivisorRegistry = struct {
    entries: [8192]Entry = undefined,
    len: usize = 0,

    const Entry = struct { key: u64, decimal: u8 };

    pub fn init() DivisorRegistry {
        return .{};
    }

    pub fn put(self: *DivisorRegistry, code: []const u8, decimal: u8) void {
        const key = keyFromSlice(code);
        for (self.entries[0..self.len]) |*entry| {
            if (entry.key == key) {
                entry.decimal = decimal;
                return;
            }
        }
        if (self.len < self.entries.len) {
            self.entries[self.len] = .{ .key = key, .decimal = decimal };
            self.len += 1;
        }
    }

    pub fn get(self: *const DivisorRegistry, code: []const u8) ?u8 {
        const key = keyFromSlice(code);
        for (self.entries[0..self.len]) |entry| {
            if (entry.key == key) return entry.decimal;
        }
        return null;
    }

    /// 计算价格除数：优先使用注册表中的 decimal，否则按 ETF 前缀启发式。
    pub fn divisor(self: *const DivisorRegistry, code: NormalizedCode) u16 {
        var buf: [8]u8 = undefined;
        if (self.get(code.fullCode(&buf))) |decimal| {
            return decimalDivisor(decimal);
        }
        if (startsAny(&code.number, &pricing_etf_prefixes)) return 10;
        return 1;
    }
};

fn decimalDivisor(decimal: u8) u16 {
    if (decimal <= 2) return 1;
    var value: u32 = 1;
    var places: u8 = 2;
    while (places < decimal) : (places += 1) {
        value = std.math.mul(u32, value, 10) catch return std.math.maxInt(u16);
        if (value > std.math.maxInt(u16)) return std.math.maxInt(u16);
    }
    return @intCast(value);
}

fn keyFromSlice(code: []const u8) u64 {
    var key: u64 = 0;
    for (code) |c| key = key *% 256 +% c;
    return key;
}

/// 默认注册表。库内部解析函数使用它；需要隔离状态的高级用户可使用
/// `DivisorRegistry.init()` 自己的实例。
pub var default_divisor_registry: DivisorRegistry = .{};

/// 使用默认注册表计算价格除数。
pub fn priceDivisor(code: NormalizedCode) u16 {
    return default_divisor_registry.divisor(code);
}

pub fn registerSecurityDecimal(code: []const u8, decimal: u8) void {
    default_divisor_registry.put(code, decimal);
}

/// Compact TDX float used for volume / amount fields.
pub fn getVolume(value: u32) f64 {
    if (value == 0) return 0.0;
    const signed: i32 = @bitCast(value);
    const logpoint: i32 = signed >> 24;
    const hleax: i32 = (signed >> 16) & 0xff;
    const lheax: i32 = (signed >> 8) & 0xff;
    const lleax: i32 = signed & 0xff;
    const base = std.math.pow(f64, 2.0, @as(f64, @floatFromInt(logpoint * 2 - 0x7f)));
    const high = if (hleax > 0x80)
        base * @as(f64, @floatFromInt(64 + (hleax & 0x7f))) / 64.0
    else
        base * @as(f64, @floatFromInt(hleax)) / 128.0;
    const scale_factor: f64 = if (hleax & 0x80 != 0) 2.0 else 1.0;
    const middle = base * @as(f64, @floatFromInt(lheax)) / 32768.0 * scale_factor;
    const low = base * @as(f64, @floatFromInt(lleax)) / 8388608.0 * scale_factor;
    return base + high + middle + low;
}

pub fn decodeKlineTime(raw: []const u8, period_raw: u16) Error!DateTimeParts {
    if (raw.len != 4) return error.InvalidData;
    if (period_raw == 0 or period_raw == 1 or period_raw == 2 or period_raw == 3 or period_raw == 7 or period_raw == 8) {
        const date_packed = try littleU16(raw[0..2]);
        const minute_of_day = try littleU16(raw[2..4]);
        const year: i32 = @as(i32, date_packed >> 11) + 2004;
        const rem: u16 = date_packed % 2048;
        const month: u8 = @intCast(rem / 100);
        const day: u8 = @intCast(rem % 100);
        const date = try DateParts.new(year, month, day);
        if (minute_of_day >= 24 * 60) return error.InvalidData;
        const minute: u16 = minute_of_day % 60;
        const hour: u8 = @intCast(minute_of_day / 60);
        return .{ .date = date, .hour = hour, .minute = @intCast(minute), .second = 0, .utc_offset_seconds = SHANGHAI_UTC_OFFSET_SECONDS };
    }
    if (period_raw == 13) {
        const seconds = try littleU32(raw);
        return shanghaiFromEpoch(seconds);
    }
    const date = DateParts.fromYyyymmdd(try littleU32(raw)) orelse return error.InvalidData;
    return .{ .date = date, .hour = 15, .minute = 0, .second = 0, .utc_offset_seconds = SHANGHAI_UTC_OFFSET_SECONDS };
}

pub fn minuteIndexTotal(index: i64) Error!i64 {
    if (index < 0) return error.InvalidArgument;
    if (index < 120) return 571 + index;
    return std.math.add(i64, index, 661) catch error.InvalidArgument;
}

pub fn minuteIndexLabel(index: i64) Error![5]u8 {
    const total = try minuteIndexTotal(index);
    const parts = try splitMinuteTotal(total);
    var buf: [5]u8 = undefined;
    buf[0] = '0' + parts.hour / 10;
    buf[1] = '0' + parts.hour % 10;
    buf[2] = ':';
    buf[3] = '0' + parts.minute / 10;
    buf[4] = '0' + parts.minute % 10;
    return buf;
}

pub fn minuteIndexDatetime(date: DateParts, index: i64) Error!DateTimeParts {
    const total = try minuteIndexTotal(index);
    const parts = try splitMinuteTotal(total);
    return .{
        .date = date,
        .hour = parts.hour,
        .minute = parts.minute,
        .second = 0,
        .utc_offset_seconds = SHANGHAI_UTC_OFFSET_SECONDS,
    };
}

const HourMinute = struct { hour: u8, minute: u8 };

fn splitMinuteTotal(total: i64) Error!HourMinute {
    if (total < 0 or total >= 24 * 60) return error.InvalidData;
    return .{
        .hour = @intCast(@divTrunc(total, 60)),
        .minute = @intCast(@mod(total, 60)),
    };
}

pub fn minuteOfDayLabel(value: u16, with_seconds: ?u8, buf: *[8]u8) []const u8 {
    const hour = value / 60;
    const minute = value % 60;
    buf[0] = '0' + @as(u8, @intCast(hour / 10));
    buf[1] = '0' + @as(u8, @intCast(hour % 10));
    buf[2] = ':';
    buf[3] = '0' + @as(u8, @intCast(minute / 10));
    buf[4] = '0' + @as(u8, @intCast(minute % 10));
    if (with_seconds) |s| {
        buf[5] = ':';
        buf[6] = '0' + s / 10;
        buf[7] = '0' + s % 10;
        return buf[0..8];
    }
    return buf[0..5];
}

fn shanghaiFromEpoch(seconds: u32) Error!DateTimeParts {
    const days = seconds / 86400;
    const day_seconds = seconds % 86400;
    var date = DateParts{ .year = 2003, .month = 12, .day = 31 };
    var remaining = days;
    while (remaining > 0) {
        const dim = monthLength(date.year, date.month);
        const after_current = dim - @as(u32, date.day);
        if (remaining <= after_current) {
            date.day = @intCast(@as(u32, date.day) + remaining);
            remaining = 0;
        } else {
            remaining -= after_current + 1;
            date.day = 1;
            if (date.month == 12) {
                date.month = 1;
                date.year += 1;
            } else date.month += 1;
        }
    }
    return .{
        .date = try DateParts.new(date.year, date.month, date.day),
        .hour = @intCast(day_seconds / 3600),
        .minute = @intCast((day_seconds % 3600) / 60),
        .second = @intCast(day_seconds % 60),
        .utc_offset_seconds = SHANGHAI_UTC_OFFSET_SECONDS,
    };
}

fn monthLength(year: i32, month: u8) u32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

fn isLeapYear(year: i32) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

fn isValidDate(year: i32, month: u8, day: u8) bool {
    if (year < 1 or year > 9999 or month < 1 or month > 12 or day == 0) return false;
    return day <= monthLength(year, month);
}

fn eqlIgnore(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

pub fn floorDiv(value: i64, divisor: i64) Error!i64 {
    if (divisor <= 0) return error.InvalidData;
    const quotient = @divTrunc(value, divisor);
    const remainder = @rem(value, divisor);
    return if (remainder < 0) quotient - 1 else quotient;
}

pub fn scaledPrice(current_milli: i64, delta: i64, divisor: i64) Error!i64 {
    return floorDiv(try add(current_milli, try scale(delta, 10)), divisor);
}

/// 分时价格：value 先 ×10 再按 divisor 向下取整（对应 Rust `checked_scale`）。
pub fn minutePriceMilli(value: i64, divisor: i64) Error!i64 {
    return floorDiv(try scale(value, 10), divisor);
}

pub fn quotePrice(raw: i64, divisor: i64) Error!f64 {
    return milliToFloat(try floorDiv(try scale(raw, 10), divisor));
}

/// Python-compatible round-half-to-even.
pub fn pythonRoundToI64(value: f64) Error!i64 {
    const min_f: f64 = -9223372036854775808.0;
    const max_f: f64 = 9223372036854775808.0;
    if (!std.math.isFinite(value) or value < min_f or value >= max_f) return error.InvalidData;
    const truncated_f = @trunc(value);
    const truncated: i64 = @intFromFloat(truncated_f);
    const fraction = value - truncated_f;
    const magnitude = @abs(fraction);
    if (magnitude < 0.5 or (magnitude == 0.5 and @mod(truncated, 2) == 0)) return truncated;
    if (fraction < 0) return std.math.sub(i64, truncated, 1) catch error.InvalidData;
    return std.math.add(i64, truncated, 1) catch error.InvalidData;
}

pub fn encodeHex(allocator: std.mem.Allocator, data: []const u8) ProtocolError![]u8 {
    const output_len = std.math.mul(usize, data.len, 2) catch return error.LimitExceeded;
    const out = try allocator.alloc(u8, output_len);
    const digits = "0123456789abcdef";
    for (data, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0xf];
    }
    return out;
}

test "varint round trip" {
    for ([_]i64{ 0, 1, 63, 64, 1000, -1, -64, -65, -100000 }) |value| {
        var buf: [16]u8 = undefined;
        // encode using the same scheme
        var magnitude: u64 = @intCast(if (value < 0) -@as(i128, value) else value);
        var pos: usize = 0;
        var first = true;
        while (true) {
            var byte: u8 = 0;
            if (first) {
                byte = @intCast(magnitude & 0x3f);
                magnitude >>= 6;
                if (value < 0) byte |= 0x40;
                first = false;
            } else {
                byte = @intCast(magnitude & 0x7f);
                magnitude >>= 7;
            }
            if (magnitude != 0) byte |= 0x80;
            buf[pos] = byte;
            pos += 1;
            if (magnitude == 0) break;
        }
        const decoded = try consumeVarint(buf[0..pos], 0);
        try std.testing.expectEqual(value, decoded.value);
        try std.testing.expectEqual(pos, decoded.next);
    }
}

test "getVolume special values" {
    try std.testing.expectEqual(@as(f64, 0), getVolume(0));
    try std.testing.expectEqual(@as(f64, 2), getVolume(0x40000000));
}

// ---------------------------------------------------------------------------
// Additional frozen vectors ported from upstream `unit.rs` tests.
// ---------------------------------------------------------------------------

test "markets and codes with beijing precedence" {
    try std.testing.expectEqual(Market.shenzhen, try Market.normalize(" 深市 "));
    try std.testing.expectEqual(Market.shanghai, try Market.normalize("SHA"));
    try std.testing.expectEqual(Market.beijing, try Market.fromId(2));

    const bse = try NormalizedCode.parse("920001");
    try std.testing.expectEqual(Market.beijing, bse.market);
    try std.testing.expectEqualStrings("920001", &bse.number);

    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("sh900901", (try NormalizedCode.parse("900901")).fullCode(&buf));
    try std.testing.expectEqualStrings("bj920001", (try NormalizedCode.parse("bj920001")).fullCode(&buf));
    try std.testing.expectEqualStrings("sz400001", (try NormalizedCode.parse("sz400001")).fullCode(&buf));
}

test "signed tdx varints" {
    const cases = [_]struct { bytes: []const u8, value: i64 }{
        .{ .bytes = &[_]u8{0x01}, .value = 1 },
        .{ .bytes = &[_]u8{0x41}, .value = -1 },
        .{ .bytes = &[_]u8{ 0x81, 0x01 }, .value = 65 },
    };
    for (cases) |case| {
        const decoded = try consumeVarint(case.bytes, 0);
        try std.testing.expectEqual(case.value, decoded.value);
        try std.testing.expectEqual(case.bytes.len, decoded.next);
    }
    try std.testing.expectError(error.InvalidData, consumeVarint(&[_]u8{0x80}, 0));
    try std.testing.expectError(error.UnexpectedEof, consumeVarint(&[_]u8{}, 0));
}

test "periods and adjustments normalization" {
    try std.testing.expectEqual(KlinePeriod{ .raw = 4, .parameter = 1 }, try KlinePeriod.normalize("daily"));
    try std.testing.expectEqual(KlinePeriod{ .raw = 8, .parameter = 10 }, try KlinePeriod.normalize("10m"));
    try std.testing.expectEqual(KlinePeriod{ .raw = 9, .parameter = 2 }, try KlinePeriod.normalize("2d"));
    try std.testing.expectEqual(KlinePeriod{ .raw = 13, .parameter = 5 }, try KlinePeriod.normalize("5s"));
    try std.testing.expectEqual(AdjustMode.fixed_qfq, try AdjustMode.normalize("fixed_front"));
    try std.testing.expectError(error.InvalidArgument, AdjustMode.normalize("bogus"));
}

test "kline time forms and minute labels" {
    const date_packed: u16 = ((2026 - 2004) << 11) + 8 * 100 + 14;
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u16, raw[0..2], date_packed, .little);
    std.mem.writeInt(u16, raw[2..4], 9 * 60 + 31, .little);
    const minute = try decodeKlineTime(&raw, 0);
    try std.testing.expectEqual(@as(i32, 2026), minute.date.year);
    try std.testing.expectEqual(@as(u8, 8), minute.date.month);
    try std.testing.expectEqual(@as(u8, 14), minute.date.day);
    try std.testing.expectEqual(@as(u8, 9), minute.hour);
    try std.testing.expectEqual(@as(u8, 31), minute.minute);
    try std.testing.expectEqual(SHANGHAI_UTC_OFFSET_SECONDS, minute.utc_offset_seconds.?);

    const second = try decodeKlineTime(&[_]u8{ 0x85, 0x51, 0x01, 0x00 }, 13); // 86405 LE
    try std.testing.expectEqual(@as(i32, 2004), second.date.year);
    try std.testing.expectEqual(@as(u8, 5), second.second);

    const day = try decodeKlineTime(&[_]u8{ 0x9e, 0x26, 0x35, 0x01 }, 4);
    try std.testing.expectEqual(@as(u8, 15), day.hour);
    try std.testing.expectEqual(@as(u8, 0), day.minute);

    try std.testing.expectEqualStrings("09:31", &try minuteIndexLabel(0));
    try std.testing.expectEqualStrings("11:30", &try minuteIndexLabel(119));
    try std.testing.expectEqualStrings("13:01", &try minuteIndexLabel(120));
    try std.testing.expectError(error.InvalidArgument, minuteIndexLabel(-1));
}

test "gbk field stops at first nul and ignores trailing garbage" {
    const a = std.testing.allocator;
    var field: [64]u8 = undefined;
    @memset(&field, 0);
    @memcpy(field[0..8], &[_]u8{ 0xc8, 0xc8, 0xb5, 0xe3, 0xcc, 0xe2, 0xb2, 0xc4 });
    field[63] = 'G';
    const decoded = try decodeGbkField(a, &field);
    defer a.free(decoded);
    try std.testing.expectEqualStrings("热点题材", decoded);

    const ascii = try decodeGbkField(a, "000988.txt");
    defer a.free(ascii);
    try std.testing.expectEqualStrings("000988.txt", ascii);
}

test "gbk text ignores malformed bytes and removes nuls" {
    const a = std.testing.allocator;
    const decoded = try decodeGbkText(a, &[_]u8{ ' ', 0xc9, 0xee, 0xff, 0xca, 0xd0, 0, ' ' });
    defer a.free(decoded);
    try std.testing.expectEqualStrings("深市", decoded);
}

test "bare code inference, period suffix and decimal divisor edges" {
    try std.testing.expectEqual(Market.shanghai, (try NormalizedCode.parse("510300")).market);
    try std.testing.expectEqual(Market.shanghai, (try NormalizedCode.parse("588000")).market);
    try std.testing.expectEqual(Market.beijing, (try NormalizedCode.parse("430047")).market);
    try std.testing.expectEqual(Market.beijing, (try NormalizedCode.parse("830799")).market);
    try std.testing.expectError(error.InvalidArgument, NormalizedCode.parse("12345"));

    try std.testing.expectEqual(KlinePeriod{ .raw = 8, .parameter = 10 }, try KlinePeriod.normalize("10M"));
    try std.testing.expectEqual(KlinePeriod{ .raw = 8, .parameter = 10 }, try KlinePeriod.normalize("10MIN"));
    try std.testing.expectEqual(KlinePeriod{ .raw = 0, .parameter = 1 }, try KlinePeriod.normalize("5Min"));
    try std.testing.expectEqual(KlinePeriod{ .raw = 7, .parameter = 1 }, try KlinePeriod.normalize("1MIN"));
    try std.testing.expectEqual(KlinePeriod{ .raw = 9, .parameter = 2 }, try KlinePeriod.normalize("2D"));
    try std.testing.expectError(error.InvalidArgument, KlinePeriod.normalize("0m"));
    try std.testing.expectError(error.InvalidArgument, KlinePeriod.normalize("m"));

    var registry = DivisorRegistry.init();
    const code = try NormalizedCode.parse("sh600000");
    registry.put("sh600000", 5);
    try std.testing.expectEqual(@as(u16, 1000), registry.divisor(code));
    registry.put("sh600000", 6);
    try std.testing.expectEqual(@as(u16, 10000), registry.divisor(code));
    registry.put("sh600000", 255);
    try std.testing.expectEqual(std.math.maxInt(u16), registry.divisor(code));
}

test "time conversions reject out-of-range values" {
    try std.testing.expectEqual(@as(u32, 19700101), try yyyymmddFromUnixSeconds(0));
    try std.testing.expectEqual(@as(u32, 20240513), try yyyymmddFromUnixSeconds(1_715_558_400));
    try std.testing.expectError(error.InvalidData, yyyymmddFromUnixSeconds(-1));
    try std.testing.expectError(error.InvalidData, yyyymmddFromUnixSeconds(253_402_300_800));

    var raw: [4]u8 = undefined;
    const date_packed: u16 = ((2026 - 2004) << 11) + 8 * 100 + 14;
    std.mem.writeInt(u16, raw[0..2], date_packed, .little);
    std.mem.writeInt(u16, raw[2..4], 24 * 60, .little);
    try std.testing.expectError(error.InvalidData, decodeKlineTime(&raw, 0));

    try std.testing.expectError(error.InvalidData, minuteIndexLabel(779));
    const date = try DateParts.new(2026, 5, 11);
    try std.testing.expectError(error.InvalidData, minuteIndexDatetime(date, 779));
    try std.testing.expectEqualStrings("15:00", &try minuteIndexLabel(239));
}

test "price divisor and volume semantics" {
    const etf = try NormalizedCode.parse("sh510300");
    const stock = try NormalizedCode.parse("sz000001");
    try std.testing.expectEqual(@as(u16, 10), priceDivisor(etf));
    try std.testing.expectEqual(@as(u16, 1), priceDivisor(stock));
    try std.testing.expectEqual(@as(f64, 0), getVolume(0));
}

test "bare convertible codes select correct market and registry overrides divisor" {
    defer default_divisor_registry = .{};
    for ([_][]const u8{ "110076", "113692", "118075" }) |code| {
        try std.testing.expectEqual(Market.shanghai, (try NormalizedCode.parse(code)).market);
    }
    for ([_][]const u8{ "123288", "127089", "128136" }) |code| {
        try std.testing.expectEqual(Market.shenzhen, (try NormalizedCode.parse(code)).market);
    }
    try std.testing.expectEqual(Market.shenzhen, (try NormalizedCode.parse("sz113692")).market);

    const bond = try NormalizedCode.parse("sh118076");
    try std.testing.expectEqual(@as(u16, 1), priceDivisor(bond));
    registerSecurityDecimal("sh118076", 4);
    try std.testing.expectEqual(@as(u16, 100), priceDivisor(bond));
}
