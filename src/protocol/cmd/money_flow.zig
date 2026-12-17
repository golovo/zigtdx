//! 0x0FFC 资金流向日数据.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const unit = @import("../unit.zig");
const reg = @import("registry.zig");
const frame = @import("../frame.zig");

pub const HEADER_SIZE: usize = 0x28;
pub const RECORD_SIZE: usize = 0x58;
pub const REQUEST_DATA_SIZE: usize = 38;
pub const ROUTE: u8 = 0x7e;
pub const CHANNEL: u8 = 0x2d;

pub const MoneyFlowRecord = struct {
    date_raw: u32,
    date: ?unit.DateParts,
    raw: [21]u32,
    total_amount: f32,
    buckets: [16]u16,
    main_net: f64,
    main_ratio: f64,
    main_buy_net: f64,
    main_buy_ratio: f64,
    main_buy_super_large_net: f64,
    main_buy_large_net: f64,
    main_buy_medium_net: f64,
    main_buy_small_net: f64,
    main_super_large_net: f64,
    main_large_net: f64,
    main_medium_net: f64,
    main_small_net: f64,
};

pub const MoneyFlowBlock = struct {
    market: ?unit.Market,
    code: [6]u8,
    records: []MoneyFlowRecord,
};

pub const MoneyFlowBatch = struct {
    blocks: []MoneyFlowBlock,
    raw_payload: []const u8,
    pub fn deinit(self: *MoneyFlowBatch, allocator: std.mem.Allocator) void {
        for (self.blocks) |*block| allocator.free(block.records);
        allocator.free(self.blocks);
        allocator.free(self.raw_payload);
    }
};

pub fn frameRequest(allocator: std.mem.Allocator, msg_id: u32, code: unit.NormalizedCode) ProtocolError!frame.RequestFrame {
    var data: [REQUEST_DATA_SIZE]u8 = undefined;
    @memset(&data, 0);
    data[0] = code.market.id();
    @memcpy(data[2..8], &code.number);
    const wire_msg_id: u32 = @as(u32, msg_id & 0xff) |
        (@as(u32, CHANNEL) << 8) |
        (@as(u32, ROUTE) << 16);
    return frame.RequestFrame.owned(allocator, wire_msg_id, reg.money_flow, &data);
}

pub fn parse(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!MoneyFlowBatch {
    if (payload.len < HEADER_SIZE) return error.InvalidData;
    var blocks: std.ArrayList(MoneyFlowBlock) = .empty;
    errdefer {
        for (blocks.items) |*b| allocator.free(b.records);
        blocks.deinit(allocator);
    }
    var offset: usize = 0;
    while (offset < payload.len) {
        if (offset + HEADER_SIZE > payload.len) return error.InvalidData;
        const header = payload[offset .. offset + HEADER_SIZE];
        const market = unit.Market.fromByte(header[0]) catch null;
        var code: [6]u8 = undefined;
        for (header[2..8], 0..) |c, i| {
            if (!std.ascii.isDigit(c)) return error.InvalidData;
            code[i] = c;
        }
        const reported_count: usize = try unit.littleU16(header[0x26..0x28]);
        const available = (payload.len - offset - HEADER_SIZE) / RECORD_SIZE;
        const count = if (reported_count == 0) available else reported_count;
        const records_end = offset + HEADER_SIZE + count * RECORD_SIZE;
        if (records_end > payload.len) return error.InvalidData;
        const records = try allocator.alloc(MoneyFlowRecord, count);
        errdefer allocator.free(records);
        for (0..count) |i| {
            const start = offset + HEADER_SIZE + i * RECORD_SIZE;
            records[i] = try parseRecord(payload[start .. start + RECORD_SIZE]);
        }
        try blocks.append(allocator, .{ .market = market, .code = code, .records = records });
        offset = records_end;
    }
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_blocks = try blocks.toOwnedSlice(allocator);
    return .{ .blocks = owned_blocks, .raw_payload = raw_payload };
}

fn parseRecord(record: []const u8) !MoneyFlowRecord {
    const date_raw = try unit.littleU32(record[0..4]);
    var raw: [21]u32 = undefined;
    for (0..21) |i| raw[i] = try unit.littleU32(record[4 + i * 4 .. 8 + i * 4]);
    const total_amount = try unit.littleF32(record[8..12]);
    var buckets: [16]u16 = undefined;
    for (0..8) |i| {
        const packed_value = raw[10 + i];
        buckets[i * 2] = @truncate(packed_value);
        buckets[i * 2 + 1] = @truncate(packed_value >> 16);
    }
    const B = struct {
        fn b(v: u16) f64 {
            return @floatFromInt(v);
        }
    };
    const bucket = B.b(buckets[0]) - B.b(buckets[1]) + B.b(buckets[4]) - B.b(buckets[5]);
    const main_buy_bucket = B.b(buckets[2]) - B.b(buckets[3]) + B.b(buckets[6]) - B.b(buckets[7]) +
        B.b(buckets[10]) - B.b(buckets[11]) + B.b(buckets[14]) - B.b(buckets[15]);
    const scale: f64 = @as(f64, total_amount) / 50_000.0;
    return .{
        .date_raw = date_raw,
        .date = unit.DateParts.fromYyyymmdd(date_raw),
        .raw = raw,
        .total_amount = total_amount,
        .buckets = buckets,
        .main_net = bucket / 50_000.0 * @as(f64, total_amount),
        .main_ratio = bucket / 500.0,
        .main_buy_net = main_buy_bucket / 50_000.0 * @as(f64, total_amount),
        .main_buy_ratio = main_buy_bucket / 500.0,
        .main_buy_super_large_net = (B.b(buckets[2]) - B.b(buckets[3])) * scale,
        .main_buy_large_net = (B.b(buckets[6]) - B.b(buckets[7])) * scale,
        .main_buy_medium_net = (B.b(buckets[10]) - B.b(buckets[11])) * scale,
        .main_buy_small_net = (B.b(buckets[14]) - B.b(buckets[15])) * scale,
        .main_super_large_net = (B.b(buckets[0]) - B.b(buckets[1])) * scale,
        .main_large_net = (B.b(buckets[4]) - B.b(buckets[5])) * scale,
        .main_medium_net = (B.b(buckets[8]) - B.b(buckets[9])) * scale,
        .main_small_net = (B.b(buckets[12]) - B.b(buckets[13])) * scale,
    };
}

test "money flow request wire layout and five-record body" {
    const a = std.testing.allocator;
    var req = try frameRequest(a, 1, try unit.NormalizedCode.parse("sz000063"));
    defer req.deinit(a);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    try req.encode(a, &wire);
    try std.testing.expectEqual(@as(usize, 50), wire.items.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x0c, 0x01, 0x2d, 0x7e, 0, 1, 0x28, 0, 0x28, 0, 0xfc, 0x0f }, wire.items[0..12]);

    var payload = try a.alloc(u8, HEADER_SIZE + 5 * RECORD_SIZE);
    defer a.free(payload);
    @memset(payload, 0);
    @memcpy(payload[2..8], "000063");
    std.mem.writeInt(u16, payload[0x26..0x28], 5, .little);
    const rec = HEADER_SIZE;
    std.mem.writeInt(u32, payload[rec + 8 .. rec + 12], @bitCast(@as(f32, 100_000)), .little);
    for ([_]struct { i: usize, lo: u16, hi: u16 }{
        .{ .i = 10, .lo = 100, .hi = 20 }, .{ .i = 11, .lo = 300, .hi = 100 },
        .{ .i = 12, .lo = 50, .hi = 10 },  .{ .i = 13, .lo = 200, .hi = 100 },
        .{ .i = 14, .lo = 60, .hi = 10 },  .{ .i = 15, .lo = 30, .hi = 10 },
        .{ .i = 16, .lo = 20, .hi = 70 },  .{ .i = 17, .lo = 70, .hi = 20 },
    }) |item| {
        const packed_value: u32 = @as(u32, item.lo) | (@as(u32, item.hi) << 16);
        const off = rec + 4 + item.i * 4;
        std.mem.writeInt(u32, payload[off..][0..4], packed_value, .little);
    }
    var batch = try parse(a, payload);
    defer batch.deinit(a);
    try std.testing.expectEqualStrings("000063", &batch.blocks[0].code);
    try std.testing.expectEqual(@as(usize, 5), batch.blocks[0].records.len);
    const first = batch.blocks[0].records[0];
    try std.testing.expectApproxEqAbs(@as(f64, 240), first.main_net, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.24), first.main_ratio, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 740), first.main_buy_net, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 400), first.main_buy_super_large_net, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -100), first.main_small_net, 1e-9);
}
