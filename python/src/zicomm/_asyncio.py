"""Asyncio socket progression using the same native connection state."""

import asyncio
from contextlib import asynccontextmanager
import socket

from ._native import AuthorizationError, CapacityError, InvalidStateError
from ._transport import (
    BackpressureError, TransportError, _Connection, _NEED_INPUT, _READ_SIZE,
    _Stream, _address, _check_socket,
)


class _AsyncStream(_Stream):
    async def send(self, payload):
        await self._connection._send(self._native, payload)

    async def recv(self):
        frame = await self._connection._recv(self.id)
        return None if frame is None else frame[1]


class _AsyncConnection(_Connection):
    _current_owner = staticmethod(asyncio.current_task)

    async def __aenter__(self):
        self._check()
        return self

    async def __aexit__(self, *_):
        self.close()

    async def open_stream(self):
        self._check()
        return _AsyncStream(self, self._open_stream())

    async def recv(self):
        return await self._recv(None)

    async def _write(self, wire):
        await asyncio.get_running_loop().sock_sendall(self._socket, wire)

    async def _read(self):
        return await asyncio.get_running_loop().sock_recv(self._socket, _READ_SIZE)

    async def _send(self, stream, payload):
        self._check()
        # Honour pending cancellation before any native sequence commitment.
        await asyncio.sleep(0)
        wire = None
        try:
            wire = self._commit(stream, payload)
            await self._write(wire)
            self._session._finish_send(True)
        except (TypeError, ValueError, CapacityError, InvalidStateError, AuthorizationError):
            if wire is not None:
                self._close()
            raise
        except OSError as exc:
            self._close()
            raise TransportError("socket write failed") from exc
        except BaseException:
            # Native close explicitly fails any outstanding egress commit.
            self._close()
            raise

    async def _recv(self, expected):
        self._check()
        try:
            while True:
                frame = self._buffered(expected)
                if frame is not _NEED_INPUT:
                    return frame
                self._input(await self._read())
        except (BackpressureError, AuthorizationError):
            raise
        except OSError as exc:
            self._close()
            raise TransportError("socket read failed") from exc
        except BaseException:
            self._close()
            raise


def adopt_socket_async(sock, *, capacity=8):
    """Adopt a connected nonblocking loopback TCP socket in the current task."""
    _check_socket(sock)
    if sock.gettimeout() != 0:
        raise ValueError("async Zicomm requires a nonblocking socket")
    if asyncio.current_task() is None:
        raise RuntimeError("async Zicomm requires a running task")
    return _AsyncConnection(sock, capacity)


@asynccontextmanager
async def connect_async(host, port, *, capacity=8):
    """Open a trusted loopback TCP connection owned by the entering task."""
    family, address = _address(host, port)
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        sock.setblocking(False)
        try:
            await asyncio.get_running_loop().sock_connect(sock, address)
        except OSError as exc:
            raise TransportError("socket connection failed") from exc
        async with adopt_socket_async(sock, capacity=capacity) as connection:
            yield connection
    finally:
        sock.close()
