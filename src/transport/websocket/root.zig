const std = @import("std");
const t = @import("zicomm").transport;
const c = @cImport({
    @cInclude("libwebsockets.h");
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/x509v3.h");
});

pub const capacity = 4096;
pub const subprotocol = "zicomm.v1";
pub const Tls = struct {
    trust_file: [:0]const u8,
    certificate_file: ?[:0]const u8,
    key_file: ?[:0]const u8,
    peer_dns_name: [:0]const u8,
};
pub const Config = struct {
    path: [:0]const u8 = "/zicomm",
    tls: ?Tls = null,
    /// Split each nontrivial write across two WebSocket fragments.
    fragment: bool = false,
};
pub const Remote = struct {
    port: u16,
    address: [:0]const u8 = "127.0.0.1",
    protocol: [:0]const u8 = subprotocol,
};

const Data = struct {
    context: ?*c.lws_context = null,
    socket: ?*c.lws = null,
    config: Config,
    server: bool,
    bound: bool = false,
    admitted: bool = false,
    ready: bool = false,
    failed: ?anyerror = null,
    closing: bool = false,
    peer_close: bool = false,
    ended: bool = false,
    destroying: bool = false,
    ping: bool = false,
    pong: bool = false,
    rx: [capacity]u8 = undefined,
    rx_start: usize = 0,
    rx_end: usize = 0,
    owed: usize = 0,
    tx: [capacity]u8 = undefined,
    tx_len: usize = 0,
    tx_offset: usize = 0,
    tx_done: bool = false,
};
pub const Storage = struct { bytes: [@sizeOf(Data)]u8 align(@alignOf(Data)) = undefined };

pub fn library_version() []const u8 {
    return std.mem.span(c.lws_get_library_version());
}

pub const Connection = opaque {
    /// The listener binds IPv4 loopback and admits one connection. Keep config strings live.
    pub fn listen(storage: *Storage, config: Config, listen_port: u16) !*Connection {
        return initialize(storage, config, listen_port, null);
    }

    pub fn connect(storage: *Storage, config: Config, remote: Remote) !*Connection {
        if (config.tls == null and !std.mem.eql(u8, remote.address, "127.0.0.1")) return error.TrustedLoopbackRequired;
        return initialize(storage, config, 0, remote);
    }

    fn initialize(storage: *Storage, config: Config, listen_port: u16, remote: ?Remote) !*Connection {
        if (config.path.len == 0 or config.path.len > 127 or config.path[0] != '/') return error.WebSocketEndpoint;
        const self: *Connection = @ptrCast(&storage.bytes);
        const d = self.data();
        d.* = .{ .config = config, .server = remote == null };
        var info = std.mem.zeroes(c.lws_context_creation_info);
        info.port = if (d.server) listen_port else c.CONTEXT_PORT_NO_LISTEN;
        info.iface = if (d.server) "127.0.0.1" else null;
        info.protocols = &protocols;
        info.user = d;
        info.gid = std.math.maxInt(@TypeOf(info.gid));
        info.uid = std.math.maxInt(@TypeOf(info.uid));
        info.fd_limit_per_thread = 16;
        info.max_http_header_data = 4096;
        info.max_http_header_pool = 4;
        info.vhost_name = "zicomm";
        info.options = c.LWS_SERVER_OPTION_DISABLE_IPV6 | c.LWS_SERVER_OPTION_SKIP_SERVER_CANONICAL_NAME;
        if (config.tls) |tls| {
            if (tls.trust_file.len == 0 or tls.peer_dns_name.len == 0 or
                ((tls.certificate_file == null) != (tls.key_file == null)) or
                (d.server and tls.certificate_file == null)) return error.WebSocketTlsConfig;
            info.options |= c.LWS_SERVER_OPTION_DO_SSL_GLOBAL_INIT | c.LWS_SERVER_OPTION_DISABLE_OS_CA_CERTS;
            if (d.server) {
                info.options |= c.LWS_SERVER_OPTION_REQUIRE_VALID_OPENSSL_CLIENT_CERT;
                info.ssl_ca_filepath = tls.trust_file.ptr;
                info.ssl_cert_filepath = tls.certificate_file.?.ptr;
                info.ssl_private_key_filepath = tls.key_file.?.ptr;
            } else {
                info.client_ssl_ca_filepath = tls.trust_file.ptr;
                info.client_ssl_cert_filepath = if (tls.certificate_file) |file| file.ptr else null;
                info.client_ssl_private_key_filepath = if (tls.key_file) |file| file.ptr else null;
            }
        }
        d.context = c.lws_create_context(&info) orelse return error.WebSocketContext;
        errdefer release(d);
        if (remote) |r| {
            var cc = std.mem.zeroes(c.lws_client_connect_info);
            cc.context = d.context;
            cc.address = r.address.ptr;
            cc.port = r.port;
            cc.host = if (config.tls) |tls| tls.peer_dns_name.ptr else r.address.ptr;
            cc.path = config.path.ptr;
            cc.protocol = r.protocol.ptr;
            cc.local_protocol_name = subprotocol;
            cc.alpn = "http/1.1";
            cc.ssl_connection = if (config.tls != null) c.LCCSCF_USE_SSL else 0;
            cc.pwsi = &d.socket;
            _ = c.lws_client_connect_via_info(&cc) orelse return error.WebSocketConnect;
        }
        return self;
    }

    pub fn port(self: *Connection) !u16 {
        const d = self.data();
        if (!d.server) return error.WebSocketListener;
        const context = d.context orelse return error.AdapterClosed;
        const vhost = c.lws_get_vhost_by_name(context, "zicomm") orelse return error.WebSocketListener;
        return std.math.cast(u16, c.lws_get_vhost_listen_port(vhost)) orelse error.WebSocketListener;
    }

    /// A nonwaiting service turn. The host controls when to call it.
    pub fn step(self: *Connection) !void {
        const d = self.data();
        const context = d.context orelse return error.AdapterClosed;
        if (d.failed) |err| return err;
        if (d.ended) return;
        c.lws_cancel_service(context);
        if (c.lws_service(context, 0) < 0) d.failed = error.WebSocketService;
        if (d.failed) |err| return err;
    }

    pub fn is_ready(self: *Connection) bool {
        const d = self.data();
        return d.ready and d.failed == null and !d.closing and !d.ended;
    }

    pub fn security(self: *Connection) t.PeerSecurity {
        const d = self.data();
        if (d.failed != null or d.ended) return .failed;
        if (d.config.tls == null) return .unverified;
        return if (d.ready) .authenticated_integrity else .handshaking;
    }

    pub fn adapter(self: *Connection) !t.Adapter {
        if (!self.is_ready()) return error.WebSocketNotReady;
        const d = self.data();
        if (d.bound) return error.AlreadyBound;
        d.bound = true;
        return .init(d, &ops);
    }

    /// Return the exact bytes retired by the host, after ingress settlement.
    pub fn credit(self: *Connection, count: usize) !void {
        const d = self.data();
        if (count > d.owed) return error.WebSocketCredit;
        d.owed -= count;
        // One callback worth of bounded storage. A host can release bytes from
        // incomplete frames once copied into the independently bounded ingress.
        if (count != 0 and d.owed == 0 and d.rx_start == d.rx_end) {
            if (d.socket) |socket| {
                if (c.lws_rx_flow_control(socket, 1 | c.LWS_RXFLOW_REASON_FLAG_PROCESS_NOW) != 0)
                    return error.WebSocketFlow;
            }
        }
    }

    pub fn ping(self: *Connection) !void {
        if (!self.is_ready() or self.data().ping) return error.WebSocketNotReady;
        const d = self.data();
        d.pong = false;
        d.ping = true;
        try writable(d);
    }

    pub fn pong_received(self: *Connection) bool {
        return self.data().pong;
    }

    pub fn begin_close(self: *Connection) !void {
        const d = self.data();
        if (!self.is_ready()) return error.WebSocketNotReady;
        if (d.tx_len != 0) return error.WebSocketWritePending;
        if (d.owed != 0 or d.rx_start != d.rx_end) return error.WebSocketReadPending;
        d.closing = true;
        try writable(d);
    }

    pub fn deinit(self: *Connection) !void {
        if (self.data().bound) return error.AlreadyBound;
        release(self.data());
    }

    fn data(self: *Connection) *Data {
        return @ptrCast(@alignCast(self));
    }
};

const protocols = [_]c.lws_protocols{
    .{ .name = "http", .callback = callback },
    .{ .name = subprotocol, .callback = callback, .rx_buffer_size = capacity },
    std.mem.zeroes(c.lws_protocols),
};

fn verified(wsi: *c.lws, d: *Data) bool {
    const tls = d.config.tls orelse return true;
    const ssl = c.lws_get_ssl(wsi) orelse return false;
    if (c.SSL_version(ssl) != c.TLS1_3_VERSION or c.SSL_get_verify_result(ssl) != c.X509_V_OK) return false;
    const cert = c.SSL_get1_peer_certificate(ssl) orelse return false;
    defer c.X509_free(cert);
    return c.X509_check_host(cert, tls.peer_dns_name.ptr, tls.peer_dns_name.len, c.X509_CHECK_FLAG_NO_WILDCARDS | c.X509_CHECK_FLAG_NEVER_CHECK_SUBJECT, null) == 1;
}

fn header_matches(wsi: *c.lws, token: c.lws_token_indexes, expected: []const u8) bool {
    var buf: [128]u8 = undefined;
    const n = c.lws_hdr_copy(wsi, &buf, buf.len, token);
    return n > 0 and std.mem.eql(u8, buf[0..@intCast(n)], expected);
}

fn writable(d: *Data) !void {
    if (c.lws_callback_on_writable(d.socket orelse return error.WebSocketClosed) < 0) {
        d.failed = error.WebSocketWrite;
        return error.WebSocketWrite;
    }
}

fn callback(socket: ?*c.lws, reason: c.lws_callback_reasons, user: ?*anyopaque, input: ?*anyopaque, len: usize) callconv(.c) c_int {
    const wsi = socket orelse return 0;
    const context = c.lws_get_context(wsi) orelse return 0;
    const d: *Data = @ptrCast(@alignCast(c.lws_context_user(context) orelse return 0));
    if (d.destroying) return 0;
    switch (reason) {
        c.LWS_CALLBACK_OPENSSL_LOAD_EXTRA_SERVER_VERIFY_CERTS, c.LWS_CALLBACK_OPENSSL_LOAD_EXTRA_CLIENT_VERIFY_CERTS => {
            if (user) |ptr| if (c.SSL_CTX_set_min_proto_version(@as(*c.SSL_CTX, @ptrCast(ptr)), c.TLS1_3_VERSION) != 1) return -1;
        },
        c.LWS_CALLBACK_HTTP => return -1,
        c.LWS_CALLBACK_FILTER_PROTOCOL_CONNECTION => {
            if (d.admitted or !header_matches(wsi, c.WSI_TOKEN_GET_URI, d.config.path) or
                !header_matches(wsi, c.WSI_TOKEN_PROTOCOL, subprotocol) or !verified(wsi, d)) return 1;
            d.admitted = true;
        },
        c.LWS_CALLBACK_CLIENT_FILTER_PRE_ESTABLISH => {
            if (!header_matches(wsi, c.WSI_TOKEN_PROTOCOL, subprotocol) or !verified(wsi, d)) return 1;
        },
        c.LWS_CALLBACK_ESTABLISHED, c.LWS_CALLBACK_CLIENT_ESTABLISHED => {
            if ((d.server and !d.admitted) or !verified(wsi, d)) {
                if (!d.server) d.failed = error.WebSocketPeer;
                return -1;
            }
            d.socket = wsi;
            d.ready = true;
        },
        c.LWS_CALLBACK_RECEIVE, c.LWS_CALLBACK_CLIENT_RECEIVE => {
            if (!d.ready or d.socket != wsi or c.lws_frame_is_binary(wsi) == 0 or
                d.rx_start != d.rx_end or d.owed != 0 or len > capacity)
            {
                d.failed = error.WebSocketReceive;
                return -1;
            }
            if (len == 0) return 0;
            const bytes: [*]const u8 = @ptrCast(input.?);
            @memcpy(d.rx[0..len], bytes[0..len]);
            d.rx_start = 0;
            d.rx_end = len;
            if (c.lws_rx_flow_control(wsi, 0) != 0) {
                d.failed = error.WebSocketFlow;
                return -1;
            }
        },
        c.LWS_CALLBACK_SERVER_WRITEABLE, c.LWS_CALLBACK_CLIENT_WRITEABLE => {
            if (d.socket != wsi) return 0;
            if (d.closing) {
                c.lws_close_reason(wsi, c.LWS_CLOSE_STATUS_NORMAL, null, 0);
                return -1;
            }
            send(d, wsi) catch |err| {
                d.failed = err;
                return -1;
            };
        },
        c.LWS_CALLBACK_RECEIVE_PONG, c.LWS_CALLBACK_CLIENT_RECEIVE_PONG => {
            if (d.socket == wsi) d.pong = true;
        },
        c.LWS_CALLBACK_WS_PEER_INITIATED_CLOSE => {
            if (d.socket == wsi) d.peer_close = true;
        },
        c.LWS_CALLBACK_CLIENT_CONNECTION_ERROR => d.failed = error.WebSocketConnect,
        c.LWS_CALLBACK_CLOSED, c.LWS_CALLBACK_CLIENT_CLOSED => {
            if (d.socket == wsi) {
                d.socket = null;
                d.ready = false;
                if (d.tx_len != 0 or (!d.peer_close and !d.closing)) {
                    d.failed = error.WebSocketDisconnected;
                } else {
                    d.ended = true;
                }
            }
        },
        else => {},
    }
    return 0;
}

fn send(d: *Data, socket: *c.lws) !void {
    if (d.ping) {
        var buf: [c.LWS_PRE + 1]u8 = undefined;
        buf[c.LWS_PRE] = 1;
        if (c.lws_write(socket, buf[c.LWS_PRE..].ptr, 1, c.LWS_WRITE_PING) < 0) return error.WebSocketWrite;
        d.ping = false;
        if (d.tx_len != 0 and !d.tx_done) try writable(d);
        return;
    }
    if (d.tx_offset == d.tx_len) {
        if (c.lws_partial_buffered(socket) != 0) return writable(d);
        d.tx_done = d.tx_len != 0;
        return;
    }
    const first = d.tx_offset == 0;
    const split = d.config.fragment and d.tx_len > 1 and first;
    const n = if (split) d.tx_len / 2 else d.tx_len - d.tx_offset;
    const flag: c.lws_write_protocol = if (split) c.LWS_WRITE_BINARY | c.LWS_WRITE_NO_FIN else if (first) c.LWS_WRITE_BINARY else c.LWS_WRITE_CONTINUATION;
    const out = d.tx[d.tx_offset..][0..n];
    // Separate scratch keeps libwebsockets' prepadding out of the retained prefix.
    var wire: [c.LWS_PRE + capacity]u8 = undefined;
    @memcpy(wire[c.LWS_PRE..][0..n], out);
    if (c.lws_write(socket, wire[c.LWS_PRE..].ptr, n, flag) != n) return error.WebSocketWrite;
    d.tx_offset += n;
    // An additional writable event fences native tail buffering.
    try writable(d);
}

fn read(ctx: *anyopaque, out: []u8) t.ReadResult {
    const d: *Data = @ptrCast(@alignCast(ctx));
    if (d.failed) |err| return .{ .failed = err };
    const n = @min(out.len, d.rx_end - d.rx_start);
    if (n == 0) {
        if (d.peer_close and d.ended) return .end_of_stream;
        if (d.ended) return .{ .failed = error.WebSocketLocalClose };
        return .would_block;
    }
    @memcpy(out[0..n], d.rx[d.rx_start..][0..n]);
    d.rx_start += n;
    d.owed += n;
    return .{ .progress = n };
}

fn write(ctx: *anyopaque, bytes: []const u8) t.WriteResult {
    const d: *Data = @ptrCast(@alignCast(ctx));
    if (d.failed) |err| return .{ .failed = err };
    if (!d.ready or d.closing) return .{ .failed = error.WebSocketClosed };
    if (d.tx_len != 0) {
        if (bytes.len < d.tx_len or !std.mem.eql(u8, bytes[0..d.tx_len], d.tx[0..d.tx_len])) {
            d.failed = error.WebSocketWriteRetry;
            return .{ .failed = error.WebSocketWriteRetry };
        }
        if (!d.tx_done) return .would_block;
        const n = d.tx_len;
        d.tx_len = 0;
        d.tx_offset = 0;
        d.tx_done = false;
        return .{ .progress = n };
    }
    d.tx_len = @min(bytes.len, capacity);
    @memcpy(d.tx[0..d.tx_len], bytes[0..d.tx_len]);
    writable(d) catch |err| return .{ .failed = err };
    return .would_block;
}

const ops: t.Ops = .{ .read = read, .write = write, .close = close };

fn close(ctx: *anyopaque) void {
    release(@ptrCast(@alignCast(ctx)));
}

fn release(d: *Data) void {
    const context = d.context orelse return;
    d.destroying = true;
    c.lws_context_destroy(context);
    d.context = null;
    d.ready = false;
    d.socket = null;
}
