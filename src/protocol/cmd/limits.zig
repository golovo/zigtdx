//! 0x0452 特殊品种涨跌停限制.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const reg = @import("registry.zig");
const unit = @import("../unit.zig");
const frame = @import("../frame.zig");

pub const RECORD_SIZE: usize = 13;

pub const SpecialLimit = struct {
    market_id: u8,
    market: ?unit.Market,
    code_num: u32,
    code: [6]u8,
    upper_price: f32,
    lower_price: f32,
};

pub const LimitPage = struct {
    records: []SpecialLimit,
    raw_payload: []const u8,
    pub fn deinit(self: *LimitPage, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        allocator.free(self.raw_payload);
    }
};

pub fn frameRequest(allocator: std.mem.Allocator, msg_id: u32, start_index: u16) ProtocolError!frame.RequestFrame {
    var data: [14]u8 = undefined;
    @memset(&data, 0);
    std.mem.writeInt(u16, data[0..2], start_index, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.special_limits, &data);
}

pub fn parse(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!LimitPage {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (payload.len != 2 + count * RECORD_SIZE) return error.InvalidData;
    const records = try allocator.alloc(SpecialLimit, count);
    errdefer allocator.free(records);
    var offset: usize = 2;
    for (0..count) |i| {
        const record = payload[offset .. offset + RECORD_SIZE];
        offset += RECORD_SIZE;
        const market_id = record[0];
        const code_num = try unit.littleU32(record[1..5]);
        if (code_num > 999_999) return error.InvalidData;
        var code: [6]u8 = undefined;
        var value = code_num;
        for (0..6) |j| {
            const index = 5 - j;
            code[index] = '0' + @as(u8, @intCast(value % 10));
            value /= 10;
        }
        records[i] = .{
            .market_id = market_id,
            .market = unit.Market.fromByte(market_id) catch null,
            .code_num = code_num,
            .code = code,
            .upper_price = try unit.littleF32(record[5..9]),
            .lower_price = try unit.littleF32(record[9..13]),
        };
    }
    const raw_payload = try allocator.dupe(u8, payload);
    return .{ .records = records, .raw_payload = raw_payload };
}

test "special limits rejects oversized code numbers" {
    const a = std.testing.allocator;
    var payload: [2 + RECORD_SIZE]u8 = undefined;
    @memset(&payload, 0);
    payload[0] = 1;
    std.mem.writeInt(u32, payload[3..7], 1_000_000, .little);
    try std.testing.expectError(error.InvalidData, parse(a, &payload));

    var zero: [2 + RECORD_SIZE]u8 = undefined;
    @memset(&zero, 0);
    zero[0] = 1;
    var page = try parse(a, &zero);
    defer page.deinit(a);
    try std.testing.expectEqualStrings("000000", &page.records[0].code);
}

test "special limits frozen record" {
    const a = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);
    try payload.appendSlice(a, &[_]u8{ 1, 0, 0 });
    var num: [4]u8 = undefined;
    std.mem.writeInt(u32, &num, 123054, .little);
    try payload.appendSlice(a, &num);
    var upper: [4]u8 = undefined;
    std.mem.writeInt(u32, &upper, @bitCast(@as(f32, 212.531)), .little);
    try payload.appendSlice(a, &upper);
    var lower: [4]u8 = undefined;
    std.mem.writeInt(u32, &lower, @bitCast(@as(f32, 141.687)), .little);
    try payload.appendSlice(a, &lower);
    var page = try parse(a, payload.items);
    defer page.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), page.records.len);
    try std.testing.expectEqualStrings("123054", &page.records[0].code);
    try std.testing.expectEqual(@as(f32, 212.531), page.records[0].upper_price);
}
