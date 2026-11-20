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
from ._transport import (
    BackpressureError, TransportCapability, TransportError, TransportKind,
    adopt_socket, connect, transport_capabilities,
)

__all__ += [
    "connect", "connect_async", "adopt_socket", "adopt_socket_async",
    "TransportError", "BackpressureError", "TransportCapability", "TransportKind", "transport_capabilities",
]

from ._tls import (
    PeerIdentity, adopt_tls_socket, adopt_tls_socket_async, connect_tls, connect_tls_async,
)

__all__ += [
    "PeerIdentity", "connect_tls", "connect_tls_async",
    "adopt_tls_socket", "adopt_tls_socket_async",
]

from ._native import AuthorizationError
from ._security import (
    AuthorizationDecision, Denial, Effect, Evidence, Identity, Operation, PeerSecurity,
    Policy, Rule,
)

__all__ += [
    "AuthorizationError", "AuthorizationDecision", "Denial", "Effect", "Evidence",
    "Identity", "Operation", "PeerSecurity", "Policy", "Rule",
]
