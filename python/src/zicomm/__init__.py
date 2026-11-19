"""Native Zicomm framing and session ownership."""

from ._native import (
    CapacityError,
    InvalidStateError,
    SequenceError,
    Session,
    Stream,
    ZicommError,
    decode,
    encode,
)

__all__ = [
    "Session", "Stream", "encode", "decode", "ZicommError",
    "InvalidStateError", "CapacityError", "SequenceError",
]

from ._asyncio import adopt_socket_async, connect_async
from ._transport import BackpressureError, TransportError, adopt_socket, connect

__all__ += [
    "connect", "connect_async", "adopt_socket", "adopt_socket_async",
    "TransportError", "BackpressureError",
]

from ._tls import (
    PeerIdentity, adopt_tls_socket, adopt_tls_socket_async, connect_tls, connect_tls_async,
)

__all__ += [
    "PeerIdentity", "connect_tls", "connect_tls_async",
    "adopt_tls_socket", "adopt_tls_socket_async",
]
