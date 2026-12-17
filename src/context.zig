//! High-level parse facade: one method per command, with error details.
//!
//! Every `parse*` method returns a heap-allocated result that must be released
//! with the matching `free*` method (or `deinit`).

const std = @import("std");
const proto = @import("protocol/unit.zig");
const frame = @import("protocol/frame.zig");
const errors = @import("protocol/error.zig");
const cmd = @import("protocol/cmd/mod.zig");
const session = cmd.session;
const security = cmd.security;
const klines = cmd.klines;
const minutes = cmd.minutes;
const trades = cmd.trades;
const auctions = cmd.auctions;
const quotes = cmd.quotes;
const resources = cmd.resources;
const limits = cmd.limits;
const money_flow = cmd.money_flow;
const corporate = cmd.corporate;

/// 高层解析门面。
///
/// `Context` 只持有 allocator，不持有可变错误状态：Zig 的错误本身就是值，
/// 调用方通过 `catch |err|` 获取错误。若需要带上下文的诊断信息，可参考
/// `protocol/error.zig` 的 `Detail` 自行包装。
pub const Context = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Context {
        return .{ .allocator = allocator };
    }

    pub fn decodeResponse(self: *Context, raw: []const u8) errors.ProtocolError!frame.ResponseFrame {
        return frame.decodeResponse(self.allocator, raw, frame.MAX_RESPONSE_PAYLOAD_SIZE);
    }

    // ---- 0x0004 / 0x000D ----
    pub fn parseHeartbeat(self: *Context, payload: []const u8) errors.ProtocolError!session.HeartbeatAck {
        return session.parseHeartbeat(self.allocator, payload);
    }
    pub fn freeHeartbeat(self: *Context, value: *session.HeartbeatAck) void {
        self.allocator.free(value.raw_payload);
    }
    pub fn parseHandshake(self: *Context, payload: []const u8) errors.ProtocolError!session.HandshakeAck {
        return session.parseHandshake(self.allocator, payload);
    }
    pub fn freeHandshake(self: *Context, value: *session.HandshakeAck) void {
        self.allocator.free(value.server_name);
        self.allocator.free(value.product_tag);
        self.allocator.free(value.raw_payload);
    }

    // ---- 0x044D / 0x044E ----
    pub fn parseSecurityList(self: *Context, payload: []const u8, market: proto.Market) errors.ProtocolError![]security.SecurityCode {
        return security.parseList(self.allocator, payload, market);
    }
    pub fn freeSecurityList(self: *Context, value: []security.SecurityCode) void {
        security.freeList(self.allocator, value);
    }

    // ---- 0x052D / 0x052B ----
    pub fn parseKlines(self: *Context, payload: []const u8, request: klines.KlinesRequest) errors.ProtocolError!klines.KlineSeries {
        return klines.parseKlines(self.allocator, payload, request);
    }
    pub fn parseDelistedKlines(self: *Context, payload: []const u8, request_count: u16) errors.ProtocolError!klines.KlineSeries {
        return klines.parseDelistedKlines(self.allocator, payload, request_count);
    }
    pub fn freeKlines(self: *Context, value: *klines.KlineSeries) void {
        value.deinit(self.allocator);
    }

    // ---- 分时 ----
    pub fn parseTodayMinutes(self: *Context, payload: []const u8, code: proto.NormalizedCode) errors.ProtocolError!minutes.MinuteSeries {
        return minutes.parseToday(self.allocator, payload, code);
    }
    pub fn parseHistoricalMinutes(self: *Context, payload: []const u8, code: proto.NormalizedCode, date: proto.DateParts) errors.ProtocolError!minutes.MinuteSeries {
        return minutes.parseHistorical(self.allocator, payload, code, date);
    }
    pub fn parseRecentMinutes(self: *Context, payload: []const u8, code: proto.NormalizedCode, date: proto.DateParts) errors.ProtocolError!minutes.MinuteSeries {
        return minutes.parseRecent(self.allocator, payload, code, date);
    }
    pub fn parseMinuteAux(self: *Context, payload: []const u8, kind: minutes.AuxKind) errors.ProtocolError!minutes.AuxSeries {
        return minutes.parseAux(self.allocator, payload, kind);
    }
    pub fn parseSparkline(self: *Context, payload: []const u8) errors.ProtocolError!minutes.SparklineSeries {
        return minutes.parseSparkline(self.allocator, payload);
    }
    pub fn freeMinutes(self: *Context, value: *minutes.MinuteSeries) void {
        value.deinit(self.allocator);
    }
    pub fn freeMinuteAux(self: *Context, value: *minutes.AuxSeries) void {
        value.deinit(self.allocator);
    }
    pub fn freeSparkline(self: *Context, value: *minutes.SparklineSeries) void {
        value.deinit(self.allocator);
    }

    // ---- 成交 / 竞价 ----
    pub fn parseTodayTicks(self: *Context, payload: []const u8, code: proto.NormalizedCode, start: u16) errors.ProtocolError!trades.TradePage {
        return trades.parseToday(self.allocator, payload, code, start);
    }
    pub fn parseHistoricalTicks(self: *Context, payload: []const u8, code: proto.NormalizedCode, date: proto.DateParts, start: u16) errors.ProtocolError!trades.TradePage {
        return trades.parseHistorical(self.allocator, payload, code, date, start);
    }
    pub fn parseAuctionSeries(self: *Context, payload: []const u8) errors.ProtocolError!auctions.AuctionSeries {
        return auctions.parse(self.allocator, payload);
    }
    pub fn freeTicks(self: *Context, value: *trades.TradePage) void {
        value.deinit(self.allocator);
    }
    pub fn freeAuctionSeries(self: *Context, value: *auctions.AuctionSeries) void {
        value.deinit(self.allocator);
    }

    // ---- 行情 ----
    pub fn parseSnapshots(self: *Context, payload: []const u8, codes: []const proto.NormalizedCode) errors.ProtocolError![]quotes.Snapshot {
        return quotes.parseSnapshots(self.allocator, payload, codes);
    }
    pub fn parseLegacyQuotes(self: *Context, payload: []const u8, codes: []const proto.NormalizedCode) errors.ProtocolError![]quotes.LegacyQuote {
        return quotes.parseLegacy(self.allocator, payload, codes);
    }
    pub fn parseRefresh(self: *Context, payload: []const u8, codes: []const proto.NormalizedCode) errors.ProtocolError!quotes.RefreshPage {
        return quotes.parseRefresh(self.allocator, payload, codes);
    }
    pub fn parseCategoryQuotes(self: *Context, payload: []const u8) errors.ProtocolError!quotes.CategoryPage {
        return quotes.parseCategory(self.allocator, payload);
    }
    pub fn freeSnapshots(self: *Context, value: []quotes.Snapshot) void {
        self.allocator.free(value);
    }
    pub fn freeLegacyQuotes(self: *Context, value: []quotes.LegacyQuote) void {
        self.allocator.free(value);
    }
    pub fn freeRefresh(self: *Context, value: *quotes.RefreshPage) void {
        value.deinit(self.allocator);
    }
    pub fn freeCategoryQuotes(self: *Context, value: *quotes.CategoryPage) void {
        value.deinit(self.allocator);
    }

    // ---- 资源 / 限制 / 资金流 / 公司行为 ----
    pub fn parseFileContent(self: *Context, payload: []const u8) errors.ProtocolError!resources.FileContentChunk {
        return resources.parseFileContent(self.allocator, payload);
    }
    pub fn freeFileContent(self: *Context, value: *resources.FileContentChunk) void {
        value.deinit(self.allocator);
    }
    pub fn parseBlockMeta(self: *Context, payload: []const u8) errors.ProtocolError!resources.BlockMeta {
        return resources.parseBlockMeta(self.allocator, payload);
    }
    pub fn freeBlockMeta(self: *Context, value: *resources.BlockMeta) void {
        self.allocator.free(value.md5);
    }
    pub fn parseSpecialLimits(self: *Context, payload: []const u8) errors.ProtocolError!limits.LimitPage {
        return limits.parse(self.allocator, payload);
    }
    pub fn freeSpecialLimits(self: *Context, value: *limits.LimitPage) void {
        value.deinit(self.allocator);
    }
    pub fn parseMoneyFlow(self: *Context, payload: []const u8) errors.ProtocolError!money_flow.MoneyFlowBatch {
        return money_flow.parse(self.allocator, payload);
    }
    pub fn freeMoneyFlow(self: *Context, value: *money_flow.MoneyFlowBatch) void {
        value.deinit(self.allocator);
    }
    pub fn parseCapitalChanges(self: *Context, payload: []const u8) errors.ProtocolError!corporate.CapitalBatch {
        return corporate.parseCapitalChanges(self.allocator, payload);
    }
    pub fn parseFinanceBatch(self: *Context, payload: []const u8) errors.ProtocolError!corporate.FinanceBatch {
        return corporate.parseFinanceBatch(self.allocator, payload);
    }
    pub fn parseCompanyCategories(self: *Context, payload: []const u8) errors.ProtocolError![]corporate.CompanyInfoCategory {
        return corporate.parseCompanyCategories(self.allocator, payload);
    }
    pub fn parseCompanyContent(self: *Context, payload: []const u8) errors.ProtocolError![]u8 {
        return corporate.parseCompanyContent(self.allocator, payload);
    }
    pub fn freeCapitalChanges(self: *Context, value: *corporate.CapitalBatch) void {
        value.deinit(self.allocator);
    }
    pub fn freeFinanceBatch(self: *Context, value: *corporate.FinanceBatch) void {
        value.deinit(self.allocator);
    }
    pub fn freeCompanyCategories(self: *Context, value: []corporate.CompanyInfoCategory) void {
        for (value) |*item| {
            self.allocator.free(item.name);
            self.allocator.free(item.filename);
        }
        self.allocator.free(value);
    }
    pub fn freeCompanyContent(self: *Context, value: []const u8) void {
        self.allocator.free(value);
    }
};

/// 无需 Context 即可使用的辅助函数（纯函数，无分配）。
pub fn normalizeCode(value: []const u8) errors.ProtocolError!proto.NormalizedCode {
    return proto.NormalizedCode.parse(value);
}
pub fn normalizeMarket(value: []const u8) errors.ProtocolError!proto.Market {
    return proto.Market.normalize(value);
}
pub fn normalizePeriod(value: []const u8) errors.ProtocolError!proto.KlinePeriod {
    return proto.KlinePeriod.normalize(value);
}
pub fn parseSecurityCount(payload: []const u8) errors.ProtocolError!u16 {
    return security.parseCount(payload);
}

pub const Error = errors.Error;
