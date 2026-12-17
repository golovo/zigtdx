//! 7709 command identifiers.

pub const heartbeat: u16 = 0x0004;
pub const handshake: u16 = 0x000d;
pub const capital_changes: u16 = 0x000f;
pub const finance_batch: u16 = 0x0010;
pub const block_meta: u16 = 0x02c5;
pub const company_info_category: u16 = 0x02cf;
pub const company_info_content: u16 = 0x02d0;
pub const security_list: u16 = 0x044d;
pub const security_count: u16 = 0x044e;
pub const special_limits: u16 = 0x0452;
pub const intraday_aux: u16 = 0x051b;
pub const delisted_klines: u16 = 0x052b;
pub const klines: u16 = 0x052d;
pub const today_intraday: u16 = 0x0537;
pub const legacy_quotes: u16 = 0x053e;
pub const refresh_stream: u16 = 0x0547;
pub const category_quotes: u16 = 0x054b;
pub const snapshots: u16 = 0x054c;
pub const auction_series: u16 = 0x056a;
pub const file_content: u16 = 0x06b9;
pub const historical_intraday: u16 = 0x0fb4;
pub const today_ticks: u16 = 0x0fc5;
pub const historical_ticks: u16 = 0x0fc6;
pub const sparkline: u16 = 0x0fd1;
pub const recent_intraday: u16 = 0x0feb;
pub const money_flow: u16 = 0x0ffc;

pub const all = [_]u16{
    heartbeat,             handshake,            capital_changes,  finance_batch,  block_meta,
    company_info_category, company_info_content, security_list,    security_count, special_limits,
    intraday_aux,          delisted_klines,      klines,           today_intraday, legacy_quotes,
    refresh_stream,        category_quotes,      snapshots,        auction_series, file_content,
    historical_intraday,   today_ticks,          historical_ticks, sparkline,      recent_intraday,
    money_flow,
};

pub fn isSupported(command: u16) bool {
    for (all) |code| if (code == command) return true;
    return false;
}
