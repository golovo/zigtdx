//! zigtdx — 7709 通达信行情协议 Zig 复刻
//!
//! 这是一个纯 Zig（0.17+）库，把 https://github.com/electkismet/eltdx 项目
//! 的 7709 协议层提取出来：帧编解码、26 个命令的请求构造与响应解析、
//! GBK 文本解码、zlib 解压、varint/紧凑浮点等私有编码。
//!
//! 用法：
//! ```zig
//! const tdx = @import("zigtdx");
//!
//! // 1. 构造请求帧字节（可自行通过任何 socket 发送）
//! var req: std.ArrayList(u8) = .empty;
//! var req_frame = try tdx.quotes.snapshotsFrame(a, 1, &codes);
//! defer req_frame.deinit(a);
//! try req_frame.encode(a, &req);
//!
//! // 2. 解码收到的一帧
//! var frame = try tdx.frame.decodeResponse(a, raw, tdx.frame.MAX_RESPONSE_PAYLOAD_SIZE);
//! defer frame.deinit(a);
//!
//! // 3. 按命令解析载荷错误是值，直接 catch
//! var ctx = tdx.Context.init(a);
//! const snaps = ctx.parseSnapshots(frame.data, &codes) catch |err| {
//!     std.debug.print("解析失败: {s}\n", .{tdx.errorName(err)});
//!     return;
//! };
//! defer ctx.freeSnapshots(snaps);
//! ```
//!
//! 若希望库自己负责 TCP 连接、握手与心跳，请使用 `tdx.Client`。

const std = @import("std");

pub const proto = @import("protocol/unit.zig");
pub const errors = @import("protocol/error.zig");
pub const frame = @import("protocol/frame.zig");
pub const reg = @import("protocol/cmd/registry.zig");

pub const session = @import("protocol/cmd/session.zig");
pub const security = @import("protocol/cmd/security.zig");
pub const klines = @import("protocol/cmd/klines.zig");
pub const minutes = @import("protocol/cmd/minutes.zig");
pub const trades = @import("protocol/cmd/trades.zig");
pub const auctions = @import("protocol/cmd/auctions.zig");
pub const quotes = @import("protocol/cmd/quotes.zig");
pub const resources = @import("protocol/cmd/resources.zig");
pub const limits = @import("protocol/cmd/limits.zig");
pub const money_flow = @import("protocol/cmd/money_flow.zig");
pub const corporate = @import("protocol/cmd/corporate.zig");

pub const Client = @import("client.zig").Client;
pub const Host = @import("client.zig").Host;
pub const Context = @import("context.zig").Context;

pub const Error = errors.Error;

/// Convenience re-exports of the most common types.
pub const Market = proto.Market;
pub const NormalizedCode = proto.NormalizedCode;
pub const DateParts = proto.DateParts;
pub const KlinePeriod = proto.KlinePeriod;
pub const AdjustMode = proto.AdjustMode;
pub const RequestFrame = frame.RequestFrame;
pub const ResponseFrame = frame.ResponseFrame;

pub fn errorName(err: Error) []const u8 {
    return errors.message(err);
}

pub const default_hosts = [_][]const u8{
    "116.205.183.150:7709",
    "116.205.171.132:7709",
    "111.230.186.52:7709",
    "129.204.230.128:7709",
    "116.205.163.254:7709",
    "110.41.2.72:7709",
    "159.75.29.111:7709",
    "43.139.95.83:7709",
    "175.178.128.227:7709",
    "110.41.147.114:7709",
    "124.71.9.153:7709",
    "81.71.32.47:7709",
    "43.139.18.171:7709",
    "119.97.185.59:7709",
    "123.60.70.228:7709",
    "123.60.73.44:7709",
};

test "public facade imports" {
    try std.testing.expect(reg.isSupported(reg.klines));
    try std.testing.expect(!reg.isSupported(0x9999));
}

// Ensure all module unit tests are linked into the test binary.
test {
    _ = @import("client.zig");
    _ = @import("protocol/unit.zig");
    _ = @import("protocol/frame.zig");
    _ = @import("protocol/cmd/session.zig");
    _ = @import("protocol/cmd/security.zig");
    _ = @import("protocol/cmd/klines.zig");
    _ = @import("protocol/cmd/minutes.zig");
    _ = @import("protocol/cmd/trades.zig");
    _ = @import("protocol/cmd/auctions.zig");
    _ = @import("protocol/cmd/quotes.zig");
    _ = @import("protocol/cmd/resources.zig");
    _ = @import("protocol/cmd/limits.zig");
    _ = @import("protocol/cmd/money_flow.zig");
    _ = @import("protocol/cmd/corporate.zig");
}
