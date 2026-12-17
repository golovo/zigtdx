//! 0x044D 代码表 / 0x044E 代码数量.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const CODE_RECORD_SIZE: usize = 37;
pub const DEFAULT_CODE_PAGE_SIZE: u16 = 1600;
pub const MAX_CODE_PAGE_SIZE: u16 = 1600;

pub const SecurityCategory = enum {
    index,
    etf,
    a_share,
    b_share,
    private_convertible_bond,
    bond,
    unknown,

    pub fn asStr(self: SecurityCategory) []const u8 {
        return @tagName(self);
    }
};

pub const SecurityBoard = enum {
    sse_main_board,
    sse_star_market,
    szse_main_board,
    szse_chinext,
    bse_listed_stock,
    none,

    pub fn asStr(self: SecurityBoard) []const u8 {
        return @tagName(self);
    }
};

pub const SecurityCode = struct {
    market: unit.Market,
    code: [6]u8,
    name: []const u8,
    multiple: u16,
    decimal: u8,
    previous_close_price: f32,
    volume_ratio_base: f32,
    category: SecurityCategory,
    board: SecurityBoard,

    pub fn fullCode(self: SecurityCode, buf: *[8]u8) []const u8 {
        @memcpy(buf[0..2], self.market.asStr());
        @memcpy(buf[2..8], &self.code);
        return buf;
    }
};

pub fn countFrame(allocator: std.mem.Allocator, msg_id: u32, market: unit.Market, client_date: u32) ProtocolError!frame.RequestFrame {
    var data: [6]u8 = undefined;
    std.mem.writeInt(u16, data[0..2], market.id(), .little);
    std.mem.writeInt(u32, data[2..6], client_date, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.security_count, &data);
}

pub fn listFrame(allocator: std.mem.Allocator, msg_id: u32, market: unit.Market, start: u32, limit: u16) ProtocolError!frame.RequestFrame {
    if (limit > MAX_CODE_PAGE_SIZE) return error.InvalidArgument;
    var data: [14]u8 = undefined;
    std.mem.writeInt(u16, data[0..2], market.id(), .little);
    std.mem.writeInt(u32, data[2..6], start, .little);
    std.mem.writeInt(u32, data[6..10], limit, .little);
    @memset(data[10..14], 0);
    return frame.RequestFrame.owned(allocator, msg_id, reg.security_list, &data);
}

pub fn parseCount(payload: []const u8) ProtocolError!u16 {
    if (payload.len < 2) return error.InvalidData;
    return unit.littleU16(payload[0..2]);
}

pub fn parseList(allocator: std.mem.Allocator, payload: []const u8, market: unit.Market) ProtocolError![]SecurityCode {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    const expected = 2 + count * CODE_RECORD_SIZE;
    if (payload.len != expected) return error.InvalidData;
    var items: std.ArrayList(SecurityCode) = .empty;
    errdefer {
        for (items.items) |*item| allocator.free(item.name);
        items.deinit(allocator);
    }
    for (0..count) |i| {
        const record = payload[2 + i * CODE_RECORD_SIZE .. 2 + (i + 1) * CODE_RECORD_SIZE];
        var code: [6]u8 = undefined;
        for (0..6) |j| {
            if (!std.ascii.isDigit(record[j])) return error.InvalidData;
            code[j] = record[j];
        }
        const category = classifySecurity(market, &code);
        const name = try unit.decodeGbkField(allocator, record[8..24]);
        errdefer allocator.free(name);
        try items.append(allocator, .{
            .market = market,
            .code = code,
            .name = name,
            .multiple = try unit.littleU16(record[6..8]),
            .decimal = record[28],
            .previous_close_price = try unit.littleF32(record[29..33]),
            .volume_ratio_base = try unit.littleF32(record[24..28]),
            .category = category,
            .board = classifyBoard(market, &code, category),
        });
    }
    for (items.items) |item| {
        var full_buf: [8]u8 = undefined;
        unit.registerSecurityDecimal(item.fullCode(&full_buf), item.decimal);
    }
    return items.toOwnedSlice(allocator);
}

pub fn freeList(allocator: std.mem.Allocator, items: []SecurityCode) void {
    for (items) |*item| allocator.free(item.name);
    allocator.free(items);
}

fn starts(value: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, value, prefix);
}
fn startsAny(value: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| if (starts(value, p)) return true;
    return false;
}

pub fn classifySecurity(market: unit.Market, code: []const u8) SecurityCategory {
    if ((market == .shanghai and startsAny(code, &[_][]const u8{ "000", "880", "881", "999" })) or
        (market == .shenzhen and starts(code, "399")) or
        (market == .beijing and starts(code, "899"))) return .index;
    if ((market == .shanghai and startsAny(code, &[_][]const u8{ "510", "511", "512", "513", "515", "516", "517", "518", "520", "560", "561", "562", "563", "588" })) or
        (market == .shenzhen and (starts(code, "158") or starts(code, "159")))) return .etf;
    if (market == .shanghai and startsAny(code, &[_][]const u8{ "600", "601", "603", "605", "688", "689" })) return .a_share;
    if (market == .shenzhen and (startsAny(code, &[_][]const u8{ "000", "001", "002", "003", "004" }) or starts(code, "30"))) return .a_share;
    if (market == .beijing and starts(code, "92")) return .a_share;
    if ((market == .shanghai and starts(code, "900")) or
        (market == .shenzhen and starts(code, "20") and code.len >= 3 and std.ascii.isDigit(code[2]))) return .b_share;
    if (market == .beijing and starts(code, "810")) return .private_convertible_bond;
    if (market == .beijing and starts(code, "821")) return .bond;
    return .unknown;
}

pub fn classifyBoard(market: unit.Market, code: []const u8, category: SecurityCategory) SecurityBoard {
    if (category != .a_share) return .none;
    if (market == .shanghai and startsAny(code, &[_][]const u8{ "600", "601", "603", "605" })) return .sse_main_board;
    if (market == .shanghai and (starts(code, "688") or starts(code, "689"))) return .sse_star_market;
    if (market == .shenzhen and startsAny(code, &[_][]const u8{ "000", "001", "002", "003", "004" })) return .szse_main_board;
    if (market == .shenzhen and starts(code, "30")) return .szse_chinext;
    if (market == .beijing and starts(code, "92")) return .bse_listed_stock;
    return .none;
}

test "security request wire data" {
    var count = try countFrame(std.testing.allocator, 3, .shenzhen, 20_260_519);
    defer count.deinit(std.testing.allocator);
    // payload is embedded in the encoded frame at offset 12
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try count.encode(std.testing.allocator, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0xa7, 0x26, 0x35, 0x01 }, out.items[12..]);

    var out2: std.ArrayList(u8) = .empty;
    defer out2.deinit(std.testing.allocator);
    var list = try listFrame(std.testing.allocator, 4, .beijing, 0, 1600);
    defer list.deinit(std.testing.allocator);
    try list.encode(std.testing.allocator, &out2);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 2, 0, 0, 0, 0, 0, 0x40, 0x06, 0, 0, 0, 0, 0, 0 }, out2.items[12..]);
}

fn parseListAndFree(allocator: std.mem.Allocator, payload: []const u8) !void {
    const items = try parseList(allocator, payload, .shenzhen);
    freeList(allocator, items);
}

test "parse security list rejects bad lengths and rolls back on allocation failure" {
    const a = std.testing.allocator;
    var payload: [2 + 2 * CODE_RECORD_SIZE]u8 = undefined;
    @memset(&payload, 0);
    std.mem.writeInt(u16, payload[0..2], 2, .little);
    for (0..2) |i| {
        const record = payload[2 + i * CODE_RECORD_SIZE .. 2 + (i + 1) * CODE_RECORD_SIZE];
        @memcpy(record[0..6], if (i == 0) "000001" else "000002");
        const name = if (i == 0) "AAA" else "BBB";
        @memcpy(record[8 .. 8 + name.len], name);
        record[28] = 2;
    }
    try std.testing.checkAllAllocationFailures(a, parseListAndFree, .{&payload});

    try std.testing.expectError(error.InvalidData, parseList(a, payload[0 .. payload.len - 1], .shenzhen));
    var bad = payload;
    bad[3] = 'x';
    try std.testing.expectError(error.InvalidData, parseList(a, &bad, .shenzhen));
}

test "parse security list record" {
    var record: [37]u8 = undefined;
    @memset(&record, 0);
    @memcpy(record[0..6], "000001");
    std.mem.writeInt(u16, record[6..8], 100, .little);
    @memcpy(record[8..16], &[_]u8{ 0xc6, 0xbd, 0xb0, 0xb2, 0xd2, 0xf8, 0xd0, 0xd0 });
    record[28] = 2;
    std.mem.writeInt(u32, record[29..33], @bitCast(@as(f32, 10.99)), .little);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(std.testing.allocator);
    try payload.appendSlice(std.testing.allocator, &[_]u8{ 1, 0 });
    try payload.appendSlice(std.testing.allocator, &record);
    const items = try parseList(std.testing.allocator, payload.items, .shenzhen);
    defer freeList(std.testing.allocator, items);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("平安银行", items[0].name);
    try std.testing.expectEqual(SecurityCategory.a_share, items[0].category);
    try std.testing.expectEqual(SecurityBoard.szse_main_board, items[0].board);
}
