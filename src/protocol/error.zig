//! Protocol errors. Mirrors the error taxonomy of eltdx's Rust protocol core.

/// 协议层公开错误集合。所有公开 API 都显式返回该集合（加 OutOfMemory）。
pub const ProtocolError = error{
    OutOfMemory,

    /// Invalid argument (bad market, code, period, count, ...).
    InvalidArgument,
    /// Payload ended sooner than required.
    UnexpectedEof,
    /// Semantically invalid payload bytes.
    InvalidData,
    /// A configured/resource limit was exceeded.
    LimitExceeded,
    /// Field length did not match the expectation.
    LengthMismatch,
    /// Compressed (zlib) payload could not be decoded.
    Compression,
    /// Unknown command code.
    UnsupportedCommand,
};

/// 可选的错误上下文，供需要携带字段名的调用方使用。
/// Zig 的错误本身就是值，大多数调用方只需 `catch |err|` 即可。
pub const Detail = struct {
    err: Error,
    context: []const u8 = "",
    message: []const u8 = "",
};

pub fn message(err: ProtocolError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.InvalidArgument => "invalid argument",
        error.UnexpectedEof => "unexpected end of payload",
        error.InvalidData => "invalid data",
        error.LimitExceeded => "resource exceeds limit",
        error.LengthMismatch => "field length mismatch",
        error.Compression => "invalid compressed response payload",
        error.UnsupportedCommand => "unsupported command",
    };
}

/// 向后兼容的短名。
pub const Error = ProtocolError;
