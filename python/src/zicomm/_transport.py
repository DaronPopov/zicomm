"""Bounded, single-owner TCP over trusted loopback."""

from enum import IntEnum, IntFlag
import ipaddress
import socket
from threading import current_thread

from ._native import AuthorizationError, CapacityError, InvalidStateError, Session, ZicommError, _transport_capabilities
from ._security import Evidence, PeerSecurity, Policy


class TransportKind(IntEnum):
    MEMORY = 0
    TCP = 1
    UNIX = 2
    TLS = 3
    HTTP2 = 4
    WS = 5
    WSS = 6


class TransportCapability(IntFlag):
    ORDERED = 1
    DUPLEX = 2
    WRITE_SHUTDOWN = 4
    AUTH_CAPABLE = 8
    INTEGRITY_CAPABLE = 16
    BACKPRESSURE = 32
    PLATFORM_AVAILABLE = 64
    ZIG_ENGINE_SELECTED = 128


def transport_capabilities(kind: TransportKind) -> TransportCapability:
    """Describe native build capabilities for one transport kind."""
    return TransportCapability(_transport_capabilities(kind))


class TransportError(ZicommError):
    """Socket establishment, delivery, or framing EOF failure."""


class BackpressureError(ZicommError):
    """A different stream must accept its pending frame before reads resume."""

    def __init__(self, stream_id):
        self.stream_id = stream_id
        super().__init__(f"stream {stream_id} has the pending frame")


_READ_SIZE = 16 * 1024
_NEED_INPUT = object()


def _address(host, port):
    address = ipaddress.ip_address(host)
    if not address.is_loopback or getattr(address, "scope_id", None):
        raise ValueError("Zicomm TCP requires a numeric loopback address")
    family = socket.AF_INET if address.version == 4 else socket.AF_INET6
    return family, (str(address), port)


def _check_socket(sock):
    if sock.family not in (socket.AF_INET, socket.AF_INET6):
        raise ValueError("Zicomm requires a connected loopback TCP socket")
    if sock.getsockopt(socket.SOL_SOCKET, socket.SO_TYPE) != socket.SOCK_STREAM:
        raise ValueError("Zicomm requires a connected loopback TCP socket")
    peer = sock.getpeername()
    local = sock.getsockname()
    _address(*peer[:2])
    _address(*local[:2])


class _Connection:
    def __init__(self, sock, capacity):
        self._socket = sock
        self._owner = self._current_owner()
        self._session = Session(capacity)
        self._native_bytes = self._session._network_start()
        self._closed = False
        self._eof = False
        self._chunk = b""
        self._offset = 0
        self._pending = None
        self._guarded = False
        self._policy = None
        self._transport_evidence = Evidence(PeerSecurity.UNVERIFIED)

    @property
    def evidence(self) -> Evidence:
        """Current host attestation for this connection."""
        self._check_owner()
        if self._closed or self._transport_failed():
            return Evidence(PeerSecurity.FAILED)
        return self._transport_evidence

    def _transport_failed(self) -> bool:
        return False

    def configure_policy(self, policy: Policy | None) -> None:
        """Use guarded operations thereafter. A missing policy denies."""
        self._check()
        if policy is not None and not isinstance(policy, Policy):
            raise TypeError("expected a Policy or None")
        self._policy = policy
        self._guarded = True

    def _open_stream(self):
        if self._guarded:
            return self._session.open_stream_guarded(self.evidence.snapshot(self._policy))
        return self._session.open_stream()

    def _commit(self, stream, payload):
        if self._guarded:
            return stream.commit_guarded(payload, self.evidence.snapshot(self._policy))
        return stream._commit(payload)

    def abandon_pending(self) -> None:
        """Terminate the carrier after explicitly abandoning a pending frame."""
        self._check()
        self._session.abandon_pending()
        self._close()

    def _check_owner(self):
        if self._owner is not self._current_owner():
            raise InvalidStateError("connection belongs to another thread or task")

    def _check(self):
        self._check_owner()
        if self._closed:
            raise InvalidStateError("connection is closed")

    def _close(self):
        if not self._closed:
            self._closed = True
            self._chunk = b""
            self._pending = None
            try:
                self._close_transport()
            finally:
                self._session.close()

    def _close_transport(self):
        self._socket.close()

    def close(self):
        """Close the socket and release all native protocol state."""
        self._check_owner()
        self._close()

    def _buffered(self, expected):
        if self._eof:
            return None
        if self._pending is None and self._offset < len(self._chunk):
            used, stream_id, length = self._session._feed(self._chunk, self._offset)
            self._offset += used
            if self._offset == len(self._chunk):
                self._chunk = b""
                self._offset = 0
            if stream_id:
                self._pending = (stream_id, length)
        if self._pending is None:
            return _NEED_INPUT
        stream_id, length = self._pending
        if expected is not None and expected != stream_id:
            raise BackpressureError(stream_id)
        if self._guarded:
            payload = self._session._take(length, self.evidence.snapshot(self._policy))
        else:
            payload = self._session._take(length)
        self._pending = None
        return stream_id, payload

    def _input(self, chunk):
        if chunk:
            self._chunk = chunk
            self._offset = 0
        else:
            try:
                self._session._eof()
            except ValueError as exc:
                raise TransportError("peer disconnected inside a frame") from exc
            self._eof = True

    def _close_stream(self, stream):
        self._check_owner()
        if not self._closed and self._pending is not None:
            try:
                stream_id = stream.id
            except InvalidStateError:
                return
            if stream_id == self._pending[0]:
                raise BackpressureError(stream_id)
        stream.close()


class _Stream:
    def __init__(self, connection, native):
        self._connection = connection
        self._native = native

    @property
    def id(self):
        self._connection._check()
        return self._native.id

    def close(self):
        self._connection._close_stream(self._native)


class _SyncStream(_Stream):
    def send(self, payload):
        """Commit and send one DATA frame."""
        self._connection._send(self._native, payload)

    def recv(self):
        """Receive one frame for this stream, or None on clean EOF."""
        frame = self._connection._recv(self.id)
        return None if frame is None else frame[1]


class _SyncConnection(_Connection):
    _current_owner = staticmethod(current_thread)

    def __enter__(self):
        self._check()
        return self

    def __exit__(self, *_):
        self.close()

    def open_stream(self):
        self._check()
        return _SyncStream(self, self._open_stream())

    def recv(self):
        """Receive the next (stream ID, payload), or None on clean EOF."""
        return self._recv(None)

    def _send(self, stream, payload):
        self._check()
        wire = None
        try:
            wire = self._commit(stream, payload)
            with memoryview(wire) as view:
                offset = 0
                while offset < len(view):
                    sent = self._socket.send(view[offset:])
                    if sent == 0:
                        raise TransportError("socket stopped accepting bytes")
                    offset += sent
            self._session._finish_send(True)
        except (TypeError, ValueError, CapacityError, InvalidStateError, AuthorizationError):
            if wire is not None:
                self._close()
            raise
        except OSError as exc:
            self._close()
            raise TransportError("socket write failed") from exc
        except BaseException:
            self._close()
            raise

    def _recv(self, expected):
        self._check()
        try:
            while True:
                frame = self._buffered(expected)
                if frame is not _NEED_INPUT:
                    return frame
                self._input(self._socket.recv(_READ_SIZE))
        except (BackpressureError, AuthorizationError):
            raise
        except OSError as exc:
            self._close()
            raise TransportError("socket read failed") from exc
        except BaseException:
            self._close()
            raise


def adopt_socket(sock, *, capacity=8):
    """Adopt a connected blocking loopback TCP socket on success."""
    _check_socket(sock)
    if sock.gettimeout() == 0:
        raise ValueError("synchronous Zicomm requires a blocking socket")
    return _SyncConnection(sock, capacity)


def connect(host, port, *, capacity=8, timeout=None):
    """Open a trusted loopback TCP connection owned by the calling thread."""
    family, address = _address(host, port)
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        sock.settimeout(timeout)
        sock.connect(address)
        return adopt_socket(sock, capacity=capacity)
    except OSError as exc:
        sock.close()
        raise TransportError("socket connection failed") from exc
    except BaseException:
        sock.close()
        raise
