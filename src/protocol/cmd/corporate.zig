//! 公司行为类命令: 0x000F 股本变迁, 0x0010 财务数据,
//! 0x02CF 公司信息目录, 0x02D0 公司信息内容.

const std = @import("std");
const ProtocolError = @import("../error.zig").ProtocolError;
const reg = @import("registry.zig");
const unit = @import("../unit.zig");
const frame = @import("../frame.zig");

pub const CAPITAL_RECORD_SIZE: usize = 29;
pub const FINANCE_RECORD_SIZE: usize = 143;
pub const FINANCE_INFO_SIZE: usize = 136;
pub const NAME_SIZE: usize = 64;
pub const FILENAME_SIZE: usize = 80;
pub const COMPANY_RECORD_SIZE: usize = NAME_SIZE + FILENAME_SIZE + 8;
pub const CONTENT_HEADER_SIZE: usize = 12;
pub const CONTENT_FILENAME_SIZE: usize = 80;

pub const CapitalChange = struct {
    market_id: u8,
    market: ?unit.Market,
    code: [6]u8,
    date: ?unit.DateParts,
    category_raw: u8,
    c1: f64,
    c2: f64,
    c3: f64,
    c4: f64,
};

pub const CapitalBatch = struct {
    blocks: []CapitalChangeBlock,
    raw_payload: []const u8,
    pub fn deinit(self: *CapitalBatch, allocator: std.mem.Allocator) void {
        for (self.blocks) |*b| allocator.free(b.records);
        allocator.free(self.blocks);
        allocator.free(self.raw_payload);
    }
};
pub const CapitalChangeBlock = struct {
    market_id: u8,
    code: [6]u8,
    records: []CapitalChange,
};

fn codeListFrame(allocator: std.mem.Allocator, msg_id: u32, code: u16, codes: []const unit.NormalizedCode) !frame.RequestFrame {
    if (codes.len == 0 or codes.len > 200) return error.InvalidArgument;
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    var count: [2]u8 = undefined;
    std.mem.writeInt(u16, &count, @intCast(codes.len), .little);
    try data.appendSlice(allocator, &count);
    for (codes) |c| {
        try data.append(allocator, c.market.id());
        try data.appendSlice(allocator, &c.number);
    }
    return .{ .msg_id = msg_id, .msg_type = code, .data = try data.toOwnedSlice(allocator) };
}

pub fn capitalChangesFrame(allocator: std.mem.Allocator, msg_id: u32, codes: []const unit.NormalizedCode) ProtocolError!frame.RequestFrame {
    return codeListFrame(allocator, msg_id, reg.capital_changes, codes);
}
pub fn financeBatchFrame(allocator: std.mem.Allocator, msg_id: u32, codes: []const unit.NormalizedCode) ProtocolError!frame.RequestFrame {
    return codeListFrame(allocator, msg_id, reg.finance_batch, codes);
}

fn asciiCode(data: []const u8) ![6]u8 {
    if (data.len != 6) return error.InvalidData;
    var code: [6]u8 = undefined;
    for (data, 0..) |c, i| {
        if (!std.ascii.isDigit(c)) return error.InvalidData;
        code[i] = c;
    }
    return code;
}

pub fn parseCapitalChanges(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!CapitalBatch {
    if (payload.len < 2) return error.InvalidData;
    var blocks: std.ArrayList(CapitalChangeBlock) = .empty;
    errdefer {
        for (blocks.items) |*b| allocator.free(b.records);
        blocks.deinit(allocator);
    }
    var offset: usize = 2;
    while (offset < payload.len) {
        if (offset + 9 > payload.len) return error.InvalidData;
        const market_id = payload[offset];
        _ = unit.Market.fromByte(market_id) catch null;
        const code = try asciiCode(payload[offset + 1 .. offset + 7]);
        const count: usize = try unit.littleU16(payload[offset + 7 .. offset + 9]);
        const header_end = offset + 9;
        const records_end = header_end + count * CAPITAL_RECORD_SIZE;
        if (records_end > payload.len) return error.InvalidData;
        const records = try allocator.alloc(CapitalChange, count);
        errdefer allocator.free(records);
        for (0..count) |i| {
            const record = payload[header_end + i * CAPITAL_RECORD_SIZE .. header_end + (i + 1) * CAPITAL_RECORD_SIZE];
            const category_raw = record[12];
            const c1f = try unit.littleF32(record[13..17]);
            const c2f = try unit.littleF32(record[17..21]);
            const c3f = try unit.littleF32(record[21..25]);
            const c4f = try unit.littleF32(record[25..29]);
            const share_count = switch (category_raw) {
                1...5, 7...9 => true,
                else => false,
            };
            const factor: f64 = if (share_count) 10000.0 else 1.0;
            records[i] = .{
                .market_id = record[0],
                .market = unit.Market.fromByte(record[0]) catch null,
                .code = try asciiCode(record[1..7]),
                .date = unit.DateParts.fromYyyymmdd(try unit.littleU32(record[8..12])),
                .category_raw = category_raw,
                .c1 = @as(f64, c1f) * if (category_raw == 6) 1.0 else factor,
                .c2 = @as(f64, c2f) * if (category_raw == 6) 1.0 else factor,
                .c3 = @as(f64, c3f) * if (category_raw == 6) 10000.0 else factor,
                .c4 = @as(f64, c4f) * if (category_raw == 6) 1.0 else factor,
            };
        }
        try blocks.append(allocator, .{ .market_id = market_id, .code = code, .records = records });
        offset = records_end;
    }
    const raw_payload = try allocator.dupe(u8, payload);
    errdefer allocator.free(raw_payload);
    const owned_blocks = try blocks.toOwnedSlice(allocator);
    return .{ .blocks = owned_blocks, .raw_payload = raw_payload };
}

pub const FinanceRecord = struct {
    market: ?unit.Market,
    code: [6]u8,
    liu_tong_gu_ben: f32,
    province_raw: u16,
    industry_raw: u16,
    updated_date: ?unit.DateParts,
    ipo_date: ?unit.DateParts,
    fields: [29]f32,
};

pub const FinanceBatch = struct {
    records: []FinanceRecord,
    raw_payload: []const u8,
    pub fn deinit(self: *FinanceBatch, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        allocator.free(self.raw_payload);
    }
};

pub fn parseFinanceBatch(allocator: std.mem.Allocator, payload: []const u8) ProtocolError!FinanceBatch {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (payload.len != 2 + count * FINANCE_RECORD_SIZE) return error.InvalidData;
    const records = try allocator.alloc(FinanceRecord, count);
    errdefer allocator.free(records);
    for (0..count) |i| {
        const record = payload[2 + i * FINANCE_RECORD_SIZE .. 2 + (i + 1) * FINANCE_RECORD_SIZE];
        const market = try unit.Market.fromByte(record[0]);
        const code = try asciiCode(record[1..7]);
        const info = record[7..143];
        var fields: [29]f32 = undefined;
        for (0..29) |j| fields[j] = try unit.littleF32(info[16 + j * 4 .. 20 + j * 4]);
        records[i] = .{
            .market = market,
            .code = code,
            .liu_tong_gu_ben = try unit.littleF32(info[0..4]),
            .province_raw = try unit.littleU16(info[4..6]),
            .industry_raw = try unit.littleU16(info[6..8]),
            .updated_date = unit.DateParts.fromYyyymmdd(try unit.littleU32(info[8..12])),
            .ipo_date = unit.DateParts.fromYyyymmdd(try unit.littleU32(info[12..16])),
            .fields = fields,
        };
    }
    return .{ .records = records, .raw_payload = try allocator.dupe(u8, payload) };
}

// ---- Company info 0x02CF / 0x02D0 ----

pub fn companyCategoryFrame(allocator: std.mem.Allocator, msg_id: u32, market: unit.Market, code: []const u8) ProtocolError!frame.RequestFrame {
    if (code.len != 6) return error.InvalidArgument;
    var data: [12]u8 = undefined;
    @memset(&data, 0);
    std.mem.writeInt(u16, data[0..2], market.id(), .little);
    @memcpy(data[2..8], code);
    return frame.RequestFrame.owned(allocator, msg_id, reg.company_info_category, &data);
}

pub fn companyContentFrame(allocator: std.mem.Allocator, msg_id: u32, market: unit.Market, code: []const u8, filename: []const u8, offset: u32, length: u32) ProtocolError!frame.RequestFrame {
    if (code.len != 6 or filename.len == 0 or filename.len > CONTENT_FILENAME_SIZE or length == 0) return error.InvalidArgument;
    var data: [102]u8 = undefined;
    @memset(&data, 0);
    std.mem.writeInt(u16, data[0..2], market.id(), .little);
    @memcpy(data[2..8], code);
    @memcpy(data[10 .. 10 + filename.len], filename);
    std.mem.writeInt(u32, data[90..94], offset, .little);
    std.mem.writeInt(u32, data[94..98], length, .little);
    return frame.RequestFrame.owned(allocator, msg_id, reg.company_info_content, &data);
}

pub const CompanyInfoCategory = struct {
    name: []const u8,
    filename: []const u8,
    start: u32,
    length: u32,
};

pub fn parseCompanyCategories(allocator: std.mem.Allocator, payload: []const u8) ProtocolError![]CompanyInfoCategory {
    if (payload.len < 2) return error.InvalidData;
    const count: usize = try unit.littleU16(payload[0..2]);
    if (payload.len < 2 + count * COMPANY_RECORD_SIZE) return error.InvalidData;
    const result = try allocator.alloc(CompanyInfoCategory, count);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |*item| {
            allocator.free(item.name);
            allocator.free(item.filename);
        }
        allocator.free(result);
    }
    for (0..count) |i| {
        const record = payload[2 + i * COMPANY_RECORD_SIZE .. 2 + (i + 1) * COMPANY_RECORD_SIZE];
        const name = try unit.decodeGbkField(allocator, record[0..NAME_SIZE]);
        errdefer allocator.free(name);
        const filename = try unit.decodeGbkField(allocator, record[NAME_SIZE .. NAME_SIZE + FILENAME_SIZE]);
        errdefer allocator.free(filename);
        const start = try unit.littleU32(record[NAME_SIZE + FILENAME_SIZE ..][0..4]);
        const length = try unit.littleU32(record[NAME_SIZE + FILENAME_SIZE + 4 ..][0..4]);
        result[i] = .{
            .name = name,
            .filename = filename,
            .start = start,
            .length = length,
        };
        initialized = i + 1;
    }
    return result;
}

pub fn parseCompanyContent(allocator: std.mem.Allocator, payload: []const u8) ProtocolError![]u8 {
    if (payload.len < CONTENT_HEADER_SIZE) return error.InvalidData;
    const length: usize = try unit.littleU16(payload[10..12]);
    const end = CONTENT_HEADER_SIZE + length;
    if (payload.len < end) return error.InvalidData;
    return unit.decodeGbkText(allocator, payload[CONTENT_HEADER_SIZE..end]);
}

fn parseCompanyCategoriesAndFree(allocator: std.mem.Allocator, payload: []const u8) !void {
    const items = try parseCompanyCategories(allocator, payload);
    for (items) |*item| {
        allocator.free(item.name);
        allocator.free(item.filename);
    }
    allocator.free(items);
}

test "company categories parse and roll back on allocation failure" {
    const a = std.testing.allocator;
    var payload: [2 + 2 * COMPANY_RECORD_SIZE]u8 = undefined;
    @memset(&payload, 0);
    std.mem.writeInt(u16, payload[0..2], 2, .little);
    for (0..2) |i| {
        const base = 2 + i * COMPANY_RECORD_SIZE;
        const name = if (i == 0) "cat1" else "cat2";
        const filename = if (i == 0) "file1.txt" else "file2.txt";
        @memcpy(payload[base .. base + name.len], name);
        @memcpy(payload[base + NAME_SIZE .. base + NAME_SIZE + filename.len], filename);
        std.mem.writeInt(u32, payload[base + NAME_SIZE + FILENAME_SIZE ..][0..4], @intCast(100 + i), .little);
        std.mem.writeInt(u32, payload[base + NAME_SIZE + FILENAME_SIZE + 4 ..][0..4], @intCast(200 + i), .little);
    }

    try std.testing.checkAllAllocationFailures(a, parseCompanyCategoriesAndFree, .{&payload});

    const items = try parseCompanyCategories(a, &payload);
    defer {
        for (items) |*item| {
            a.free(item.name);
            a.free(item.filename);
        }
        a.free(items);
    }
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("cat1", items[0].name);
    try std.testing.expectEqualStrings("file1.txt", items[0].filename);
    try std.testing.expectEqual(@as(u32, 100), items[0].start);
    try std.testing.expectEqual(@as(u32, 200), items[0].length);
    try std.testing.expectEqualStrings("cat2", items[1].name);
    try std.testing.expectEqual(@as(u32, 101), items[1].start);
}

fn parseCapitalChangesAndFree(allocator: std.mem.Allocator, payload: []const u8) !void {
    var batch = try parseCapitalChanges(allocator, payload);
    batch.deinit(allocator);
}

test "capital changes parse and roll back on allocation failure" {
    const a = std.testing.allocator;
    var payload: [2 + 9 + CAPITAL_RECORD_SIZE]u8 = undefined;
    @memset(&payload, 0);
    payload[2] = 0; // market
    @memcpy(payload[3..9], "000001");
    std.mem.writeInt(u16, payload[9..11], 1, .little);
    const record = payload[11..];
    record[0] = 0;
    @memcpy(record[1..7], "000001");
    std.mem.writeInt(u32, record[8..12], 20_260_519, .little);
    record[12] = 1;
    std.mem.writeInt(u32, record[13..17], @bitCast(@as(f32, 1.0)), .little);
    std.mem.writeInt(u32, record[17..21], @bitCast(@as(f32, 2.0)), .little);
    std.mem.writeInt(u32, record[21..25], @bitCast(@as(f32, 3.0)), .little);
    std.mem.writeInt(u32, record[25..29], @bitCast(@as(f32, 4.0)), .little);

    try std.testing.checkAllAllocationFailures(a, parseCapitalChangesAndFree, .{&payload});

    var batch = try parseCapitalChanges(a, &payload);
    defer batch.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), batch.blocks.len);
    try std.testing.expectEqualStrings("000001", &batch.blocks[0].code);
    try std.testing.expectEqual(@as(usize, 1), batch.blocks[0].records.len);
    try std.testing.expectEqual(@as(i32, 2026), batch.blocks[0].records[0].date.?.year);
    try std.testing.expectApproxEqAbs(@as(f64, 10000), batch.blocks[0].records[0].c1, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f64, 40000), batch.blocks[0].records[0].c4, 1e-3);
}

fn parseFinanceBatchAndFree(allocator: std.mem.Allocator, payload: []const u8) !void {
    var batch = try parseFinanceBatch(allocator, payload);
    batch.deinit(allocator);
}

test "finance batch parse and roll back on allocation failure" {
    const a = std.testing.allocator;
    var payload: [2 + FINANCE_RECORD_SIZE]u8 = undefined;
    @memset(&payload, 0);
    std.mem.writeInt(u16, payload[0..2], 1, .little);
    const record = payload[2..];
    record[0] = 0;
    @memcpy(record[1..7], "000001");
    const info = record[7..143];
    std.mem.writeInt(u32, info[0..4], @bitCast(@as(f32, 123.5)), .little);
    std.mem.writeInt(u16, info[4..6], 7, .little);
    std.mem.writeInt(u16, info[6..8], 8, .little);
    std.mem.writeInt(u32, info[8..12], 20_260_519, .little);

    try std.testing.checkAllAllocationFailures(a, parseFinanceBatchAndFree, .{&payload});

    var batch = try parseFinanceBatch(a, &payload);
    defer batch.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), batch.records.len);
    try std.testing.expectEqualStrings("000001", &batch.records[0].code);
    try std.testing.expectEqual(@as(f32, 123.5), batch.records[0].liu_tong_gu_ben);
    try std.testing.expectEqual(@as(u16, 7), batch.records[0].province_raw);
    try std.testing.expectEqual(@as(i32, 2026), batch.records[0].updated_date.?.year);
}

test "company content decodes gbk payload slice" {
    const a = std.testing.allocator;
    var payload: [CONTENT_HEADER_SIZE + 4]u8 = undefined;
    @memset(&payload, 0);
    std.mem.writeInt(u16, payload[10..12], 4, .little);
    @memcpy(payload[12..16], &[_]u8{ 0xc9, 0xee, 0xca, 0xd0 });
    const text = try parseCompanyContent(a, &payload);
    defer a.free(text);
    try std.testing.expectEqualStrings("深市", text);
}
