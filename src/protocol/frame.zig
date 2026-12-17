//! Wire frame encoding/decoding for the 7709 protocol.
//!
//! Ported from `eltdx-protocol::frame`.

const std = @import("std");
const ProtocolError = @import("error.zig").ProtocolError;
const Error = @import("error.zig").Error;
const unit = @import("unit.zig");

pub const REQUEST_PREFIX: u8 = 0x0c;
pub const RESPONSE_PREFIX = [4]u8{ 0xb1, 0xcb, 0x74, 0x00 };
pub const DEFAULT_CONTROL: u8 = 0x01;

pub const REQUEST_HEADER_SIZE: usize = 12;
pub const RESPONSE_HEADER_SIZE: usize = 16;
pub const MAX_REQUEST_DATA_SIZE: usize = 65535 - 2;
pub const MAX_RESPONSE_PAYLOAD_SIZE: usize = 65535;
pub const MAX_RESPONSE_BUFFER_SIZE: usize = RESPONSE_HEADER_SIZE + MAX_RESPONSE_PAYLOAD_SIZE;
pub const MAX_RESYNC_BYTES: usize = 0x1_0000;

pub const RequestFrame = struct {
    msg_id: u32,
    msg_type: u16,
    data: []const u8,
    control: u8 = DEFAULT_CONTROL,

    pub fn new(msg_id: u32, msg_type: u16, data: []const u8) RequestFrame {
        return .{ .msg_id = msg_id, .msg_type = msg_type, .data = data };
    }

    /// Build a frame whose payload is heap-allocated (safe to return from a
    /// builder function). Release it with `deinit`.
    pub fn owned(allocator: std.mem.Allocator, msg_id: u32, msg_type: u16, data: []const u8) ProtocolError!RequestFrame {
        return .{ .msg_id = msg_id, .msg_type = msg_type, .data = try allocator.dupe(u8, data) };
    }

    pub fn deinit(self: *RequestFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }

    /// Decode an encoded request frame. The returned frame borrows `raw`.
    pub fn decode(raw: []const u8) Error!RequestFrame {
        if (raw.len < REQUEST_HEADER_SIZE) return error.UnexpectedEof;
        if (raw[0] != REQUEST_PREFIX) return error.InvalidData;
        const first_length = try unit.littleU16(raw[6..8]);
        const second_length = try unit.littleU16(raw[8..10]);
        if (first_length != second_length) return error.InvalidData;
        if (first_length < 2) return error.InvalidData;
        const data_length: usize = first_length - 2;
        const expected_length = REQUEST_HEADER_SIZE + data_length;
        if (raw.len != expected_length) return error.LengthMismatch;
        return .{
            .msg_id = try unit.littleU32(raw[1..5]),
            .msg_type = try unit.littleU16(raw[10..12]),
            .control = raw[5],
            .data = raw[REQUEST_HEADER_SIZE..],
        };
    }

    /// Append the encoded frame to `out` (a growable ArrayList).
    pub fn encode(self: RequestFrame, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) ProtocolError!void {
        if (self.data.len > MAX_REQUEST_DATA_SIZE) return error.LimitExceeded;
        const length: u16 = @intCast(self.data.len + 2);
        try out.ensureUnusedCapacity(allocator, REQUEST_HEADER_SIZE + self.data.len);
        out.appendAssumeCapacity(REQUEST_PREFIX);
        appendLe(u32, out, self.msg_id);
        out.appendAssumeCapacity(self.control);
        appendLe(u16, out, length);
        appendLe(u16, out, length);
        appendLe(u16, out, self.msg_type);
        out.appendSliceAssumeCapacity(self.data);
    }
};

fn appendLe(comptime T: type, out: *std.ArrayList(u8), value: T) void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    out.appendSliceAssumeCapacity(&buf);
}

pub const ResponseHeader = struct {
    control: u8,
    msg_id: u32,
    reserved: u8,
    msg_type: u16,
    zip_length: u16,
    length: u16,

    pub fn parse(raw: []const u8) Error!ResponseHeader {
        if (raw.len < RESPONSE_HEADER_SIZE) return error.UnexpectedEof;
        if (!std.mem.eql(u8, raw[0..4], &RESPONSE_PREFIX)) return error.InvalidData;
        return .{
            .control = raw[4],
            .msg_id = try unit.littleU32(raw[5..9]),
            .reserved = raw[9],
            .msg_type = try unit.littleU16(raw[10..12]),
            .zip_length = try unit.littleU16(raw[12..14]),
            .length = try unit.littleU16(raw[14..16]),
        };
    }

    pub fn frameSize(self: ResponseHeader) usize {
        return RESPONSE_HEADER_SIZE + @as(usize, self.zip_length);
    }
};

pub const ResponseFrame = struct {
    control: u8,
    msg_id: u32,
    msg_type: u16,
    zip_length: u16,
    length: u16,
    data: []const u8,
    raw: []const u8,
    response_header_reserved: u8,

    pub fn deinit(self: *const ResponseFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
        allocator.free(self.raw);
    }
};

/// Decode one complete response frame (including optional zlib decompression).
pub fn decodeResponse(
    allocator: std.mem.Allocator,
    raw: []const u8,
    max_payload_size: usize,
) !ResponseFrame {
    if (max_payload_size > MAX_RESPONSE_PAYLOAD_SIZE) return error.InvalidArgument;
    const header = try ResponseHeader.parse(raw);
    const zip_len: usize = header.zip_length;
    const length: usize = header.length;
    if (zip_len > max_payload_size or length > max_payload_size) return error.LimitExceeded;
    const expected = header.frameSize();
    if (raw.len != expected) return error.InvalidData;

    const body = raw[RESPONSE_HEADER_SIZE..];
    var data: []u8 = undefined;
    if (zip_len == length) {
        data = try allocator.dupe(u8, body);
    } else {
        data = try decompressLimited(allocator, body, length);
    }
    errdefer allocator.free(data);
    if (data.len != length) return error.LengthMismatch;
    const raw_copy = try allocator.dupe(u8, raw);
    return .{
        .control = header.control,
        .msg_id = header.msg_id,
        .msg_type = header.msg_type,
        .zip_length = header.zip_length,
        .length = header.length,
        .data = data,
        .raw = raw_copy,
        .response_header_reserved = header.reserved,
    };
}

/// zlib decompress with a hard output cap (matches Rust's bounded decoder).
pub fn decompressLimited(allocator: std.mem.Allocator, payload: []const u8, expected_len: usize) ProtocolError![]u8 {
    var input: std.Io.Reader = .fixed(payload);
    var decompressor: std.compress.flate.Decompress = .init(&input, .zlib, &.{});
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const output_limit = std.math.add(usize, expected_len, 1) catch return error.InvalidData;
    // Stream at most `output_limit` bytes; a valid stream ends before that and
    // returns error.EndOfStream. Anything larger is rejected.
    var total: usize = 0;
    while (true) {
        if (total > expected_len or total == output_limit) return error.Compression;
        const remaining = output_limit - total;
        const n = decompressor.reader.stream(&out.writer, .limited(remaining)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.WriteFailed => return error.OutOfMemory,
            else => return error.Compression,
        };
        total += n;
        if (total > expected_len) return error.Compression;
        if (n == 0) break;
    }
    if (input.seek != payload.len) return error.Compression;
    const written = out.written();
    if (written.len != expected_len) return error.LengthMismatch;
    return out.toOwnedSlice();
}

/// Incremental response-frame decoder. Handles partial frames and prefix
/// resynchronization exactly like the Rust `ResponseFrameDecoder`.
pub const ResponseFrameDecoder = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8) = .empty,
    max_payload_size: usize = MAX_RESPONSE_PAYLOAD_SIZE,
    max_buffer_size: usize = MAX_RESPONSE_BUFFER_SIZE,
    resync_discarded: usize = 0,

    pub fn init(allocator: std.mem.Allocator) ResponseFrameDecoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResponseFrameDecoder) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn bufferedBytes(self: *ResponseFrameDecoder) usize {
        return self.buffer.items.len;
    }

    pub fn feed(self: *ResponseFrameDecoder, data: []const u8) ProtocolError![]ResponseFrame {
        if (self.buffer.items.len > self.max_buffer_size) return error.LimitExceeded;
        if (data.len > self.max_buffer_size - self.buffer.items.len) return error.LimitExceeded;
        var frames: std.ArrayList(ResponseFrame) = .empty;
        errdefer {
            for (frames.items) |*frame| frame.deinit(self.allocator);
            frames.deinit(self.allocator);
        }
        try self.buffer.appendSlice(self.allocator, data);
        while (true) {
            const buf = self.buffer.items;
            if (buf.len == 0) break;
            const prefix_index = std.mem.indexOf(u8, buf, &RESPONSE_PREFIX) orelse {
                const keep = prefixSuffixLength(buf);
                try self.resync(buf.len - keep);
                break;
            };
            if (prefix_index > 0) try self.resync(prefix_index);
            if (self.buffer.items.len < RESPONSE_HEADER_SIZE) break;
            const header = try ResponseHeader.parse(self.buffer.items);
            if (header.zip_length > self.max_payload_size or header.length > self.max_payload_size)
                return error.LimitExceeded;
            const frame_size = header.frameSize();
            if (frame_size > self.max_buffer_size) return error.LimitExceeded;
            if (self.buffer.items.len < frame_size) break;

            const frame = try decodeResponse(self.allocator, self.buffer.items[0..frame_size], self.max_payload_size);
            frames.append(self.allocator, frame) catch |err| {
                frame.deinit(self.allocator);
                return err;
            };
            const remaining = self.buffer.items[frame_size..];
            std.mem.copyForwards(u8, self.buffer.items[0..remaining.len], remaining);
            self.buffer.items.len = remaining.len;
        }
        return frames.toOwnedSlice(self.allocator);
    }

    fn resync(self: *ResponseFrameDecoder, count: usize) !void {
        self.resync_discarded += count;
        if (self.resync_discarded > MAX_RESYNC_BYTES) return error.LimitExceeded;
        const remaining = self.buffer.items[count..];
        std.mem.copyForwards(u8, self.buffer.items[0..remaining.len], remaining);
        self.buffer.items.len = remaining.len;
    }
};

fn prefixSuffixLength(data: []const u8) usize {
    const maximum = @min(data.len, RESPONSE_PREFIX.len - 1);
    var size = maximum;
    while (size > 0) : (size -= 1) {
        if (std.mem.eql(u8, data[data.len - size ..], RESPONSE_PREFIX[0..size])) return size;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Tests using frozen wire vectors from the Rust crate.
// ---------------------------------------------------------------------------

test "request frame matches frozen python header" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    const data = [_]u8{ 0x00, 0x00, 0xa7, 0x26, 0x35, 0x01 };
    try RequestFrame.new(123, 0x044e, &data).encode(std.testing.allocator, &list);
    const expected = [_]u8{ 0x0c, 0x7b, 0, 0, 0, 1, 8, 0, 8, 0, 0x4e, 0x04, 0, 0, 0xa7, 0x26, 0x35, 0x01 };
    try std.testing.expectEqualSlices(u8, &expected, list.items);
}

test "response header and frame decode" {
    const raw = [_]u8{
        0xb1, 0xcb, 0x74, 0x00, 0x02, 0x78, 0x56, 0x34, 0x12, 0xaa, 0x4e, 0x04, 0x02, 0x00, 0x02, 0x00, 0x34, 0x12,
    };
    const header = try ResponseHeader.parse(&raw);
    try std.testing.expectEqual(@as(u32, 0x12345678), header.msg_id);
    try std.testing.expectEqual(@as(u16, 0x044e), header.msg_type);
    var frame = try decodeResponse(std.testing.allocator, &raw, 65535);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x34, 0x12 }, frame.data);
    try std.testing.expectEqual(@as(u8, 0xaa), frame.response_header_reserved);
}

test "zlib frame decodes hello" {
    const compressed = [_]u8{ 0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x06, 0x2c, 0x02, 0x15 };
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(std.testing.allocator);
    try raw.appendSlice(std.testing.allocator, &[_]u8{ 0xb1, 0xcb, 0x74, 0x00, 0, 1, 0, 0, 0, 0, 4, 0, 13, 0, 5, 0 });
    try raw.appendSlice(std.testing.allocator, &compressed);
    var frame = try decodeResponse(std.testing.allocator, raw.items, 65535);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, "hello", frame.data);
}

test "incremental decoder handles single-byte fragments and resync" {
    const frame_bytes = [_]u8{
        0xb1, 0xcb, 0x74, 0x00, 0x00, 0x78, 0x56, 0x34, 0x12, 0x00, 0x4e, 0x04, 0x02, 0x00, 0x02, 0x00, 0x34, 0x12,
    };
    var decoder = ResponseFrameDecoder.init(std.testing.allocator);
    defer decoder.deinit();
    var total: usize = 0;
    for (frame_bytes) |b| {
        const frames = try decoder.feed(&[_]u8{b});
        for (frames) |*f| f.deinit(std.testing.allocator);
        std.testing.allocator.free(frames);
        total += frames.len;
    }
    try std.testing.expectEqual(@as(usize, 1), total);
    try std.testing.expectEqual(@as(usize, 0), decoder.bufferedBytes());
}

test "frame limits and malformed inputs are rejected" {
    const a = std.testing.allocator;
    const tiny = [_]u8{ 0x0c, 0, 0 };
    try std.testing.expectError(error.UnexpectedEof, RequestFrame.decode(&tiny));
    // Response header rejects bad prefix and short input.
    try std.testing.expectError(error.InvalidData, ResponseHeader.parse(&[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }));
    try std.testing.expectError(error.UnexpectedEof, ResponseHeader.parse(&[_]u8{0xb1}));

    // zip_length/length mismatch against raw length.
    const bad = [_]u8{ 0xb1, 0xcb, 0x74, 0x00, 0, 1, 0, 0, 0, 0, 4, 0, 1, 0, 1, 0 };
    try std.testing.expectError(error.InvalidData, decodeResponse(a, &bad, 65535));

    // Oversized declared payload fails the limit check.
    var huge = [_]u8{ 0xb1, 0xcb, 0x74, 0x00, 0, 1, 0, 0, 0, 0, 4, 0, 0xff, 0xff, 0, 0 };
    try std.testing.expectError(error.LimitExceeded, decodeResponse(a, &huge, 100));
    huge[12] = 0;
    try std.testing.expectError(error.LimitExceeded, decodeResponse(a, &huge, 100));
}

test "decoder resynchronizes and reports truncated eof" {
    const a = std.testing.allocator;
    const frame_bytes = [_]u8{
        0xb1, 0xcb, 0x74, 0x00, 0, 1, 0, 0, 0, 0, 4, 0, 1, 0, 1, 0, 0x7f,
    };
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    try wire.appendSlice(a, &[_]u8{ 0xff, 0xee });
    try wire.appendSlice(a, &frame_bytes);
    try wire.appendSlice(a, &frame_bytes);
    var decoder = ResponseFrameDecoder.init(a);
    defer decoder.deinit();
    const frames = try decoder.feed(wire.items);
    for (frames) |*f| f.deinit(a);
    a.free(frames);
    try std.testing.expectEqual(@as(usize, 2), frames.len);
    try std.testing.expectEqual(@as(usize, 2), decoder.resync_discarded);
    try std.testing.expectEqual(@as(usize, 0), decoder.bufferedBytes());

    var truncated = ResponseFrameDecoder.init(a);
    defer truncated.deinit();
    _ = try truncated.feed(&[_]u8{ 0xff, 0xb1, 0xcb });
    try std.testing.expectEqual(@as(usize, 2), truncated.bufferedBytes());
    try std.testing.expectEqual(@as(usize, 1), truncated.resync_discarded);
}

test "compressed payload rejects trailing data" {
    const a = std.testing.allocator;
    const compressed = [_]u8{ 0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x06, 0x2c, 0x02, 0x15 };
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    try raw.appendSlice(a, &[_]u8{ 0xb1, 0xcb, 0x74, 0x00, 0, 1, 0, 0, 0, 0, 4, 0, 13, 0, 5, 0 });
    try raw.appendSlice(a, &compressed);
    try raw.append(a, 0); // trailing byte beyond zip length
    try std.testing.expectError(error.InvalidData, decodeResponse(a, raw.items, 65535));

    // A trailing byte inside the declared compressed stream must also fail.
    var body: [14]u8 = undefined;
    @memcpy(body[0..13], &compressed);
    body[13] = 0;
    try std.testing.expectError(error.Compression, decompressLimited(a, &body, 5));

    // Truncated zlib streams and over-long output are rejected.
    try std.testing.expectError(error.Compression, decompressLimited(a, compressed[0..12], 5));
    try std.testing.expectError(error.Compression, decompressLimited(a, &compressed, 4));
    try std.testing.expectError(error.LengthMismatch, decompressLimited(a, &compressed, 6));
}
