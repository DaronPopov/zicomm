const std = @import("std");
const t = @import("zicomm").transport;
const tls = @import("zicomm_tls");
const c = @cImport(@cInclude("nghttp2/nghttp2.h"));

pub const Role = tls.Role;
pub const receive_window = 128 * 1024;
pub const send_capacity = 16 * 1024;
const header_limit = 4096;

const Data = struct {
    session: *c.nghttp2_session,
    connection: *tls.Connection,
    lower: t.Adapter,
    role: Role,
    authority: [255]u8 = undefined,
    authority_len: usize,
    stream: i32 = 0,
    ready: bool = false,
    bound: bool = false,
    eof: bool = false,
    ending: bool = false,
    sent_end: bool = false,
    deferred: bool = false,
    aborting: bool = false,
    terminal_output: ?anyerror = null,
    failed: ?anyerror = null,
    closed: bool = false,
    method_ok: bool = false,
    authority_ok: bool = false,
    response_ok: bool = false,
    header_bytes: usize = 0,
    rx: [receive_window]u8 = undefined,
    head: usize = 0,
    len: usize = 0,
    borrowed_credit: usize = 0,
    tx: [send_capacity]u8 = undefined,
    tx_len: usize = 0,
    wire: []const u8 = &.{},
};

pub const Storage = struct { bytes: [@sizeOf(Data)]u8 align(@alignOf(Data)) = undefined };

/// One owner drives the TLS byte stream and all nghttp2 callbacks.
pub const Tunnel = opaque {
    /// The authority is an application-selected CONNECT endpoint, never a
    /// forwarding destination. TLS ownership transfers only on success.
    pub fn init(storage: *Storage, connection: *tls.Connection, role: Role, authority: []const u8) !*Tunnel {
        if (!connection.negotiated_h2()) return error.H2AuthenticationRequired;
        if (authority.len == 0 or authority.len > 255) return error.H2Endpoint;

        var callbacks: ?*c.nghttp2_session_callbacks = null;
        try check(c.nghttp2_session_callbacks_new(&callbacks));
        defer c.nghttp2_session_callbacks_del(callbacks);
        c.nghttp2_session_callbacks_set_on_header_callback(callbacks, header);
        c.nghttp2_session_callbacks_set_on_frame_recv_callback(callbacks, on_frame);
        c.nghttp2_session_callbacks_set_on_data_chunk_recv_callback(callbacks, on_data);
        c.nghttp2_session_callbacks_set_on_stream_close_callback(callbacks, on_close);
        c.nghttp2_session_callbacks_set_on_frame_send_callback(callbacks, on_send);
        var options: ?*c.nghttp2_option = null;
        try check(c.nghttp2_option_new(&options));
        defer c.nghttp2_option_del(options);
        c.nghttp2_option_set_no_auto_window_update(options, 1);
        c.nghttp2_option_set_max_outbound_ack(options, 32);
        c.nghttp2_option_set_max_settings(options, 16);
        c.nghttp2_option_set_max_send_header_block_length(options, header_limit);
        c.nghttp2_option_set_max_deflate_dynamic_table_size(options, 0);

        const self: *Tunnel = @ptrCast(&storage.bytes);
        const d = self.data();
        var session: ?*c.nghttp2_session = null;
        try check(switch (role) {
            .client => c.nghttp2_session_client_new2(&session, callbacks, d, options),
            .server => c.nghttp2_session_server_new2(&session, callbacks, d, options),
        });
        errdefer c.nghttp2_session_del(session);
        const settings = [_]c.nghttp2_settings_entry{
            .{ .settings_id = c.NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, .value = receive_window },
            .{ .settings_id = c.NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS, .value = 1 },
            .{ .settings_id = c.NGHTTP2_SETTINGS_HEADER_TABLE_SIZE, .value = 0 },
            .{ .settings_id = c.NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE, .value = header_limit },
        };
        try check(c.nghttp2_submit_settings(session, 0, &settings, settings.len));
        try check(c.nghttp2_session_set_local_window_size(session, 0, 0, receive_window));
        if (role == .client)
            try check(c.nghttp2_submit_settings(session, 0, &.{ .settings_id = c.NGHTTP2_SETTINGS_ENABLE_PUSH, .value = 0 }, 1));
        var id: i32 = 0;
        if (role == .client) {
            const headers = [_]c.nghttp2_nv{ nv(":method", "CONNECT"), nv(":authority", authority) };
            var provider: c.nghttp2_data_provider2 = .{ .source = .{ .ptr = null }, .read_callback = send_data };
            id = c.nghttp2_submit_request2(session, null, &headers, headers.len, &provider, null);
            try check(id);
        }
        d.* = .{
            .session = session.?,
            .connection = connection,
            .lower = try connection.adapter(),
            .role = role,
            .authority_len = authority.len,
            .stream = id,
        };
        @memcpy(d.authority[0..authority.len], authority);
        return self;
    }

    pub fn is_ready(self: *Tunnel) bool {
        const d = self.data();
        return !d.closed and !d.aborting and d.failed == null and d.ready;
    }

    pub fn adapter(self: *Tunnel) !t.Adapter {
        if (!self.is_ready()) return error.H2NotReady;
        if (self.data().bound) return error.AlreadyBound;
        self.data().bound = true;
        return .init(self, &ops);
    }

    /// No callback escapes this step. Host scheduling supplies readiness and deadlines.
    pub fn step(self: *Tunnel) !bool {
        const d = self.data();
        if (d.closed) return error.AdapterClosed;
        if (d.failed) |err| return err;
        return step_inner(d) catch |err| {
            d.failed = err;
            return err;
        };
    }

    /// Return credit only after the corresponding bytes have left the bounded
    /// receive path, including any frame waiting for acceptance.
    pub fn credit(self: *Tunnel, count: usize) !void {
        const d = self.data();
        if (d.closed) return error.AdapterClosed;
        if (d.failed) |err| return err;
        if (count > d.borrowed_credit) return error.H2InvalidCredit;
        if (count == 0) return;
        const rc = if (d.eof and d.sent_end)
            c.nghttp2_session_consume_connection(d.session, count)
        else
            c.nghttp2_session_consume(d.session, d.stream, count);
        try check(rc);
        d.borrowed_credit -= count;
    }

    pub fn abort(self: *Tunnel) !void {
        const d = self.data();
        if (!self.is_ready() or (d.sent_end and d.eof)) return error.H2NotReady;
        try check(c.nghttp2_submit_rst_stream(d.session, 0, d.stream, c.NGHTTP2_CANCEL));
        d.aborting = true;
    }

    pub fn deinit(self: *Tunnel) !void {
        if (self.data().bound) return error.AlreadyBound;
        release(self.data());
    }

    fn data(self: *Tunnel) *Data {
        return @ptrCast(@alignCast(self));
    }
};

fn check(rc: anytype) !void {
    if (rc < 0) return error.H2Protocol;
}

fn nv(name: []const u8, value: []const u8) c.nghttp2_nv {
    return .{ .name = @constCast(name.ptr), .namelen = name.len, .value = @constCast(value.ptr), .valuelen = value.len, .flags = c.NGHTTP2_NV_FLAG_NO_INDEX };
}

fn step_inner(d: *Data) !bool {
    var progress = false;
    if (d.wire.len == 0) {
        var ptr: [*c]const u8 = null;
        const n = c.nghttp2_session_mem_send2(d.session, &ptr);
        try check(n);
        d.wire = if (n == 0) &.{} else ptr[0..@intCast(n)];
    }
    if (d.wire.len != 0) switch (d.lower.write(d.wire)) {
        .progress => |n| {
            d.wire = d.wire[n..];
            progress = true;
        },
        .would_block => {},
        .failed => |err| return err,
    };
    _ = try d.connection.flush();
    var input: [4096]u8 = undefined;
    switch (d.lower.read(&input)) {
        .progress => |n| {
            const used = c.nghttp2_session_mem_recv2(d.session, &input, n);
            if (used != n) return error.H2Protocol;
            progress = true;
        },
        .would_block => {},
        .failed => |err| return err,
        .end_of_stream => if (!d.eof or !d.sent_end) return error.H2ConnectionClosed,
    }
    if (d.failed) |err| return err;
    if (d.wire.len == 0 and !d.connection.has_pending_ciphertext()) {
        if (d.terminal_output) |err| return err;
    }
    return progress;
}

fn owner(user: ?*anyopaque) *Data {
    return @ptrCast(@alignCast(user.?));
}

fn header(_: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, name: [*c]const u8, n: usize, value: [*c]const u8, v: usize, _: u8, user: ?*anyopaque) callconv(.c) c_int {
    const d = owner(user);
    if (d.ready or frame.*.hd.type != c.NGHTTP2_HEADERS) return 0;
    const field_overhead = 32;
    const remaining = header_limit - d.header_bytes;
    if (remaining < field_overhead or n > remaining - field_overhead or v > remaining - field_overhead - n)
        return c.NGHTTP2_ERR_CALLBACK_FAILURE;
    d.header_bytes += field_overhead + n + v;
    const key = name[0..n];
    const val = value[0..v];
    if (std.mem.eql(u8, key, ":method")) d.method_ok = std.mem.eql(u8, val, "CONNECT");
    if (std.mem.eql(u8, key, ":authority")) d.authority_ok = std.mem.eql(u8, val, d.authority[0..d.authority_len]);
    if (std.mem.eql(u8, key, ":status")) d.response_ok = std.mem.eql(u8, val, "200");
    return 0;
}

fn on_frame(session: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, user: ?*anyopaque) callconv(.c) c_int {
    const d = owner(user);
    const h = frame.*.hd;
    if (h.type == c.NGHTTP2_GOAWAY) {
        d.failed = error.H2ConnectionClosed;
        return 0;
    }
    if (h.type == c.NGHTTP2_RST_STREAM and h.stream_id == d.stream) {
        d.failed = error.H2StreamReset;
        return 0;
    }
    if (h.type == c.NGHTTP2_HEADERS) {
        if (d.ready) return c.NGHTTP2_ERR_CALLBACK_FAILURE;
        if (d.role == .server) {
            if (!d.method_ok or !d.authority_ok) {
                d.failed = error.H2EndpointRejected;
                return 0;
            }
            d.stream = h.stream_id;
            const headers = [_]c.nghttp2_nv{nv(":status", "200")};
            var provider: c.nghttp2_data_provider2 = .{ .source = .{ .ptr = null }, .read_callback = send_data };
            if (c.nghttp2_submit_response2(session, d.stream, &headers, headers.len, &provider) != 0)
                return c.NGHTTP2_ERR_CALLBACK_FAILURE;
        } else if (h.stream_id != d.stream or !d.response_ok) {
            d.failed = error.H2EndpointRejected;
            return 0;
        }
        d.ready = true;
    }
    if (h.stream_id == d.stream and (h.type == c.NGHTTP2_HEADERS or h.type == c.NGHTTP2_DATA) and
        h.flags & c.NGHTTP2_FLAG_END_STREAM != 0) d.eof = true;
    return 0;
}

fn on_data(_: ?*c.nghttp2_session, _: u8, stream: i32, input: [*c]const u8, n: usize, user: ?*anyopaque) callconv(.c) c_int {
    const d = owner(user);
    if (!d.ready or stream != d.stream or n > receive_window - d.len - d.borrowed_credit)
        return c.NGHTTP2_ERR_CALLBACK_FAILURE;
    const tail = (d.head + d.len) % receive_window;
    const first = @min(n, receive_window - tail);
    @memcpy(d.rx[tail..][0..first], input[0..first]);
    @memcpy(d.rx[0 .. n - first], input[first..n]);
    d.len += n;
    return 0;
}

fn on_close(_: ?*c.nghttp2_session, stream: i32, code: u32, user: ?*anyopaque) callconv(.c) c_int {
    const d = owner(user);
    if (stream == d.stream and code != c.NGHTTP2_NO_ERROR and !d.aborting) d.failed = error.H2StreamReset;
    return 0;
}

fn on_send(_: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, user: ?*anyopaque) callconv(.c) c_int {
    const d = owner(user);
    if (frame.*.hd.type == c.NGHTTP2_RST_STREAM and frame.*.hd.stream_id == d.stream)
        d.terminal_output = error.H2StreamReset;
    if (frame.*.hd.type == c.NGHTTP2_GOAWAY)
        d.terminal_output = error.H2ConnectionClosed;
    return 0;
}

fn send_data(_: ?*c.nghttp2_session, _: i32, dest: [*c]u8, capacity: usize, flags: [*c]u32, _: [*c]c.nghttp2_data_source, user: ?*anyopaque) callconv(.c) isize {
    const d = owner(user);
    if (d.tx_len == 0 and !d.ending) {
        d.deferred = true;
        return c.NGHTTP2_ERR_DEFERRED;
    }
    const n = @min(capacity, d.tx_len);
    @memcpy(dest[0..n], d.tx[0..n]);
    std.mem.copyForwards(u8, d.tx[0 .. d.tx_len - n], d.tx[n..d.tx_len]);
    d.tx_len -= n;
    if (d.ending and d.tx_len == 0) {
        flags.* |= c.NGHTTP2_DATA_FLAG_EOF;
        d.sent_end = true;
    }
    return @intCast(n);
}

const ops: t.Ops = .{ .read = read, .write = write, .shutdown_write = shutdown, .close = close };

fn read(ctx: *anyopaque, out: []u8) t.ReadResult {
    const d = @as(*Tunnel, @ptrCast(ctx)).data();
    if (d.failed) |err| return .{ .failed = err };
    if (d.aborting) return .{ .failed = error.H2StreamReset };
    if (d.len == 0) return if (d.eof) .end_of_stream else .would_block;
    const n = @min(out.len, d.len, receive_window - d.head);
    @memcpy(out[0..n], d.rx[d.head..][0..n]);
    d.head = (d.head + n) % receive_window;
    d.len -= n;
    d.borrowed_credit += n;
    return .{ .progress = n };
}

fn write(ctx: *anyopaque, in: []const u8) t.WriteResult {
    const d = @as(*Tunnel, @ptrCast(ctx)).data();
    if (d.failed) |err| return .{ .failed = err };
    if (d.aborting) return .{ .failed = error.H2StreamReset };
    if (d.ending) return .{ .failed = error.H2WriteClosing };
    if (d.tx_len != 0 or d.wire.len != 0) return .would_block;
    const n = @min(in.len, send_capacity);
    if (!resume_send(d)) return .{ .failed = error.H2Protocol };
    @memcpy(d.tx[0..n], in[0..n]);
    d.tx_len = n;
    return .{ .progress = n };
}

fn shutdown(ctx: *anyopaque) t.ShutdownResult {
    const d = @as(*Tunnel, @ptrCast(ctx)).data();
    if (d.failed) |err| return .{ .failed = err };
    if (d.aborting) return .{ .failed = error.H2StreamReset };
    if (!d.ending) {
        if (!resume_send(d)) return .{ .failed = error.H2Protocol };
        d.ending = true;
    }
    return if (d.sent_end and d.wire.len == 0 and !d.connection.has_pending_ciphertext()) .success else .would_block;
}

fn close(ctx: *anyopaque) void {
    release(@as(*Tunnel, @ptrCast(ctx)).data());
}

fn release(d: *Data) void {
    if (d.closed) return;
    c.nghttp2_session_del(d.session);
    d.lower.close();
    d.closed = true;
}

fn resume_send(d: *Data) bool {
    if (!d.deferred) return true;
    if (c.nghttp2_session_resume_data(d.session, d.stream) != 0) return false;
    d.deferred = false;
    return true;
}
