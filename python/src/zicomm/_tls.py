"""TLS 1.3 transports with caller-supplied mutual authentication policy."""

import asyncio
from contextlib import asynccontextmanager
from dataclasses import dataclass
from hashlib import sha256
from math import isfinite
import ipaddress
import socket
import ssl

from ._native import AuthorizationError
from ._asyncio import _AsyncConnection
from ._security import Evidence, PeerSecurity
from ._transport import TransportError, _READ_SIZE, _SyncConnection


@dataclass(frozen=True, slots=True)
class PeerIdentity:
    """Snapshot of the locally verified peer certificate and TLS parameters."""

    fingerprint_sha256: str
    subject_alt_names: tuple[tuple[str, str], ...]
    version: str
    cipher: str


def _context(context, *, server):
    if not isinstance(context, ssl.SSLContext):
        raise TypeError("ssl_context must be an SSLContext")
    protocol = ssl.PROTOCOL_TLS_SERVER if server else ssl.PROTOCOL_TLS_CLIENT
    if context.protocol != protocol or context.verify_mode != ssl.CERT_REQUIRED:
        raise ValueError("TLS requires a role-specific context with CERT_REQUIRED")
    if (context.minimum_version != ssl.TLSVersion.TLSv1_3 or
            context.maximum_version != ssl.TLSVersion.TLSv1_3):
        raise ValueError("TLS context must allow exactly TLS 1.3")
    if not server and (not context.check_hostname or context.hostname_checks_common_name):
        raise ValueError("TLS clients require hostname verification using certificate SANs")
    if context.post_handshake_auth or context.options & getattr(ssl, "OP_IGNORE_UNEXPECTED_EOF", 0):
        raise ValueError("TLS requires initial authentication and strict EOF handling")
    if not context.get_ca_certs():
        raise ValueError("TLS context requires loaded trust anchors")


def _timeout(value):
    if not isfinite(value) or value <= 0:
        raise ValueError("TLS timeouts must be finite and positive")


def _hostname(host, name):
    identity = host if name is None else name
    if not isinstance(identity, str) or not identity:
        raise ValueError("TLS requires an expected server hostname or IP address")
    return identity


def _peer(channel, context, *, server):
    if channel is None or channel.context is not context or channel.version() != "TLSv1.3":
        raise TransportError("TLS handshake did not retain the required context and version")
    _context(context, server=server)
    if channel.session_reused:
        raise TransportError("resumed TLS sessions are outside the authentication contract")
    der = channel.getpeercert(binary_form=True)
    cert = channel.getpeercert()
    if not der or not cert:
        raise TransportError("verified peer certificate missing")
    return PeerIdentity(sha256(der).hexdigest(), tuple(cert.get("subjectAltName", ())),
                        channel.version(), channel.cipher()[0])


def _dns_evidence(peer, expected, *, required):
    # Chain verification completed on this connection. Match the host's
    # configured expected DNS name against an exact dNSName SAN.
    try:
        ascii_name = expected.encode("ascii") if expected is not None else None
    except UnicodeEncodeError:
        ascii_name = None
    if ascii_name:
        try:
            ipaddress.ip_address(expected)
        except ValueError:
            if any(kind == "DNS" and name.isascii() and name.lower() == expected.lower()
                   for kind, name in peer.subject_alt_names):
                evidence = Evidence(PeerSecurity.AUTHENTICATED_INTEGRITY, expected)
                try:
                    evidence.identity()
                except AuthorizationError:
                    pass
                else:
                    return evidence
    if required:
        raise TransportError("peer certificate lacks the configured exact DNS SAN")
    return Evidence(PeerSecurity.AUTHENTICATED_INTEGRITY)


class _SyncTLSConnection(_SyncConnection):
    def __init__(self, channel, capacity, peer, evidence, shutdown_timeout):
        super().__init__(channel, capacity)
        self._peer_identity = peer
        self._transport_evidence = evidence
        self._shutdown_timeout = shutdown_timeout

    @property
    def peer_identity(self):
        self._check_owner()
        return self._peer_identity

    def close(self):
        self._check_owner()
        if self._closed:
            return
        try:
            self._socket.settimeout(self._shutdown_timeout)
            with self._socket.unwrap():
                pass
        except OSError as exc:
            raise TransportError("TLS shutdown failed") from exc
        finally:
            self._close()

    def __exit__(self, exc_type, *_):
        if exc_type is None:
            self.close()
        else:
            self._check_owner()
            self._close()


def _wrap_sync(sock, context, name, capacity, handshake_timeout, shutdown_timeout, peer_dns_name=None):
    channel = None
    server = name is None
    try:
        io_timeout = sock.gettimeout()
        channel = context.wrap_socket(sock, server_side=server, server_hostname=name,
                                      do_handshake_on_connect=False, suppress_ragged_eofs=False)
        channel.settimeout(handshake_timeout)
        channel.do_handshake()
        peer = _peer(channel, context, server=server)
        channel.settimeout(io_timeout)
        expected = peer_dns_name if server else channel.server_hostname
        evidence = _dns_evidence(peer, expected, required=peer_dns_name is not None)
        return _SyncTLSConnection(channel, capacity, peer, evidence, shutdown_timeout)
    except BaseException as exc:
        (channel if channel is not None else sock).close()
        if isinstance(exc, OSError):
            raise TransportError("TLS handshake failed") from exc
        raise


def connect_tls(host, port, *, ssl_context, server_hostname=None, capacity=8,
                connect_timeout=10.0, handshake_timeout=10.0, shutdown_timeout=5.0):
    """Connect with TLS 1.3 and verify the DNS or IP identity in the certificate."""
    _context(ssl_context, server=False)
    name = _hostname(host, server_hostname)
    for value in (connect_timeout, handshake_timeout, shutdown_timeout):
        _timeout(value)
    try:
        sock = socket.create_connection((host, port), timeout=connect_timeout)
    except OSError as exc:
        raise TransportError("TLS TCP connection failed") from exc
    return _wrap_sync(sock, ssl_context, name, capacity, handshake_timeout, shutdown_timeout)


def adopt_tls_socket(sock, *, ssl_context, peer_dns_name: str | None = None, capacity=8, handshake_timeout=10.0,
                     shutdown_timeout=5.0):
    """Transfer an accepted blocking TCP socket into a server-side TLS handshake."""
    _context(ssl_context, server=True)
    if peer_dns_name is not None:
        _hostname(None, peer_dns_name)
    _timeout(handshake_timeout)
    _timeout(shutdown_timeout)
    if sock.gettimeout() == 0 or isinstance(sock, ssl.SSLSocket):
        raise ValueError("TLS adoption requires a blocking plain TCP socket")
    return _wrap_sync(sock, ssl_context, None, capacity, handshake_timeout, shutdown_timeout, peer_dns_name)


class _AsyncTLSConnection(_AsyncConnection):
    def __init__(self, reader, writer, capacity, peer, evidence):
        super().__init__(writer.get_extra_info("socket"), capacity)
        self._reader = reader
        self._writer = writer
        self._channel = writer.get_extra_info("ssl_object")
        self._peer_identity = peer
        self._transport_evidence = evidence

    @property
    def peer_identity(self):
        self._check_owner()
        return self._peer_identity

    def _transport_failed(self) -> bool:
        return self._reader.exception() is not None

    async def _write(self, wire):
        self._writer.write(wire)
        await self._writer.drain()
        if self._writer.is_closing():
            raise TransportError("TLS transport closed during handoff")

    def _require_close_notify(self):
        # StreamReader EOF can also come from the underlying TCP transport.
        # Only a verified TLS close notification produces SSLObject read EOF.
        try:
            if self._channel.read(1) == b"":
                return
        except ssl.SSLZeroReturnError:
            return
        except ssl.SSLError as exc:
            raise TransportError("TLS connection ended without close_notify") from exc
        raise TransportError("TLS connection ended with unconsumed plaintext")

    async def _read(self):
        chunk = await self._reader.read(_READ_SIZE)
        if not chunk:
            self._require_close_notify()
        return chunk

    def _close_transport(self):
        self._writer.transport.abort()

    async def __aexit__(self, exc_type, *_):
        self._check_owner()
        if self._closed:
            return
        try:
            if exc_type is None:
                self._writer.close()
                await self._writer.wait_closed()
                self._require_close_notify()
        except OSError as exc:
            raise TransportError("TLS shutdown failed") from exc
        finally:
            self._close()


async def _wrap_async(sock, context, name, capacity, handshake_timeout, shutdown_timeout, peer_dns_name=None):
    server = name is None
    writer = None
    try:
        if server:
            loop = asyncio.get_running_loop()
            reader = asyncio.StreamReader(limit=_READ_SIZE)
            protocol = asyncio.StreamReaderProtocol(reader)
            transport, _ = await loop.connect_accepted_socket(
                lambda: protocol, sock, ssl=context, ssl_handshake_timeout=handshake_timeout,
                ssl_shutdown_timeout=shutdown_timeout,
            )
            writer = asyncio.StreamWriter(transport, protocol, reader, loop)
        else:
            reader, writer = await asyncio.open_connection(
                sock=sock, ssl=context, server_hostname=name, limit=_READ_SIZE,
                ssl_handshake_timeout=handshake_timeout, ssl_shutdown_timeout=shutdown_timeout,
            )
        channel = writer.get_extra_info("ssl_object")
        peer = _peer(channel, context, server=server)
        expected = peer_dns_name if server else channel.server_hostname
        evidence = _dns_evidence(peer, expected, required=peer_dns_name is not None)
        # asyncio's TLS protocol pauses at >= high, including an empty buffer
        # when high is zero. One byte makes drain wait for any pending bytes.
        writer.transport.set_write_buffer_limits(high=1, low=0)
        return _AsyncTLSConnection(reader, writer, capacity, peer, evidence)
    except BaseException as exc:
        if writer is not None:
            writer.transport.abort()
        else:
            sock.close()
        if isinstance(exc, OSError):
            raise TransportError("TLS handshake failed") from exc
        raise


async def _connect_tcp(host, port, timeout):
    loop = asyncio.get_running_loop()
    try:
        async with asyncio.timeout(timeout):
            records = await loop.getaddrinfo(host, port, type=socket.SOCK_STREAM, proto=socket.IPPROTO_TCP)
            last_error = None
            for family, kind, proto, _, address in records:
                sock = socket.socket(family, kind, proto)
                try:
                    sock.setblocking(False)
                    await loop.sock_connect(sock, address)
                    return sock
                except OSError as exc:
                    last_error = exc
                    sock.close()
                except BaseException:
                    sock.close()
                    raise
            raise OSError("no TCP address accepted the connection") from last_error
    except OSError as exc:
        raise TransportError("TLS TCP connection failed") from exc


@asynccontextmanager
async def connect_tls_async(host, port, *, ssl_context, server_hostname=None, capacity=8,
                            connect_timeout=10.0, handshake_timeout=10.0, shutdown_timeout=5.0):
    """Open a verified TLS connection owned by the entering task."""
    _context(ssl_context, server=False)
    name = _hostname(host, server_hostname)
    for value in (connect_timeout, handshake_timeout, shutdown_timeout):
        _timeout(value)
    sock = await _connect_tcp(host, port, connect_timeout)
    connection = await _wrap_async(sock, ssl_context, name, capacity, handshake_timeout, shutdown_timeout)
    async with connection:
        yield connection


async def adopt_tls_socket_async(sock, *, ssl_context, peer_dns_name: str | None = None, capacity=8, handshake_timeout=10.0,
                                 shutdown_timeout=5.0):
    """Transfer an accepted nonblocking TCP socket into a server-side TLS handshake."""
    _context(ssl_context, server=True)
    if peer_dns_name is not None:
        _hostname(None, peer_dns_name)
    _timeout(handshake_timeout)
    _timeout(shutdown_timeout)
    if sock.gettimeout() != 0 or isinstance(sock, ssl.SSLSocket):
        raise ValueError("async TLS adoption requires a nonblocking plain TCP socket")
    return await _wrap_async(sock, ssl_context, None, capacity, handshake_timeout, shutdown_timeout, peer_dns_name)
