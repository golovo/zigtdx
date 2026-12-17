//! zigtdx 命令行示例，演示协议 API 的用法。
//!
//!   zigtdx-cli encode <command> <hex-payload>   编码请求帧为十六进制
//!   zigtdx-cli frame  <hex-response-frame>      解码一个响应帧并输出 payload
//!   zigtdx-cli quotes <host:port> <code>...     连接服务器并获取快照
//!   zigtdx-cli kline  <host:port> <code> <period> <count>   获取K线

const std = @import("std");
const tdx = @import("zigtdx");

const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return usage();

    const command = args[1];
    if (std.mem.eql(u8, command, "encode")) {
        if (args.len < 3) return usage();
        const msg_type = try parseHexU16(args[2]);
        const payload = if (args.len >= 4) try parseHex(a, args[3]) else &[_]u8{};
        var req: std.ArrayList(u8) = .empty;
        try tdx.RequestFrame.new(1, msg_type, payload).encode(a, &req);
        try printHex(req.items);
        std.debug.print("\n", .{});
    } else if (std.mem.eql(u8, command, "frame")) {
        if (args.len < 3) return usage();
        const raw = try parseHex(a, args[2]);
        var frame = try tdx.frame.decodeResponse(a, raw, tdx.frame.MAX_RESPONSE_PAYLOAD_SIZE);
        defer frame.deinit(a);
        std.debug.print("msg_id={d} msg_type=0x{x:0>4} zip={d} len={d}\n", .{ frame.msg_id, frame.msg_type, frame.zip_length, frame.length });
        try printHex(frame.data);
        std.debug.print("\n", .{});
    } else if (std.mem.eql(u8, command, "quotes")) {
        if (args.len < 4) return usage();
        try runQuotes(a, args[2], args[3..]);
    } else if (std.mem.eql(u8, command, "kline")) {
        if (args.len < 6) return usage();
        try runKline(a, args[2], args[3], args[4], try std.fmt.parseInt(u16, args[5], 10));
    } else if (std.mem.eql(u8, command, "smoke")) {
        if (args.len < 3) return usage();
        try runSmoke(a, args[2]);
    } else {
        return usage();
    }
}

fn usage() !void {
    const text =
        \\用法:
        \\  zigtdx-cli encode <command-hex> [payload-hex]   编码请求帧
        \\  zigtdx-cli frame  <frame-hex>                    解码响应帧
        \\  zigtdx-cli quotes <host:port> <code>...          获取行情快照
        \\  zigtdx-cli kline  <host:port> <code> <period> <count>  获取K线
        \\  zigtdx-cli smoke  <host:port>                    多命令冒烟测试
        \\
    ;
    std.debug.print("{s}", .{text});
}

fn runQuotes(a: Allocator, endpoint: []const u8, code_args: []const [:0]const u8) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var client = tdx.Client.init(a, io, .{});
    defer client.deinit();
    try client.open(endpoint);
    std.debug.print("已连接 {s}\n", .{endpoint});
    if (client.handshake()) |info| {
        std.debug.print("握手: {s}\n", .{info.server_name});
        client.handshake_info = info;
    } else |err| std.debug.print("握手失败: {s}\n", .{@errorName(err)});

    var codes: std.ArrayList(tdx.NormalizedCode) = .empty;
    defer codes.deinit(a);
    for (code_args) |arg| try codes.append(a, try tdx.NormalizedCode.parse(arg));

    const snapshots = try client.getSnapshots(codes.items);
    defer a.free(snapshots);
    for (snapshots, codes.items) |snap, code| {
        var code_buf: [8]u8 = undefined;
        const full = code.fullCode(&code_buf);
        std.debug.print("{s} {s} 现价={d:.2} 昨收={d:.2} 买一={d:.2} 卖一={d:.2}\n", .{
            full,
            snap.code,
            snap.last_price,
            snap.pre_close_price,
            snap.bid.price,
            snap.ask.price,
        });
    }
}

fn runKline(a: Allocator, endpoint: []const u8, code_arg: []const u8, period_arg: []const u8, count: u16) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var client = try tdx.Client.connect(a, io, endpoint, .{});
    defer client.deinit();

    const request = tdx.klines.KlinesRequest{
        .code = try tdx.NormalizedCode.parse(code_arg),
        .period = try tdx.KlinePeriod.normalize(period_arg),
        .start = 0,
        .count = count,
        .adjust = .none,
        .anchor_date_raw = 0,
    };
    var series = try client.getKlines(request);
    defer series.deinit(a);
    std.debug.print("共 {d} 根K线\n", .{series.bars.len});
    for (series.bars) |bar| {
        std.debug.print("{d:0>4}-{d:0>2}-{d:0>2} O={d:.2} H={d:.2} L={d:.2} C={d:.2} 量={d:.0}\n", .{
            bar.time.date.year, bar.time.date.month, bar.time.date.day,
            bar.open,           bar.high,            bar.low,
            bar.close,          bar.volume_lots,
        });
    }
}

fn stripHexPrefix(text: []const u8) []const u8 {
    if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) return text[2..];
    return text;
}

fn parseHexU16(text: []const u8) !u16 {
    const cleaned = stripHexPrefix(text);
    if (cleaned.len == 0 or cleaned.len > 4) return error.InvalidArgument;
    var value: u16 = 0;
    for (cleaned) |c| {
        const digit = std.fmt.charToDigit(c, 16) catch return error.InvalidArgument;
        value = std.math.mul(u16, value, 16) catch return error.InvalidArgument;
        value = std.math.add(u16, value, digit) catch return error.InvalidArgument;
    }
    return value;
}

fn parseHex(a: Allocator, text: []const u8) ![]u8 {
    const cleaned = stripHexPrefix(text);
    if (cleaned.len % 2 != 0) return error.InvalidArgument;
    const out = try a.alloc(u8, cleaned.len / 2);
    for (out, 0..) |*byte, i| {
        const hi = std.fmt.charToDigit(cleaned[i * 2], 16) catch return error.InvalidArgument;
        const lo = std.fmt.charToDigit(cleaned[i * 2 + 1], 16) catch return error.InvalidArgument;
        byte.* = (hi << 4) | lo;
    }
    return out;
}

fn printHex(data: []const u8) !void {
    for (data) |b| std.debug.print("{x:0>2}", .{b});
}

fn runSmoke(a: Allocator, endpoint: []const u8) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var client = try tdx.Client.connect(a, threaded.io(), endpoint, .{});
    defer client.deinit();

    const code = try tdx.NormalizedCode.parse("sz000001");

    // 代码数量
    const count: u16 = client.getSecurityCount(.shenzhen) catch |err| blk: {
        std.debug.print("代码数量 失败: {s}\n", .{@errorName(err)});
        break :blk 0;
    };
    std.debug.print("深市代码数量: {d}\n", .{count});

    // 旧版完整行情（含五档）
    const legacy = client.getLegacyQuotes(&[_]tdx.NormalizedCode{code}) catch |err| {
        std.debug.print("旧版行情 失败: {s}\n", .{@errorName(err)});
        return;
    };
    defer a.free(legacy);
    if (legacy.len > 0) std.debug.print("旧版行情: 现价={d:.2} 买一={d:.2} 卖一={d:.2}\n", .{ legacy[0].last_price, legacy[0].buy_levels[0].price, legacy[0].sell_levels[0].price });

    // 代码表（只取第一页少量）
    const list = client.getSecurityList(.shenzhen, 0, 5) catch |err| {
        std.debug.print("代码表 失败: {s}\n", .{@errorName(err)});
        return;
    };
    defer tdx.security.freeList(a, list);
    std.debug.print("代码表前 {d} 条\n", .{list.len});

    // 当日分时
    var today = client.getTodayMinutes(code) catch |err| {
        std.debug.print("当日分时 失败: {s}\n", .{@errorName(err)});
        return;
    };
    defer today.deinit(a);
    std.debug.print("当日分时 {d} 点, 最新价 {d:.2}\n", .{ today.points.len, if (today.points.len > 0) today.points[today.points.len - 1].price else 0 });

    // 当日成交
    var ticks = client.getTodayTicks(code, 0, 10) catch |err| {
        std.debug.print("当日成交 失败: {s}\n", .{@errorName(err)});
        return;
    };
    defer ticks.deinit(a);
    std.debug.print("当日成交 {d} 笔, 最新价 {d:.2}\n", .{ ticks.ticks.len, if (ticks.ticks.len > 0) ticks.ticks[ticks.ticks.len - 1].price else 0 });

    // 竞价明细
    var auction = client.getAuctionSeries(code, null) catch |err| {
        std.debug.print("竞价明细 失败: {s}\n", .{@errorName(err)});
        return;
    };
    defer auction.deinit(a);
    std.debug.print("竞价明细 {d} 点\n", .{auction.points.len});

    // 分类行情
    var category = client.getCategoryQuotes(6, 0, 5) catch |err| {
        std.debug.print("分类行情 失败: {s}\n", .{@errorName(err)});
        return;
    };
    defer category.deinit(a);
    std.debug.print("分类行情 {d} 条\n", .{category.records.len});

    // 五档刷新（初次游标=0）
    var refresh = client.getRefresh(&[_]tdx.quotes.RefreshCursor{.{ .code = code, .cursor = 0 }}) catch |err| {
        std.debug.print("增量刷新 失败: {s}\n", .{@errorName(err)});
        return;
    };
    defer refresh.deinit(a);
    std.debug.print("五档刷新 {d} 条\n", .{refresh.records.len});
    for (refresh.records) |rec| {
        std.debug.print("  {s} 现价={d:.2} 昨收={d:.2} 买一={d:.2}/{d} 卖一={d:.2}/{d}\n", .{ rec.code, rec.last_price, rec.last_close_price, rec.buy_levels[0].price, rec.buy_levels[0].volume, rec.sell_levels[0].price, rec.sell_levels[0].volume });
    }
}
