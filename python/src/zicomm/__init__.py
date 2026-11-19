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
