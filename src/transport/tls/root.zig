const std = @import("std");
const t = @import("zicomm").transport;
const c = @cImport({
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
    @cInclude("openssl/x509v3.h");
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
    @cInclude("netinet/in.h");
});

comptime {
    if (c.OPENSSL_VERSION_MAJOR != 3 or c.OPENSSL_VERSION_MINOR < 5)
        @compileError("zicomm_tls requires OpenSSL 3.5 or newer 3.x development headers");
}

pub const Role = enum { client, server };
pub const Security = t.PeerSecurity;
pub const Progress = enum { ready, would_block };
pub const Config = struct {
    role: Role,
    trust_file: [:0]const u8,
    certificate_file: [:0]const u8,
    key_file: [:0]const u8,
    peer_dns_name: [:0]const u8,
    require_h2: bool = false,
};

const record_size = 16 * 1024;
const bio_size = 32 * 1024;
const cipher_chunk = 4096;

const Engine = struct {
    ssl: *c.SSL,
    wire: *c.BIO,
    fd: c_int,
    security: Security = .handshaking,
    bound: bool = false,
    require_h2: bool = false,
    tcp_eof: bool = false,
    shutdown_started: bool = false,
    shutdown_done: bool = false,
    pending_write: usize = 0,
    pending_read_start: usize = 0,
    pending_read_end: usize = 0,
    write_buf: [record_size]u8 = undefined,
    read_buf: [record_size]u8 = undefined,
};

pub const Storage = struct {
    bytes: [@sizeOf(Engine)]u8 align(@alignOf(Engine)) = undefined,
};

/// The host owns readiness scheduling and must serialize calls on a connection.
pub const Connection = opaque {
    /// Adopt a connected TCP socket only after all TLS configuration succeeds.
    /// The caller keeps the descriptor on error. Both roles require verified
    /// certificate chains and the configured DNS certificate identity.
    pub fn adopt(storage: *Storage, fd: c_int, config: Config) !*Connection {
        if (config.peer_dns_name.len == 0 or std.mem.indexOfScalar(u8, config.peer_dns_name, 0) != null)
            return error.InvalidPeerIdentity;
        var address: c.struct_sockaddr_storage = undefined;
        var address_len: c.socklen_t = @sizeOf(@TypeOf(address));
        if (c.getpeername(fd, @ptrCast(&address), &address_len) != 0) return error.NotConnected;
        if (address.ss_family != c.AF_INET and address.ss_family != c.AF_INET6) return error.WrongSocketFamily;
        var proto: c_int = 0;
        var proto_len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_PROTOCOL, &proto, &proto_len) != 0 or proto != c.IPPROTO_TCP)
            return error.WrongSocketProtocol;

        const ctx = c.SSL_CTX_new(c.TLS_method()) orelse return error.TlsContext;
        defer c.SSL_CTX_free(ctx);
        if (c.SSL_CTX_set_min_proto_version(ctx, c.TLS1_3_VERSION) != 1 or
            c.SSL_CTX_set_max_proto_version(ctx, c.TLS1_3_VERSION) != 1)
            return error.TlsVersion;
        if (c.SSL_CTX_load_verify_locations(ctx, config.trust_file.ptr, null) != 1)
            return error.TrustAnchor;
        if (c.SSL_CTX_use_certificate_chain_file(ctx, config.certificate_file.ptr) != 1 or
            c.SSL_CTX_use_PrivateKey_file(ctx, config.key_file.ptr, c.SSL_FILETYPE_PEM) != 1 or
            c.SSL_CTX_check_private_key(ctx) != 1)
            return error.LocalIdentity;
        c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_PEER | c.SSL_VERIFY_FAIL_IF_NO_PEER_CERT, null);
        if (c.SSL_CTX_set_num_tickets(ctx, 0) != 1) return error.TlsContext;

        if (config.require_h2 and config.role == .server)
            c.SSL_CTX_set_alpn_select_cb(ctx, select_h2, null);
        const ssl = c.SSL_new(ctx) orelse return error.TlsContext;
        errdefer c.SSL_free(ssl);
        const param = c.SSL_get0_param(ssl) orelse return error.TlsContext;
        c.X509_VERIFY_PARAM_set_hostflags(param, c.X509_CHECK_FLAG_NO_WILDCARDS | c.X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
        if (c.SSL_set1_host(ssl, config.peer_dns_name.ptr) != 1) return error.InvalidPeerIdentity;
        if (config.require_h2 and config.role == .client and c.SSL_set_alpn_protos(ssl, h2_wire, h2_wire.len) != 0)
            return error.TlsAlpn;
        switch (config.role) {
            .client => {
                if (c.SSL_set_tlsext_host_name(ssl, config.peer_dns_name.ptr) != 1) return error.InvalidPeerIdentity;
                c.SSL_set_connect_state(ssl);
            },
            .server => c.SSL_set_accept_state(ssl),
        }

        var internal: ?*c.BIO = null;
        var wire: ?*c.BIO = null;
        if (c.BIO_new_bio_pair(&internal, bio_size, &wire, bio_size) != 1)
            return error.TlsBuffer;
        c.SSL_set_bio(ssl, internal, internal);
        const self: *Connection = @ptrCast(&storage.bytes);
        self.data().* = .{ .ssl = ssl, .wire = wire.?, .fd = fd, .require_h2 = config.require_h2 };
        return self;
    }

    pub fn security(self: *const Connection) Security {
        const engine: *const Engine = @ptrCast(@alignCast(self));
        return engine.security;
    }

    /// One step of the real handshake. The host retries under a readiness
    /// policy and a deadline, including when OpenSSL needs the opposite I/O.
    pub fn handshake(self: *Connection) !Progress {
        const e = self.data();
        switch (e.security) {
            .failed, .unverified => return error.TlsFailed,
            .authenticated_integrity => return .ready,
            .handshaking => {},
        }
        return advance_handshake(e) catch |err| {
            e.security = .failed;
            return err;
        };
    }

    fn advance_handshake(e: *Engine) !Progress {
        try pump(e);
        c.ERR_clear_error();
        const rc = c.SSL_do_handshake(e.ssl);
        if (rc != 1) {
            if (try classify(e, rc) == .eof) return error.TlsHandshakeFailed;
            try pump(e);
            return .would_block;
        }
        const certificate = c.SSL_get1_peer_certificate(e.ssl) orelse return error.PeerCertificateRequired;
        c.X509_free(certificate);
        if (c.SSL_get_verify_result(e.ssl) != c.X509_V_OK) return error.PeerVerificationFailed;
        if (e.require_h2 and !has_h2(e)) return error.TlsAlpn;
        try pump(e);
        e.security = .authenticated_integrity;
        return .ready;
    }

    const h2_wire = "\x02h2";

    fn select_h2(_: ?*c.SSL, out: [*c][*c]const u8, out_len: [*c]u8, offered: [*c]const u8, len: c_uint, _: ?*anyopaque) callconv(.c) c_int {
        var selected: [*c]u8 = null;
        if (c.SSL_select_next_proto(&selected, out_len, h2_wire, h2_wire.len, offered, len) != c.OPENSSL_NPN_NEGOTIATED)
            return c.SSL_TLSEXT_ERR_ALERT_FATAL;
        out.* = selected;
        return c.SSL_TLSEXT_ERR_OK;
    }

    fn has_h2(e: *const Engine) bool {
        var name: [*c]const u8 = null;
        var len: c_uint = 0;
        c.SSL_get0_alpn_selected(e.ssl, &name, &len);
        return len == 2 and std.mem.eql(u8, name[0..2], "h2");
    }

    pub fn negotiated_h2(self: *const Connection) bool {
        const engine: *const Engine = @ptrCast(@alignCast(self));
        return engine.security == .authenticated_integrity and has_h2(engine);
    }

    pub fn adapter(self: *Connection) !t.Adapter {
        const e = self.data();
        if (e.security != .authenticated_integrity) return error.TlsNotAuthenticated;
        if (e.bound) return error.AlreadyBound;
        e.bound = true;
        return .init(self, &ops);
    }

    pub fn deinit(self: *Connection) !void {
        if (self.data().bound) return error.AlreadyBound;
        release(self.data());
    }

    const ops: t.Ops = .{ .read = read, .write = write, .shutdown_write = shutdown, .close = close };

    fn data(self: *Connection) *Engine {
        return @ptrCast(@alignCast(self));
    }

    /// Move at most one bounded ciphertext prefix in each socket direction.
    fn pump(e: *Engine) !void {
        var send_ptr: [*c]u8 = null;
        const available = c.BIO_nread0(e.wire, &send_ptr);
        if (available > 0) {
            const n = c.send(e.fd, send_ptr, @intCast(available), c.MSG_DONTWAIT | c.MSG_NOSIGNAL);
            if (n > 0) {
                if (c.BIO_nread(e.wire, &send_ptr, @intCast(n)) != n) return error.TlsBuffer;
            } else if (n < 0) switch (std.c.errno(n)) {
                .AGAIN, .INTR => {},
                else => return error.TlsSocketWrite,
            };
        }

        if (!e.tcp_eof) {
            var recv_ptr: [*c]u8 = null;
            const space = c.BIO_nwrite0(e.wire, &recv_ptr);
            if (space > 0) {
                const n = c.recv(e.fd, recv_ptr, @min(cipher_chunk, @as(usize, @intCast(space))), c.MSG_DONTWAIT);
                if (n > 0) {
                    if (c.BIO_nwrite(e.wire, &recv_ptr, @intCast(n)) != n) return error.TlsBuffer;
                } else if (n == 0) {
                    e.tcp_eof = true;
                    _ = c.BIO_shutdown_wr(e.wire);
                } else switch (std.c.errno(n)) {
                    .AGAIN, .INTR => {},
                    else => return error.TlsSocketRead,
                }
            }
        }
    }

    fn classify(e: *Engine, rc: c_int) !enum { retry, eof } {
        const ssl_error = c.SSL_get_error(e.ssl, rc);
        return switch (ssl_error) {
            c.SSL_ERROR_WANT_READ, c.SSL_ERROR_WANT_WRITE => .retry,
            c.SSL_ERROR_ZERO_RETURN => .eof,
            else => {
                if (c.SSL_get_verify_result(e.ssl) != c.X509_V_OK) return error.PeerVerificationFailed;
                const reason = c.ERR_GET_REASON(c.ERR_peek_last_error());
                if (e.tcp_eof and (ssl_error == c.SSL_ERROR_SYSCALL or reason == c.SSL_R_UNEXPECTED_EOF_WHILE_READING))
                    return error.TlsTruncated;
                return error.TlsProtocol;
            },
        };
    }

    fn read(ctx: *anyopaque, dest: []u8) t.ReadResult {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        return read_step(self.data(), dest) catch |err| {
            self.data().security = .failed;
            return .{ .failed = err };
        };
    }

    fn read_step(e: *Engine, dest: []u8) !t.ReadResult {
        if (e.security != .authenticated_integrity) return error.TlsFailed;
        try pump(e);
        if (e.pending_write != 0) return .would_block;
        if (e.pending_read_start == e.pending_read_end) {
            var n: usize = 0;
            c.ERR_clear_error();
            const rc = c.SSL_read_ex(e.ssl, &e.read_buf, e.read_buf.len, &n);
            if (rc != 1) {
                if (try classify(e, rc) == .eof) return .end_of_stream;
                try pump(e);
                return .would_block;
            }
            e.pending_read_start = 0;
            e.pending_read_end = n;
        }
        const n = @min(dest.len, e.pending_read_end - e.pending_read_start);
        @memcpy(dest[0..n], e.read_buf[e.pending_read_start..][0..n]);
        e.pending_read_start += n;
        return .{ .progress = n };
    }

    fn write(ctx: *anyopaque, source: []const u8) t.WriteResult {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        return write_step(self.data(), source) catch |err| {
            self.data().security = .failed;
            return .{ .failed = err };
        };
    }

    fn write_step(e: *Engine, source: []const u8) !t.WriteResult {
        if (e.security != .authenticated_integrity) return error.TlsFailed;
        if (e.shutdown_started) return error.TlsWriteClosing;
        try pump(e);
        if (e.pending_write == 0) {
            // Leave space for a new record before asking SSL to retain a retry.
            // Reads can continue while established ciphertext is backpressured.
            if (c.BIO_ctrl_pending(e.wire) != 0) return .would_block;
            e.pending_write = @min(source.len, e.write_buf.len);
            @memcpy(e.write_buf[0..e.pending_write], source[0..e.pending_write]);
        } else if (source.len < e.pending_write or !std.mem.eql(u8, source[0..e.pending_write], e.write_buf[0..e.pending_write])) {
            return error.TlsWriteRetryMismatch;
        }
        var n: usize = 0;
        c.ERR_clear_error();
        const rc = c.SSL_write_ex(e.ssl, &e.write_buf, e.pending_write, &n);
        if (rc != 1) {
            if (try classify(e, rc) == .eof) return error.TlsPeerClosed;
            try pump(e);
            return .would_block;
        }
        e.pending_write = 0;
        // Publish the accepted prefix before any further fallible socket step.
        return .{ .progress = n };
    }

    /// Drive queued ciphertext explicitly, even when no further frame is due.
    pub fn flush(self: *Connection) !Progress {
        const e = self.data();
        if (e.security != .authenticated_integrity) return error.TlsNotAuthenticated;
        pump(e) catch |err| {
            e.security = .failed;
            return err;
        };
        return if (c.BIO_ctrl_pending(e.wire) == 0) .ready else .would_block;
    }

    pub fn has_pending_ciphertext(self: *const Connection) bool {
        const e: *const Engine = @ptrCast(@alignCast(self));
        return e.fd >= 0 and c.BIO_ctrl_pending(e.wire) != 0;
    }

    fn shutdown(ctx: *anyopaque) t.ShutdownResult {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        return shutdown_step(self.data()) catch |err| {
            self.data().security = .failed;
            return .{ .failed = err };
        };
    }

    fn shutdown_step(e: *Engine) !t.ShutdownResult {
        if (e.security != .authenticated_integrity) return error.TlsFailed;
        if (e.pending_write != 0) return .would_block;
        e.shutdown_started = true;
        try pump(e);
        if (!e.shutdown_done) {
            c.ERR_clear_error();
            const rc = c.SSL_shutdown(e.ssl);
            if (rc < 0 and try classify(e, rc) == .retry) {
                try pump(e);
                return .would_block;
            }
            e.shutdown_done = c.SSL_get_shutdown(e.ssl) & c.SSL_SENT_SHUTDOWN != 0;
        }
        try pump(e);
        return if (e.shutdown_done and c.BIO_ctrl_pending(e.wire) == 0) .success else .would_block;
    }

    fn close(ctx: *anyopaque) void {
        const self: *Connection = @ptrCast(@alignCast(ctx));
        release(self.data());
    }

    fn release(e: *Engine) void {
        if (e.fd < 0) return;
        c.SSL_free(e.ssl);
        _ = c.BIO_free(e.wire);
        _ = c.close(e.fd);
        e.fd = -1;
        e.security = .failed;
    }
};
