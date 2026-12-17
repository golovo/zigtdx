//! 一个可直接使用的 7709 TCP 客户端。
//!
//! 使用 Zig 0.17 的 `std.Io` 接口实现连接、帧收发、握手与请求/响应配对。
//! 调用方负责提供一个 Io（例如 `std.Io.Threaded` 的 `thread.io()`）；
//! `Client.connect` 是常用的便捷构造函数。

const std = @import("std");
const proto = @import("protocol/unit.zig");
const frame = @import("protocol/frame.zig");
const reg = @import("protocol/cmd/registry.zig");
const cmd = @import("protocol/cmd/mod.zig");

/// 客户端错误集合：包含协议错误和 Zig 0.17 I/O 层的宽泛错误集。
/// 这里使用 `anyerror` 是因为 std.Io 的网络错误集合随目标平台变化；
/// 需要精确判断时请使用 `err == error.X` 或 `std.meta.isError`。
pub const ClientError = anyerror;

pub const Host = struct {
    address: []const u8,
    port: u16 = 7709,
};

pub const ClientOptions = struct {
    auto_handshake: bool = true,
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: ?std.Io.net.Stream = null,
    options: ClientOptions = .{},
    next_msg_id: u32 = 1,
    decoder: frame.ResponseFrameDecoder,
    handshake_info: ?cmd.session.HandshakeAck = null,
    push_queue: PushQueue = .empty,

    pub const PushQueue = std.ArrayList(frame.ResponseFrame);
    pub const Options = ClientOptions;

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: ClientOptions) Client {
        return .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .decoder = frame.ResponseFrameDecoder.init(allocator),
        };
    }

    /// 便捷构造函数：新建客户端、连接、握手。握手失败不会中断连接。
    pub fn connect(allocator: std.mem.Allocator, io: std.Io, endpoint: []const u8, options: Options) ClientError!Client {
        var self = Client.init(allocator, io, options);
        errdefer self.deinit();
        try self.open(endpoint);
        if (options.auto_handshake) {
            if (self.handshake()) |info| {
                self.handshake_info = info;
            } else |_| {}
        }
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.close();
        self.decoder.deinit();
        self.deinitPushQueue();
        if (self.handshake_info) |*info| {
            self.allocator.free(info.server_name);
            self.allocator.free(info.product_tag);
            self.allocator.free(info.raw_payload);
            self.handshake_info = null;
        }
    }

    pub fn deinitPushQueue(self: *Client) void {
        for (self.push_queue.items) |*f| f.deinit(self.allocator);
        self.push_queue.deinit(self.allocator);
        self.push_queue = .empty;
    }

    pub fn close(self: *Client) void {
        if (self.stream) |*stream| {
            stream.close(self.io);
            self.stream = null;
        }
    }

    pub fn isConnected(self: *Client) bool {
        return self.stream != null;
    }

    /// 连接到 "host:port"。host 可以是 IP 或域名。
    pub fn open(self: *Client, host_port: []const u8) ClientError!void {
        const colon = std.mem.lastIndexOfScalar(u8, host_port, ':') orelse return error.InvalidArgument;
        const host = host_port[0..colon];
        const port = std.fmt.parseInt(u16, host_port[colon + 1 ..], 10) catch return error.InvalidArgument;
        const address = try std.Io.net.IpAddress.resolve(self.io, host, port);
        self.close();
        self.stream = try address.connect(self.io, .{ .mode = .stream });
    }

    pub fn connectHost(self: *Client, host: Host) ClientError!void {
        var buf: [64]u8 = undefined;
        const endpoint = std.fmt.bufPrint(&buf, "{s}:{d}", .{ host.address, host.port }) catch return error.InvalidArgument;
        return self.open(endpoint);
    }

    /// 依次尝试多个主机，返回第一个连接成功的地址。
    pub fn connectAny(self: *Client, hosts: []const []const u8) ClientError![]const u8 {
        for (hosts) |host| {
            self.close();
            if (self.open(host)) |_| {
                return host;
            } else |_| {}
        }
        return error.ConnectionFailed;
    }

    fn nextId(self: *Client) u32 {
        const id = self.next_msg_id;
        self.next_msg_id +%= 1;
        return id;
    }

    fn requireStream(self: *Client) !*const std.Io.net.Stream {
        return if (self.stream) |*s| s else error.InvalidArgument;
    }

    fn sendRequest(self: *Client, req: frame.RequestFrame) !void {
        const stream = try self.requireStream();
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(self.allocator);
        try req.encode(self.allocator, &encoded);
        var writer = std.Io.net.Stream.writer(stream.*, self.io, &.{});
        try writer.interface.writeAll(encoded.items);
        try writer.interface.flush();
    }

    /// 读取网络数据并把匹配 `msg_id` 的帧返回；其余帧进入推送队列。
    fn readMatching(self: *Client, msg_id: u32) !frame.ResponseFrame {
        const stream = try self.requireStream();
        var buf: [16384]u8 = undefined;
        var slices = [_][]u8{&buf};
        while (true) {
            const n = stream.read(self.io, &slices) catch return error.UnexpectedEof;
            if (n == 0) return error.UnexpectedEof;
            const frames = try self.decoder.feed(buf[0..n]);
            // Frames before `transferred` have had their ownership moved out
            // (into the push queue or into the return value); free the rest.
            var transferred: usize = 0;
            defer {
                for (frames[transferred..]) |*f| f.deinit(self.allocator);
                self.allocator.free(frames);
            }
            for (frames, 0..) |*f, i| {
                if (f.msg_id != msg_id) {
                    try self.push_queue.append(self.allocator, f.*);
                    transferred = i + 1;
                    continue;
                }
                transferred = i + 1;
                return f.*;
            }
        }
    }

    /// 发送一帧并读取匹配响应帧。
    pub fn request(self: *Client, msg_type: u16, data: []const u8) ClientError!frame.ResponseFrame {
        const msg_id = self.nextId();
        try self.sendRequest(frame.RequestFrame.new(msg_id, msg_type, data));
        return self.readMatching(msg_id);
    }

    /// 取出一个未匹配的推送帧（由 `request` 自动缓存）。
    pub fn pollPush(self: *Client) ?frame.ResponseFrame {
        if (self.push_queue.items.len == 0) return null;
        return self.push_queue.orderedRemove(0);
    }

    pub fn handshake(self: *Client) ClientError!cmd.session.HandshakeAck {
        const msg_id = self.nextId();
        var req = try cmd.session.handshakeFrame(self.allocator, msg_id);
        defer req.deinit(self.allocator);
        try self.sendRequest(req);

        const stream = try self.requireStream();
        var buf: [16384]u8 = undefined;
        var slices = [_][]u8{&buf};
        while (true) {
            const n = stream.read(self.io, &slices) catch return error.UnexpectedEof;
            if (n == 0) return error.UnexpectedEof;
            const frames = try self.decoder.feed(buf[0..n]);
            var transferred: usize = 0;
            defer {
                // The matched frame is parsed into newly owned memory, so every
                // remaining frame (including it) can be freed here.
                for (frames[transferred..]) |*f| f.deinit(self.allocator);
                self.allocator.free(frames);
            }
            for (frames, 0..) |*f, i| {
                if (f.msg_id != msg_id or f.msg_type != reg.handshake) {
                    try self.push_queue.append(self.allocator, f.*);
                    transferred = i + 1;
                    continue;
                }
                transferred = i;
                return cmd.session.parseHandshake(self.allocator, f.data);
            }
        }
    }

    pub fn heartbeat(self: *Client) ClientError!cmd.session.HeartbeatAck {
        const f = try self.request(reg.heartbeat, &.{});
        defer f.deinit(self.allocator);
        return cmd.session.parseHeartbeat(self.allocator, f.data);
    }

    // ---- 高层业务方法 ----

    pub fn getSecurityCount(self: *Client, market: proto.Market) ClientError!u16 {
        const now_ns = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        const seconds = std.math.cast(i64, @divFloor(now_ns, std.time.ns_per_s)) orelse return error.InvalidData;
        const today = try proto.yyyymmddFromUnixSeconds(seconds);
        var req = try cmd.security.countFrame(self.allocator, self.nextId(), market, today);
        defer req.deinit(self.allocator);
        const f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.security.parseCount(f.data);
    }

    pub fn getSecurityList(self: *Client, market: proto.Market, start: u32, limit: u16) ClientError![]cmd.security.SecurityCode {
        var req = try cmd.security.listFrame(self.allocator, self.nextId(), market, start, limit);
        defer req.deinit(self.allocator);
        const f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.security.parseList(self.allocator, f.data, market);
    }

    pub fn getKlines(self: *Client, kline_request: cmd.klines.KlinesRequest) ClientError!cmd.klines.KlineSeries {
        var req = try cmd.klines.klinesFrame(self.allocator, kline_request, self.nextId());
        defer req.deinit(self.allocator);
        const f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.klines.parseKlines(self.allocator, f.data, kline_request);
    }

    pub fn getSnapshots(self: *Client, codes: []const proto.NormalizedCode) ClientError![]cmd.quotes.Snapshot {
        const bytes = try encodeCodeList(self.allocator, codes);
        defer self.allocator.free(bytes);
        var f = try self.request(reg.snapshots, bytes);
        defer f.deinit(self.allocator);
        return cmd.quotes.parseSnapshots(self.allocator, f.data, codes);
    }

    pub fn getLegacyQuotes(self: *Client, codes: []const proto.NormalizedCode) ClientError![]cmd.quotes.LegacyQuote {
        const bytes = try encodeCodeList(self.allocator, codes);
        defer self.allocator.free(bytes);
        var f = try self.request(reg.legacy_quotes, bytes);
        defer f.deinit(self.allocator);
        return cmd.quotes.parseLegacy(self.allocator, f.data, codes);
    }

    pub fn getRefresh(self: *Client, cursors: []const cmd.quotes.RefreshCursor) ClientError!cmd.quotes.RefreshPage {
        var req = try cmd.quotes.refreshFrame(self.allocator, self.nextId(), cursors);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        const codes = try self.allocator.alloc(proto.NormalizedCode, cursors.len);
        defer self.allocator.free(codes);
        for (cursors, 0..) |c, i| codes[i] = c.code;
        return cmd.quotes.parseRefresh(self.allocator, f.data, codes);
    }

    pub fn getCategoryQuotes(self: *Client, category: u16, start: u32, count: u16) ClientError!cmd.quotes.CategoryPage {
        var req = try cmd.quotes.categoryFrame(self.allocator, self.nextId(), category, start, count);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.quotes.parseCategory(self.allocator, f.data);
    }

    pub fn getTodayMinutes(self: *Client, code: proto.NormalizedCode) ClientError!cmd.minutes.MinuteSeries {
        var req = try cmd.minutes.todayFrame(self.allocator, self.nextId(), code, cmd.minutes.DEFAULT_TODAY_RESERVED_TAIL);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.minutes.parseToday(self.allocator, f.data, code);
    }

    pub fn getHistoricalMinutes(self: *Client, code: proto.NormalizedCode, date: proto.DateParts) ClientError!cmd.minutes.MinuteSeries {
        var req = try cmd.minutes.historicalFrame(self.allocator, self.nextId(), code, date);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.minutes.parseHistorical(self.allocator, f.data, code, date);
    }

    pub fn getRecentMinutes(self: *Client, code: proto.NormalizedCode, date: proto.DateParts) ClientError!cmd.minutes.MinuteSeries {
        var req = try cmd.minutes.recentFrame(self.allocator, self.nextId(), code, date);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.minutes.parseRecent(self.allocator, f.data, code, date);
    }

    pub fn getMinuteAux(self: *Client, code: proto.NormalizedCode, kind: cmd.minutes.AuxKind) ClientError!cmd.minutes.AuxSeries {
        var req = try cmd.minutes.auxFrame(self.allocator, self.nextId(), code, kind);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.minutes.parseAux(self.allocator, f.data, kind);
    }

    pub fn getSparkline(self: *Client, code: proto.NormalizedCode) ClientError!cmd.minutes.SparklineSeries {
        var req = try cmd.minutes.sparklineFrame(self.allocator, self.nextId(), code, cmd.minutes.DEFAULT_SPARKLINE_SELECTOR, cmd.minutes.DEFAULT_SPARKLINE_WINDOW, cmd.minutes.DEFAULT_SPARKLINE_FIXED_RAW);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.minutes.parseSparkline(self.allocator, f.data);
    }

    pub fn getTodayTicks(self: *Client, code: proto.NormalizedCode, start: u16, count: u16) ClientError!cmd.trades.TradePage {
        var req = try cmd.trades.todayFrame(self.allocator, self.nextId(), code, start, count);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.trades.parseToday(self.allocator, f.data, code, start);
    }

    pub fn getHistoricalTicks(self: *Client, code: proto.NormalizedCode, date: proto.DateParts, start: u16, count: u16) ClientError!cmd.trades.TradePage {
        var req = try cmd.trades.historicalFrame(self.allocator, self.nextId(), code, date, start, count);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.trades.parseHistorical(self.allocator, f.data, code, date, start);
    }

    pub fn getAuctionSeries(self: *Client, code: proto.NormalizedCode, date: ?proto.DateParts) ClientError!cmd.auctions.AuctionSeries {
        var req = try cmd.auctions.frameRequest(self.allocator, self.nextId(), code, date, cmd.auctions.DEFAULT_SELECTOR, cmd.auctions.DEFAULT_START, cmd.auctions.DEFAULT_LIMIT);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.auctions.parse(self.allocator, f.data);
    }

    pub fn getSpecialLimits(self: *Client, start_index: u16) ClientError!cmd.limits.LimitPage {
        var req = try cmd.limits.frameRequest(self.allocator, self.nextId(), start_index);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.limits.parse(self.allocator, f.data);
    }

    pub fn getMoneyFlow(self: *Client, code: proto.NormalizedCode) ClientError!cmd.money_flow.MoneyFlowBatch {
        var req = try cmd.money_flow.frameRequest(self.allocator, self.nextId(), code);
        defer req.deinit(self.allocator);
        var f = try self.requestFrame(req);
        defer f.deinit(self.allocator);
        return cmd.money_flow.parse(self.allocator, f.data);
    }

    fn requestFrame(self: *Client, req: frame.RequestFrame) !frame.ResponseFrame {
        try self.sendRequest(req);
        return self.readMatching(req.msg_id);
    }
};

fn encodeCodeList(allocator: std.mem.Allocator, codes: []const proto.NormalizedCode) ![]u8 {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    try data.appendSlice(allocator, &[_]u8{ 5, 0, 0, 0, 0, 0, 0, 0 });
    const count_len = std.math.cast(u16, codes.len) orelse return error.InvalidArgument;
    var count: [2]u8 = undefined;
    std.mem.writeInt(u16, &count, count_len, .little);
    try data.appendSlice(allocator, &count);
    for (codes) |code| {
        try data.append(allocator, code.market.id());
        try data.appendSlice(allocator, &code.number);
    }
    return data.toOwnedSlice(allocator);
}

test "client message ids start at one and wrap safely" {
    var client = Client.init(std.testing.allocator, std.testing.io, .{});
    defer client.deinit();
    try std.testing.expectEqual(@as(u32, 1), client.nextId());
    try std.testing.expectEqual(@as(u32, 2), client.nextId());
    client.next_msg_id = std.math.maxInt(u32);
    try std.testing.expectEqual(std.math.maxInt(u32), client.nextId());
    try std.testing.expectEqual(@as(u32, 0), client.nextId());
    try std.testing.expectEqual(@as(u32, 1), client.nextId());
}
